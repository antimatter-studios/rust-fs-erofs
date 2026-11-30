//! rust-fs-core's conformance helpers over this driver's layers (#311).
//!
//! `check_healthy` and `check_damaged` (fs_core::layers::conformance) hold
//! `ErofsVolume` to the contract of each layer, and the salvage set
//! (`conformance::salvage::run_sources`) holds `ErofsSalvage` to the
//! salvage verbs' five rules, over an image this crate's builder writes into
//! a file, with one structure damaged per case: an `Overlay` of the damage
//! on that file, so no image is held in memory. Conformance proves the shape of the
//! contract; whether the layers read EROFS correctly is the kernel's call,
//! in tests/layers_kernel.rs.

mod common;

use common::{dir, file, DiskImage};
use fs_core::layers::conformance::salvage::{self, DamagedSource, Evidence, Overlay, SourceDriver};
use fs_core::layers::conformance::{check_damaged, check_healthy, Expected, Limits};
use fs_core::layers::{DamageKind, Extent, OpenVolume};
use fs_core::BlockRead;
use fs_erofs::layers::{ErofsSalvage, ErofsVolume};
use fs_erofs::primitives::inspect_superblock;
use fs_erofs::{mkfs, Filesystem, Inode};
use std::sync::Arc;

const BLOCK: usize = 4096;

fn wide_names() -> Vec<String> {
    (0..300).map(|i| format!("entry-{i:03}")).collect()
}

fn big() -> Vec<u8> {
    (0..5 * BLOCK as u32 + 123)
        .map(|i| (i % 251) as u8)
        .collect()
}

fn tree() -> mkfs::Node<'static> {
    let names = wide_names();
    dir(vec![
        ("hello.txt", file(b"hello\n")),
        ("big.bin", file(&big())),
        ("empty", file(b"")),
        (
            "wide",
            dir(names
                .iter()
                .map(|n| (n.as_str(), file(n.as_bytes())))
                .collect()),
        ),
        ("docs", dir(vec![("readme", file(b"read me\n"))])),
    ])
}

/// The healthy image, in a file.
fn healthy() -> DiskImage {
    DiskImage::build(tree(), 12)
}

fn inode_of(image: &DiskImage, path: &str) -> Inode {
    image.open().lookup_path(path).expect("lookup")
}

/// The salvage set's driver. It owns the files its sources read: the healthy
/// image, and the one damage an overlay cannot make, a shorter file.
struct Erofs {
    healthy: DiskImage,
    truncated: DiskImage,
}

impl Erofs {
    fn new() -> Self {
        let healthy = healthy();
        let truncated = healthy.copy();
        truncated.truncate(healthy.len() - 2 * BLOCK as u64);
        Erofs { healthy, truncated }
    }
}

/// The damaged sources: each loses one structure, and each must leave its
/// evidence on the salvage path while the strict reader refuses it. Each is
/// an `Overlay` of its damage on the healthy file, but for the cut-off one.
fn damaged(erofs: &Erofs, healthy: &Arc<dyn BlockRead>) -> Vec<DamagedSource> {
    let over = || Overlay::new(Arc::clone(healthy));
    let geometry = inspect_superblock(&**healthy).geometry().expect("geometry");
    let mut out = Vec::new();

    out.push(DamagedSource::new(
        "superblock magic destroyed",
        Arc::new(over().patch(1024, [0u8; 4])),
        Evidence::Damage(DamageKind::Signature),
    ));

    let name = erofs.healthy.read(1024 + 0x40, 1)[0];
    out.push(DamagedSource::new(
        "superblock checksum mismatch",
        Arc::new(over().patch(1024 + 0x40, [name ^ 0xFF])),
        Evidence::Damage(DamageKind::Checksum),
    ));

    let wide = inode_of(&erofs.healthy, "/wide");
    let at = u64::from(wide.raw_u) * BLOCK as u64;
    out.push(DamagedSource::new(
        "a directory block destroyed",
        Arc::new(over().patch(at, vec![0xFF; BLOCK])),
        Evidence::Damage(DamageKind::Malformed),
    ));

    let big = inode_of(&erofs.healthy, "/big.bin");
    let at = geometry.inode_offset(big.nid);
    out.push(DamagedSource::new(
        "a file's blocks moved past the source",
        Arc::new(over().patch(at + 0x10, 0x00FF_FFFFu32.to_le_bytes())),
        Evidence::BrokenWalk,
    ));

    out.push(DamagedSource::new(
        "the image's last blocks cut off",
        erofs.truncated.device(),
        Evidence::Damage(DamageKind::Missing),
    ));

    let data = u64::from(big.raw_u) * BLOCK as u64;
    out.push(
        DamagedSource::new(
            "a sector of file data unreadable",
            Arc::clone(healthy),
            Evidence::Damage(DamageKind::Unreadable),
        )
        .unreadable(Extent::new(data + 512, 512)),
    );
    out
}

impl SourceDriver for Erofs {
    type Adapter = ErofsSalvage;
    type StrictError = String;

    fn salvage(&self, source: &dyn BlockRead) -> ErofsSalvage {
        ErofsSalvage::new(source).unwrap_or_else(|_| {
            // No superblock: the hypothesis every image this builder writes
            // satisfies, metadata from block 0.
            ErofsSalvage::from_hypothesis(
                fs_erofs::primitives::Geometry::hypothesis(BLOCK as u64, 0, 0, source.size_bytes())
                    .expect("4 KiB"),
            )
        })
    }

    fn strict(&self, source: Arc<dyn BlockRead>) -> Result<(), String> {
        let fs = Filesystem::open(source).map_err(|e| e.to_string())?;
        let mut queue = vec![fs.root_inode().map_err(|e| e.to_string())?];
        while let Some(dir) = queue.pop() {
            for entry in fs.read_dir(&dir).map_err(|e| e.to_string())? {
                if entry.name == b"." || entry.name == b".." {
                    continue;
                }
                let inode = fs.read_inode(entry.nid).map_err(|e| e.to_string())?;
                if inode.is_dir() {
                    queue.push(inode);
                } else {
                    let mut buf = vec![0u8; inode.size as usize];
                    fs.read_file(&inode, 0, &mut buf)
                        .map_err(|e| e.to_string())?;
                }
            }
        }
        Ok(())
    }

    fn healthy(&self) -> Arc<dyn BlockRead> {
        self.healthy.device()
    }

    fn damaged(&self, healthy: &Arc<dyn BlockRead>) -> Vec<DamagedSource> {
        damaged(self, healthy)
    }
}

#[test]
fn the_salvage_adapter_conforms() {
    salvage::run_sources(&Erofs::new()).assert_conforms();
}

#[test]
fn a_healthy_volume_passes_every_layer_check() {
    let image = healthy();
    let volume = ErofsVolume::open(image.device()).expect("open");
    let mut expected = vec![
        Expected::file("/hello.txt", b"hello\n"),
        Expected::file("/big.bin", &big()),
        Expected::file("/empty", b""),
        Expected::file("/docs/readme", b"read me\n"),
        Expected::directory("/wide"),
        Expected::directory("/docs"),
        Expected::absent("/missing"),
    ];
    for name in wide_names().iter().step_by(37) {
        expected.push(Expected::file(&format!("/wide/{name}"), name.as_bytes()));
    }
    check_healthy(&volume, &expected, &Limits::default()).assert_passed();
}

#[test]
fn every_damaged_volume_opened_for_salvage_passes_the_volume_and_primitive_checks() {
    let erofs = Erofs::new();
    let healthy = erofs.healthy.device();
    for case in damaged(&erofs, &healthy) {
        if !case.unreadable.is_empty() {
            continue; // A file has no unreadable ranges; the salvage set covers them.
        }
        let volume = ErofsVolume::open_for_salvage(case.source).expect("salvage open");
        let report = check_damaged(&volume, &Limits::default());
        assert!(report.passed(), "[{}] {report}", case.name);
    }
}

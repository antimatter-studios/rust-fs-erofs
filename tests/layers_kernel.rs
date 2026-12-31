//! The layers against the Linux kernel, on images `mkfs.erofs` made (#311).
//!
//! The conformance helpers prove the shape of the contract; this proves
//! the layers read EROFS as Linux does. For plain, chunked, LZ4 with
//! ztailpacking, and LZ4HC with fragments and dedupe:
//!
//! - `check_healthy` passes with every file the kernel lists expected at
//!   the bytes the kernel reads;
//! - `FileAPI` lists every directory as the kernel does, with its sizes;
//! - the salvage tree gives every path the kernel walks a parent claim on
//!   the candidate of the directory the kernel finds it in, and the root
//!   the root claim;
//! - with a directory block destroyed, the volume opened for salvage
//!   passes `check_damaged`, and the damage report names that block.

use crate::common::{
    build_with_mkfs_erofs, damaged_copy, dir, file, image_device, mixed_run_files, open_image_path,
    DiskImage,
};
use fs_core::layers::conformance::{check_damaged, check_healthy, Expected, Limits};
use fs_core::layers::{CandidateKind, FileAPI, OpenVolume, Parent, PrimitiveAPI};
use fs_erofs::layers::ErofsVolume;
use fs_erofs::primitives::inspect_superblock;
use fs_erofs::superblock::EROFS_SUPER_OFFSET;
use fs_erofs::{mkfs, Filesystem};
use fs_erofs_test_support::{
    fill_image_region, guest_kernel_read, guest_kernel_read_devices, sha256_hex,
};
use std::collections::BTreeMap;

fn tree() -> fs_erofs::mkfs::Node<'static> {
    let files = mixed_run_files();
    let names: Vec<String> = (0..300).map(|i| format!("entry-{i:03}")).collect();
    dir(vec![
        ("hello.txt", file(b"hello\n")),
        (
            "data",
            dir(files.iter().map(|(n, d)| (n.as_str(), file(d))).collect()),
        ),
        (
            "wide",
            dir(names
                .iter()
                .map(|n| (n.as_str(), file(n.as_bytes())))
                .collect()),
        ),
        (
            "nested",
            dir(vec![("deeper", dir(vec![("leaf.txt", file(b"leaf\n"))]))]),
        ),
        ("empty", dir(vec![])),
    ])
}

/// Every path the kernel walks: path -> (inode, type, size, SHA-256 for
/// a file).
type Walk = BTreeMap<String, (u64, char, u64, Option<String>)>;

fn kernel_walk(image: &std::path::Path) -> Walk {
    let out = guest_kernel_read(
        image.to_str().expect("utf-8 image path"),
        r#"cd "$MNT"
find . -printf '%P|%i|%y|%s\n' | while IFS='|' read -r p i y s; do
    h=-
    if [ "$y" = f ]; then h="$(sha256sum < "$p")"; h="${h%% *}"; fi
    printf '/%s|%s|%s|%s|%s\n' "$p" "$i" "$y" "$s" "$h"
done"#,
    );
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(|line| {
            let f: Vec<&str> = line.split('|').collect();
            let path = if f[0] == "/" {
                "/".to_string()
            } else {
                f[0].to_string()
            };
            (
                path,
                (
                    f[1].parse().unwrap(),
                    f[2].chars().next().unwrap(),
                    f[3].parse().unwrap(),
                    (f[4] != "-").then(|| f[4].to_string()),
                ),
            )
        })
        .collect()
}

fn open(image: &std::path::Path) -> ErofsVolume {
    ErofsVolume::open(image_device(image)).expect("open")
}

const SHAPES: [&[&str]; 4] = [
    &["-b4096"],
    &["-b4096", "--chunksize=8192"],
    &["-b4096", "-zlz4", "-Eztailpacking"],
    &["-b4096", "-zlz4hc", "-Efragments,dedupe"],
];

#[test]
fn the_layers_read_mkfs_erofs_images_as_the_kernel_reads_them() {
    let built = tree();
    let built_files: BTreeMap<String, Vec<u8>> = {
        let mut out = BTreeMap::new();
        out.insert("/hello.txt".to_string(), b"hello\n".to_vec());
        out.insert("/nested/deeper/leaf.txt".to_string(), b"leaf\n".to_vec());
        for (n, d) in mixed_run_files() {
            out.insert(format!("/data/{n}"), d);
        }
        for i in 0..300 {
            let n = format!("entry-{i:03}");
            out.insert(format!("/wide/{n}"), n.into_bytes());
        }
        out
    };
    let limits = Limits {
        max_nodes: 8192,
        ..Limits::default()
    };
    for args in SHAPES {
        let img = build_with_mkfs_erofs(args, &built);
        let kernel = kernel_walk(&img.path);
        let volume = open(&img.path);

        // check_healthy, expecting what the kernel reads.
        let mut expected = Vec::new();
        for (path, (_, kind, _, hash)) in &kernel {
            match kind {
                'd' if path != "/" => expected.push(Expected::directory(path)),
                'f' => {
                    let data = &built_files[path];
                    assert_eq!(
                        Some(sha256_hex(data)),
                        *hash,
                        "{args:?} {path}: the kernel reads other bytes than were built"
                    );
                    expected.push(Expected::file(path, data));
                }
                _ => {}
            }
        }
        expected.push(Expected::absent("/not-there"));
        let report = check_healthy(&volume, &expected, &limits);
        let failed: Vec<_> = report.failures().collect();
        assert!(failed.is_empty(), "{args:?}: {report}");

        // FileAPI lists each path at the kernel's inode and size.
        for (path, (ino, _, size, _)) in &kernel {
            let node = volume
                .lookup(path)
                .unwrap_or_else(|e| panic!("{args:?} {path}: {e}"));
            assert_eq!(node, *ino, "{args:?} {path}: inode");
            if !path.ends_with('/') && kernel[path].1 == 'f' {
                assert_eq!(
                    volume.metadata(&node).unwrap().size,
                    *size,
                    "{args:?} {path}"
                );
            }
        }

        // The salvage tree: each path's candidate claims the directory the
        // kernel finds it in.
        let salvage = volume.salvage().expect("salvage");
        let candidates = salvage.all_candidates().expect("candidates");
        let at: BTreeMap<u64, u64> = candidates
            .iter()
            .map(|c| (c.detail, c.location.offset))
            .collect();
        let tree = salvage.rebuild_tree(&candidates).expect("tree");
        let claims: BTreeMap<u64, Vec<Parent>> = tree
            .nodes
            .iter()
            .map(|n| (n.candidate, n.parents.iter().map(|c| c.parent).collect()))
            .collect();
        for (path, (ino, kind, _, _)) in &kernel {
            let Some(offset) = at.get(ino) else {
                panic!("{args:?} {path}: inode {ino} is not a candidate");
            };
            let want = if path == "/" {
                Parent::Root
            } else {
                let parent = path.rsplit_once('/').unwrap().0;
                let parent = if parent.is_empty() { "/" } else { parent };
                Parent::Candidate(at[&kernel[parent].0])
            };
            assert!(
                claims[offset].contains(&want),
                "{args:?} {path}: claims {:?}, not {want:?}",
                claims[offset]
            );
            let candidate = candidates.iter().find(|c| c.detail == *ino).unwrap();
            let kind_ok = match kind {
                'd' => candidate.kind == CandidateKind::Directory,
                'f' => candidate.kind == CandidateKind::File,
                _ => true,
            };
            assert!(kind_ok, "{args:?} {path}: {:?}", candidate.kind);
        }
    }
}

#[test]
fn a_damaged_mkfs_erofs_image_passes_the_damaged_checks_and_names_its_damage() {
    let img = build_with_mkfs_erofs(&["-b4096"], &tree());
    let kernel = kernel_walk(&img.path);
    let volume = open(&img.path);
    let wide = open_image_path(&img.path)
        .read_inode(kernel["/wide"].0)
        .unwrap();
    let block = u64::from(wide.raw_u) * 4096;
    drop(volume);
    let (image, _guard) = damaged_copy("layers-damage", &img.path);
    fill_image_region(&image, block, 4096, 0xFF);
    // The kernel still mounts it and reads the files outside the block.
    let damaged_walk = guest_kernel_read(
        image.to_str().unwrap(),
        "cat \"$MNT/hello.txt\" && ! ls \"$MNT/wide\" > /dev/null 2>&1 && echo OK",
    );
    assert_eq!(
        String::from_utf8_lossy(&damaged_walk.stdout)
            .trim_end()
            .lines()
            .last(),
        Some("OK")
    );

    let volume = ErofsVolume::open_for_salvage(image_device(&image)).expect("salvage open");
    let report = check_damaged(&volume, &Limits::default());
    assert!(report.passed(), "{report}");
    let mut damage = Vec::new();
    volume
        .salvage()
        .unwrap()
        .report_damage(&mut damage)
        .expect("report");
    assert!(
        damage
            .iter()
            .any(|d| d.location.offset >= block && d.location.offset < block + 4096),
        "no damage reported in the destroyed block at {block}: {damage:#?}"
    );
}

/// A two-device image built by this crate's writer: a chunked file whose
/// second chunk lives on a second device named by the device table.
/// Mirrors the fixture `tests/layers_conformance.rs` walks, but keeps the
/// devices as files so each can be mounted as its own loop device.
fn two_device_image() -> (DiskImage, DiskImage, Vec<u8>) {
    const BLOCK: u64 = 4096;
    let first = vec![b'A'; BLOCK as usize];
    let second = vec![b'B'; BLOCK as usize];
    let file = mkfs::Node::ChunkedFile {
        mode: mkfs::DEFAULT_FILE_MODE,
        chunk_bits: 0,
        chunks: vec![Some(first.clone()), Some(second.clone())],
        use_indexed_format: true,
        meta: mkfs::NodeMeta::default(),
        xattrs: Vec::new(),
    };
    let primary = DiskImage::build(dir(vec![("split.bin", file)]), 12);
    let device = primary.device();
    let fs = Filesystem::open(device.clone()).expect("open");
    let inode = fs.lookup_path("/split.bin").expect("lookup");
    let sb = inspect_superblock(&*device).fields.expect("superblock");
    let map_start = inode.body_end(&sb);
    drop(fs);

    // Add the device table to the superblock and clear the checksum bit,
    // because these bytes are patched after the writer computed it.
    let mut raw = primary.read(EROFS_SUPER_OFFSET, 128);
    raw[0x08..0x0C].copy_from_slice(&0u32.to_le_bytes());
    let incompat = u32::from_le_bytes(raw[0x50..0x54].try_into().unwrap());
    raw[0x50..0x54].copy_from_slice(&(incompat | 0x8).to_le_bytes());
    raw[0x56..0x58].copy_from_slice(&1u16.to_le_bytes());
    raw[0x58..0x5A].copy_from_slice(&9u16.to_le_bytes());
    primary.write(EROFS_SUPER_OFFSET, &raw);

    // Device table slot at 9 * 128: tag "blob1", one block long.
    let mut slot = [0u8; 128];
    slot[..5].copy_from_slice(b"blob1");
    slot[64..68].copy_from_slice(&1u32.to_le_bytes());
    primary.write(9 * 128, &slot);

    // Chunk 1's indexed entry names device 1 at its block 0.
    primary.write(map_start + 8 + 2, &1u16.to_le_bytes());
    primary.write(map_start + 8 + 4, &0u32.to_le_bytes());

    let extra = DiskImage::zeros(BLOCK);
    extra.write(0, &second);
    let expected = [first, second].concat();
    (primary, extra, expected)
}

#[test]
fn the_kernel_mounts_a_two_device_image_and_reads_the_spanning_file() {
    let (primary, extra, expected) = two_device_image();
    let primary_path = primary.path().to_str().expect("utf-8 primary path");
    let extra_path = extra.path().to_str().expect("utf-8 extra path");
    let out = guest_kernel_read_devices(
        &[primary_path, extra_path],
        r#"printf 'kernel\t%s\n' "$(uname -srm)" >&2
printf 'losetup\t%s\n' "$(losetup --version 2>&1 | head -n1)" >&2
printf 'mount\t%s\n' "$(mount --version 2>&1 | head -n1)" >&2
cat "$MNT/split.bin""#,
    );
    assert!(
        out.status.success(),
        "the kernel could not read the spanning file ({:?}):\n{}{}",
        out.status.code(),
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    let versions = String::from_utf8_lossy(&out.stderr);
    assert!(
        versions
            .lines()
            .any(|line| line.starts_with("kernel\tLinux ")),
        "the kernel version was not recorded:\n{versions}"
    );
    assert_eq!(
        out.stdout, expected,
        "the kernel read different bytes from the file spanning both devices:\n{versions}"
    );
    println!("[kernel vm] multi-device oracle versions:\n{versions}");
}

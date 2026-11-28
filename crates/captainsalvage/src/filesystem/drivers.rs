//! The registry of drivers the engine reads through rust-fs-core's layers, and the one object they are all read as.
//!
//! A driver that implements `OpenVolume`, `PrimitiveAPI` (with a `SalvageAdapter`) and `FileAPI` is added here with one
//! entry: the bytes its volumes begin with (to tell it from the others), its `probe`, how to `open` it, and what it
//! lacks (`Capabilities`). Nothing else in the engine names the format. It gets a `FilesystemKind` label, which is only a
//! label: the shared engine asks what a volume can do (`Claims::Driver`, `FilesystemDetails::Driver`, the derived
//! support rows), and never which driver it is.
//!
//! Every registered driver is read as a [`DriverAccess`], an object-safe view of `generic::GenericVolume` over the
//! driver, so the engine holds one type for any of them.

use super::fat_generic::Overlay;
use super::generic::{capability_rows, DerivedCapability, GenericVolume};
use super::salvage::{FilesystemBoot, Inspected};
use super::{
    Capability, DriverFacts, FilesystemDetails, FilesystemKind, RecordEntry, SalvageEntry, Support,
    VolumeGeometry, STORAGE_DRIVER, STORAGE_DRIVER_NODE, STORAGE_DRIVER_PARTIAL,
};
use crate::changes::StructureCopy;
use crate::source::BlockSource;
use anyhow::{anyhow, bail, Result};
use fs_core_layers::layers::{
    Candidate, CandidateKind, CandidateState, Capabilities, Damage, Extent, ExtentWalk, FileAPI,
    Geometry, Integrity, OpenVolume, Parent, PrimitiveAPI, Probe, Recognition, SalvageAdapter,
    Structure, StructureRole, VolumeHealth, VolumeSupport,
};
use fs_core_layers::BlockRead;
use serde::de::DeserializeOwned;
use serde::Serialize;
use std::ops::ControlFlow;
use std::sync::Arc;

/// How a driver opens a volume over a source it is lent.
pub type OpenDriver = fn(Arc<dyn BlockRead>) -> Result<Box<dyn DriverAccess>>;

/// One driver in the registry.
pub struct RegisteredDriver {
    pub kind: FilesystemKind,
    /// The name the driver gives its format (`VolumeAPI::format`).
    pub format: &'static str,
    /// Bytes every volume of the format has, as `(offset, bytes)` in its first 2048: enough to tell it from the others
    /// without opening it. The driver's own `probe` then says whether it is intact.
    pub magic: &'static [(usize, &'static [u8])],
    pub probe: fn(&dyn BlockRead) -> Result<Probe>,
    pub open: OpenDriver,
    /// What the driver's salvage adapter lacks, which the support rows are derived from.
    pub capabilities: fn() -> Capabilities,
    /// The number the map gives the volume's root folder. Every other candidate of the volume is numbered from
    /// [`FIRST_RECORD`], so this must be below it.
    pub root_record: u32,
}

/// The first number the map gives a driver's candidates, in the order they are stored. A driver's root folder has the number its
/// entry says (`RegisteredDriver::root_record`), below this.
pub const FIRST_RECORD: i64 = 16;

/// The volumes of a driver, as the engine reads them: the geometry, what the driver says it supports, how healthy its
/// own structures are, where they are, and what is damaged.
/// A driver's candidate as the engine keeps it: the fields every format has, and the whole candidate as JSON, which the
/// driver is handed back to walk it, read it and place it. The engine never looks inside it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DriverRecord {
    /// The driver's `candidate_id`: what trees and parent claims name, unique among the candidates of one source.
    pub id: u64,
    /// The record bytes that describe the candidate.
    pub location: Extent,
    pub name: Option<String>,
    pub kind: CandidateKind,
    pub state: CandidateState,
    pub integrity: Integrity,
    /// The logical size the record claims.
    pub size: Option<u64>,
    pub candidate: String,
}

impl DriverRecord {
    /// A record rebuilt from what the map stored of it: the driver is given back the candidate, and reads nothing else.
    pub fn stored(id: u64, candidate: String) -> Self {
        Self {
            id,
            location: Extent::new(0, 0),
            name: None,
            kind: CandidateKind::Other,
            state: CandidateState::Live,
            integrity: Integrity::Unchecked,
            size: None,
            candidate,
        }
    }
}

/// What a parent claim names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ParentRef {
    Root,
    Record(u64),
}

/// A parent a candidate claims, and the name that claim gives it (as bytes, as the directory entry stores it), when it has one.
pub type NamedClaim = (ParentRef, Option<Vec<u8>>);

/// One bounded read of a candidate's bytes: the bytes, and the ranges of them (from the start of the read) that could not
/// be read, which are zeros in the bytes.
pub struct DriverRead {
    pub data: Vec<u8>,
    pub unreadable: Vec<Extent>,
}

pub trait DriverAccess: Send + Sync {
    fn format(&self) -> &'static str;
    fn geometry(&self) -> Result<Geometry>;
    fn support(&self) -> Result<VolumeSupport>;
    fn health(&self) -> Result<VolumeHealth>;
    fn structures(&self) -> Result<Vec<Structure>>;
    /// The first `limit` things the driver finds wrong in the volume's own structures (its salvage audit, which reads the
    /// metadata tables the quick verdict of `health` does not). A volume can have millions: none are held past the limit.
    fn damage(&self, limit: usize) -> Result<Vec<Damage>>;
    /// Hands every candidate whose record starts inside `range` to `sink`, as the scan reads the source a cluster at a
    /// time. Nothing is held: the engine keeps a cluster's records, never the volume's.
    fn find(
        &self,
        range: Extent,
        sink: &mut dyn FnMut(DriverRecord) -> ControlFlow<()>,
    ) -> Result<()>;
    /// The storage a candidate claims, as far as its map could be followed.
    fn walk(&self, record: &DriverRecord) -> Result<ExtentWalk>;
    /// The parents each of `files` claims, found with `folders` (every folder of the volume) beside them, in the order of
    /// `files`. A candidate whose folder is not among the `folders` has no claim.
    fn parents(
        &self,
        folders: &[DriverRecord],
        files: &[DriverRecord],
    ) -> Result<Vec<Vec<ParentRef>>>;
    /// The same claims with the name each gives its candidate. A format that keeps its names in directory entries (ext4,
    /// XFS, Btrfs, EROFS) has them here and nowhere else: the candidate itself carries none. A driver that names its
    /// candidates gives none here, which is the default.
    fn claims(
        &self,
        folders: &[DriverRecord],
        files: &[DriverRecord],
    ) -> Result<Vec<Vec<NamedClaim>>> {
        Ok(self
            .parents(folders, files)?
            .into_iter()
            .map(|claims| claims.into_iter().map(|claim| (claim, None)).collect())
            .collect())
    }
    /// `length` bytes of the node at `path` (from the root, `/`-separated), from `start`, through the driver's file layer: a
    /// file's bytes, a symbolic link's target, nothing for a special file. For a candidate that is not a stream of bytes
    /// the driver walks.
    fn read_node(&self, path: &str, start: u64, length: u64) -> Result<Vec<u8>>;
    /// `length` bytes of what the walk rebuilds, from `start`, decoding what the driver stored compressed. A stretch whose
    /// source bytes cannot be read is zeros, and named.
    fn read(&self, walk: &ExtentWalk, start: u64, length: u64) -> Result<DriverRead>;
}

fn record_of<D: Serialize>(id: u64, candidate: &Candidate<D>) -> Result<DriverRecord> {
    Ok(DriverRecord {
        id,
        location: candidate.location,
        name: candidate.name.clone(),
        kind: candidate.kind,
        state: candidate.state,
        integrity: candidate.integrity,
        size: candidate.size,
        candidate: serde_json::to_string(candidate)?,
    })
}

fn candidate_of<D: DeserializeOwned>(record: &DriverRecord) -> Result<Candidate<D>> {
    Ok(serde_json::from_str(&record.candidate)?)
}

impl<V> DriverAccess for GenericVolume<V>
where
    V: OpenVolume + PrimitiveAPI + FileAPI + Send + Sync,
    <V as PrimitiveAPI>::Adapter: SalvageAdapter + Sized,
{
    fn format(&self) -> &'static str {
        GenericVolume::format(self)
    }
    fn geometry(&self) -> Result<Geometry> {
        GenericVolume::geometry(self)
    }
    fn support(&self) -> Result<VolumeSupport> {
        GenericVolume::support(self)
    }
    fn health(&self) -> Result<VolumeHealth> {
        GenericVolume::health(self)
    }
    fn structures(&self) -> Result<Vec<Structure>> {
        GenericVolume::structures(self)
    }
    fn damage(&self, limit: usize) -> Result<Vec<Damage>> {
        let mut found: Vec<Damage> = Vec::new();
        self.volume()
            .salvage()?
            .report_damage(&mut |damage: Damage| {
                found.push(damage);
                if found.len() >= limit {
                    ControlFlow::Break(())
                } else {
                    ControlFlow::Continue(())
                }
            })?;
        Ok(found)
    }
    fn find(
        &self,
        range: Extent,
        sink: &mut dyn FnMut(DriverRecord) -> ControlFlow<()>,
    ) -> Result<()> {
        let adapter = self.volume().adapter()?;
        let mut found: Vec<Candidate<<V::Adapter as SalvageAdapter>::Detail>> = Vec::new();
        self.volume()
            .salvage()?
            .find_candidates(range, &mut found)?;
        for candidate in &found {
            let record = record_of(adapter.candidate_id(candidate), candidate)?;
            if sink(record).is_break() {
                break;
            }
        }
        Ok(())
    }
    fn walk(&self, record: &DriverRecord) -> Result<ExtentWalk> {
        let candidate = candidate_of(record)?;
        GenericVolume::extents(self, &candidate)
    }
    fn parents(
        &self,
        folders: &[DriverRecord],
        files: &[DriverRecord],
    ) -> Result<Vec<Vec<ParentRef>>> {
        Ok(self
            .claims(folders, files)?
            .into_iter()
            .map(|claims| claims.into_iter().map(|(parent, _)| parent).collect())
            .collect())
    }
    fn claims(
        &self,
        folders: &[DriverRecord],
        files: &[DriverRecord],
    ) -> Result<Vec<Vec<NamedClaim>>> {
        let mine: std::collections::HashSet<u64> = files.iter().map(|file| file.id).collect();
        let candidates: Vec<Candidate<<V::Adapter as SalvageAdapter>::Detail>> = files
            .iter()
            .chain(folders.iter().filter(|folder| !mine.contains(&folder.id)))
            .map(candidate_of)
            .collect::<Result<_>>()?;
        let tree = self.volume().salvage()?.rebuild_tree(&candidates)?;
        let claims: std::collections::HashMap<u64, Vec<NamedClaim>> = tree
            .nodes
            .iter()
            .map(|node| {
                (
                    node.candidate,
                    node.parents
                        .iter()
                        .map(|claim| {
                            let parent = match claim.parent {
                                Parent::Root => ParentRef::Root,
                                Parent::Candidate(id) => ParentRef::Record(id),
                            };
                            (parent, claim.name.clone())
                        })
                        .collect(),
                )
            })
            .collect();
        Ok(files
            .iter()
            .map(|file| claims.get(&file.id).cloned().unwrap_or_default())
            .collect())
    }
    fn read_node(&self, path: &str, start: u64, length: u64) -> Result<Vec<u8>> {
        let volume = self.volume();
        let node = volume.lookup(path).map_err(|error| anyhow!("{error}"))?;
        let kind = volume
            .metadata(&node)
            .map_err(|error| anyhow!("{error}"))?
            .kind;
        let whole = match kind {
            fs_core_layers::layers::NodeKind::Symlink => volume
                .read_link(&node)
                .map_err(|error| anyhow!("{error}"))?,
            fs_core_layers::layers::NodeKind::File => {
                let mut bytes = vec![0u8; usize::try_from(length)?];
                let read = volume
                    .read_at(&node, start, &mut bytes)
                    .map_err(|error| anyhow!("{error}"))?;
                bytes.truncate(read);
                return Ok(bytes);
            }
            _ => Vec::new(),
        };
        let from = usize::try_from(start)
            .unwrap_or(usize::MAX)
            .min(whole.len());
        let to = from
            .saturating_add(usize::try_from(length).unwrap_or(usize::MAX))
            .min(whole.len());
        Ok(whole[from..to].to_vec())
    }
    fn read(&self, walk: &ExtentWalk, start: u64, length: u64) -> Result<DriverRead> {
        let adapter = self.volume().adapter()?;
        let plan = walk.plan();
        let reader = adapter.plan_reader(self.volume().source(), &plan)?;
        let end = start.saturating_add(length).min(reader.len());
        if start >= end {
            return Ok(DriverRead {
                data: Vec::new(),
                unreadable: Vec::new(),
            });
        }
        let mut data = vec![0u8; usize::try_from(end - start)?];
        let read = reader.read_at(start, &mut data)?;
        data.truncate(usize::try_from(read.length)?);
        Ok(DriverRead {
            data,
            unreadable: read
                .unreadable()
                .map(|range| Extent::new(range.offset - start, range.length))
                .collect(),
        })
    }
}

fn probe_as<V: OpenVolume>(source: &dyn BlockRead) -> Result<Probe> {
    V::probe(source).map_err(|error| anyhow!("{error}"))
}

fn open_as<V>(source: Arc<dyn BlockRead>) -> Result<Box<dyn DriverAccess>>
where
    V: OpenVolume<Source = Arc<dyn BlockRead>> + PrimitiveAPI + FileAPI + Send + Sync + 'static,
    <V as PrimitiveAPI>::Adapter: SalvageAdapter + Sized,
{
    Ok(Box::new(GenericVolume::<V>::open_for_salvage(source)?))
}

const SQUASHFS: RegisteredDriver = RegisteredDriver {
    kind: FilesystemKind::Squashfs,
    format: "squashfs",
    magic: &[(0, b"hsqs")],
    probe: probe_as::<fs_squashfs::layers::SquashfsVolume>,
    open: open_as::<fs_squashfs::layers::SquashfsVolume>,
    capabilities: || {
        fs_squashfs::layers::SquashfsAdapter::new(fs_squashfs::Superblock::decode(&[0; 96]))
            .capabilities()
    },
    root_record: 2,
};

/// ext2, ext3 and ext4: one driver, which names the flavour of each volume. The superblock is at byte 1024 and its magic
/// at 1080, so a volume is recognised from the first 2048 bytes, not the first 512.
const EXT4: RegisteredDriver = RegisteredDriver {
    kind: FilesystemKind::Ext4,
    format: "ext4",
    magic: &[(EXT4_MAGIC_OFFSET, &[0x53, 0xEF])],
    probe: probe_as::<fs_ext4::layers::Ext4Volume<Arc<dyn BlockRead>>>,
    open: open_as::<fs_ext4::layers::Ext4Volume<Arc<dyn BlockRead>>>,
    capabilities: || {
        fs_ext4::layers::Ext4Adapter::new(placeholder_ext4_superblock()).capabilities()
    },
    root_record: 2,
};

/// Where an ext2/3/4 superblock's magic (`0xEF53`, little-endian) is: 1024 bytes in, and 0x38 into the superblock.
const EXT4_MAGIC_OFFSET: usize = 1024 + 0x38;

/// A superblock that parses and says nothing, for asking the adapter what it lacks (`capabilities` does not read it).
fn placeholder_ext4_superblock() -> fs_ext4::Superblock {
    let mut raw = vec![0u8; 1024];
    raw[0x00..0x04].copy_from_slice(&8u32.to_le_bytes()); // inodes
    raw[0x04..0x08].copy_from_slice(&8192u32.to_le_bytes()); // blocks
    raw[0x14..0x18].copy_from_slice(&1u32.to_le_bytes()); // first data block
    raw[0x20..0x24].copy_from_slice(&8192u32.to_le_bytes()); // blocks per group
    raw[0x28..0x2C].copy_from_slice(&8u32.to_le_bytes()); // inodes per group
    raw[0x38..0x3A].copy_from_slice(&[0x53, 0xEF]);
    fs_ext4::Superblock::parse(raw).expect("a minimal superblock parses")
}

/// EROFS: its superblock is at byte 1024, as ext's is, and its magic (`0xE0F5E1E2`, little-endian) is its first four bytes.
const EROFS: RegisteredDriver = RegisteredDriver {
    kind: FilesystemKind::Erofs,
    format: "erofs",
    magic: &[(EROFS_MAGIC_OFFSET, &[0xE2, 0xE1, 0xF5, 0xE0])],
    probe: probe_as::<fs_erofs::layers::ErofsVolume>,
    open: open_as::<fs_erofs::layers::ErofsVolume>,
    capabilities: || {
        let geometry = fs_erofs::primitives::Geometry::hypothesis(4096, 0, 0, 0)
            .expect("a 4096-byte block is a geometry");
        fs_erofs::layers::ErofsSalvage::from_hypothesis(geometry).capabilities()
    },
    root_record: 2,
};

/// Where an EROFS superblock, and so its magic, begins.
const EROFS_MAGIC_OFFSET: usize = 1024;

/// Every driver the engine reads through the layers.
pub fn registry() -> &'static [RegisteredDriver] {
    &[SQUASHFS, EXT4, EROFS]
}

/// The driver whose volumes begin with these bytes (the first 2048 of a source, or what a saved copy holds of them).
pub fn recognise(head: &[u8]) -> Option<&'static RegisteredDriver> {
    // A boot sector that names another filesystem is that filesystem's, whatever lies at the offsets a driver tests.
    if matches!(head.get(3..11), Some(b"EXFAT   " | b"NTFS    ")) {
        return None;
    }
    registry().iter().find(|driver| {
        driver
            .magic
            .iter()
            .all(|(offset, bytes)| head.get(*offset..*offset + bytes.len()) == Some(*bytes))
    })
}

/// The registry's entry for a label.
pub fn of_kind(kind: FilesystemKind) -> Option<&'static RegisteredDriver> {
    registry().iter().find(|driver| driver.kind == kind)
}

/// Whether the engine lists the entries of a driver's filesystem (the scan, the map, browsing, preview and copy over
/// `EntrySource::Driver`). Until it does, the support table offers only what is true: the volume opens, and its structures
/// are kept.
const LISTS_ENTRIES: bool = true;

/// The rows a driver's `Capabilities` give, on a volume that is clean and uses nothing the driver cannot read.
fn derived_rows(salvage: Capabilities) -> Vec<DerivedCapability> {
    let support = VolumeSupport {
        files: true,
        salvage,
        unsupported: Vec::new(),
    };
    capability_rows(&support, &VolumeHealth::from_findings(Vec::new()))
}

/// What the exFAT driver's salvage adapter lacks. exFAT and FAT are not in the registry, because the app reads their
/// volumes with adapters of its own, but their support levels come from their drivers all the same. The adapter says
/// what it lacks without any geometry, so it is probed on a source with nothing on it.
pub(super) fn exfat_capabilities() -> Capabilities {
    fs_exfat::salvage::ExfatSalvage::probe(&Prefix {
        bytes: Vec::new(),
        size: 0,
    })
    .capabilities()
}

/// A driver's rows, for a table whose reasons are the app's own.
pub(super) struct DriverRows(Vec<DerivedCapability>);

impl DriverRows {
    pub(super) fn new(salvage: Capabilities) -> Self {
        Self(derived_rows(salvage))
    }

    /// The row of a feature the driver decides, at the level its capabilities give and no other. `reason` is the app's;
    /// where the driver lacks something the row needs, that is named after it.
    pub(super) fn row(&self, feature: &'static str, reason: &'static str) -> Capability {
        let row = self
            .0
            .iter()
            .find(|row| row.feature == feature)
            .expect("a feature the driver decides has a derived row");
        let note = if row.lacks.is_empty() {
            reason
        } else {
            leak(&format!(
                "{reason} The driver lacks {}.",
                row.lacks.join(", ")
            ))
        };
        Capability {
            feature,
            support: row.support,
            note,
        }
    }
}

/// The rows of the support table for a driver's filesystem. What the driver decides (open, scan, browse, export,
/// rebuilds, damage, geometry hypotheses) is derived from what it says it lacks, with a volume that is clean and uses
/// nothing the driver cannot read. What the app decides, the same for every driver, is written here once.
pub fn capability_table(kind: FilesystemKind) -> Vec<Capability> {
    use Support::{Limited, Missing, Supported};
    let Some(driver) = of_kind(kind) else {
        return Vec::new();
    };
    let derived = derived_rows((driver.capabilities)());
    let row = |feature: &'static str| {
        derived
            .iter()
            .find(|row| row.feature == feature)
            .map(|row| (row.support, leak(&row.note)))
    };
    let mut table = Vec::new();
    let mut add = |feature: &'static str, support: Support, note: &'static str| {
        table.push(Capability {
            feature,
            support,
            note,
        })
    };
    let (support, note) = row("open").unwrap_or((Missing, "The driver cannot open a volume."));
    add("open", support, note);
    if !LISTS_ENTRIES {
        // The engine opens the volume and says what it is. It does not yet list what is in it, so no feature that
        // needs the entries is offered, whatever the driver can do.
        const NOT_YET: &str = "Not yet: the volume opens and says what it is, but the app does not list the entries of this filesystem yet.";
        for feature in [
            "scan",
            "map",
            "browse",
            "preview",
            "resume",
            "file_tests",
            "rebuilds",
            "export",
        ] {
            add(feature, Missing, NOT_YET);
        }
        add("baseline", Supported, "The volume's first structures (its superblock) are hashed and kept; changes are explained.");
        add(
            "mount_block",
            Missing,
            "macOS does not mount this filesystem, so there is nothing to block.",
        );
        return table;
    }
    let (support, note) = row("scan").unwrap_or((Missing, ""));
    add("scan", support, note);
    add("map", Limited, "The driver gives no allocation, so every cluster of the map is allocation unknown, which is not free and not in use. Content and ownership layers.");
    let (support, note) = row("browse").unwrap_or((Missing, ""));
    add(
        "browse",
        support,
        leak(&format!("{note} A symbolic link is listed as a file that holds its target, and a special file as an empty one.")),
    );
    add("preview", Limited, "Bytes are read through the driver, which decodes compressed blocks and fragment tails. A range that cannot be read is marked, as for the other filesystems.");
    add(
        "resume",
        Supported,
        "A paused or interrupted scan continues from where it was.",
    );
    add("baseline", Supported, "The volume's first structures (its superblock) are hashed and kept; changes are explained.");
    add(
        "file_tests",
        Supported,
        "File formats are walked through the bytes the driver reads.",
    );
    let (support, note) = row("rebuilds").unwrap_or((Missing, ""));
    add(
        "rebuilds",
        support,
        leak(&format!("{note} A Disk Rebuild gathers the folders and files the scan found (a file the disk lost the name of can be named by an accepted entry) and copies them out at their rebuilt paths. A file's storage is the driver's walk of it, so a Disk Rebuild cannot replace it with a list of clusters. A link is read by its path in the volume's own namespace, so one whose folders are lost cannot be copied.")),
    );
    let (support, note) = row("export").unwrap_or((Missing, ""));
    add("export", support, note);
    add(
        "mount_block",
        Missing,
        "macOS does not mount this filesystem, so there is nothing to block.",
    );
    table
}

/// A note derived at run time, kept for the life of the process: the support table hands out `&'static str`, and a
/// driver's table is made once per call, with a handful of short notes.
fn leak(note: &str) -> &'static str {
    Box::leak(note.to_string().into_boxed_str())
}

/// How much of the start of a source is read to find a driver's structures. They are small and near the start (a
/// superblock, a boot record); a table that is megabytes or gigabytes long is read from the source when it is needed,
/// never held.
const PREFIX_BYTES: usize = 1 << 20;
/// More than any volume: a reader of the start of a source says this when it is asked only what the volume declares.
const UNBOUNDED: u64 = 1 << 62;

/// The first bytes of a volume and nothing after them, as a driver reads a volume it was not lent whole. A read past the
/// bytes fails as a read past a device does.
struct Prefix {
    bytes: Vec<u8>,
    size: u64,
}

impl BlockRead for Prefix {
    fn read_at(&self, offset: u64, output: &mut [u8]) -> fs_core_layers::Result<()> {
        let outside = || fs_core_layers::Error::OutOfBounds {
            offset,
            len: output.len() as u64,
            size: self.size,
        };
        let start = usize::try_from(offset).map_err(|_| outside())?;
        let bytes = self
            .bytes
            .get(start..start.saturating_add(output.len()))
            .ok_or_else(outside)?;
        output.copy_from_slice(bytes);
        Ok(())
    }
    fn size_bytes(&self) -> u64 {
        self.size
    }
}

/// What a source holds at its start, up to `limit` bytes: a source shorter than that gives what it has.
fn read_prefix(source: &dyn BlockSource, limit: usize) -> Vec<u8> {
    let mut bytes = Vec::new();
    for step in [64 * 1024, 4096, 512] {
        while bytes.len() < limit {
            let mut chunk = vec![0; step.min(limit - bytes.len())];
            if source
                .read_exact_at(bytes.len() as u64, &mut chunk)
                .is_err()
            {
                break;
            }
            bytes.extend_from_slice(&chunk);
        }
    }
    bytes
}

/// The length a volume declares, from the driver's own probe over the bytes at its start. A volume that does not declare
/// one is read as far as the bytes go.
fn declared_bytes(driver: &RegisteredDriver, head: &[u8]) -> Result<u64> {
    let probe = (driver.probe)(&Prefix {
        bytes: head.to_vec(),
        size: UNBOUNDED,
    })?;
    if probe.recognition == Recognition::No {
        bail!("{}: {}", driver.format, probe.detail);
    }
    Ok(probe.declared_bytes.unwrap_or(head.len() as u64))
}

/// Saves what a driver's volume is known by: the bytes from the start of the source to the end of the last of its
/// primary boot and superblock structures. They are the baseline, and what the driver is lent in place of the disk's own
/// when the disk's are written over. The other regions of a copy are empty: a driver's tables are read from the source.
pub fn read_structures(
    source: &dyn BlockSource,
    driver: &'static RegisteredDriver,
) -> Result<StructureCopy> {
    let bytes = read_prefix(source, PREFIX_BYTES);
    let size = declared_bytes(driver, &bytes)?;
    let access = (driver.open)(Arc::new(Prefix {
        bytes: bytes.clone(),
        size,
    }))?;
    let end = access
        .structures()?
        .iter()
        .filter(|structure| {
            structure.copy == 0
                && matches!(
                    structure.role,
                    StructureRole::Boot | StructureRole::Superblock
                )
        })
        .map(|structure| structure.location.offset + structure.location.length)
        .filter(|end| *end <= bytes.len() as u64)
        .max()
        .ok_or_else(|| anyhow!("{}: no boot record or superblock to keep", driver.format))?;
    Ok(StructureCopy {
        main: bytes[..end as usize].to_vec(),
        backup: Vec::new(),
        fat: Vec::new(),
        bitmap: Vec::new(),
        root: Vec::new(),
        unread: Vec::new(),
    })
}

/// What a saved copy says of the volume: its geometry, as the driver reports it from the saved bytes, and what is wrong
/// with its own structures. The driver gives no allocation, so none is known.
pub fn inspect(structures: &StructureCopy, driver: &'static RegisteredDriver) -> Result<Inspected> {
    let size = declared_bytes(driver, &structures.main)?;
    let access = (driver.open)(Arc::new(Prefix {
        bytes: structures.main.clone(),
        size,
    }))?;
    let geometry = access.geometry()?;
    let unit = geometry.allocation_unit.max(4096);
    let volume_size = geometry.declared_bytes.max(size);
    let cluster_count = u32::try_from(volume_size.div_ceil(unit))
        .map_err(|_| anyhow!("{}: more allocation units than a map holds", driver.format))?;
    let details = FilesystemDetails::Driver {
        format: driver.format.to_string(),
        name: driver.kind.to_string(),
        allocation_unit: geometry.allocation_unit,
        allocation_units: geometry.allocation_units,
        declared_bytes: geometry.declared_bytes,
        label: geometry.label.clone(),
        serial: geometry.serial.clone(),
    };
    Ok(Inspected {
        boot: FilesystemBoot::Driver(details.clone()),
        backup_boot: None,
        boot_check: None,
        geometry: VolumeGeometry {
            volume_serial: 0,
            // The map's tree is made of record numbers, and the folder every parent claim names the root of has the number the
            // driver's entry gives it (`MapDb::link_driver_records`); NTFS's root is record 5 by its own format.
            root_cluster: driver.root_record,
            partition_offset: 0,
            // Cluster 2 is the first allocation unit, at the start of the source.
            data_offset: 0,
            fat_offset: 0,
            fat_bytes: 0,
            bytes_per_sector: u64::from(geometry.sector_size.max(1)),
            cluster_size: unit,
            cluster_count,
            volume_size,
            record_size: 0,
        },
        fat: Vec::new(),
        bitmap: vec![0; usize::try_from(u64::from(cluster_count).div_ceil(8))?],
        root_clusters: Vec::new(),
        kind: driver.kind,
        details,
        dirty_flag: false,
        allocation_known: false,
        // What is wrong with the volume's own tables is judged over the source, when the driver opens it (`findings`): the
        // saved bytes hold no tables.
        damage: Vec::new(),
    })
}

/// What is wrong with a driver's volume, in words for the person: the driver's own findings about its structures, the
/// first few.
pub fn findings(access: &dyn DriverAccess) -> Vec<String> {
    const SHOWN: usize = 20;
    let mut said: Vec<String> = Vec::new();
    match access.health() {
        Ok(health) => said.extend(
            health
                .findings
                .iter()
                .map(|finding| format!("{}: {}", finding.structure, finding.detail)),
        ),
        Err(error) => said.push(format!("The driver could not judge the volume: {error:#}")),
    }
    // The audit of the metadata tables, which the quick verdict leaves out: a volume whose inode or directory table is
    // damaged says so, instead of opening as an empty one.
    if said.len() < SHOWN {
        if let Ok(found) = access.damage(SHOWN) {
            for finding in found {
                let line = format!("{}: {}", finding.structure, finding.detail);
                if !said.contains(&line) {
                    said.push(line);
                }
            }
        }
    }
    said.truncate(SHOWN);
    said
}

/// The entries whose records start in the cluster `cluster` of the scan, as the app's entries: what the driver says of each
/// candidate (live or not, whole or damaged, its size and its name), the storage it walked for it, and the number of the name
/// among those that share its record bytes (`name_slot`; the inodes of one SquashFS metadata block do), which keeps them
/// apart in the map. The map's own numbers (the `record_number` of each, and the record a folder is in) are given when the
/// entries are stored and linked.
pub fn entries_in_cluster(
    access: &dyn DriverAccess,
    geometry: &VolumeGeometry,
    cluster: u32,
) -> Vec<SalvageEntry> {
    let start = crate::allocation::cluster_offset(geometry, cluster);
    if start >= geometry.volume_size {
        return Vec::new();
    }
    let range = Extent::new(
        start,
        geometry.cluster_size.min(geometry.volume_size - start),
    );
    let mut records = Vec::new();
    if access
        .find(range, &mut |record| {
            records.push(record);
            ControlFlow::Continue(())
        })
        .is_err()
    {
        return Vec::new();
    }
    let mut slots: std::collections::HashMap<u64, u32> = std::collections::HashMap::new();
    let mut entries = Vec::new();
    for record in records {
        if record.kind == CandidateKind::Structure {
            continue;
        }
        // A symbolic link or a special file is not a stream of bytes the driver walks: it is read by its path through the
        // driver's file layer, which gives a link's target and nothing for a device.
        let node = record.kind == CandidateKind::Other;
        let walk = match access.walk(&record) {
            Ok(walk) => walk,
            Err(_) if node => ExtentWalk {
                extents: Vec::new(),
                claimed: 0,
                end: fs_core_layers::layers::WalkEnd::Complete,
            },
            Err(_) => continue,
        };
        let slot = slots.entry(record.location.offset).or_insert(0);
        let name_slot = *slot;
        *slot += 1;
        let is_dir = record.kind == CandidateKind::Directory;
        let length = if is_dir {
            0
        } else {
            record.size.unwrap_or(walk.claimed)
        };
        let complete = walk.end == fs_core_layers::layers::WalkEnd::Complete;
        entries.push(SalvageEntry {
            offset: (record.location.offset - start) as usize,
            name: record.name.clone().unwrap_or_default(),
            in_use: record.state != CandidateState::Deleted,
            checksum_ok: record.integrity != Integrity::Failed,
            attributes: 0,
            is_dir,
            first_cluster: 0,
            length,
            valid_length: length,
            no_fat_chain: false,
            created: None,
            modified: None,
            accessed: None,
            slots: 1,
            record: Some(RecordEntry {
                attribute_list: false,
                record_number: None,
                sequence: 0,
                parent_record: None,
                parent_sequence: None,
                storage: if node {
                    STORAGE_DRIVER_NODE
                } else if complete {
                    STORAGE_DRIVER
                } else {
                    STORAGE_DRIVER_PARTIAL
                }
                .to_string(),
                runs: Vec::new(),
            }),
            ranges: crate::ranges::RangeList::from_walk(&walk),
            name_slot,
            weak: None,
            walk: None,
            driver: Some(DriverFacts { record, walk }),
        });
    }
    entries
}

/// What is wrong with a driver's volume that its own structures cannot say, because the driver is lent a source as long as the
/// volume says it is: the source ends before the volume does (a truncated image, a partial copy). The last byte of the volume
/// is read, and a source that has none says so.
pub fn length_findings(source: &dyn BlockSource, geometry: &VolumeGeometry) -> Option<String> {
    let last = geometry.volume_size.checked_sub(1)?;
    let mut byte = [0u8; 1];
    match source.read_exact_at(last, &mut byte) {
        Ok(()) => None,
        Err(error) if error.kind() == std::io::ErrorKind::UnexpectedEof => Some(format!(
            "The source ends before the volume does: the volume says it is {} bytes long, and nothing is there at byte {last}.",
            geometry.volume_size
        )),
        // A read that failed otherwise is a bad spot, which the health map and the scan report, not a short source.
        Err(_) => None,
    }
}

/// Opens the volume through its driver, over the source with the saved structures read in place of the disk's own.
pub fn open(
    source: &Arc<dyn BlockSource>,
    geometry: &VolumeGeometry,
    structures: &StructureCopy,
    driver: &'static RegisteredDriver,
) -> Result<Box<dyn DriverAccess>> {
    (driver.open)(Arc::new(Overlay::new(
        Arc::clone(source),
        geometry.volume_size,
        vec![(0, structures.main.clone())],
    )))
}

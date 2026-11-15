//! Shared helpers for integration tests.
//!
//! The combined integration target shares this module. The two allocator
//! targets compile it separately and each uses only a subset of the helpers.

#![allow(dead_code)]

use fs_core::{BlockRead, FileDevice};
use fs_erofs::{mkfs, Filesystem};
use fs_erofs_test_support::{
    assert_images_equal, copy_sparse_at, first_difference, image_len, oracle, read_image_region,
    truncate_image, write_image_region, ScratchDir,
};
use std::collections::BTreeMap;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Arc;

// ---- images on disk ---------------------------------------------------
//
// A DISK IMAGE LIVES ON DISK. This suite used to build every image into a
// `Vec<u8>` and read it through an in-memory device, so each test held its
// whole image -- up to 100 MiB here, and a copy for every damaged variant --
// for as long as it ran, multiplied by every test libtest runs at once. A
// file's bytes are the page cache's, which the kernel gives back under
// pressure. So an image is built straight into a file in the scratch
// directory (inside the repository, where the guest's tools can open it
// too), read through a `FileDevice`, damaged by writing a region of the
// file, and compared a mebibyte at a time. Memory holds only what a test is
// looking at: a superblock, a block, a file's contents.

/// An EROFS image in a file of its own in the scratch directory, removed
/// with the directory when dropped.
pub struct DiskImage {
    /// The image's file, for a tool or the kernel to open.
    pub path: PathBuf,
    _dir: ScratchDir,
}

impl DiskImage {
    /// A new, empty file to build or copy an image into.
    fn empty(tag: &str) -> DiskImage {
        let dir = ScratchDir::new(tag);
        let path = dir.join("image.img");
        std::fs::File::create(&path).unwrap_or_else(|e| panic!("create {}: {e}", path.display()));
        DiskImage { path, _dir: dir }
    }

    /// Build `root` with this crate's writer, straight into a file.
    #[track_caller]
    pub fn build(root: mkfs::Node<'_>, blkszbits: u8) -> DiskImage {
        DiskImage::try_build(root, blkszbits).expect("build image")
    }

    /// [`DiskImage::build`], answering the writer's refusal instead of
    /// panicking on it.
    pub fn try_build(root: mkfs::Node<'_>, blkszbits: u8) -> fs_erofs::Result<DiskImage> {
        DiskImage::try_build_with(root, blkszbits, mkfs::BuildOptions::default())
    }

    /// Build `root` with `options`, straight into a file.
    #[track_caller]
    pub fn build_with(
        root: mkfs::Node<'_>,
        blkszbits: u8,
        options: mkfs::BuildOptions,
    ) -> DiskImage {
        DiskImage::try_build_with(root, blkszbits, options).expect("build image")
    }

    /// [`DiskImage::build_with`], answering the writer's refusal.
    pub fn try_build_with(
        root: mkfs::Node<'_>,
        blkszbits: u8,
        options: mkfs::BuildOptions,
    ) -> fs_erofs::Result<DiskImage> {
        let image = DiskImage::empty("built");
        let mut sink = std::fs::OpenOptions::new()
            .write(true)
            .open(&image.path)
            .unwrap_or_else(|e| panic!("open {}: {e}", image.path.display()));
        mkfs::build_image_to(root, blkszbits, options, &mut sink)?;
        Ok(image)
    }

    /// A small hand-made image -- a toy holding one structure, a few KiB --
    /// written to a file so it is read the way every other image is.
    pub fn from_bytes(bytes: &[u8]) -> DiskImage {
        let image = DiskImage::empty("bytes");
        std::fs::write(&image.path, bytes)
            .unwrap_or_else(|e| panic!("write {}: {e}", image.path.display()));
        image
    }

    /// A file of `len` zero bytes: no image at all, for a reader to refuse.
    pub fn zeros(len: u64) -> DiskImage {
        let image = DiskImage::empty("zeros");
        std::fs::OpenOptions::new()
            .write(true)
            .open(&image.path)
            .and_then(|f| f.set_len(len))
            .unwrap_or_else(|e| panic!("size {} to {len}: {e}", image.path.display()));
        image
    }

    /// An image someone else made at `path` (`mkfs.erofs`, a fixture), kept
    /// alive by `dir`.
    pub fn adopt(path: PathBuf, dir: ScratchDir) -> DiskImage {
        DiskImage { path, _dir: dir }
    }

    /// The image's file, for a tool or the kernel to open.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The image's length in bytes.
    pub fn len(&self) -> u64 {
        image_len(&self.path)
    }

    /// Whether the image's file is empty.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// The image as a read-only device.
    pub fn device(&self) -> Arc<dyn BlockRead> {
        image_device(&self.path)
    }

    /// The image opened as a filesystem. Panics on a parse failure: a test
    /// that expects one asks [`DiskImage::try_open`].
    #[track_caller]
    pub fn open(&self) -> Filesystem {
        Filesystem::open(self.device()).expect("filesystem open")
    }

    /// The image opened as a filesystem, or the reader's refusal.
    pub fn try_open(&self) -> fs_erofs::Result<Filesystem> {
        Filesystem::open(self.device())
    }

    /// `len` bytes from `offset`: a structure, at most 1 MiB.
    #[track_caller]
    pub fn read(&self, offset: u64, len: usize) -> Vec<u8> {
        read_image_region(&self.path, offset, len)
    }

    /// Overwrite `bytes` at `offset`: damage, or a hand-made field.
    #[track_caller]
    pub fn write(&self, offset: u64, bytes: &[u8]) {
        write_image_region(&self.path, offset, bytes)
    }

    /// Cut the image to `len` bytes.
    #[track_caller]
    pub fn truncate(&self, len: u64) {
        truncate_image(&self.path, len)
    }

    /// A copy of the image on disk, to damage without touching this one.
    pub fn copy(&self) -> DiskImage {
        DiskImage::copy_of(&self.path)
    }

    /// A copy of the image file at `path` (a committed fixture), to damage
    /// without touching the original.
    pub fn copy_of(path: &Path) -> DiskImage {
        let (path, dir) = damaged_copy("copy", path);
        DiskImage::adopt(path, dir)
    }

    /// Whether `other` holds exactly these bytes, compared a mebibyte at a
    /// time.
    pub fn same_as(&self, other: &DiskImage) -> bool {
        first_difference(&self.path, &other.path).is_none()
    }

    /// Fail, saying where, unless `other` holds exactly these bytes.
    #[track_caller]
    pub fn assert_same_as(&self, other: &DiskImage, context: &str) {
        assert_images_equal(&self.path, &other.path, context)
    }
}

/// Build `root` with this crate's writer straight into a new file at `path`,
/// for a test that names where its image goes (a tool's argument, a guest
/// path).
#[track_caller]
pub fn build_image_file(path: &Path, root: mkfs::Node<'_>, blkszbits: u8) {
    let mut sink =
        std::fs::File::create(path).unwrap_or_else(|e| panic!("create {}: {e}", path.display()));
    mkfs::build_image_to(root, blkszbits, mkfs::BuildOptions::default(), &mut sink)
        .expect("build image");
}

/// Open an EROFS image from a file path, read as the filesystem asks for it.
pub fn open_image_path(path: &Path) -> Filesystem {
    Filesystem::open(image_device(path)).expect("filesystem open")
}

/// An image file as a read-only device that holds none of it in memory.
pub fn file_device(path: &Path) -> FileDevice {
    FileDevice::open(path).unwrap_or_else(|e| panic!("open {}: {e}", path.display()))
}

/// [`file_device`] in the shape `Filesystem::open` wants.
pub fn image_device(path: &Path) -> Arc<dyn BlockRead> {
    Arc::new(file_device(path))
}

/// A sparse copy of the image at `source` for a test to damage, plus the
/// guard that deletes it. Inside the repository, so the guest can read it.
pub fn damaged_copy(tag: &str, source: &Path) -> (PathBuf, ScratchDir) {
    let dir = ScratchDir::new(tag);
    let path = dir.join("image.img");
    copy_sparse_at(source, &path, 0);
    (path, dir)
}

// ---- mkfs::Node tree builders -----------------------------------------

/// Build a `mkfs::Node::Dir` from a `(name, child)` slice.
pub fn dir(entries: Vec<(&str, mkfs::Node<'static>)>) -> mkfs::Node<'static> {
    let mut m = BTreeMap::new();
    for (k, v) in entries {
        m.insert(k.to_string(), v);
    }
    mkfs::Node::Dir {
        mode: mkfs::DEFAULT_DIR_MODE,
        entries: m,
        meta: mkfs::NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

/// Build a `mkfs::Node::File` from a byte slice.
pub fn file(data: &[u8]) -> mkfs::Node<'static> {
    mkfs::Node::File {
        mode: mkfs::DEFAULT_FILE_MODE,
        data: data.to_vec(),
        meta: mkfs::NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

// ---- erofs-utils oracle plumbing --------------------------------------
//
// THE TOOLS RUN IN THE HARNESS VM AND NOWHERE ELSE. What used to be
// here was a `tool_available()` probe and three `*_available()` helpers
// whose callers returned early when the answer was no: on a machine
// without erofs-utils the oracle suites passed having compared this
// driver against nothing, and the only thing standing between that and
// CI was an assert keyed on the `CI` environment variable. Measured on
// this host, `mkfs.erofs` was present and was version 1.5, which does
// not answer `-V` at all -- so the probe said "absent", every oracle
// test returned early, and `a_freshly_built_zstd_image_reads_back_exactly`
// reported ok having built no image.
//
// There is now one way in -- fs_erofs_test_support::oracle -- it runs
// the tool in the guest where erofs-utils 1.9.1 is built from source,
// and it FAILS when it cannot. tests/test_contract.rs refuses any other
// shape.

/// Materialize a `mkfs::Node` tree onto disk under `root`. Used to
/// stage a source tree for `mkfs.erofs` to ingest.
pub fn materialize_tree(root: &Path, node: &mkfs::Node) {
    match node {
        mkfs::Node::Dir { entries, .. } => {
            std::fs::create_dir_all(root).expect("create dir");
            for (name, child) in entries {
                let p = root.join(name);
                materialize_node(&p, child);
            }
        }
        mkfs::Node::File { data, .. } => {
            // Top-level "tree" is a file -- write it directly. Unusual
            // but supported for symmetry.
            let mut f = std::fs::File::create(root).expect("create file");
            f.write_all(data).expect("write");
        }
        mkfs::Node::Symlink { target, .. } => {
            #[cfg(unix)]
            std::os::unix::fs::symlink(target, root).expect("create symlink");
            #[cfg(not(unix))]
            {
                let _ = target;
                panic!("symlink materialization only supported on unix");
            }
        }
        mkfs::Node::Device { .. }
        | mkfs::Node::Special { .. }
        | mkfs::Node::ChunkedFile { .. }
        | mkfs::Node::CompressedFile(_)
        | mkfs::Node::HardLink { .. }
        | mkfs::Node::StreamedFile { .. }
        | mkfs::Node::TransplantedFile { .. } => {
            panic!("materialize_tree: non-regular Node kinds aren't supported in oracle staging");
        }
    }
}

fn materialize_node(path: &Path, node: &mkfs::Node) {
    match node {
        mkfs::Node::Dir { entries, .. } => {
            std::fs::create_dir_all(path).expect("create dir");
            for (name, child) in entries {
                materialize_node(&path.join(name), child);
            }
        }
        mkfs::Node::File { data, .. } => {
            let mut f = std::fs::File::create(path).expect("create file");
            f.write_all(data).expect("write");
        }
        mkfs::Node::Symlink { target, .. } => {
            #[cfg(unix)]
            std::os::unix::fs::symlink(target, path).expect("create symlink");
            #[cfg(not(unix))]
            {
                let _ = target;
                panic!("symlink materialization only supported on unix");
            }
        }
        mkfs::Node::Device { .. }
        | mkfs::Node::Special { .. }
        | mkfs::Node::ChunkedFile { .. }
        | mkfs::Node::CompressedFile(_)
        | mkfs::Node::HardLink { .. }
        | mkfs::Node::StreamedFile { .. }
        | mkfs::Node::TransplantedFile { .. } => {
            panic!("materialize_node: non-regular Node kinds aren't supported in oracle staging");
        }
    }
}

/// Run `mkfs.erofs <extra_args> out_path source_dir` IN THE GUEST.
/// Returns the exit status and captured streams for diagnosis; callers
/// decide what a non-zero status means.
pub fn run_mkfs_erofs(extra_args: &[&str], out_path: &Path, source_dir: &Path) -> RunResult {
    let mut call = oracle("mkfs.erofs");
    for a in extra_args {
        call = call.arg(a);
    }
    let out = call.arg(out_path).arg(source_dir).output();
    RunResult {
        status_code: out.status.code(),
        stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
    }
}

/// Build an EROFS image with `mkfs.erofs` from an in-memory Node tree
/// plus an args list, and return it as the file `mkfs.erofs` wrote, which
/// tests read a region at a time (#302).
///
/// THE SOURCE TREE AND THE IMAGE LIVE INSIDE THIS REPOSITORY, under the
/// scratch directory, because that is the only tree the guest can see.
/// A `tempfile::tempdir()` under /tmp -- which is what this used to do
/// -- is a path `mkfs.erofs` in the guest cannot open.
pub fn build_with_mkfs_erofs(args: &[&str], tree: &mkfs::Node<'static>) -> DiskImage {
    build_with_mkfs_erofs_from(args, |src| materialize_tree(src, tree))
}

/// [`build_with_mkfs_erofs`], with the source tree made by `source`
/// straight on disk, so that a large file is never held to be written out.
pub fn build_with_mkfs_erofs_from(args: &[&str], source: impl FnOnce(&Path)) -> DiskImage {
    let dir = ScratchDir::new("mkfs");
    let src = dir.join("src");
    let img = dir.join("out.img");
    source(&src);
    let result = run_mkfs_erofs(args, &img, &src);
    if result.status_code != Some(0) {
        panic!(
            "mkfs.erofs {:?} failed: code={:?}\nstderr: {}\nstdout: {}",
            args, result.status_code, result.stderr, result.stdout
        );
    }
    std::fs::remove_dir_all(&src).expect("retire mkfs.erofs source tree");
    DiskImage::adopt(img, dir)
}

#[derive(Debug)]
pub struct RunResult {
    pub status_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
}

// ---- C ABI (capi) test helpers ----------------------------------------
//
// The `tests/capi_*.rs` suites drive `fs_erofs::capi` -- the exact code
// behind the exported C symbols. A staticlib doesn't re-export unmangled
// C symbols to integration tests, so (following the sibling fs-ext4
// suite) we call the `pub extern "C"` items through the rlib. The
// fixture tree lives here so every capi suite agrees on one image.

/// POSIX errno values the C ABI reports through `fs_erofs_last_errno()`.
/// Mirrors the hand-rolled constants in `src/capi.rs`, which avoids a
/// libc dependency just to name a handful of numbers.
pub mod errno {
    use std::os::raw::c_int;
    pub const ENOENT: c_int = 2;
    pub const EIO: c_int = 5;
    pub const ENOTDIR: c_int = 20;
    pub const EINVAL: c_int = 22;
    pub const ERANGE: c_int = 34;
}

/// Body of `/hello.txt` in the shared capi fixture. 12 bytes -- short
/// enough that mkfs stores it inline in the metadata area.
pub const HELLO: &[u8] = b"hello erofs\n";

/// Target of `/link` in the shared capi fixture.
pub const LINK_TARGET: &str = "hello.txt";

/// Target of `/longlink`. 200 bytes -- too long for the inline tail, so
/// the reader has to fetch it from a data block.
pub const LONG_LINK_TARGET_LEN: usize = 200;

/// Size of `/big.bin`: two whole 4 KiB blocks plus a 100-byte tail, so
/// reads that cross a block boundary and reads of a short final block
/// are both exercised.
pub const BIG_LEN: usize = 8192 + 100;

/// uid/gid/mtime stamped on `/owned.txt`. Any non-default `NodeMeta`
/// field promotes the inode to the 64-byte extended shape, which is the
/// only one carrying mtime -- so this fixture also covers the extended
/// inode path through `fill_attr`.
pub const OWNED_UID: u32 = 1000;
pub const OWNED_GID: u32 = 2000;
pub const OWNED_MTIME: u64 = 1_700_000_000;

/// Deterministic, non-repeating-per-block body for `/big.bin`. The 251
/// modulus is coprime with the 4096-byte block size, so no two blocks
/// share a byte pattern and an off-by-one-block read is detectable.
pub fn big_body() -> Vec<u8> {
    (0..BIG_LEN).map(|i| (i % 251) as u8).collect()
}

/// The 200-byte symlink target used by `/longlink`.
pub fn long_link_target() -> String {
    "a".repeat(LONG_LINK_TARGET_LEN)
}

/// Build a `mkfs::Node::Symlink` with the default symlink mode.
pub fn symlink(target: &str) -> mkfs::Node<'static> {
    mkfs::Node::Symlink {
        mode: mkfs::DEFAULT_SYMLINK_MODE,
        target: target.to_string(),
        meta: mkfs::NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

/// Build a `mkfs::Node::Device`. `mode` must carry S_IFCHR or S_IFBLK.
pub fn device(mode: u16, rdev: u32) -> mkfs::Node<'static> {
    mkfs::Node::Device {
        mode,
        rdev,
        meta: mkfs::NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

/// Build a `mkfs::Node::Special`. `mode` must carry S_IFIFO or S_IFSOCK.
pub fn special(mode: u16) -> mkfs::Node<'static> {
    mkfs::Node::Special {
        mode,
        meta: mkfs::NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

/// Build a `mkfs::Node::File` carrying explicit uid/gid/mtime.
pub fn file_with_meta(data: &[u8], meta: mkfs::NodeMeta) -> mkfs::Node<'static> {
    mkfs::Node::File {
        mode: mkfs::DEFAULT_FILE_MODE,
        data: data.to_vec(),
        meta,
        xattrs: Vec::new(),
    }
}

/// The tree every capi suite mounts. One node of each type the ABI can
/// describe, so `mode_to_abi` / `fill_attr` / `dir_entry_to_abi` are all
/// driven over real on-disk inodes rather than synthetic values.
///
/// ```text
/// /hello.txt   regular, 12 bytes, inline tail
/// /empty.bin   regular, 0 bytes
/// /big.bin     regular, 8292 bytes (multi-block)
/// /owned.txt   regular, extended inode (uid/gid/mtime set)
/// /link        symlink -> "hello.txt"        (inline target)
/// /longlink    symlink -> 200 x 'a'          (target in a data block)
/// /sub/nested.txt
/// /sub/deeper/leaf.txt
/// /chr /blk /fifo /sock
/// ```
pub fn capi_fixture_tree() -> mkfs::Node<'static> {
    use fs_erofs::inode::{S_IFBLK, S_IFCHR, S_IFIFO, S_IFSOCK};
    let big = big_body();
    let long = long_link_target();
    dir(vec![
        ("hello.txt", file(HELLO)),
        ("empty.bin", file(b"")),
        ("big.bin", file(&big)),
        (
            "owned.txt",
            file_with_meta(
                b"owned\n",
                mkfs::NodeMeta {
                    uid: OWNED_UID,
                    gid: OWNED_GID,
                    mtime: OWNED_MTIME,
                    mtime_nsec: 0,
                },
            ),
        ),
        ("link", symlink(LINK_TARGET)),
        ("longlink", symlink(&long)),
        (
            "sub",
            dir(vec![
                ("nested.txt", file(b"nested\n")),
                ("deeper", dir(vec![("leaf.txt", file(b"leaf\n"))])),
            ]),
        ),
        ("chr", device(S_IFCHR | 0o600, 0x0102)),
        ("blk", device(S_IFBLK | 0o660, 0x0802)),
        ("fifo", special(S_IFIFO | 0o644)),
        ("sock", special(S_IFSOCK | 0o755)),
    ])
}

/// Render [`capi_fixture_tree`] to an image file with 4 KiB blocks.
pub fn capi_fixture_image() -> DiskImage {
    DiskImage::build(capi_fixture_tree(), 12)
}

/// An image, with its path pre-converted to the `CString` that
/// `fs_erofs_mount` wants. Dropping it removes the file, so tests must hold
/// it for as long as the mount lives.
pub struct TempImage {
    pub image: DiskImage,
    pub path: std::ffi::CString,
}

/// Hand `image` to the C ABI by path.
pub fn temp_image(image: DiskImage) -> TempImage {
    let path = std::ffi::CString::new(image.path().to_str().expect("utf-8 image path"))
        .expect("no NUL in path");
    TempImage { image, path }
}

/// Read this thread's `fs_erofs_last_error()` as an owned `String`.
/// Never returns `<null>` in practice -- the thread-local is initialised
/// to an empty `CString` -- but the guard documents the ABI contract
/// that the pointer must always be dereferenceable.
pub fn capi_last_error() -> String {
    let p = fs_erofs::capi::fs_erofs_last_error();
    if p.is_null() {
        return "<null>".to_string();
    }
    unsafe { std::ffi::CStr::from_ptr(p) }
        .to_string_lossy()
        .into_owned()
}

/// Decode a NUL-terminated `[c_char]` field (dirent name, volume name)
/// into a `Vec<u8>` of the bytes before the terminator. Panics if the
/// field has no NUL -- that itself is an ABI violation worth failing on.
pub fn cchar_field_to_bytes(field: &[std::os::raw::c_char]) -> Vec<u8> {
    let end = field
        .iter()
        .position(|&c| c == 0)
        .expect("C string field is not NUL-terminated");
    // `to_ne_bytes`, not `c as u8`: `c_char` is `u8` on aarch64-linux,
    // where the cast is a same-type cast clippy refuses (#89).
    field[..end].iter().map(|&c| c.to_ne_bytes()[0]).collect()
}

/// Recompute the superblock checksum after a test has edited superblock
/// bytes, so the edit is what the test exercises rather than the checksum
/// the reader verifies at open (#52). No-op when the image does not set
/// `EROFS_FEATURE_COMPAT_SB_CHKSUM`. Span and algorithm as
/// `Superblock::verify_checksum`: CRC32C from the superblock to the end of
/// its block, checksum field zeroed, no final XOR. Reads and writes the
/// superblock's block alone.
pub fn reseal_superblock(image: &DiskImage) {
    const SB: u64 = 1024;
    let head = image.read(SB, 0x10);
    let compat = u32::from_le_bytes(head[0x08..0x0C].try_into().unwrap());
    if compat & fs_erofs::EROFS_FEATURE_COMPAT_SB_CHKSUM == 0 {
        return;
    }
    let block_size = 1u64 << head[0x0C];
    let want_len = block_size - SB % block_size;
    let mut span = image.read(SB, want_len as usize);
    span[4..8].fill(0);
    let crc = crc32c::crc32c(&span) ^ 0xFFFF_FFFF;
    image.write(SB + 0x04, &crc.to_le_bytes());
}

/// Forty files alternating compressible and random runs of uneven
/// lengths. `mkfs.erofs` stores the random runs as PLAIN pclusters that
/// start partway into a block, beside compressed pclusters spanning
/// several lclusters -- the layouts the read-path tests need, which
/// a hand-written tree of small files never produces -- and, several of
/// them sharing their opening bytes, the extents `-Ededupe` reuses.
pub fn mixed_run_files() -> Vec<(String, Vec<u8>)> {
    let mut seed = 0x9E37_79B9_7F4A_7C15u64;
    let mut files = Vec::new();
    for f in 0..40usize {
        let mut data = Vec::new();
        for s in 0..1 + f % 7 {
            let len = 1000 + (f * 7919 + s * 104_729) % 30_000;
            if (f + s) % 2 == 0 {
                data.extend((0..len).map(|i| b"abcdefgh"[i % 8]));
            } else {
                data.extend((0..len).map(|_| {
                    seed ^= seed << 13;
                    seed ^= seed >> 7;
                    seed ^= seed << 17;
                    (seed >> 24) as u8
                }));
            }
        }
        files.push((format!("f{f:02}.bin"), data));
    }
    files
}

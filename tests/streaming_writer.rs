//! The writer streams: each file's bytes come from a reader the caller
//! supplies, opened once when the writer reaches it, and the image goes to
//! a `Write + Seek` sink. File data is written first, as it is read; the
//! metadata area and directories follow it, once every inode's shape is
//! known, and the superblock is written last.
//!
//! What these hold: a streamed file builds the same image as the same
//! bytes in memory, every content is opened and read exactly once, content
//! of the wrong length is refused, and the metadata area sits after the
//! data. `streaming_memory.rs` holds the bound on memory, in a binary of
//! its own so no other test's allocations reach its counter.

mod common;

use common::{dir, file, DiskImage};
use fs_erofs::mkfs::{self, BuildOptions, Content, Node, NodeMeta, DEFAULT_FILE_MODE};
use fs_erofs_test_support::{assert_file_bytes, ScratchDir};
use std::io::{Cursor, Read};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

fn streamed(content: Content<'_>) -> Node<'_> {
    Node::StreamedFile {
        mode: DEFAULT_FILE_MODE,
        content,
        meta: NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

fn pattern(len: usize, seed: u8) -> Vec<u8> {
    (0..len)
        .map(|i| (i as u8).wrapping_mul(31).wrapping_add(seed))
        .collect()
}

/// One of every size the layout treats differently: empty, inline, one
/// block exactly, and many blocks with a partial tail.
fn sizes() -> [(&'static str, usize); 4] {
    [
        ("empty", 0),
        ("inline", 700),
        ("block", 4096),
        ("big", 300_001),
    ]
}

#[test]
fn a_streamed_file_builds_the_same_image_as_the_same_bytes_in_memory() {
    let in_memory = dir(sizes()
        .iter()
        .map(|(name, len)| (*name, file(&pattern(*len, len.to_le_bytes()[0]))))
        .collect());
    let from_readers = dir(sizes()
        .iter()
        .map(|(name, len)| {
            (
                *name,
                streamed(Content::from_bytes(pattern(*len, len.to_le_bytes()[0]))),
            )
        })
        .collect());
    DiskImage::build(in_memory, 12).assert_same_as(
        &DiskImage::build(from_readers, 12),
        "a streamed file builds the same image as the same bytes in memory",
    );
}

/// A reader that counts what is asked of it.
struct Counted {
    inner: Cursor<Vec<u8>>,
    read: Arc<AtomicUsize>,
}

impl Read for Counted {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.read.fetch_add(n, Ordering::SeqCst);
        Ok(n)
    }
}

#[test]
fn every_content_is_opened_once_and_read_once_and_reads_back() {
    let opens = Arc::new(AtomicUsize::new(0));
    let read = Arc::new(AtomicUsize::new(0));
    let entries = sizes().map(|(name, len)| {
        let (opens, read) = (opens.clone(), read.clone());
        let bytes = pattern(len, 7);
        let node = streamed(Content::new(len as u64, move || {
            opens.fetch_add(1, Ordering::SeqCst);
            Ok(Counted {
                inner: Cursor::new(bytes),
                read,
            })
        }));
        (name, node)
    });
    let img = DiskImage::build(dir(entries.into_iter().collect()), 12);
    assert_eq!(opens.load(Ordering::SeqCst), sizes().len());
    let total: usize = sizes().iter().map(|(_, len)| len).sum();
    assert_eq!(read.load(Ordering::SeqCst), total, "each byte read once");

    let fs = img.open();
    for (name, len) in sizes() {
        let inode = fs.lookup_path(&format!("/{name}")).unwrap();
        assert_eq!(inode.size, len as u64, "{name}");
        let mut buf = vec![0u8; len];
        fs.read_file(&inode, 0, &mut buf).unwrap();
        assert_eq!(buf, pattern(len, 7), "{name}");
    }
}

#[test]
fn content_shorter_or_longer_than_its_size_is_refused() {
    for (label, declared, actual) in [
        ("short inline", 100u64, 99usize),
        ("long inline", 100, 101),
        ("short", 50_000, 49_999),
        ("long", 50_000, 50_001),
    ] {
        let node = streamed(Content::new(declared, move || {
            Ok(Cursor::new(vec![1u8; actual]))
        }));
        assert!(
            DiskImage::try_build(dir(vec![("f", node)]), 12).is_err(),
            "{label}: content of {actual} bytes declared as {declared}"
        );
    }
}

#[test]
fn build_image_to_writes_what_build_image_with_returns() {
    let tree = || {
        dir(vec![
            ("a", file(&pattern(9000, 1))),
            (
                "sub",
                dir(vec![("b", streamed(Content::from_bytes(pattern(40, 2))))]),
            ),
        ])
    };
    let options = || BuildOptions {
        build_time: 1_230_768_000,
        mtime_is_build_time: true,
        ..BuildOptions::default()
    };
    let scratch = ScratchDir::new("build-image-to");
    let path = scratch.join("image.img");
    let mut sink = std::fs::File::create(&path).unwrap();
    let len = mkfs::build_image_to(tree(), 12, options(), &mut sink).unwrap();
    drop(sink);
    // THE ONE IMAGE IN MEMORY IN THIS SUITE, ON PURPOSE: `build_image_with`
    // is the public API that returns an image as a `Vec`, and this is the
    // test that it is `build_image_to`'s image. A tree of two small files,
    // about 20 KiB.
    let img = mkfs::build_image_with(tree(), 12, options()).unwrap();
    assert_eq!(len, img.len() as u64);
    assert_file_bytes(&path, &img, "build_image_to and build_image_with");
}

/// The layout that lets one pass write the file data: data first, from
/// the block after the superblock, then the metadata area, whose position
/// the superblock records.
#[test]
fn the_metadata_area_follows_the_file_data() {
    let img = DiskImage::build(dir(vec![("big", file(&pattern(300_001, 3)))]), 12);
    let fs = img.open();
    let big = fs.lookup_path("/big").unwrap();
    // Its whole blocks; the last partial one is inline, after the inode.
    let data_blocks = (big.size / 4096) as u32;
    assert_eq!(
        big.raw_u, 1,
        "the data starts at the first block after the superblock"
    );
    assert!(
        fs.superblock().meta_blkaddr >= big.raw_u + data_blocks,
        "metadata area at block {} overlaps or precedes the data, blocks {}..{}",
        fs.superblock().meta_blkaddr,
        big.raw_u,
        big.raw_u + data_blocks
    );
}

/// A tree stays `Send` whatever it borrows, so it can be built on another
/// thread than the one that described it.
const _: fn() = || {
    fn send<T: Send>() {}
    send::<Node<'_>>();
    send::<Content<'_>>();
};

/// A tree whose contents borrow -- here a local buffer, as a caller's
/// would borrow another open image -- need not be `'static`.
fn borrowing_tree<'a>(buf: &'a [u8], opens: &'a AtomicUsize) -> Node<'a> {
    let names = ["small", "block", "big", "half"];
    let lens = [700, 4096, buf.len(), buf.len() / 2 + 3];
    let entries = names
        .iter()
        .zip(lens)
        .map(|(name, len)| {
            let content = Content::new(len as u64, move || {
                opens.fetch_add(1, Ordering::SeqCst);
                Ok(&buf[..len])
            });
            (name.to_string(), streamed(content))
        })
        .collect();
    Node::Dir {
        mode: mkfs::DEFAULT_DIR_MODE,
        entries,
        meta: NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

#[test]
fn contents_that_borrow_build_and_read_back() {
    let buf = pattern(300_001, 9);
    let opens = AtomicUsize::new(0);
    for compression in [None, Some(mkfs::Compression::LZ4HC_12_32K)] {
        opens.store(0, Ordering::SeqCst);
        let options = BuildOptions {
            compression,
            // Two: more than one worker borrows the contents, and no more.
            threads: 2,
            ..BuildOptions::default()
        };
        let img = DiskImage::build_with(borrowing_tree(&buf, &opens), 12, options);
        assert_eq!(
            opens.load(Ordering::SeqCst),
            4,
            "{compression:?}: each content opened once"
        );
        let fs = img.open();
        for (name, len) in [
            ("small", 700),
            ("block", 4096),
            ("big", buf.len()),
            ("half", buf.len() / 2 + 3),
        ] {
            let inode = fs.lookup_path(&format!("/{name}")).unwrap();
            let mut got = vec![0u8; inode.size as usize];
            fs.read_file(&inode, 0, &mut got).unwrap();
            assert!(got == buf[..len], "{compression:?}: {name}");
        }
    }
}

//! A file's pclusters taken from one image into another as they are:
//! `Transplant::of` describes them, and `Node::transplanted_file` writes
//! them under an index of the new image's own, without recompression.
//!
//! These read every file back through this crate's reader, from an image
//! built of another's pclusters, and hold that it is the file that went
//! into the first. Both images here are this crate's own;
//! `transplant_oracle.rs` takes the pclusters `mkfs.erofs` wrote, and has
//! `fsck.erofs` and the kernel read what was built of them.

use crate::common::{dir, file, DiskImage};
use fs_erofs::mkfs::{
    self, BuildOptions, Compression, Content, Node, NodeMeta, Pcluster, Transplant,
    DEFAULT_FILE_MODE,
};
use fs_erofs::{DataLayout, Filesystem, Inode};
use std::io::{Cursor, Read};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

fn compressing(max_pcluster_bytes: u32) -> BuildOptions {
    BuildOptions {
        threads: 1,
        compression: Some(Compression {
            lz4hc_level: 12,
            max_pcluster_bytes,
        }),
        ..BuildOptions::default()
    }
}

/// Text that compresses about as well as a configuration file does.
fn text(len: usize, seed: u64) -> Vec<u8> {
    const WORDS: [&str; 16] = [
        "system", "vendor", "service", "class", "user", "group", "oneshot", "disabled", "socket",
        "property", "trigger", "start", "write", "chmod", "0755", "/data",
    ];
    let mut state = seed | 1;
    let mut out = Vec::with_capacity(len + 16);
    while out.len() < len {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        out.extend_from_slice(WORDS[(state % 16) as usize].as_bytes());
        out.push(if state.is_multiple_of(7) { b'\n' } else { b' ' });
    }
    out.truncate(len);
    out
}

/// Bytes that do not compress.
fn noise(len: usize, seed: u64) -> Vec<u8> {
    let mut state = seed | 1;
    (0..len)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state as u8
        })
        .collect()
}

/// Files of every shape the compressor writes: all compressed, with a
/// partial last block and without; stored blocks between compressed
/// pclusters; more than one 4 MiB segment; a pcluster of zeros that holds
/// far more than it fills; and three it stores uncompressed, two of whole
/// blocks with a tail inline after the inode and one of whole blocks alone.
fn files() -> Vec<(&'static str, Vec<u8>)> {
    let mut mixed = text(70_001, 1);
    mixed.extend(noise(50_000, 2));
    mixed.extend(text(90_000, 3));
    mixed.extend(noise(4_097, 4));
    vec![
        ("text", text(300_001, 5)),
        ("blocks", text(40 * 4096, 6)),
        ("mixed", mixed),
        ("segments", text((9 << 20) + 123, 7)),
        ("zeros", vec![0u8; 3 << 20]),
        ("two", text(4097, 8)),
        ("noise", noise(100_000, 9)),
        ("noise-blocks", noise(40 * 4096, 12)),
        ("inline", text(700, 10)),
    ]
}

/// The names of [`files`] the compressor stores uncompressed, and the
/// layout it gives each.
const FLAT: [(&str, DataLayout); 3] = [
    ("noise", DataLayout::FlatInline),
    ("noise-blocks", DataLayout::FlatPlain),
    ("inline", DataLayout::FlatInline),
];

fn source(options: BuildOptions) -> DiskImage {
    let tree = dir(files()
        .iter()
        .map(|(name, data)| (*name, file(data)))
        .collect());
    DiskImage::build_with(tree, 12, options)
}

pub(super) fn assert_readback(fs: &Filesystem, path: &str, expected: &[u8]) {
    let inode = fs.lookup_path(path).unwrap();
    assert_eq!(inode.size, expected.len() as u64, "{path}: size");
    let mut buffer = [0; 64 << 10];
    for (index, chunk) in expected.chunks(buffer.len()).enumerate() {
        let offset = index as u64 * buffer.len() as u64;
        fs.read_file(&inode, offset, &mut buffer[..chunk.len()])
            .unwrap();
        assert!(&buffer[..chunk.len()] == chunk, "{path}: bytes at {offset}");
    }
}

pub(super) fn file_content<'a>(fs: &'a Filesystem, inode: Inode) -> Content<'a> {
    struct FileReader<'a> {
        fs: &'a Filesystem,
        inode: Inode,
        offset: u64,
    }

    impl Read for FileReader<'_> {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let len = (self.inode.size - self.offset).min(buf.len() as u64) as usize;
            if len > 0 {
                self.fs
                    .read_file(&self.inode, self.offset, &mut buf[..len])
                    .map_err(std::io::Error::other)?;
                self.offset += len as u64;
            }
            Ok(len)
        }
    }

    Content::new(inode.size, move || {
        Ok(FileReader {
            fs,
            inode,
            offset: 0,
        })
    })
}

fn transplanted(data: Transplant<'_>) -> Node<'_> {
    Node::transplanted_file(DEFAULT_FILE_MODE, data, NodeMeta::default(), Vec::new())
}

/// A file of these bytes, in a tree that may borrow.
fn plain<'a>(data: &[u8]) -> Node<'a> {
    Node::File {
        mode: DEFAULT_FILE_MODE,
        data: data.to_vec(),
        meta: NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

/// A root directory holding `f` alone.
fn alone(f: Node<'_>) -> Node<'_> {
    Node::Dir {
        mode: mkfs::DEFAULT_DIR_MODE,
        entries: [("f".to_string(), f)].into(),
        meta: NodeMeta::default(),
        xattrs: Vec::new(),
    }
}

/// Every file of `from`, transplanted where it can be and read out where
/// it cannot, with a file of its own between them.
fn rebuilt(from: &Filesystem, options: BuildOptions) -> DiskImage {
    let mut entries = std::collections::BTreeMap::new();
    for (name, _) in files() {
        let inode = from.lookup_path(&format!("/{name}")).unwrap();
        let node = match Transplant::of(from, &inode).unwrap() {
            Some(data) => transplanted(data),
            None => Node::StreamedFile {
                mode: DEFAULT_FILE_MODE,
                content: file_content(from, inode),
                meta: NodeMeta::default(),
                xattrs: Vec::new(),
            },
        };
        entries.insert(name.to_string(), node);
    }
    entries.insert("new".into(), plain(&text(123_456, 11)));
    let tree = Node::Dir {
        mode: mkfs::DEFAULT_DIR_MODE,
        entries,
        meta: NodeMeta::default(),
        xattrs: Vec::new(),
    };
    DiskImage::build_with(tree, 12, options)
}

fn assert_every_file_reads_back(img: DiskImage) {
    let fs = img.open();
    for (name, data) in files() {
        assert_readback(&fs, &format!("/{name}"), &data);
    }
    assert_readback(&fs, "/new", &text(123_456, 11));
}

#[test]
fn a_compressed_file_and_a_flat_one_can_be_transplanted() {
    let fs = source(compressing(32 << 10)).open();
    for (name, data) in files() {
        let inode = fs.lookup_path(&format!("/{name}")).unwrap();
        let transplant = Transplant::of(&fs, &inode)
            .unwrap()
            .unwrap_or_else(|| panic!("{name}"));
        assert_eq!(transplant.size(), data.len() as u64);
        assert_eq!(transplant.blkszbits(), 12);
        assert_eq!(transplant.pclusters()[0].offset, 0);
        if let Some((_, layout)) = FLAT.iter().find(|(flat, _)| *flat == name) {
            assert_eq!(inode.format.layout, *layout, "{name}");
            // A block of the file, stored as it is, for each block of it.
            let blocks = (data.len() as u64).div_ceil(4096);
            let stored: Vec<Pcluster> = (0..blocks)
                .map(|at| pcluster(at * 4096, 1, false))
                .collect();
            assert_eq!(transplant.pclusters(), stored, "{name}");
        }
    }
}

#[test]
fn a_transplanted_flat_file_is_flat_in_the_image_that_takes_it() {
    let from = source(compressing(32 << 10)).open();
    let fs = rebuilt(&from, compressing(32 << 10)).open();
    for (name, layout) in FLAT {
        let inode = fs.lookup_path(&format!("/{name}")).unwrap();
        assert_eq!(inode.format.layout, layout, "{name}");
    }
}

#[test]
fn transplanted_files_read_back_from_an_image_that_compresses() {
    for max in [4 << 10, 32 << 10, 1 << 20] {
        let from = source(compressing(max)).open();
        assert_every_file_reads_back(rebuilt(&from, compressing(32 << 10)));
    }
}

#[test]
fn transplanted_files_read_back_from_an_image_that_compresses_nothing() {
    let from = source(compressing(32 << 10)).open();
    let img = rebuilt(&from, BuildOptions::default());
    let fs = img.open();
    // Its own file is stored as it is; the transplanted one is compressed.
    let layout = |path| fs.lookup_path(path).unwrap().format.layout;
    assert_eq!(layout("/new"), DataLayout::FlatInline);
    assert_eq!(layout("/text"), DataLayout::CompressionLegacy);
    assert_every_file_reads_back(img);
}

#[test]
fn a_transplanted_image_can_be_transplanted_again() {
    let first = source(compressing(32 << 10)).open();
    let second = rebuilt(&first, compressing(32 << 10)).open();
    assert_every_file_reads_back(rebuilt(&second, compressing(32 << 10)));
}

#[test]
fn a_transplanted_file_takes_the_blocks_its_source_gave_it() {
    let source = source(compressing(32 << 10));
    let from = source.open();
    let dest = rebuilt(&from, compressing(32 << 10));
    let to = dest.open();
    let source_inode = from.lookup_path("/text").unwrap();
    let dest_inode = to.lookup_path("/text").unwrap();
    assert_eq!(source_inode.raw_u, dest_inode.raw_u);
    let source_dev = source.device();
    let dest_dev = dest.device();
    let source_map = fs_erofs::ZMap::open(&*source_dev, from.superblock(), &source_inode).unwrap();
    let dest_map = fs_erofs::ZMap::open(&*dest_dev, to.superblock(), &dest_inode).unwrap();
    let mut offset = 0;
    while offset < source_inode.size {
        let a = source_map.pcluster_extent(&*source_dev, offset).unwrap();
        let b = dest_map.pcluster_extent(&*dest_dev, offset).unwrap();
        assert_eq!(a.source_end_byte, b.source_end_byte);
        assert_eq!(a.cluster_type, b.cluster_type);
        assert_eq!(a.pcluster_block_count, b.pcluster_block_count);
        if a.cluster_type == fs_erofs::zmap::Z_EROFS_LCLUSTER_TYPE_HEAD1 {
            let len = a.pcluster_block_count as usize * 4096;
            assert_eq!(
                source.read(u64::from(a.pcluster_blkaddr) * 4096, len),
                dest.read(u64::from(b.pcluster_blkaddr) * 4096, len),
                "compressed bytes changed at file offset {offset}"
            );
        }
        offset = a.source_end_byte;
    }
}

#[test]
fn the_same_transplants_build_the_same_bytes_on_any_number_of_threads() {
    let from = source(compressing(32 << 10)).open();
    let with = |threads| BuildOptions {
        threads,
        ..compressing(32 << 10)
    };
    rebuilt(&from, with(1)).assert_same_as(&rebuilt(&from, with(4)), "thread count");
}

#[test]
fn the_blocks_are_opened_once_and_read_once() {
    let from = source(compressing(32 << 10)).open();
    let inode = from.lookup_path("/text").unwrap();
    let transplant = Transplant::of(&from, &inode).unwrap().unwrap();
    let pclusters = transplant.pclusters().to_vec();
    let total: u64 = pclusters.iter().map(|p| p.blocks as u64).sum();
    // Alone in an image, the file's blocks are the first after the
    // superblock's.
    let img = DiskImage::build(alone(transplanted(transplant)), 12);
    let fs = img.open();
    let blocks = img.read(4096, (total * 4096) as usize);

    struct Counted(Cursor<Vec<u8>>, Arc<AtomicUsize>);
    impl std::io::Read for Counted {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let n = self.0.read(buf)?;
            self.1.fetch_add(n, Ordering::SeqCst);
            Ok(n)
        }
    }
    let (read, opens) = (Arc::new(AtomicUsize::new(0)), Arc::new(AtomicUsize::new(0)));
    let (r, o, bytes) = (read.clone(), opens.clone(), blocks.clone());
    let again = Transplant::new(
        12,
        inode.size,
        pclusters,
        Content::new(blocks.len() as u64, move || {
            o.fetch_add(1, Ordering::SeqCst);
            Ok(Counted(Cursor::new(bytes), r))
        }),
    )
    .unwrap();
    let rebuilt = DiskImage::build(alone(transplanted(again)), 12);
    assert_eq!(opens.load(Ordering::SeqCst), 1);
    assert_eq!(read.load(Ordering::SeqCst), blocks.len());
    rebuilt.assert_same_as(&img, "counted reader");
    assert_readback(&fs, "/f", &text(300_001, 5));
}

/// Whether pclusters of 4 KiB blocks, over `blocks` blocks of zeros, are
/// taken as a file of `size` bytes.
fn taken(size: u64, pclusters: Vec<Pcluster>, blocks: usize) -> bool {
    Transplant::new(
        12,
        size,
        pclusters,
        Content::from_bytes(vec![0u8; blocks * 4096]),
    )
    .is_ok()
}

fn pcluster(offset: u64, blocks: u32, compressed: bool) -> Pcluster {
    Pcluster {
        offset,
        blocks,
        compressed,
    }
}

#[test]
fn pclusters_no_file_is_made_of_are_refused() {
    let two = || vec![pcluster(0, 1, true), pcluster(9000, 1, true)];
    assert!(taken(20_000, two(), 2));
    // More blocks than the pclusters fill, and fewer.
    assert!(!taken(20_000, two(), 3));
    assert!(!taken(20_000, two(), 1));
    // None, not from the start of the file, out of order, or past its end.
    assert!(!taken(20_000, Vec::new(), 0));
    assert!(!taken(20_000, vec![pcluster(100, 1, true)], 1));
    assert!(!taken(
        20_000,
        vec![pcluster(0, 1, true), pcluster(0, 1, true)],
        2
    ));
    assert!(!taken(
        20_000,
        vec![pcluster(0, 1, true), pcluster(20_000, 1, true)],
        2
    ));
    // Two that start in one block of the file.
    assert!(!taken(
        20_000,
        vec![pcluster(0, 1, true), pcluster(100, 1, true)],
        2
    ));
    // No blocks, more than 1 MiB of them, and more than a block stored.
    assert!(!taken(20_000, vec![pcluster(0, 0, true)], 0));
    assert!(taken(20_000, vec![pcluster(0, 256, true)], 256));
    assert!(!taken(20_000, vec![pcluster(0, 257, true)], 257));
    assert!(!taken(20_000, vec![pcluster(0, 1, false)], 1));
    assert!(!taken(20_000, vec![pcluster(0, 2, false)], 2));
    assert!(taken(4_000, vec![pcluster(0, 1, false)], 1));
    // A block size no image has.
    let blocks = || Content::from_bytes(vec![0u8; 4096]);
    assert!(Transplant::new(8, 20_000, vec![pcluster(0, 1, true)], blocks()).is_err());
}

#[test]
fn an_image_of_another_block_size_refuses_the_pclusters() {
    let from = source(compressing(32 << 10)).open();
    let inode = from.lookup_path("/text").unwrap();
    let take = || transplanted(Transplant::of(&from, &inode).unwrap().unwrap());
    assert!(DiskImage::try_build_with(alone(take()), 12, BuildOptions::default()).is_ok());
    let err = DiskImage::try_build_with(alone(take()), 13, BuildOptions::default())
        .err()
        .expect("different block size");
    assert!(err.to_string().contains("/f"), "{err}");
    assert!(err.to_string().contains("another block size"), "{err}");
}

#[test]
fn blocks_that_end_early_or_go_on_are_refused() {
    let build = |actual: usize| {
        let data = Transplant::new(
            12,
            8192,
            vec![pcluster(0, 1, false), pcluster(4096, 1, false)],
            Content::new(8192, move || Ok(Cursor::new(vec![0u8; actual]))),
        )
        .unwrap();
        DiskImage::try_build_with(alone(transplanted(data)), 12, BuildOptions::default())
    };
    assert!(build(8192).is_ok());
    assert!(build(8191).is_err());
    assert!(build(8193).is_err());
}

#[test]
fn damaged_compressed_blocks_are_refused() {
    let source = source(compressing(32 << 10));
    let fs = source.open();
    let inode = fs.lookup_path("/text").unwrap();
    let dev = source.device();
    let map = fs_erofs::ZMap::open(&*dev, fs.superblock(), &inode).unwrap();
    let extent = map.pcluster_extent(&*dev, 0).unwrap();
    assert!(Transplant::of(&fs, &inode).unwrap().unwrap().pclusters()[0].compressed);
    fs_erofs_test_support::fill_image_region(
        source.path(),
        u64::from(extent.pcluster_blkaddr) * 4096,
        extent.pcluster_block_count * 4096,
        0,
    );
    let data = Transplant::of(&fs, &inode)
        .unwrap()
        .expect("LZ4 layout")
        .with_source_path("/original/text");
    let err = DiskImage::try_build(alone(transplanted(data)), 12)
        .err()
        .expect("a corrupt LZ4 block was copied");
    assert!(err.to_string().contains("/original/text"), "{err}");
    assert!(err.to_string().contains("LZ4"), "{err}");
}

#[test]
fn the_destination_must_allow_the_lz4_match_distance() {
    let source = source(compressing(32 << 10));
    let fs = source.open();
    let inode = fs.lookup_path("/text").unwrap();
    let data = Transplant::of(&fs, &inode).unwrap().unwrap();
    let options = BuildOptions {
        compr_cfgs: Some(mkfs::ComprCfgsConfig {
            lz4: Some(1),
            ..Default::default()
        }),
        ..Default::default()
    };
    let err = DiskImage::try_build_with(alone(transplanted(data)), 12, options)
        .err()
        .expect("the destination advertised a one-byte match distance");
    assert!(err.to_string().contains("/f"), "{err}");
    assert!(err.to_string().contains("match distance"), "{err}");
}

#[test]
fn the_last_lcluster_keeps_the_big_pcluster_block_count() {
    const BLOCK: usize = 4096;
    let data = noise(BLOCK + 100, 17);
    let compressed = lz4_flex::block::compress(&data);
    assert!((BLOCK + 1..=2 * BLOCK).contains(&compressed.len()));
    let mut stored = vec![0; 2 * BLOCK];
    stored[2 * BLOCK - compressed.len()..].copy_from_slice(&compressed);
    let transplant = Transplant::new(
        12,
        data.len() as u64,
        vec![pcluster(0, 2, true)],
        Content::from_bytes(stored),
    )
    .unwrap();
    let image = DiskImage::build(alone(transplanted(transplant)), 12);
    let fs = image.open();
    let inode = fs.lookup_path("/f").unwrap();
    let dev = image.device();
    let map = fs_erofs::ZMap::open(&*dev, fs.superblock(), &inode).unwrap();
    let last = map.read_lcluster(&*dev, 1).unwrap();
    assert_eq!(last.cblkcnt, Some(2));
    assert_readback(&fs, "/f", &data);
}

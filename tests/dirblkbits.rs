//! A nonzero `dirblkbits` refuses the image at open (#58).
//!
//! `read_dir` walks a directory in filesystem-block steps. `dirblkbits`
//! was parsed and read by nothing, so an image declaring a different
//! directory block size would have had its dirent arrays taken from the
//! wrong offsets -- a `BadDirent` or a listing assembled from unrelated
//! bytes, indistinguishable from corruption. erofs-utils writes zero on
//! every option combination measured on #58, which means "the filesystem
//! block size", which is what the reader does. The field is a shift
//! relative to `blkszbits`, so a nonzero value -- including one equal to
//! `blkszbits`, which names a 2^24-byte block on a 4 KiB image -- is a
//! different directory block size, and is refused by name.
//!
//! The image is this crate's own, with the byte patched and the superblock
//! checksum recomputed so the case stays valid once the checksum is
//! verified (#52).

use crate::common::{dir, file, reseal_superblock, DiskImage};

use fs_erofs::Error;

const SB: u64 = 1024;
const DIRBLKBITS_AT: u64 = SB + 0x5A;

/// An image whose superblock names `value` as its directory block size,
/// its checksum recomputed over the edit (`crate::common::reseal_superblock`:
/// CRC32C over the superblock to the end of its block, checksum field
/// zeroed, no final XOR -- `Superblock::verify_checksum`).
fn image_with_dirblkbits(value: u8) -> DiskImage {
    let tree = dir(vec![
        ("a.txt", file(b"alpha\n")),
        ("sub", dir(vec![("b.txt", file(b"beta\n"))])),
    ]);
    let img = DiskImage::build(tree, 12);
    assert_eq!(
        img.read(DIRBLKBITS_AT, 1)[0],
        0,
        "the writer is expected to write zero"
    );
    img.write(DIRBLKBITS_AT, &[value]);
    reseal_superblock(&img);
    img
}

#[test]
fn a_directory_block_size_other_than_the_block_size_is_refused() {
    for value in [1u8, 9, 12, 13, 16] {
        let image = image_with_dirblkbits(value);
        match image.try_open() {
            Err(Error::BadSuperblock(why)) => assert!(
                why.contains("dirblkbits"),
                "dirblkbits {value} refused, but the reason {why:?} does not name it"
            ),
            Err(other) => panic!("dirblkbits {value} refused for the wrong reason: {other:?}"),
            Ok(_) => panic!(
                "dirblkbits {value} on a 4 KiB-block image opened, and read_dir would walk \
                 its directories in 4 KiB steps regardless"
            ),
        }
    }
}

/// The negative control: zero, what erofs-utils writes, means the
/// directory block is the filesystem block, and must still open and list.
#[test]
fn zero_still_lists() {
    let image = image_with_dirblkbits(0);
    let fs = image.try_open().expect("dirblkbits 0 must open");
    let root = fs.root_inode().expect("root");
    let mut names: Vec<Vec<u8>> = fs
        .read_dir(&root)
        .expect("list root")
        .into_iter()
        .map(|e| e.name)
        .filter(|n| n != b"." && n != b"..")
        .collect();
    names.sort();
    assert_eq!(names, [&b"a.txt"[..], b"sub"]);
}

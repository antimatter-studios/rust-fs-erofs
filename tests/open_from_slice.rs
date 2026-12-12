//! A filesystem opened over a borrowed `&[u8]`, with no copy (#426).
//!
//! `Filesystem::open` takes an `Arc<dyn BlockRead>`, which is `'static`,
//! so an image already in memory had to be copied before it could be
//! opened. `BorrowedFilesystem::open_slice` borrows it instead, and the
//! lifetime in the type keeps the filesystem from outliving the bytes.

use crate::common::{dir, file, DiskImage};

use fs_core::BlockRead;
use fs_erofs::{BorrowedFilesystem, SliceDevice};

fn fixture() -> (DiskImage, Vec<u8>) {
    let big: Vec<u8> = (0..300_000usize)
        .map(|i| (i * 7 + i / 4093) as u8)
        .collect();
    let image = DiskImage::build(
        dir(vec![
            ("hello.txt", file(b"hello from a slice\n")),
            ("big.bin", file(&big)),
            ("sub", dir(vec![("inner.txt", file(b"inner"))])),
        ]),
        12,
    );
    let bytes = image.read(0, image.len() as usize);
    (image, bytes)
}

fn read_all(fs: &BorrowedFilesystem<'_>, path: &str) -> Vec<u8> {
    let inode = fs.lookup_path(path).expect("lookup");
    let mut buf = vec![0u8; inode.size as usize];
    fs.read_file(&inode, 0, &mut buf).expect("read");
    buf
}

#[test]
fn an_image_opened_from_a_slice_reads_the_same_as_one_opened_from_a_device() {
    let (image, bytes) = fixture();
    let borrowed = BorrowedFilesystem::open_slice(&bytes).expect("open from the slice");
    let owned = image.open();

    assert_eq!(read_all(&borrowed, "/hello.txt"), b"hello from a slice\n");
    assert_eq!(read_all(&borrowed, "/sub/inner.txt"), b"inner");
    assert_eq!(
        read_all(&borrowed, "/big.bin"),
        read_all(&owned, "/big.bin")
    );

    let names = |entries: Vec<fs_erofs::DirEntry>| {
        let mut n: Vec<Vec<u8>> = entries.into_iter().map(|e| e.name).collect();
        n.sort();
        n
    };
    let root_b = borrowed.root_inode().unwrap();
    let root_o = owned.root_inode().unwrap();
    assert_eq!(
        names(borrowed.read_dir(&root_b).unwrap()),
        names(owned.read_dir(&root_o).unwrap())
    );
}

#[test]
fn a_borrowed_device_opens_without_being_owned() {
    let (_image, bytes) = fixture();
    let device = SliceDevice::new(&bytes);
    let fs = BorrowedFilesystem::open_borrowed(&device).expect("open the borrowed device");
    assert_eq!(read_all(&fs, "/sub/inner.txt"), b"inner");
}

#[test]
fn a_slice_that_is_not_an_image_is_refused() {
    let zeros = vec![0u8; 8192];
    assert!(BorrowedFilesystem::open_slice(&zeros).is_err());
    assert!(BorrowedFilesystem::open_slice(&[]).is_err());
}

#[test]
fn a_slice_device_refuses_reads_past_its_end() {
    let bytes = [1u8, 2, 3, 4];
    let dev = SliceDevice::new(&bytes);
    assert_eq!(dev.size_bytes(), 4);
    let mut buf = [0u8; 2];
    dev.read_at(2, &mut buf).unwrap();
    assert_eq!(buf, [3, 4]);
    assert!(dev.read_at(3, &mut buf).is_err());
    assert!(dev.read_at(u64::MAX, &mut buf).is_err());
}

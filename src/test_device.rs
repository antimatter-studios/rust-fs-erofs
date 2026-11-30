//! The test images: [`TestImage`] on disk, and [`MemDev`] for toys.
//!
//! # Why one is enough
//!
//! This type was declared **seven times** in this crate — six inside
//! `src/` and once in `tests/common/mod.rs` — with bodies that differed
//! only in whether the buffer sat behind a `Mutex`, and in whether the
//! locals were called `start`/`end` or `s`/`e`.
//!
//! Test scaffolding duplicates more readily than production code
//! precisely because nobody is looking for it: each module needed a
//! device, writing twenty lines was quicker than finding the one next
//! door, and no reviewer notices a helper that only tests use. The cost
//! is the same as anywhere else — seven chances for the short-read
//! behaviour to differ, which is the one behaviour a device under test
//! is being asked about.
//!
//! # The one that stays
//!
//! This one, for toys. The integration tests' copy in `tests/common/mod.rs`
//! is gone: they build every image into a file.
//!
//! # Images live on disk
//!
//! An image this crate's writer builds is a disk image, and a disk image
//! belongs on disk: [`TestImage`] builds one straight into a temporary file
//! with [`crate::mkfs::build_image_to`] and reads it through a
//! [`fs_core::FileDevice`]. Held in a `Vec`, every test would keep its whole
//! image for as long as it ran, times every test libtest runs at once.
//! [`MemDev`] is left for toys: a hand-made image of a few blocks, under
//! 64 KiB, that models one structure.

use crate::mkfs::{build_image_to, BuildOptions, Node};
use crate::Filesystem;
use fs_core::{BlockRead, FileDevice, Result as BlockResult};
use std::io::{Read, Seek, SeekFrom, Write};
use std::sync::{Arc, Mutex};

/// An image in a temporary file, removed when dropped.
pub(crate) struct TestImage {
    file: tempfile::NamedTempFile,
}

impl TestImage {
    /// `build_image`, into a file.
    pub(crate) fn build(root: Node<'_>, blkszbits: u8) -> crate::Result<TestImage> {
        TestImage::build_with(root, blkszbits, BuildOptions::default())
    }

    /// `build_image_with`, into a file.
    pub(crate) fn build_with(
        root: Node<'_>,
        blkszbits: u8,
        options: BuildOptions,
    ) -> crate::Result<TestImage> {
        let mut file = tempfile::NamedTempFile::new().expect("a file to build an image into");
        build_image_to(root, blkszbits, options, file.as_file_mut())?;
        Ok(TestImage { file })
    }

    /// A hand-made image, written to a file and read like any other.
    pub(crate) fn from_bytes(bytes: &[u8]) -> TestImage {
        let mut file = tempfile::NamedTempFile::new().expect("a file for an image");
        file.write_all(bytes).expect("write the image");
        TestImage { file }
    }

    /// The image's length in bytes.
    pub(crate) fn len(&self) -> u64 {
        self.file
            .as_file()
            .metadata()
            .expect("stat the image")
            .len()
    }

    /// The image as a read-only device.
    pub(crate) fn device(&self) -> Arc<dyn BlockRead> {
        Arc::new(FileDevice::open(self.file.path()).expect("open the image"))
    }

    /// The image, opened.
    pub(crate) fn open(&self) -> Filesystem {
        Filesystem::open(self.device()).expect("open the image")
    }

    /// `len` bytes from `offset`: a structure, never the image.
    pub(crate) fn read(&self, offset: u64, len: usize) -> Vec<u8> {
        assert!(len <= 1 << 20, "read {len} bytes: a test reads structures");
        let mut file = self.file.reopen().expect("open the image");
        file.seek(SeekFrom::Start(offset)).expect("seek the image");
        let mut bytes = vec![0u8; len];
        file.read_exact(&mut bytes).expect("read the image");
        bytes
    }

    /// Whether `other` holds exactly these bytes, compared a mebibyte at a
    /// time.
    pub(crate) fn same_as(&self, other: &TestImage) -> bool {
        if self.len() != other.len() {
            return false;
        }
        let (mut a, mut b) = (
            self.file.reopen().expect("open the image"),
            other.file.reopen().expect("open the other image"),
        );
        let (mut x, mut y) = (vec![0u8; 1 << 20], vec![0u8; 1 << 20]);
        let mut left = self.len();
        while left > 0 {
            let n = (left as usize).min(x.len());
            a.read_exact(&mut x[..n]).expect("read the image");
            b.read_exact(&mut y[..n]).expect("read the other image");
            if x[..n] != y[..n] {
                return false;
            }
            left -= n as u64;
        }
        true
    }
}

/// A byte buffer that answers reads like a device: for toys only (see the
/// module's note).
///
/// Behind a `Mutex` so it satisfies `Sync`, which `Arc<dyn BlockRead>`
/// requires — not because anything here writes to it.
pub(crate) struct MemDev(pub Mutex<Vec<u8>>);

impl MemDev {
    /// A device holding `bytes`.
    pub(crate) fn new(bytes: Vec<u8>) -> Self {
        MemDev(Mutex::new(bytes))
    }
}

impl BlockRead for MemDev {
    /// Reads that run past the end fail as [`fs_core::Error::ShortRead`]
    /// rather than being padded.
    ///
    /// A device that quietly zero-fills makes a parser reading past its
    /// structure look correct, which is the opposite of what a test
    /// device is for.
    fn read_at(&self, offset: u64, buf: &mut [u8]) -> BlockResult<()> {
        let v = self.0.lock().unwrap();
        let start = offset as usize;
        let end = start + buf.len();
        if end > v.len() {
            return Err(fs_core::Error::ShortRead {
                offset,
                want: buf.len(),
                got: v.len().saturating_sub(start),
            });
        }
        buf.copy_from_slice(&v[start..end]);
        Ok(())
    }

    fn size_bytes(&self) -> u64 {
        self.0.lock().unwrap().len() as u64
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A read past the end is refused, and says how much it got.
    ///
    /// This is the behaviour the seven copies each restated, and the
    /// only one a parser under test can actually observe.
    #[test]
    fn a_read_past_the_end_is_a_short_read_not_a_zero_fill() {
        let dev = MemDev::new(vec![0xAB; 8]);
        let mut buf = [0u8; 16];
        let err = dev.read_at(0, &mut buf).expect_err("past the end");
        match err {
            fs_core::Error::ShortRead { offset, want, got } => {
                assert_eq!((offset, want, got), (0, 16, 8));
            }
            other => panic!("expected ShortRead, got {other:?}"),
        }
        assert_eq!(buf, [0u8; 16], "a refused read leaves the buffer alone");
    }

    /// An offset past the end reports zero available, not a wrapped
    /// subtraction.
    #[test]
    fn an_offset_past_the_end_reports_nothing_available() {
        let dev = MemDev::new(vec![0xAB; 8]);
        let mut buf = [0u8; 4];
        match dev.read_at(100, &mut buf).expect_err("past the end") {
            fs_core::Error::ShortRead { got, .. } => assert_eq!(got, 0),
            other => panic!("expected ShortRead, got {other:?}"),
        }
    }

    #[test]
    fn a_read_inside_the_buffer_returns_those_bytes() {
        let dev = MemDev::new((0u8..16).collect());
        let mut buf = [0u8; 4];
        dev.read_at(4, &mut buf).expect("inside");
        assert_eq!(buf, [4, 5, 6, 7]);
        assert_eq!(dev.size_bytes(), 16);
    }
}

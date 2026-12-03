//! Multi-megabyte file round-trips. Uses a deterministic PRNG so the
//! test is reproducible without storing megabytes of expected bytes.
//!
//! The writer reads the file's bytes from the generator as it builds the
//! image into a file, and they are read back and compared a mebibyte at a
//! time, so the 100 MB case holds neither the file nor the image.

use crate::common::{dir, DiskImage};
use fs_erofs::mkfs;
use std::io::Read;

/// xorshift64 PRNG -- deterministic, keeps the test cheap. Filling one
/// buffer, or several in turn whose lengths are multiples of 8, gives the
/// same stream.
struct PseudoRandom(u64);

impl PseudoRandom {
    fn new(seed: u64) -> Self {
        PseudoRandom(if seed == 0 {
            0xdead_beef_cafe_babe
        } else {
            seed
        })
    }

    fn fill(&mut self, buf: &mut [u8]) {
        for chunk in buf.chunks_mut(8) {
            let x = &mut self.0;
            *x ^= *x << 13;
            *x ^= *x >> 7;
            *x ^= *x << 17;
            let bytes = x.to_le_bytes();
            for (i, b) in chunk.iter_mut().enumerate() {
                *b = bytes[i];
            }
        }
    }
}

fn fill_pseudo_random(buf: &mut [u8], seed: u64) {
    PseudoRandom::new(seed).fill(buf);
}

/// The [`PseudoRandom`] stream as a reader of `left` bytes, made a block
/// at a time as they are read.
struct Generated {
    random: PseudoRandom,
    block: [u8; 4096],
    /// The first byte of `block` not yet read.
    at: usize,
    left: usize,
}

impl Read for Generated {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        if self.at == self.block.len() {
            self.random.fill(&mut self.block);
            self.at = 0;
        }
        let n = buf.len().min(self.left).min(self.block.len() - self.at);
        buf[..n].copy_from_slice(&self.block[self.at..self.at + n]);
        self.at += n;
        self.left -= n;
        Ok(n)
    }
}

/// An image of one regular file, `/big.bin`, of `n_bytes` of the stream
/// `seed` starts.
fn one_file_image(n_bytes: usize, seed: u64) -> DiskImage {
    let content = mkfs::Content::new(n_bytes as u64, move || {
        Ok(Generated {
            random: PseudoRandom::new(seed),
            block: [0; 4096],
            at: 4096,
            left: n_bytes,
        })
    });
    let big = mkfs::Node::StreamedFile {
        mode: mkfs::DEFAULT_FILE_MODE,
        content,
        meta: mkfs::NodeMeta::default(),
        xattrs: Vec::new(),
    };
    DiskImage::build(dir(vec![("big.bin", big)]), 12)
}

/// Build an image of one file of size `n_bytes`, read it all back,
/// and verify byte-for-byte equality.
fn round_trip_size(n_bytes: usize, seed: u64) {
    let img = one_file_image(n_bytes, seed);
    let fs = img.open();
    let inode = fs.lookup_path("/big.bin").unwrap();
    assert_eq!(inode.size as usize, n_bytes);
    // Compared a mebibyte at a time, which also keeps a failure message
    // from dumping megabytes.
    let mut expected = PseudoRandom::new(seed);
    let mut got = vec![0u8; 1 << 20];
    let mut want = vec![0u8; 1 << 20];
    for start in (0..n_bytes).step_by(1 << 20) {
        let n = (n_bytes - start).min(1 << 20);
        fs.read_file(&inode, start as u64, &mut got[..n]).unwrap();
        expected.fill(&mut want[..n]);
        for (i, (a, b)) in got[..n].iter().zip(&want[..n]).enumerate() {
            assert_eq!(a, b, "byte {} differs", start + i);
        }
    }
}

#[test]
fn one_mb_round_trip() {
    // `1 * 1024 * 1024` parallels the `8 * 1024 * 1024` /
    // `100 * 1024 * 1024` neighbours below; keep the leading factor for
    // readability rather than collapsing to a bare `1024 * 1024`.
    #[allow(clippy::identity_op)]
    let n = 1 * 1024 * 1024;
    round_trip_size(n, 0x1111_2222_3333_4444);
}

#[test]
fn eight_mb_round_trip() {
    round_trip_size(8 * 1024 * 1024, 0xaaaa_bbbb_cccc_dddd);
}

/// A HUNDRED MEGABYTES, AND IT RUNS. It was `#[ignore]`d for being slow
/// under a bare `cargo test`, which meant it ran only in CI's
/// `--ignored` pass -- and when that pass selected nothing, as it can,
/// nobody would have noticed. It is a few seconds in the release profile
/// the tiers use.
#[test]
fn one_hundred_mb_round_trip() {
    round_trip_size(100 * 1024 * 1024, 0x9999_8888_7777_6666);
}

/// Verify partial reads at arbitrary offsets land on the right bytes.
#[test]
fn partial_reads_at_offsets() {
    // 1 MiB; spelled `1 * 1024 * 1024` so it scans like the other MB-sized
    // round-trip sizes in this file.
    #[allow(clippy::identity_op)]
    let n_bytes = 1 * 1024 * 1024;
    let mut payload = vec![0u8; n_bytes];
    fill_pseudo_random(&mut payload, 0xfeed_face_cafe_babe);
    let img = DiskImage::build(dir(vec![("big.bin", crate::common::file(&payload))]), 12);
    let fs = img.open();
    let inode = fs.lookup_path("/big.bin").unwrap();

    // Spot-check at block boundaries and mid-block.
    for &off in &[0u64, 1, 4095, 4096, 4097, 100_000, 1_048_575] {
        let len = 256usize.min(n_bytes - off as usize);
        let mut buf = vec![0u8; len];
        fs.read_file(&inode, off, &mut buf).unwrap();
        assert_eq!(
            buf,
            &payload[off as usize..off as usize + len],
            "offset {off}",
        );
    }
}

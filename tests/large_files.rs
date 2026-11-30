//! Multi-megabyte file round-trips. Uses a deterministic PRNG so the
//! test is reproducible without storing megabytes of expected bytes.
//!
//! The image is built into a file, and the expected bytes are generated
//! again a mebibyte at a time to compare against, so the 100 MB case
//! holds the file's contents once at a time -- in the tree while it is
//! built, then in the read-back buffer -- and never the image.

use crate::common::{dir, DiskImage};
use fs_erofs::mkfs;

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

/// An image of one regular file, `/big.bin`, holding `payload`. The
/// payload moves into the tree rather than being copied.
fn one_file_image(payload: Vec<u8>) -> DiskImage {
    let big = mkfs::Node::File {
        mode: mkfs::DEFAULT_FILE_MODE,
        data: payload,
        meta: mkfs::NodeMeta::default(),
        xattrs: Vec::new(),
    };
    DiskImage::build(dir(vec![("big.bin", big)]), 12)
}

/// Build an image of one file of size `n_bytes`, read it all back,
/// and verify byte-for-byte equality.
fn round_trip_size(n_bytes: usize, seed: u64) {
    let mut payload = vec![0u8; n_bytes];
    fill_pseudo_random(&mut payload, seed);

    let img = one_file_image(payload);
    let fs = img.open();
    let inode = fs.lookup_path("/big.bin").unwrap();
    assert_eq!(inode.size as usize, n_bytes);
    let mut buf = vec![0u8; n_bytes];
    fs.read_file(&inode, 0, &mut buf).unwrap();
    assert_eq!(buf.len(), n_bytes);
    // Use chunked compare so failure messages don't dump megabytes, and
    // the expected bytes are generated a mebibyte at a time.
    let mut expected = PseudoRandom::new(seed);
    let mut want = vec![0u8; 1 << 20];
    for (part, got) in buf.chunks(want.len()).enumerate() {
        let want = &mut want[..got.len()];
        expected.fill(want);
        for (i, (a, b)) in got.iter().zip(want.iter()).enumerate() {
            assert_eq!(a, b, "byte {} differs", part * (1 << 20) + i);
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

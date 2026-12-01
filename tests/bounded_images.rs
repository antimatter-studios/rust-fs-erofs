//! The helpers the suite looks at images through (#302): they see a changed
//! byte wherever it is, past the first buffer included, and they refuse to
//! read a large file whole.

use fs_erofs_test_support::{
    assert_image_unchanged, assert_images_equal, copy_sparse_at, fill_image_region,
    first_difference, image_len, read_image_region, read_small_file, read_tool_stderr,
    read_tool_stdout, sha256_file, snapshot_image, truncate_image, write_image_region, ScratchDir,
    SMALL_FILE, STDERR_END, STDOUT_LIMIT,
};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

const IMAGE_LEN: u64 = (5 << 20) / 2 + 123;

/// Longer than two buffers, with holes and with data on both sides of each.
fn write_fixture(path: &Path, offset: u64, len: u64) {
    let mut file = std::fs::File::create(path).unwrap();
    file.set_len(offset + len).unwrap();
    for at in [0, 4095, 1 << 20, (1 << 20) + 5, (2 << 20) + 17] {
        if at < len {
            file.seek(SeekFrom::Start(offset + at)).unwrap();
            file.write_all(&[0xA5]).unwrap();
        }
    }
    if IMAGE_LEN <= len {
        file.seek(SeekFrom::Start(offset + IMAGE_LEN - 1)).unwrap();
        file.write_all(&[7]).unwrap();
    }
}

#[test]
fn a_snapshot_matches_until_a_byte_past_the_first_buffer_changes() {
    let dir = ScratchDir::new("bounded-snapshot");
    let path = dir.join("image.img");
    write_fixture(&path, 0, IMAGE_LEN);
    let before = snapshot_image(&path);
    assert_image_unchanged(&path, &before, "untouched");
    let copy = dir.join("copy.img");
    copy_sparse_at(&path, &copy, 0);
    assert_eq!(first_difference(&path, &copy), None);

    write_image_region(&path, (2 << 20) + 18, &[1]);
    assert_eq!(
        first_difference(&path, &copy).as_deref(),
        Some("first differing byte at 0x200012: 0x01 and 0x00")
    );
    assert_eq!(read_image_region(&path, (2 << 20) + 17, 2), [0xA5, 1]);
}

#[test]
#[should_panic(expected = "the image changed: lengths differ")]
fn a_longer_image_is_a_changed_image() {
    let dir = ScratchDir::new("bounded-length");
    let path = dir.join("image.img");
    std::fs::write(&path, b"short").unwrap();
    let before = snapshot_image(&path);
    std::fs::write(&path, b"longer").unwrap();
    assert_image_unchanged(&path, &before, "the image changed");
}

#[test]
fn an_embedded_copy_starts_at_its_offset() {
    let dir = ScratchDir::new("bounded-embed");
    let path = dir.join("image.img");
    write_fixture(&path, 0, IMAGE_LEN);
    let embedded = dir.join("embedded.img");
    copy_sparse_at(&path, &embedded, 4096);
    let expected = dir.join("expected.img");
    write_fixture(&expected, 4096, IMAGE_LEN);
    assert_images_equal(&embedded, &expected, "embedded");
    assert_eq!(
        sha256_file(&embedded),
        "04b798ff6cf5e3704cda8b5ffb09a9ac71767ced8a0e93ae0ff18c94a981da73"
    );
}

#[test]
fn a_small_file_is_read_whole() {
    let dir = ScratchDir::new("bounded-small");
    let path = dir.join("small");
    let bytes = vec![3u8; SMALL_FILE as usize];
    std::fs::write(&path, &bytes).unwrap();
    assert!(read_small_file(&path) == bytes);
}

#[test]
#[should_panic(expected = "a test reads whole")]
fn a_larger_file_is_not() {
    let dir = ScratchDir::new("bounded-large");
    let path = dir.join("large");
    std::fs::File::create(&path)
        .unwrap()
        .set_len(SMALL_FILE + 1)
        .unwrap();
    read_small_file(&path);
}

#[test]
fn a_region_longer_than_a_buffer_is_filled_and_a_cut_keeps_the_head() {
    let dir = ScratchDir::new("bounded-damage");
    let path = dir.join("image.img");
    write_fixture(&path, 0, IMAGE_LEN);
    let at = 4000;
    let len = (1 << 20) + 3;
    fill_image_region(&path, at, len, 0xFF);

    let expected = dir.join("expected.img");
    write_fixture(&expected, 0, IMAGE_LEN);
    let mut expected_file = std::fs::OpenOptions::new()
        .write(true)
        .open(&expected)
        .unwrap();
    expected_file.seek(SeekFrom::Start(at)).unwrap();
    assert_eq!(
        io::copy(&mut io::repeat(0xFF).take(len), &mut expected_file).unwrap(),
        len
    );
    assert_images_equal(&path, &expected, "filled");

    let cut = image_len(&path) / 2;
    truncate_image(&path, cut);
    expected_file.set_len(cut).unwrap();
    assert_images_equal(&path, &expected, "cut");
}

#[test]
#[should_panic(expected = "run past")]
fn a_fill_past_the_end_is_refused() {
    let dir = ScratchDir::new("bounded-overrun");
    let path = dir.join("image.img");
    std::fs::write(&path, [0u8; 16]).unwrap();
    fill_image_region(&path, 8, 9, 0xFF);
}

/// A tool's captured stream of `len` bytes, each its offset's low byte, with
/// a marker at each end.
fn captured(dir: &ScratchDir, len: u64) -> std::path::PathBuf {
    let path = dir.join("stream");
    let mut file = std::fs::File::create(&path).expect("create the capture");
    let mut at = 0;
    while at < len {
        let n = (len - at).min(4096) as usize;
        let chunk: Vec<u8> = (0..n).map(|i| (at + i as u64) as u8).collect();
        file.write_all(&chunk).expect("write the capture");
        at += n as u64;
    }
    path
}

#[test]
fn a_short_stream_is_handed_over_whole_and_its_file_removed() {
    let dir = ScratchDir::new("capture-short");
    let path = captured(&dir, 2 * STDERR_END);
    let got = read_tool_stderr(&path);
    assert_eq!(got.len() as u64, 2 * STDERR_END);
    assert!(!path.exists());
    let path = captured(&dir, 10_000);
    assert_eq!(read_tool_stdout(&path).len(), 10_000);
    assert!(!path.exists());
}

#[test]
fn a_long_stderr_is_cut_to_its_ends_and_kept_on_disk() {
    let dir = ScratchDir::new("capture-stderr");
    let len = 40 * STDERR_END + 7;
    let path = captured(&dir, len);
    let got = read_tool_stderr(&path);
    let end = STDERR_END as usize;
    assert!(got.len() < 2 * end + 512, "{} bytes held", got.len());
    assert!(got[..end].iter().enumerate().all(|(i, &b)| b == i as u8));
    let tail = &got[got.len() - end..];
    assert!(tail
        .iter()
        .enumerate()
        .all(|(i, &b)| b == (len - STDERR_END + i as u64) as u8));
    let middle = String::from_utf8_lossy(&got[end..got.len() - end]);
    assert!(
        middle.contains(&format!("{} bytes left out", len - 2 * STDERR_END)),
        "{middle}"
    );
    assert!(path.exists());
}

#[test]
fn a_stdout_past_the_limit_is_refused_and_kept_on_disk() {
    let dir = ScratchDir::new("capture-stdout");
    let path = captured(&dir, STDOUT_LIMIT + 1);
    let refused = std::panic::catch_unwind(|| read_tool_stdout(&path));
    assert!(refused.is_err(), "a stdout past the limit was handed over");
    assert!(path.exists());
}

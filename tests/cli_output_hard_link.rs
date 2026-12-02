//! A hard link to the image is the image, on every platform: `read -o` to one is
//! refused before anything is created, as the image under another name is. This
//! module uses no Unix-only call, so the Windows tier runs it: there a path can only
//! be compared by the file it names, not by canonical spelling, and a hard link has
//! a different canonical path from the file it links.

use crate::cli_support::*;
use crate::common::{dir, DiskImage};
use fs_erofs::mkfs;
use fs_erofs_test_support::{assert_image_unchanged, snapshot_image};
use std::fs;

#[test]
fn a_hard_link_to_the_image_is_refused_as_a_destination() {
    let tree = dir(vec![(
        "f",
        mkfs::Node::File {
            mode: mkfs::DEFAULT_FILE_MODE,
            data: b"hello from the image".to_vec(),
            meta: mkfs::NodeMeta::default(),
            xattrs: vec![],
        },
    )]);
    let built = DiskImage::build(tree, 12);
    let scratch_dir = fs::canonicalize(scratch("out-hard-link")).unwrap();
    let image = scratch_dir.join("v.img");
    fs::copy(built.path(), &image).unwrap();
    let hard = scratch_dir.join("hard");
    fs::hard_link(&image, &hard).unwrap();
    let before = snapshot_image(&image);
    let out = tool("fs.erofs")
        .arg(&image)
        .args(["read", "/f", "-o"])
        .arg(&hard)
        .output()
        .expect("run fs.erofs");
    let said = stderr(&out);
    assert_eq!(out.status.code(), Some(1), "{said}");
    assert!(said.contains("identify the same file"), "{said}");
    assert!(!scratch_dir.join("hard.partial").exists(), "{said}");
    assert_image_unchanged(&image, &before, "the image");
    assert_image_unchanged(&hard, &before, "the link");
    let _ = fs::remove_dir_all(&scratch_dir);
}

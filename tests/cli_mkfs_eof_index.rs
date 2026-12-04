use std::sync::Arc;

use fs_core::FileDevice;
use fs_erofs::zmap::{
    Z_EROFS_LCLUSTER_TYPE_NONHEAD as NONHEAD, Z_EROFS_LCLUSTER_TYPE_PLAIN as PLAIN,
};
use fs_erofs::{Filesystem, ZMap};

use crate::cli_support::{ok, scratch, tool, write_tree};
use crate::lz4hc_writer::text;

fn check_last_entry(size: usize, seed: u64, expected: (u8, u16, u32)) {
    let dir = scratch(&format!("lz4-eof-{size}"));
    let source = dir.join("source");
    let image = dir.join("image.erofs");
    write_tree(&source, &[("payload", text(size, seed))]);
    ok(tool("mkfs.erofs")
        .args(["-q", "-z", "lz4"])
        .arg(&image)
        .arg(&source));

    let device = Arc::new(FileDevice::open(&image).unwrap());
    let fs = Filesystem::open(device.clone()).unwrap();
    let inode = fs.lookup_path("/payload").unwrap();
    let zmap = ZMap::open(&*device, fs.superblock(), &inode).unwrap();
    let last = zmap.n_lclusters() - 1;
    let extent = zmap.pcluster_extent(&*device, inode.size - 1).unwrap();
    assert!(extent.head_lcluster_idx < last);
    assert_eq!(extent.pcluster_block_count, 1);
    let entry = zmap.read_lcluster(&*device, last).unwrap();
    assert_eq!(
        (entry.cluster_type, entry.clusterofs, entry.u_raw),
        expected,
        "{size} bytes"
    );
}

// Host mkfs.erofs -b4096 -zlz4 -Elegacy-compress writes a PLAIN head at
// EOF when the last pcluster starts before the partial final block.
#[test]
fn lz4_ends_a_small_partial_block_with_a_head() {
    check_last_entry(5_000, 5_000, (PLAIN, 904, 0));
}

#[test]
fn lz4_ends_a_large_partial_block_with_a_head() {
    check_last_entry(1_713_440, 1, (PLAIN, 1_312, 0));
}

#[test]
fn lz4_keeps_the_nonhead_at_aligned_eof() {
    check_last_entry(8_192, 8_192, (NONHEAD, 0, 0x0001_0001));
}

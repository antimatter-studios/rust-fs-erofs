//! On-disk EOF index regression for the legacy LZ4HC writer.

use crate::common::{dir, file, DiskImage};
use crate::lz4hc_writer::{options, text};
use fs_erofs::mkfs::Node;
use fs_erofs::ZMap;

/// How an image ends each file's index: for every name, the last
/// lcluster's type, its offset in the block, and for a head its block;
/// having held that the file's last pcluster starts in an earlier block.
fn index_ends(img: &DiskImage, names: &[String]) -> Vec<(String, u8, u16, u32)> {
    use fs_erofs::zmap::Z_EROFS_LCLUSTER_TYPE_NONHEAD as NONHEAD;
    let dev = img.device();
    let dev = &*dev;
    let fs = img.open();
    names
        .iter()
        .map(|name| {
            let inode = fs.lookup_path(&format!("/{name}")).unwrap();
            let zmap = ZMap::open(dev, fs.superblock(), &inode).unwrap();
            let last = zmap.n_lclusters() - 1;
            let holds_the_end = zmap.pcluster_extent(dev, inode.size - 1).unwrap();
            assert!(
                holds_the_end.head_lcluster_idx < last,
                "{name}: its last pcluster starts in its last block, which ends the index itself"
            );
            let entry = zmap.read_lcluster(dev, last).unwrap();
            let block = if entry.cluster_type == NONHEAD {
                0
            } else {
                entry.u_raw
            };
            (name.clone(), entry.cluster_type, entry.clusterofs, block)
        })
        .collect()
}

/// A partial final block needs a PLAIN head at EOF if the final pcluster
/// began in an earlier block. Linux 5.10 otherwise asks the decoder for
/// bytes through the end of the block and the read can fail with EIO.
pub(crate) fn check_compressed_eof_index(build: impl FnOnce(Node<'static>) -> DiskImage) {
    use fs_erofs::zmap::{
        Z_EROFS_LCLUSTER_TYPE_NONHEAD as NONHEAD, Z_EROFS_LCLUSTER_TYPE_PLAIN as PLAIN,
    };
    let sizes = [5000usize, 8192, 12_000, 75_811, 100_000, 1_713_440];
    let names: Vec<String> = sizes.iter().map(|s| format!("s{s}")).collect();
    let tree = dir(names
        .iter()
        .zip(sizes)
        .map(|(name, size)| (name.as_str(), file(&text(size, size as u64))))
        .collect());

    let image = build(tree);
    for ((name, kind, clusterofs, block), size) in index_ends(&image, &names).into_iter().zip(sizes)
    {
        let expected = match (size % 4096) as u16 {
            0 => (NONHEAD, 0, 0),
            tail => (PLAIN, tail, 0),
        };
        assert_eq!((kind, clusterofs, block), expected, "{name}");
    }
}

#[test]
fn a_compressed_file_ending_inside_a_block_has_a_head_at_eof() {
    check_compressed_eof_index(|tree| DiskImage::build_with(tree, 12, options()));
}

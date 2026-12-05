## Building an image

| Library builder: a compressed file that ends inside a block ends its index with a head there, as `mkfs.erofs` does, so Linux 5.10 reads its last pcluster | Supported | Unreleased (#386) | #309 | `lz4hc_eof_oracle.rs` (`a_file_ending_inside_a_compressed_block_ends_its_index_as_mkfs_erofs_does`) |
| Library builder: a file's LZ4 pclusters taken from another image as they are (`Transplant::of`, `Node::transplanted_file`) | Experimental; a file stored uncompressed is taken as its blocks and stays uncompressed; a file with another codec, ztailpacking, fragments, a deduplicated extent or interlaced blocks is declined, to be read and written instead | Unreleased (#386) | #310 | `transplant.rs`, `transplant_oracle.rs`, `transplant_kernel.rs` |

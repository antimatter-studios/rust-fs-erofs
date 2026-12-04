## Building an image

| Library builder: a compressed file that ends inside a block ends its index with a head there, as `mkfs.erofs` does, so Linux 5.10 reads its last pcluster when pclusters are one block | Supported | Unreleased (#309) | | `writer_eof_index.rs` (`a_compressed_file_ending_inside_a_block_has_a_head_at_eof`), `oracle_writer.rs` |

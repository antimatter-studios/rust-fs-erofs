### Added

- Reuse an unchanged file's stored blocks or LZ4 pclusters when building
  an image from another image with the same block size. The builder
  validates the LZ4 data and writes it without recompressing. Flat files
  stay uncompressed.

### Fixed

- A streamed LZ4 file that ends inside a block can end its index with a
  PLAIN head at EOF, as `mkfs.erofs` does, so Linux 5.10 reads its last
  pcluster. A big pcluster retains the entry that records its block count.

### Added

- Reuse an unchanged file's stored blocks or LZ4 pclusters when building
  an image from another image with the same block size. The builder
  validates the LZ4 data and writes it without recompressing. Flat files
  stay uncompressed.

### Fixed

- A streamed LZ4 file that ends inside a block now reads on Linux 5.10.

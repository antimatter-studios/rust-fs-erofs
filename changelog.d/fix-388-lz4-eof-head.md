### Fixed

- Images built with `-z lz4` now mark the exact end of a compressed file
  that stops inside a block, as `mkfs.erofs` does. Linux 5.10 needs that
  marker to know how much data to decompress when the final compressed
  cluster starts in an earlier block. Linux 5.10 supports one-block
  compressed clusters. Images with larger compressed clusters require
  Linux 5.13 or later.

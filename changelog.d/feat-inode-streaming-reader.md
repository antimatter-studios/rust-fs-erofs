### Added

- **A long-lived streaming reader for inodes.** `Filesystem::reader` returns a `FileReader` that keeps a compressed inode's index open and reuses one block buffer across chunks, instead of reopening the index and allocating a block buffer per block (#446).

### Added

- **An image in memory opens without being copied.**
  `BorrowedFilesystem::open_slice(&[u8])` reads an EROFS image where it is,
  such as a memory-mapped file, instead of copying it into an owned device
  first; for a multi-GB image that copy doubled peak memory. The borrow is a
  lifetime on `BorrowedFilesystem<'a>`, so no `unsafe` transmute is needed.
  `BorrowedFilesystem::open_borrowed` does the same for any borrowed
  `BlockRead`, and `SliceDevice<'a>` is the `BlockRead` over a slice.
  `Filesystem` is now `BorrowedFilesystem<'static>`, and `Filesystem::open`
  is unchanged.

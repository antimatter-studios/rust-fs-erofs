### Security

- **`mkfs.erofs` refuses a symlink at its output path.** An existing output
  symlink is refused before writing, and an existing regular output is replaced
  by rename, so a pre-created link cannot redirect the image onto its target.
- **The C ABI refuses directory entry names longer than 255 bytes.**
  `fs_erofs_dir_open` fails with `ERANGE` instead of truncating a name that
  cannot fit `fs_erofs_dirent_t`, preventing wrong names and collisions across
  the boundary.

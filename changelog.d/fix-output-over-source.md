### Fixed

- **`fs.erofs read -o`, `xattr -o` and `export` no longer write over the image they read.** A destination that is the image, under its own name, through a symlink or hard link, or by another spelling of its path, is refused with exit 1 before anything is created. `-o` creates `FILE.partial` exclusively and stops when that name is taken, so a file, symlink or hard link already there is no longer emptied.

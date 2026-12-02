### Fixed

- **`fs.erofs read -o`, `xattr -o` and `export` also refuse a destination that is a hard link to the image on Windows, and a named pipe, socket or device node anywhere.** On Windows a destination was compared with the image by its spelling, which a hard link does not share; it is now compared by the file. A FIFO, socket or device node as the destination was replaced by the rename that publishes the output; it is now refused before anything is created, with exit 1 ("not a regular file").

## Building an image

| `mkfs.erofs` refuses a symlink at OUTPUT | Supported: an existing output symlink is refused; an existing regular output is replaced by rename | Unreleased (#485) | | `cli.rs` |

## Interfaces

| C ABI directory entry names longer than 255 bytes | Refused: `fs_erofs_dir_open` fails with `ERANGE` instead of truncating the name | Unreleased (#485) | | `capi_dir.rs` |

### Changed

- **LZ4HC comes from `rust-lz4-flex`,** the new name of `am-lz4-flex`, the
  published fork of `lz4_flex` (#305). The version is still 0.14.0 and its code
  is identical, so every image built is too. No `am-*` crate is left in this
  crate's dependency tree.

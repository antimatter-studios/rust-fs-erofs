### Changed

- **Dependencies resolve to their latest compatible releases.** `lz4_flex`
  reaches 0.14, `ruzstd` 0.9, `lru` 0.19, `saphyr` 0.4 and `sha2` 0.11. 0.14
  publishes the `Vec`-returning block encoder only under its `alloc` feature,
  so the crate enables it beside the two safe codecs it already asked for.

### Added

- **The superblock decoder exposes every field in its 128-byte base.** `Superblock` now carries `xattr_filter_reserved`, `ishare_xattr_prefix_id`, `reserved_after_ishare`, `build_time_add`, `rootnid_8b` and `reserved2` after `packed_nid`, decoded from the on-disk layout.

- **Superblock checksum verification no longer copies the span.** `Superblock::verify_checksum` streams the CRC32C over the range and feeds the checksum field as four zero bytes, allocating no temporary buffer while preserving its behaviour.

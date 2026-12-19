### Breaking

- **`Superblock` gains the fields after `packed_nid`.** The decoder now
  carries `xattr_filter_reserved`, `ishare_xattr_prefix_id`,
  `reserved_after_ishare`, `build_time_add`, `rootnid_8b` and `reserved2`,
  decoded from the 128-byte on-disk layout. A `Superblock` literal built
  from the public fields needs the new ones too, so the version moves to
  0.9.0.

### Added

- **Superblock checksum verification no longer copies the span.** `Superblock::verify_checksum` streams the CRC32C over the range and feeds the checksum field as four zero bytes, allocating no temporary buffer while preserving its behaviour.

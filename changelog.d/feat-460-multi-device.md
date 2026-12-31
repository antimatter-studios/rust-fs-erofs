### Added
- `ErofsVolume::open_with_devices` joins the superblock's device table into one `JoinedSource` and reports it through `PrimitiveAPI::devices`, so layer walks and plans rebuild files whose extents span devices.
- `ErofsSalvage` maps extents on extra devices onto the joined source and no longer ends `Broken` at the first cross-device run.

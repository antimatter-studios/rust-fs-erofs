### Fixed

- `fs.erofs IMAGE import --verify SOURCE PATH` is refused as read-only (exit 3) before the image or source is opened, as plain `import` is; before, `--verify` was a usage error (#439).

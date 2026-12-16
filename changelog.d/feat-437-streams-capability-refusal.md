### Fixed

- `fs.erofs TARGET streams PATH` is refused as a capability EROFS lacks (exit 3, one JSON error, no stdout, image unchanged) instead of failing as an unknown subcommand (exit 2) (#437).

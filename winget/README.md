# winget manifests

**These are not submitted anywhere.** The command-line tools are installed
on Windows from the
[Scoop bucket](https://github.com/antimatter-studios/scoop-bucket); winget is
only for the Windows drivers (#281). The manifests of earlier releases are
kept as a record.

They describe the Windows tools in the form
[winget-pkgs](https://github.com/microsoft/winget-pkgs) takes (#185), one
directory per release tag. `v<X.Y.Z>/` is the layout winget-pkgs expects
under `manifests/a/AntimatterStudios/rust-fs-erofs/<X.Y.Z>/`:

- `AntimatterStudios.rust-fs-erofs.yaml`: the version manifest.
- `AntimatterStudios.rust-fs-erofs.locale.en-US.yaml`: description,
  license and tags.
- `AntimatterStudios.rust-fs-erofs.installer.yaml`: the two release zips,
  `windows-x86_64` as `x64` and `windows-arm64` as `arm64`, each with its
  SHA-256.

## What a user gets

The installer is the release zip itself, `InstallerType: zip` with
`NestedInstallerType: portable`. winget unpacks it and puts one command
alias on PATH per name in the zip's `bin\`: `rust-fs-erofs`, plus every
dotted name `[package.metadata.package-cli]` in `Cargo.toml` declares.
Each dotted `.exe` is a byte-identical copy of `rust-fs-erofs.exe`, and
the tool dispatches on the name it was invoked by, `.exe` stripped.

`tests/winget_manifests.rs` holds every directory here to that: the
aliases are exactly those names, the URLs are this repository's release
assets for the directory's version, the hashes are SHA-256 hex, the
license is `Cargo.toml`'s, and the three files agree on the identifier,
version and manifest version.

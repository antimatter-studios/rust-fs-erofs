# winget manifests

The manifests that submit the Windows tools to
[winget-pkgs](https://github.com/microsoft/winget-pkgs) (#185), one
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

## A new version

1. Tag the release. `release.yml` attaches
   `rust-fs-erofs-<X.Y.Z>-windows-{x86_64,arm64}.zip` and attests them.
2. With `gh` and Python 3 installed, write the directory from the published release:
   `scripts/winget-manifests.sh <X.Y.Z>`. It uses the preceding version's
   manifests, sets `PackageVersion`, `ReleaseDate` and the URLs, and takes
   each `InstallerSha256` from the release asset digests. If the target
   directory exists, the command compares the generated manifests with it
   and reports any difference. Run `cargo test --test integration winget`
   and commit the generated directory for a new release.

Later versions are submitted by the `winget` job in `release.yml`, with
`wingetcreate update`, from the fork the organisation's `WINGET_TOKEN`
secret can push to. That command fails until winget-pkgs holds the package
at all (#281), so the first version is submitted by hand.

## The first submission (#281)

The first version to register is 0.7.0. From the repository root, run
`scripts/winget-manifests.sh 0.7.0` to confirm that the published release
metadata reproduces the three committed manifests byte for byte.

The owner validates the manifests on Windows from a checkout of `main`.
After validation succeeds, submit them using the organisation's fork.

```powershell
winget validate --manifest .\winget\v0.7.0\
wingetcreate submit --token <a GitHub token for the org's winget-pkgs fork> .\winget\v0.7.0\
```

`wingetcreate submit` opens the pull request in microsoft/winget-pkgs from
that fork, as was done for AntimatterStudios.ext4-win-driver
(microsoft/winget-pkgs#371874). When it merges, link the submission in
[#281](https://github.com/antimatter-studios/rust-fs-erofs/issues/281).
The next tagged release's `winget` job should submit the update for both
x86_64 and ARM64. Link that successful job in the issue as well.

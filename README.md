# rust-fs-erofs

A pure-Rust, clean-room implementation of the **EROFS** (Enhanced Read-Only File System) on-disk format. Reads and writes images that the Linux kernel's EROFS driver and `erofs-utils` toolchain accept.

The repository ships one library crate (published on crates.io as `rust-fs-erofs`, library name `fs_erofs`) plus its command-line tools: one multi-call binary, `rust-fs-erofs`, also installed as `mkfs.erofs` and `fs.erofs`.

- **Reader**: every EROFS feature emitted by `mkfs.erofs` 1.9 + AOSP build systems
- **Writer (`mkfs.erofs`)**: produces images `fsck.erofs` accepts as valid, streamed into a `Write + Seek` sink with memory bounded by the tree's metadata, LZ4HC-compressed to within 0.6% of `mkfs.erofs -zlz4hc,12 -C 32768`
- **Cross-platform**: builds + runs on Linux, macOS, Windows
- **License**: MIT, fully permissive deps tree (no GPL/LGPL anywhere)

## Status

Reads every layout, index and codec erofs-utils writes (LZ4, LZMA, DEFLATE,
ZSTD), with big, fragmented, interlaced and inline pclusters, deduplicated
images, multi-device images, extended attributes and ACLs; 48-bit addressing,
the metabox and any other unknown incompatible bit are refused by name. The
library builds LZ4, LZ4HC (into big pclusters), LZMA and DEFLATE images the
kernel mounts, streaming file content from readers into any `Write + Seek`
sink, with hard links, shared xattrs and inline tails; the `mkfs.erofs` tool
builds uncompressed ones. Each is checked against
`mkfs.erofs`, `fsck.erofs`, `dump.erofs` and the kernel in the harness VM.
[Features](https://antimatter-studios.github.io/rust-fs-erofs/features.html) · [Read benchmarks](https://antimatter-studios.github.io/rust-fs-erofs/benchmarks.html)

## Use cases

- **Reading Android `system.img` / `vendor.img` on macOS, Windows, Linux** — the canonical use case. Feed an unwrapped (post-`simg2img`) image to `Filesystem::open` and read every file.
- **Custom read-only volumes for embedded / immutable-OS distributions** — `mkfs.erofs out.img source-tree/` produces a kernel-mountable image with strong compression.
- **Windows users browsing Linux/Android disk images** — when paired with a Windows mount layer (e.g. WinFsp), expose EROFS images as drive letters.
- **Differential filesystem fixtures** — deterministic image generation (reproducible builds, content-addressable storage, OCI/container layers).

## Installation

### From crates.io (when published)

```toml
[dependencies]
rust-fs-erofs = "0.4"
```

### From source (workspace path-dep)

```toml
[dependencies]
fs-erofs = { path = "../rust-fs-erofs" }
rust-fs-core = "=0.4.3"   # the release this crate pins, from crates.io
```

### Building locally

```sh
git clone https://github.com/antimatter-studios/rust-fs-erofs
cd rust-fs-erofs
chore siblings          # ../rust-fs-core and ../fs-linux-test-harness, at their pinned refs
chore tools             # what the HOST needs: python3 and the VM
chore fixtures          # the mkfs.erofs-made images, built inside the VM
cargo build --release
chore test
```

`rust-fs-core` comes from crates.io at the exact release `Cargo.toml` pins; `../rust-fs-core` is checked out only for its scripts. To build against a local core while changing both, put a `[patch.crates-io]` with `rust-fs-core = { path = "../rust-fs-core" }` in `.cargo/config.toml`, which is gitignored, and remove it before committing.

The command-line tools are behind the `cli` feature, so the library a consumer links gains nothing from them: `chore cli:install` builds them and stages them under every name in `tmp/cli/bin` (it prints the `PATH` line to use), and `chore test:cli` tests them as installed.

## Library usage

[docs/three-layer-api.md](docs/three-layer-api.md) maps the API onto the three layers every rust-fs driver shares (VolumeAPI, PrimitiveAPI with the salvage verbs, FileAPI), and says what is still to come.

```rust
use std::sync::Arc;
use fs_core::{BlockRead, FileDevice};
use fs_erofs::Filesystem;

// Open an image file (or any BlockRead).
let dev = Arc::new(FileDevice::open("system.img")?) as Arc<dyn BlockRead>;
let fs = Filesystem::open(dev)?;

// Inspect the volume.
println!("block size: {}", fs.superblock().block_size());
println!("blocks:     {}", fs.superblock().blocks);
println!("root NID:   {}", fs.superblock().root_nid);

// Resolve a path and read its content.
let inode = fs.lookup_path("/etc/hostname")?;
let mut buf = vec![0u8; inode.size as usize];
fs.read_file(&inode, 0, &mut buf)?;
println!("hostname: {}", String::from_utf8_lossy(&buf));

// List a directory.
let dir = fs.lookup_path("/etc")?;
for entry in fs.read_dir(&dir)? {
    let name = String::from_utf8_lossy(&entry.name);
    println!("{:>3} {:>10} {}", entry.file_type, entry.nid, name);
}

// Follow a symlink.
let target = fs.read_symlink_target(&fs.lookup_path("/some/link")?)?;
let resolved = fs.resolve_path("/some/link", true)?;  // follow symlinks

// Read xattrs.
for (full_name, value) in fs.xattrs(&inode)? {
    println!("{} = {}", String::from_utf8_lossy(&full_name),
                       String::from_utf8_lossy(&value));
}

// LRU cache management (default capacity: 256 pclusters).
let (entries, capacity, hits, misses) = fs.pcluster_cache_stats();
fs.set_pcluster_cache_capacity(1024); // bigger cache for sequential workloads
fs.set_pcluster_cache_capacity(0);    // disable for memory-constrained hosts
```

### Multi-device images

```rust
use fs_erofs::Filesystem;

let primary = Arc::new(FileDevice::open("primary.img")?);
let extras = vec![
    Arc::new(FileDevice::open("blob1.img")?) as Arc<dyn BlockRead>,
    Arc::new(FileDevice::open("blob2.img")?) as Arc<dyn BlockRead>,
];
let fs = Filesystem::open_with_devices(primary, extras)?;

// Inspect the SB device table.
for slot in fs.read_device_table()? {
    let tag = std::str::from_utf8(&slot.tag).unwrap_or("(non-utf8)");
    println!("tag={tag:?} blocks={}", slot.blocks);
}
```

### Building an image

`build_image_to` writes an image into any `Write + Seek` sink. Each file's
content is a `Content`: its size, and a reader opened once, when the builder
reaches the file, and read straight into the image. The builder holds the
tree's metadata in memory -- inodes, xattrs, inline tails, compression
indexes, directory entries -- and never its file data, and the same tree and
options build the same bytes.

```rust
use std::collections::BTreeMap;
use fs_erofs::mkfs::{self, BuildOptions, Compression, Content, Node, NodeMeta, XattrSpec};
use fs_erofs::xattr::ns;

let meta = NodeMeta { uid: 0, gid: 2000, ..NodeMeta::default() };
let label = XattrSpec::new(ns::SECURITY, "selinux", b"u:object_r:system_file:s0\0".to_vec());

let mut bin = BTreeMap::new();
bin.insert("toybox".to_string(), Node::StreamedFile {
    mode: 0o100755,
    // Opened lazily, when the builder reaches this file.
    content: Content::new(size, || std::fs::File::open("out/toybox")),
    meta,
    xattrs: vec![label.clone()],
});
// Another name for the same inode; its nlink counts both.
bin.insert("sh".to_string(), Node::HardLink { target: "/bin/toybox".to_string() });
bin.insert("ls".to_string(), Node::Symlink {
    mode: 0o120777, target: "toybox".to_string(), meta, xattrs: vec![label.clone()],
});

let mut root = BTreeMap::new();
root.insert("bin".to_string(), Node::Dir { mode: 0o040755, entries: bin, meta, xattrs: vec![label.clone()] });
let tree = Node::Dir { mode: 0o040755, entries: root, meta, xattrs: vec![label] };

let options = BuildOptions {
    uuid: *uuid.as_bytes(),                         // -U
    build_time: 1_230_768_000,                      // -T: the build time ...
    mtime_is_build_time: true,                      // ... and every inode's mtime
    share_xattrs: true,                             // each repeated label written once
    compression: Some(Compression::LZ4HC_12_32K),   // -zlz4hc,12 -C 32768
    ..BuildOptions::default()
};
let mut sink = std::fs::File::create("system.img")?;
let bytes = mkfs::build_image_to(tree, 12, options, &mut sink)?;  // 12: 4 KiB blocks
```

`Node::File { data: Vec<u8>, .. }` is the same file with its bytes in
memory, and `build_image` / `build_image_with` are `build_image_to` writing
into a `Vec`.

A file that comes from another image, unchanged, need not be compressed
again. `Transplant::of` describes the LZ4 pclusters an open image stores it
in, and `Node::transplanted_file` writes them as they are, under an index of
the new image's own. The builder decodes each compressed pcluster to
validate it. It requires the same block size and an LZ4 configuration
that allows the full match distance. Flat files stay flat. When
`Transplant::of` returns `None` for layouts such as another codec,
ztailpacking, fragments or deduplicated extents, use ordinary file content.

```rust
use fs_erofs::mkfs::Transplant;

let source_path = "/bin/toybox";
let inode = source.lookup_path(source_path)?;
let node = match Transplant::of(&source, &inode)? {
    Some(data) => Node::transplanted_file(inode.mode, data.with_source_path(source_path), meta, xattrs),
    None => Node::StreamedFile { mode: inode.mode, content, meta, xattrs },
};
```

## Command-line tools

One binary, `rust-fs-erofs`, dispatching on the name it is started under, the way busybox does. Each tool is a symlink to it, and `rust-fs-erofs <verb> ...` reaches the same tool under the one name nothing else on `PATH` can shadow.

| name | what |
|---|---|
| `mkfs.erofs OUTPUT SOURCE [-b BYTES] [-z ALGORITHM]` | build an image of a directory, uncompressed or LZ4 / LZ4HC (the same argument order as erofs-utils) |
| `fs.erofs IMAGE ls\|stat\|read\|xattr\|get\|info [...]` | list a directory, inspect a path or its attributes, read raw bytes, or report the volume, without mounting it (every compressor the library reads) |
| `rust-fs-erofs doctor` | is every name on `PATH` this program? If not, what wins and how to fix it |

```sh
mkfs.erofs out.img source-tree/                 # 4 KiB blocks, no compression
mkfs.erofs -b 16384 out.img source-tree/        # another block size
mkfs.erofs -z lz4hc,12 out.img source-tree/     # compressed: lz4, lz4hc or lz4hc,LEVEL
mkfs.erofs out.img source-tree/ | jq .skipped   # what was left out, and why
fs.erofs out.img ls /etc                        # JSON entries; a symlink's carries its target
fs.erofs out.img ls -R --max-depth 8 --limit 1000 /etc # a bounded depth-first walk
fs.erofs out.img stat /etc/hostname             # one path's full metadata, without following symlinks
fs.erofs out.img read /etc/hostname > hostname  # raw bytes, or -o FILE
fs.erofs out.img xattr /bin/tool                # JSON names and value sizes
fs.erofs out.img xattr /bin/tool security.capability -o caps.bin # raw value
fs.erofs out.img get erofs.uuid --text
fs.erofs --offset 1048576 disk.img ls /         # a filesystem inside a larger image
rust-fs-erofs doctor --text
```

A result is JSON on stdout (`--text` for people); a failure is `{"error": "...", "code": N}` on stderr, `N` being the exit status: 1 failed, 2 the command line was wrong, 3 the tool cannot do that (`mkfs.erofs --label` is refused until the builder takes a volume name). `--version` prints `<tool> (rust-fs-erofs) <version>`.

`fs.erofs` accepts `write PATH [--at BYTES] [--atomic]`, `mkdir PATH [--parents]`
(`-p`), `rm PATH`, `rmdir PATH`, `mv SOURCE PATH`,
`ln [-s|--symbolic] TARGET PATH`, `truncate PATH BYTES`, `set KEY VALUE`
and `resize SIZE [--force]`. Every mutation answers "EROFS is read-only"
with status 3 and nothing on stdout, before opening the image or reading
stdin, even for a missing or invalid image. Build a new image with
`mkfs.erofs` instead. `--at` is a position inside a file; `--offset` remains
the filesystem's byte offset inside the image. Byte counts accept unsigned
64-bit integers; missing operands and invalid numbers are usage errors
(status 2). Every verb's help includes an example.

`stat` reports identity, type, permissions, owner, links, logical size, allocated bytes and mtime as signed seconds plus nanoseconds. A compact inode uses the image's build time; an extended inode supplies its own mtime. Access, change and birth times are null because EROFS does not record them independently. The `erofs` object reports the inode layout, data layout, actual xattr count and raw format flags in hex. A symlink adds `target`; a device adds `major` and `minor`.

`ls --recursive` (`-R`) walks depth first with names sorted as bytes in each directory. Entries retain the plain `ls` fields and add volume-absolute `path` and relative `depth` (direct children are depth 1); non-UTF-8 paths add `path_hex`. The starting directory is omitted; a starting file or symlink is listed at depth 0. Symlinks are never followed. A directory inode already visited is listed with `revisited: true` and not entered again.

Recursive defaults are `--max-depth 64 --limit 100000`; both options require `--recursive`. Zero allows no depth or entries, and exact fits succeed. If the next entry would exceed a bound, or an entry or directory cannot be read, the collected array stays on stdout and the error on stderr names the bound or path (exit 1). A missing starting path produces no report. `--text` uses full paths and marks repeated directories with `[revisited]`.

`xattr PATH` lists extended attributes as `[{"name": "user.comment", "size": 12}, ...]`, sorted by raw name bytes. Non-UTF-8 names add `name_hex`; `--text` shows size, a tab and name. `xattr PATH NAME` writes the value's raw bytes, even with `--text`, or writes through `FILE.partial` and renames on success with `-o FILE`. Empty values succeed; a missing path or attribute fails with exit 1 and nothing on stdout. Symlinks are inspected without following them. Inline, shared and prefix-dictionary attributes are supported; setting and removing attributes are unavailable.

erofs-utils installs a `mkfs.erofs` too. Only one can be first on `PATH`; `rust-fs-erofs doctor` says which, and how to change it.

Symlinks, FIFOs, sockets and device nodes are written as what they are, and the names of a hardlinked file as one inode. A name or symlink target that is not UTF-8, and a device number Linux has no room for, are left out: each is named in the report's `skipped` list and warned about on stderr. On Windows a special file is left out too, and each name of a hardlinked file is copied. Use the library API (`mkfs::build_image_with(...)`) for full control over the on-disk shape (other codecs, big pclusters, xattrs, ACLs, prefix dictionary, COMPR_CFGS blob).

The output is byte-deterministic given the same input tree and options — useful for reproducible builds.

## Read-write semantics

EROFS is **read-only by format design** — the on-disk format has no journal, no allocator, and no in-place rewrite path. This library exposes a read-only API: `Filesystem::open(...)` returns a handle whose every method reads. The `mkfs.erofs` tool creates *new* images from a source tree; it never mutates an existing one.

If your application needs writable-volume semantics (e.g. for a fuse / WinFsp adapter), the typical pattern is to overlay an in-memory or sidecar layer on top of this read engine and choose a persistence policy (discard / archive to a sidecar / re-mkfs the merged tree on flush). That layering is the consumer's responsibility — this crate provides only the read engine and the image builder.

## Testing

Every Linux thing happens inside the
[fs-linux-test-harness](https://github.com/antimatter-studios/fs-linux-test-harness)
VM: the `erofs-utils` oracles, the kernel mounts, and the fixtures. A
workstation installs none of it, and on a host that is not Linux the
suite itself runs in there too.

```sh
chore test              # everything, exactly as CI runs it
chore test:unit         # no tool, no fixture, no VM (debug: overflow checks on)
chore test:images       # the mkfs.erofs-made fixtures, read with no VM
chore test:oracle       # mkfs.erofs / fsck.erofs / dump.erofs, in the guest
chore test:kernel       # the real EROFS driver mounts our images, in the guest
chore test:vm           # the whole suite compiled and run inside the guest (not in CI)
chore test:scripts      # the shell guards
chore lint              # fmt, clippy with warnings denied, the CI gate

chore test -- --verbose # stream the whole run instead of a verdict per tier
```

Each tier prints one verdict line and writes everything else to
`tmp/logs/<tier>.log`. A tier that prints more than its measured budget
fails with status 65, and a tier that runs fewer tests than its measured
floor fails too — a suite that stopped early reports no failures at all,
so only a count can see it.

**Why the oracle tools are not installed on your machine.** `mkfs.erofs`
only compiles ZSTD in when libzstd was present at configure time, and
most packaged builds were not built that way; Debian 12 packages 1.5 and
Ubuntu 24.04 packages 1.7.1, neither of which knows the options the
writer tests use. `scripts/vm-setup.sh` builds 1.9.1 from source in the
guest, with every codec, and fails the provision if any of them is
missing. One version, one platform, the same answers everywhere.

**Nothing skips.** A missing tool, fixture or VM fails the test that
needed it and names the task that provides it.
`tests/test_contract.rs` refuses a test that spawns an oracle tool
itself, mounts a filesystem itself, or prints a skip notice.

```sh
# Coverage report
cargo install cargo-llvm-cov
rustup component add llvm-tools-preview
cargo llvm-cov --html --workspace
open target/llvm-cov/html/index.html
```

## Real-world fixture (Android)

```sh
./tests/fixtures/download-android-erofs.sh
chore test:android
```

The one image in the suite that neither this repository nor `mkfs.erofs`
made: the `system_dlkm` partition of Google's Android 16 emulator image,
as Google's build wrote it — LZ4-compressed, big pclusters, SELinux
labels on every inode. `tests/oracle_android.rs` reads all 108 inodes and
compares path, type, mode, owner, size, content hash and xattrs with what
the Linux kernel's EROFS driver and `fsck.erofs` read in the same bytes
(`tests/fixtures/android-system_dlkm.manifest`).

It is Google's to distribute, so the script downloads it (712 MB, of which
7 MB is kept), checks the zip against Google's published SHA-1 and the
partition against a pinned SHA-256, and refuses anything that is not
EROFS, naming what it found. `test:android` is its own tier: `chore test`
does not run it, the nightly `android.yml` workflow does. Inside the tier
a missing fixture **fails**, naming the script.

Every Android GSI Google publishes ships an ext4 `system.img`, so the GSI
this used to fetch could never have passed (#133).

## Performance notes

- **LRU cache**: defaults to at most 256 decompressed pclusters and at most 64 MiB of decoded bytes, whichever bound is reached first. Sequential reads of compressed multi-pcluster files see roughly 8× speedup from cache hits. Disable via `Filesystem::set_pcluster_cache_capacity(0)` for memory-constrained hosts.
- **Codec choice**: LZ4 is fastest to decompress; LZMA gives best compression ratios; DEFLATE and ZSTD are in between, and ZSTD is read-only here. The `mkfs.erofs` tool writes uncompressed images (ship a baseline image first, opt into compression via `mkfs::build_image_with`).
- **Inline tail-packing**: small files become FLAT_INLINE automatically when their tail fits in the metadata block — saves a full block of padding per file. Significant for many-small-files trees (Android `/etc`).

## Known limitations & gotchas

- **EROFS is read-only by format**. There is no in-place mutation API. Consumers needing writable semantics layer their own overlay on top.
- **`mkfs.erofs --blobdev` is broken in 1.9**. Multi-device READ is implemented + tested with synthetic byte-level images. If/when upstream fixes the writer, our oracle test will pick it up.
- **HEAD2 separate-algorithm**: handled on the read side; our writer always emits single-codec images. Real-world impact: zero, unless you specifically need to round-trip a `mkfs.erofs -z lz4hc,lzma`-built image through our writer.
- **Compacted-1B index format**: never existed in any published kernel. We have a compile-time guardrail asserting only `Legacy` and `Compact` variants exist in our `IndexFormat` enum so no future agent re-introduces a phantom branch.
- **Symlink target encoding**: stored as raw bytes; reader returns `Vec<u8>`. UTF-8 decoding is the caller's responsibility (most targets are UTF-8 in practice).
- **No FUSE driver**: we don't ship a Linux FUSE adapter — Linux already has the in-kernel EROFS driver. Use `mount -t erofs -o loop image.img /mnt`.

## Verifying a release

From the next release onward, every version published to crates.io is
also attached to the GitHub release for its tag, with a build-provenance
attestation signed by this repository's release workflow. It proves the
crate was built by `.github/workflows/release.yml` from a commit in this
repository, not uploaded from someone's machine. To check the crates.io
download of version `X.Y.Z`:

```sh
curl -sSfLo rust-fs-erofs-X.Y.Z.crate https://static.crates.io/crates/rust-fs-erofs/rust-fs-erofs-X.Y.Z.crate
gh attestation verify rust-fs-erofs-X.Y.Z.crate \
  --repo antimatter-studios/rust-fs-erofs \
  --signer-workflow antimatter-studios/rust-fs-erofs/.github/workflows/release.yml
```

The workflow refuses to attest a `.crate` whose sha256 differs from the
checksum crates.io records for that version, so the file on the release
page and the crates.io download are the same bytes.

The command-line tools ride the same release, at the same version:
`rust-fs-erofs-X.Y.Z-darwin-arm64.tar.gz` and `-linux-x86_64.tar.gz`, each an
install prefix (`bin/`, `share/man/`, the shell completions,
`share/rust-fs-erofs/CAVEATS`, `LICENSE`). They are packaged and attested
by rust-fs-core's shared `release-cli.yml` workflow, which this
repository's `release.yml` calls, so that is the workflow their
attestations name:

```sh
gh attestation verify rust-fs-erofs-X.Y.Z-darwin-arm64.tar.gz \
  --repo antimatter-studios/rust-fs-erofs \
  --signer-workflow antimatter-studios/rust-fs-core/.github/workflows/release-cli.yml
```

Tarballs from releases up to 0.3.0 were packaged here, and their
attestations name `antimatter-studios/rust-fs-erofs/.github/workflows/release.yml`.

## License

MIT. See [LICENSE](LICENSE).

A pre-distribution IP audit confirms: **all transitive dependencies are permissively licensed**; no GPL / LGPL / AGPL anywhere; format spec referenced via public EROFS documentation only ([erofs.docs.kernel.org](https://erofs.docs.kernel.org/)) — implementation is entirely independent of `linux/fs/erofs/*.c` (GPL-2) and `erofs-utils` source (BSD-2/GPL-2 dual; we avoid even the BSD election for cleanroom posture).

External tools (`mkfs.erofs`, `fsck.erofs`, `dump.erofs`, `mount`) are invoked at arm's length via subprocess from `#[ignore]`-gated integration tests only — never linked, never source-copied. Permitted under the standard interpretation of GPL "mere aggregation."

## Spec references

- [EROFS on-disk format documentation](https://erofs.docs.kernel.org/en/latest/design.html) (canonical public reference)
- "EROFS: A Compression-friendly Readonly File System for Resource-scarce Devices" — Gao et al., USENIX ATC 2019 (the original paper)
- `erofs_fs.h` — public format-definition header (struct layouts, constants)

## Contributing

Issues + PRs welcome. Before opening:
- Run `chore test` (the whole gate) and `chore lint` (zero warnings).
- For format-spec changes, cite the public docs above (NOT kernel `.c` files — clean-room posture).
- New features should land with both unit tests and an oracle test against `erofs-utils` where applicable.
- Maintain coverage ≥ 94% line.

### What CI runs on a stack of pull requests

Pull requests land as one stack (AGENTS.md). In a trial the owner approved
on 2026-11-20, only the **top** of the stack runs the full suite on its
pull request; every layer below it runs the fast checks (fmt, clippy, the
unit tier, the CLI, semver, the shell guards). The full suite is the
harness-VM fixtures and everything that reads them (oracle and kernel tiers,
aarch64), the LZ4HC benchmark, the Windows CLI legs and the guest smoke. The
suite in the guest (`chore test:vm`) is not run in CI, because every test in
it already runs there; its `guest smoke` job boots the guest and checks that
the guest tooling answers (the oracle tools, a writable share, a loop device
and a command's exit status), and a developer on a Mac runs the whole suite in
the guest themselves. `scripts/ci-heavy.sh` decides:

- the merge queue, a push to `main` and a manual run always run everything,
  so nothing reaches `main` less tested than before;
- a pull request with no open pull request based on its branch is the top,
  and runs everything on its own push;
- when a new top is based on another pull request's branch, it cancels that
  layer's queued or running pull-request CI and re-runs only its fast checks
  (`scripts/ci-cancel-below.sh`), so pull requests opened one at a time do
  not each keep a full run going. Merge-queue and push runs are never
  cancelled;
- a pull request labelled `full-ci` runs everything.

`ci-ok` passes a lower layer whose heavy jobs were skipped by design, or
cancelled by the new top, and fails on any job that ran and failed, and on
any other skip or cancellation.

To find the layer that broke a stack whose top is red: label the middle
layer `full-ci` and re-run its CI (`gh run rerun <run id>`, or push), then
halve towards the failure.

## Crate map

| Crate | License | Purpose |
|---|---|---|
| [`rust-fs-core`](https://crates.io/crates/rust-fs-core) | MIT | Block-device traits (`BlockRead`, `FileDevice`, slice adapters) |
| [`rust-fs-erofs`](https://crates.io/crates/rust-fs-erofs) (this) | MIT | EROFS read + write |

## Acknowledgements

EROFS originally developed by Huawei (~2018, upstreamed Linux 5.4). Format documentation maintained by the EROFS upstream project at kernel.org. This crate is independent of those projects — clean-room from public spec material — but their work is what made EROFS a viable target for an interoperable third-party reader/writer.

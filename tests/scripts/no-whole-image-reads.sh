#!/usr/bin/env bash
# A DISK IMAGE LIVES ON DISK. A test that holds a whole image in memory holds
# it once for every test running, and a comparison holds two copies (#302).
# tests/common/mod.rs builds every image straight into a file (`DiskImage`)
# and reads it through a `FileDevice`; tests/support/src/images.rs compares,
# snapshots and hashes in bounded memory, and `read_small_file` refuses
# anything over 1 MiB.
#
# The library's own tests build theirs with `TestImage` (src/test_device.rs),
# into a temporary file; `MemDev` there is for hand-made toys under 64 KiB.
#
# This fails, in the tests and in src/, on each shape that puts an image back
# in memory, beyond the files listed below with their reasons:
#
#   read      `fs::read` of a whole file
#   device    a type implementing a block-device trait: the shape of an
#             in-memory device over a `Vec` or a map
#   vec       `mkfs::build_image` / `build_image_with`, which return the
#             whole image as a `Vec`
#   sink      `build_image_to` into a `Cursor` over a `Vec`
#   kit       the salvage kit's `Vec` form, `Driver` / `salvage::run`, in place
#             of `SourceDriver` / `run_sources` over files
#   memdev    the name `MemDev`, the in-memory device this suite used to share
#             (tests only: src/test_device.rs keeps it for toys)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
fail() { echo "FAIL  $*" >&2; fails=$((fails + 1)); }

# `fs::read(`, not `fs::read_dir`, `read_link` or `read_to_string`.
read_pattern='(^|[^[:alnum:]_])fs::read[[:space:]]*\('
device_pattern='impl[^{;]*[^[:alnum:]_]Block(Read|Device|Write)[[:space:]]+for[[:space:]]'
# `build_image(` and `build_image_with(`, not `build_image_to(` or
# `build_image_file(`.
vec_pattern='(^|[^[:alnum:]_])build_image(_with)?[[:space:]]*\('
sink_pattern='Cursor::new\((Vec::new\(\)|Vec::with_capacity)'
kit_pattern='(^|[^[:alnum:]_])salvage::run[[:space:]]*\(|impl[[:space:]]+([[:alnum:]_]+::)*Driver[[:space:]]+for[[:space:]]'
memdev_pattern='(^|[^[:alnum:]_])MemDev([^[:alnum:]_]|$)'

# THE SCAN SEES WHAT IT IS FOR, so a pattern that matches nothing cannot pass.
sees() { printf '%s\n' "$2" | grep -qE "$1"; }
sees "$read_pattern" 'let bytes = std::fs::read(&image);' ||
    fail "the scan does not recognise a whole-file read"
sees "$read_pattern" 'for e in std::fs::read_dir(&dir) {' &&
    fail "the scan takes a directory listing for a whole-file read"
sees "$device_pattern" 'impl BlockRead for MemDev {' ||
    fail "the scan does not recognise an in-memory device"
sees "$device_pattern" 'impl fs_core::BlockDevice for Map {' ||
    fail "the scan does not recognise a device named by its path"
sees "$device_pattern" 'impl<T: AsRef<[u8]>> BlockRead for Bytes<T> {' ||
    fail "the scan does not recognise a generic device"
sees "$vec_pattern" 'let img = mkfs::build_image(tree, 12).unwrap();' ||
    fail "the scan does not recognise an image built into a Vec"
sees "$vec_pattern" 'mkfs::build_image_with(tree, 12, options)' ||
    fail "the scan does not recognise an image built with options into a Vec"
sees "$vec_pattern" 'mkfs::build_image_to(tree, 12, options, &mut file)' &&
    fail "the scan takes a build into a file for a build into a Vec"
sees "$vec_pattern" 'common::build_image_file(&path, tree, 12);' &&
    fail "the scan takes the file-building helper for a build into a Vec"
sees "$sink_pattern" 'let mut sink = std::io::Cursor::new(Vec::new());' ||
    fail "the scan does not recognise an in-memory sink"
sees "$sink_pattern" 'Ok(Cursor::new(bytes))' &&
    fail "the scan takes a file's content reader for an image sink"
sees "$sink_pattern" 'Ok(Cursor::new(vec![1u8; actual]))' &&
    fail "the scan takes a file's content for an image sink"
sees "$kit_pattern" '    salvage::run(&Erofs).assert_conforms();' ||
    fail "the scan does not recognise the Vec salvage kit's run"
sees "$kit_pattern" 'impl Driver for Erofs {' ||
    fail "the scan does not recognise a Vec salvage driver"
sees "$kit_pattern" 'impl SourceDriver for Erofs {' &&
    fail "the scan takes a source driver for a Vec one"
sees "$kit_pattern" '    salvage::run_sources(&Erofs::new()).assert_conforms();' &&
    fail "the scan takes run_sources for run"
sees "$memdev_pattern" 'use common::{dir, MemDev};' ||
    fail "the scan does not recognise MemDev"

# path, shape: how many are allowed there, and why.
allowed() {
    case "$1 $2" in
        # The guest's captured stdout and stderr: command output, not an image.
        "tests/support/src/oracle.rs read") echo 1 ;;
        # A device over the image's FILE that alters its first answer, to
        # show the superblock returned is the one verified. It holds no image.
        "tests/superblock_checksum.rs device") echo 1 ;;
        # The test that `build_image_with`, the public API returning an image
        # as a Vec, is `build_image_to`'s image: a 20 KiB tree, on purpose.
        "tests/streaming_writer.rs vec") echo 1 ;;
        # The definitions of `build_image` and `build_image_with`, the one
        # calling the other, a comment naming both, and the unit test that
        # the two `Vec` APIs build the same 8 KiB image.
        "src/mkfs.rs vec") echo 6 ;;
        # `build_image_with` writing into a `Cursor`: the API itself.
        "src/mkfs.rs sink") echo 1 ;;
        # Three toys of 8 to 64 KiB, each damaged one structure at a time.
        "src/primitives.rs vec") echo 3 ;;
        # The primitives' window over a source: library code, not a test.
        "src/primitives.rs device") echo 1 ;;
        # `MemDev` itself, for toys.
        "src/test_device.rs device") echo 1 ;;
        # A read counter over a toy's device; it holds nothing of its own.
        "src/zmap.rs device") echo 1 ;;
        # The command-line mkfs reads each SOURCE file it packs, and builds
        # the image in memory: library behaviour, not a test's (#355).
        "src/cli/erofs/mkfs.rs read") echo 1 ;;
        "src/cli/erofs/mkfs.rs vec") echo 1 ;;
        *) echo 0 ;;
    esac
}

scanned=0
while IFS= read -r source; do
    scanned=$((scanned + 1))
    rel="${source#"$REPO/"}"
    shapes="read device vec sink kit memdev"
    case "$rel" in src/*) shapes="read device vec sink" ;; esac
    for shape in $shapes; do
        pattern_name="${shape}_pattern"
        pattern="${!pattern_name}"
        count="$(grep -cE "$pattern" "$source" || true)"
        want="$(allowed "$rel" "$shape")"
        [ "$count" -eq "$want" ] || {
            fail "$rel has $count of shape '$shape', $want allowed: keep the image on disk (tests/common/mod.rs DiskImage)"
            grep -nE "$pattern" "$source" >&2 || true
        }
    done
done < <(find "$REPO/tests" "$REPO/src" -name '*.rs' -type f | sort)
[ "$scanned" -gt 20 ] || fail "only $scanned sources scanned"

# mkfs must stream both its source files and its finished image.
cli="src/cli/erofs/mkfs.rs"
if grep -nE "$pattern|(^|[^[:alnum:]_])build_image(_with)?[[:space:]]*\(" "$REPO/$cli"; then
    fail "$cli must use streamed source files and build_image_to"
fi

[ "$fails" -eq 0 ] || exit 1
echo "PASS  no test holds a disk image in memory ($scanned sources)"

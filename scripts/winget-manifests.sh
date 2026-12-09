#!/usr/bin/env bash
# Write winget/v<X.Y.Z>/ for a published release, from the newest existing
# manifest directory: version, release date, asset URLs and the SHA-256 of
# each Windows zip, taken from the release's own asset digests.
#
#   scripts/winget-manifests.sh 0.7.0
#
# Refuses when the release or either zip is missing, so no placeholder hash
# is ever written. tests/winget_manifests.rs checks the result.
set -euo pipefail
version="${1:?usage: scripts/winget-manifests.sh X.Y.Z}"
version="${version#v}"
repo=antimatter-studios/rust-fs-erofs
id=AntimatterStudios.rust-fs-erofs
cd "$(dirname "$0")/.."

out="winget/v$version"
[ -e "$out" ] && { echo "$out already exists" >&2; exit 1; }
src="$(ls -d winget/v*/ | sed 's#/$##' | sort -V | tail -1)"
old="${src#winget/v}"

json="$(gh release view "v$version" -R "$repo" --json publishedAt,assets)" ||
  { echo "release v$version is not published yet" >&2; exit 1; }
date="$(jq -r '.publishedAt[0:10]' <<<"$json")"
sha() {
  local d
  d="$(jq -r --arg n "rust-fs-erofs-$version-windows-$1.zip" \
    '.assets[]|select(.name==$n)|.digest // empty' <<<"$json")"
  [[ "$d" == sha256:* ]] || { echo "v$version has no digest for the windows-$1 zip" >&2; exit 1; }
  tr a-f A-F <<<"${d#sha256:}"
}
x64="$(sha x86_64)"; arm="$(sha arm64)"

mkdir -p "$out"
for f in "$src"/*.yaml; do
  sed -e "s/$old/$version/g" -e "s/^ReleaseDate: .*/ReleaseDate: $date/" "$f" > "$out/$(basename "$f")"
done
inst="$out/$id.installer.yaml"
awk -v x="$x64" -v a="$arm" '
  /Architecture: x64/ {h=x} /Architecture: arm64/ {h=a}
  /InstallerSha256:/ {sub(/InstallerSha256: .*/, "InstallerSha256: " h)} {print}' "$inst" > "$inst.tmp"
mv "$inst.tmp" "$inst"
echo "wrote $out from $src"

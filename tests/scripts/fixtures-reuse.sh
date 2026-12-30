#!/usr/bin/env bash
#
# fixtures-reuse.sh -- built fixtures are used again only for the same recipe and only
# when every one is whole, and both workflows do it the same way.
#
#   bash tests/scripts/fixtures-reuse.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
passed=0 fails=0
ok()   { passed=$(( passed + 1 )); }
fail() { echo "FAIL  $*" >&2; fails=$(( fails + 1 )); }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/fixtures-reuse.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
RECIPE="scripts/fixtures-pack.sh scripts/vm-setup.sh test-disks/build-fixtures.sh
    test-disks/guest-build-images.sh test-disks/sparse-copy.sh fs-linux-test-harness.toml"
fresh() { # a checkout holding the recipe, and nothing built
    rm -rf "$tmp/co"; mkdir -p "$tmp/co/scripts" "$tmp/co/test-disks" "$tmp/co/src"
    for f in scripts/fixtures-key.sh chores.yml .gitignore $RECIPE; do cp "$REPO/$f" "$tmp/co/$f" || exit 1; done
    git -C "$tmp/co" init -q
}

# --- the key ----------------------------------------------------------------
fresh
key() { bash "$tmp/co/scripts/fixtures-key.sh" 2>/dev/null; }
export FIXTURES_DAY=2026-12-02
first="$(key)"
[[ "$first" =~ ^fixtures-v1-[a-z0-9_]+-2026-W49-[0-9a-f]{64}$ ]] && ok || fail "not a key: $first"
touch "$tmp/co/scripts/vm-setup.sh"; echo '// unrelated' > "$tmp/co/src/lib.rs"; echo '# a comment' >> "$tmp/co/chores.yml"
[ "$(key)" = "$first" ] && ok || fail "the key follows more than the recipe"
[ "$(FIXTURES_DAY=2026-12-06 key)" = "$first" ] && ok || fail "the key follows the day"
[ "$(FIXTURES_DAY=2026-12-07 key)" != "$first" ] && ok || fail "the next week has the same key"
case "$(FIXTURES_DAY=2027-01-01 key)" in *-2026-W53-*) ok ;; *) fail "the year's end does not count by ISO week" ;; esac
FIXTURES_DAY=nonsense key >/dev/null && fail "a day that is none is not an error" || ok
for f in $RECIPE; do
    echo '# changed' >> "$tmp/co/$f"
    [ "$(key)" != "$first" ] && ok || fail "$f does not change the key"
    cp "$REPO/$f" "$tmp/co/$f"
    mv "$tmp/co/$f" "$tmp/gone"
    key >/dev/null && fail "no $f is not an error" || ok
    mv "$tmp/gone" "$tmp/co/$f"
done
sed -i.bak 's/^\( *LINUX_HARNESS_REF:\).*/\1 v9.9.9/' "$tmp/co/chores.yml"
[ "$(key)" != "$first" ] && ok || fail "the harness version does not change the key"
sed -i.bak '/LINUX_HARNESS_REF:/d' "$tmp/co/chores.yml"
key >/dev/null && fail "no harness version is not an error" || ok

# --- packing and unpacking ----------------------------------------------------
NAMES="$(sed -n 's/^IMAGES="\(.*\)"$/\1/p' "$REPO/test-disks/build-fixtures.sh")"
pack() { bash "$tmp/co/scripts/fixtures-pack.sh" "$1" >/dev/null 2>&1; }
fresh
echo committed > "$tmp/co/test-disks/erofs-zstd-4k.img"
pack pack && fail "nothing built was packed" || ok
for n in $NAMES; do echo "image $n" > "$tmp/co/test-disks/erofs-$n.img"; done
pack pack && ok || fail "the built images were not packed"
mkdir "$tmp/kept"; cp "$tmp/co/fixtures.tar.gz" "$tmp/co/fixtures.sha256" "$tmp/kept/"
[ "$(wc -l < "$tmp/kept/fixtures.sha256")" -eq "$(echo $NAMES | wc -w)" ] && ok || fail "not one sum for each image"
grep -q zstd-4k "$tmp/kept/fixtures.sha256" && fail "a committed image was packed" || ok
again() { fresh; cp "$tmp/kept/fixtures.tar.gz" "$tmp/kept/fixtures.sha256" "$tmp/co/"; }
again; pack unpack && ok || fail "whole fixtures were refused"
[ "$(cat "$tmp/co/test-disks/erofs-lzma.img")" = "image lzma" ] && ok || fail "an image is not what it was"
again; echo half > "$tmp/co/fixtures.tar.gz"; pack unpack && fail "a broken archive was accepted" || ok
again; : > "$tmp/co/fixtures.sha256"; pack unpack && fail "no sums were accepted" || ok
again; rm "$tmp/co/fixtures.sha256"; pack unpack && fail "missing sums were accepted" || ok
again; sed -i.bak '1s/^./0/;1s/^0\(.\)/f\1/' "$tmp/co/fixtures.sha256"; pack unpack && fail "a wrong sum was accepted" || ok
again; sed -i.bak '/lzma/d' "$tmp/co/fixtures.sha256"; pack unpack && fail "an image without a sum was accepted" || ok
again; echo other > "$tmp/co/test-disks/erofs-extra.img"; pack unpack && fail "an image from elsewhere was accepted" || ok
fresh; cp "$tmp/kept/fixtures.sha256" "$tmp/co/"; mkdir "$tmp/co/x"
tar -xzf "$tmp/kept/fixtures.tar.gz" -C "$tmp/co/x"; rm "$tmp/co/x/erofs-lzma.img"
(cd "$tmp/co/x" && tar -czf ../fixtures.tar.gz -- *.img); rm -rf "$tmp/co/x"
pack unpack && fail "a missing image was accepted" || ok

# --- the workflows ------------------------------------------------------------
python3 - "$REPO" <<'PY' && ok || fail "the workflows do not reuse the fixtures safely"
import sys, yaml
root = sys.argv[1]
def steps(path):
    return yaml.safe_load(open(f"{root}/.github/workflows/{path}"))["jobs"]["fixtures"]["steps"]
ci, main = steps("ci.yml"), steps("fixtures-main.yml")
# ci.yml adds one step, the upload, just before the report that is every job's last.
assert ci[-1]["name"] == main[-1]["name"] == "Memory the job held", "the report is not last"
expected_upload = "antimatter-studios/rust-fs-core/.github/actions/upload-artifact@"
assert ci[:-2] + ci[-1:] == main and ci[-2]["uses"].startswith(expected_upload), "the two fixtures jobs differ or do not upload through rust-fs-core's action"
by = {s.get("name"): s for s in ci}
key = "${{ steps.key.outputs.key }}"
assert by["Fixtures built before"]["with"]["key"] == key
assert "restore-keys" not in by["Fixtures built before"]["with"], "only the exact key may be used again"
assert by["Keep them for the other attempts and branches"]["with"]["key"] == key
build = [s for s in ci if s.get("name") in ("Install chore", "chore siblings", "chore fixtures", "Pack the fixtures")]
guard = "steps.whole.outputs.good != 'true'"
assert len(build) == 4 and all(s["if"].startswith(guard) for s in build)
assert all(s["if"] == guard for s in build if s.get("name") != "Install chore"), "only the install takes the action's Windows guard"
assert "fixtures-pack.sh unpack" in by["They are whole"]["run"]
doc = yaml.safe_load(open(f"{root}/.github/workflows/fixtures-main.yml"))
on = doc.get("on", doc.get(True))
assert on["push"]["branches"] == ["main"] and "pull_request" not in on and "merge_group" not in on
assert len(on["schedule"]) == 1 and on["schedule"][0]["cron"].split()[4] == "1", "once a week, on Monday"
jobs = doc["jobs"]
whole_ci = yaml.safe_load(open(f"{root}/.github/workflows/ci.yml"))
assert jobs["fixtures"]["timeout-minutes"] == whole_ci["jobs"]["fixtures"]["timeout-minutes"]
assert jobs["fixtures"]["if"] == "github.ref == 'refs/heads/main'"
for name, value in doc["env"].items():
    assert whole_ci["env"].get(name) == value, name
assert "FLTH_SHARED_MEMORY" in doc["env"]
# fixtures-main.yml's own runner-picker job is named gate: it is a different
# workflow from release.yml, and this rename is that one job only.
assert jobs["gate"]["steps"][0]["run"] == whole_ci["jobs"]["fixtures-gate"]["steps"][0]["run"]
assert "gh cache delete " + key in by["They are whole"]["run"]
for part in ("test-disks/build-fixtures.sh", "test-disks/guest-build-images.sh", "test-disks/sparse-copy.sh",
             "scripts/vm-setup.sh", "scripts/fixtures-key.sh", "scripts/fixtures-pack.sh",
             "fs-linux-test-harness.toml", "chores.yml"):
    assert part in on["push"]["paths"], part
PY

# --- the container engine -------------------------------------------------------
# Every job that builds the oracle image asks first whether the engine answers
# (#461), under the same condition as the build, and right before it.
python3 "$REPO/tests/scripts/wait-for-engine.py" && ok || fail "the wait for the container engine is wrong"
python3 - "$REPO" <<'PY' && ok || fail "a job builds the oracle image without waiting for the container engine"
import glob, re, sys, yaml
root = sys.argv[1]
tasks = yaml.safe_load(open(f"{root}/chores.yml"))["tasks"]
builds = {n for n, t in tasks.items() if "scripts/oracle/build.sh" in str(t.get("before", ""))} | {"test", "guest-smoke"}
assert "fixtures" in builds, "chore fixtures no longer builds the oracle image"
found = set()
for path in sorted(glob.glob(f"{root}/.github/workflows/*.yml")):
    for name, job in yaml.safe_load(open(path))["jobs"].items():
        steps = job.get("steps", [])
        for at, step in enumerate(steps):
            if not builds & set(re.findall(r"^\s*chore ([\w:-]+)", step.get("run", ""), re.M)):
                continue
            where = f"{path.rsplit('/', 1)[1]} jobs.{name}"
            found.add(where)
            before = steps[at - 1]
            assert before.get("run", "").strip() == "scripts/wait-for-engine.sh", f"{where}: no wait right before {step['run']!r}"
            assert before.get("if") == step.get("if"), f"{where}: the wait and the build have different conditions"
            assert "continue-on-error" not in before, f"{where}: the wait may fail"
assert {"ci.yml jobs.fixtures", "ci.yml jobs.test", "ci.yml jobs.guest-smoke", "fixtures-main.yml jobs.fixtures"} <= found, found
PY

[ "$fails" -eq 0 ] || exit 1
echo "fixtures-reuse: all $passed checks passed"

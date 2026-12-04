#!/usr/bin/env bash
# scripts/ci-reuse-queue-result.sh: when a push to main may reuse the merge
# queue's green run. Fixtures only, no network: the decision from files, then
# the whole script against a stub `gh` and a throwaway git repository.
#
# jq is required, not optional: without it nothing can be decided, so this test
# fails rather than passing on a runner that lacks it.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/ci-reuse-queue-result.sh"
cd "$ROOT" || exit 1

pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }

command -v jq >/dev/null || { echo "ci-reuse-queue-result: jq is required (apt-get install jq)"; exit 1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

T=1111111111111111111111111111111111111111   # this push's tree
O=2222222222222222222222222222222222222222   # another tree
WF=.github/workflows/ci.yml

run() { # id tree status conclusion [path]
  printf '{"id":%s,"html_url":"https://github.com/o/r/actions/runs/%s","path":"%s","status":"%s","conclusion":%s,"tree":"%s"}' \
    "$1" "$1" "${5:-$WF}" "$3" "$( [ "$4" = null ] && echo null || echo "\"$4\"")" "$2"
}
runs() { local IFS=,; echo "[$*]" > "$tmp/runs.json"; }
changed() { printf '%s\n' "$@" > "$tmp/changed.txt"; }

# decide: want(true|false|wait) [url]  -- against $tmp/runs.json and $tmp/changed.txt
decide() {
  local want="$1" url="${2:-}" label="$3" out rc
  out="$(WORKFLOW=ci.yml bash "$SCRIPT" decide "$T" "$tmp/runs.json" "${CHANGED_FILE:-$tmp/changed.txt}" 2>/dev/null)"
  rc=$?
  case "$want" in
    wait)
      if [ $rc -eq 3 ] && [ -z "$out" ]; then ok; else bad "$label: wanted wait (exit 3, no output), exit $rc: $out"; fi ;;
    *)
      if [ $rc -eq 0 ] && [ "$out" = "$(printf 'reuse=%s\nreuse_run=%s' "$want" "$url")" ]; then ok
      else bad "$label: wanted reuse=$want $url, exit $rc: $(echo "$out" | tr '\n' ' ')"; fi ;;
  esac
}

U=https://github.com/o/r/actions/runs

changed src/lib.rs README.md
runs "$(run 7 "$T" completed success)"
decide true "$U/7" "a green queue run of the same tree is reused"

runs "$(run 9 "$O" completed success)" "$(run 8 "$T" completed failure)" "$(run 7 "$T" completed success)"
decide true "$U/7" "the green run of this tree, past a red one and another tree's"

runs "$(run 7 "$O" completed success)"
decide false "" "another tree, however close, is never reused"

runs "$(run 7 "$T" completed failure)"
decide false "" "a failed run is not reused"

runs "$(run 7 "$T" completed cancelled)"
decide false "" "a cancelled run is not reused"

runs "$(run 7 "$T" completed skipped)"
decide false "" "a skipped run is not reused"

runs "$(run 7 "$T" completed success .github/workflows/other.yml)"
decide false "" "a run of another workflow file is not reused"

runs "$(run 7 "" completed success)"
decide false "" "a run whose tree is unknown is not reused"

runs
decide false "" "no queue run at all"

echo 'not json' > "$tmp/runs.json"
decide false "" "an unreadable run list is a full run"

runs "$(run 7 "$T" in_progress null)"
decide wait "" "a run of this tree still finishing is waited for"

runs "$(run 8 "$T" in_progress null)" "$(run 7 "$T" completed success)"
decide true "$U/7" "a finished green run is taken over one still going"

runs "$(run 7 "$T" completed success)"
for p in Cargo.lock crates/x/Cargo.lock chores.yml .github/workflows/ci.yml; do
  changed src/lib.rs "$p"
  decide false "" "a push that changes $p (a key of main's caches) runs in full"
done
changed Cargo.toml .github/workflows/release.yml docs/Cargo.lock.md
decide true "$U/7" "paths that only look like cache keys do not stop reuse"

# THIS WORKFLOW CHANGED: only a change to one of its actions/cache steps runs
# in full. The rest of it is in the tree the queue passed, like any other file.
cat > "$tmp/before.yml" <<'EOF'
jobs:
  unit:
    steps:
      - name: Cache cargo's downloads
        uses: actions/cache@v4
        with:
          path: ~/.cargo/registry
          # why the key is what it is
          key: ${{ runner.os }}-unit-cargo-deps-${{ hashFiles('**/Cargo.lock') }}
      - name: chore test:unit
        run: chore test:unit
EOF
edit() { sed "$1" "$tmp/before.yml" > "$tmp/after.yml"; }
changed .github/workflows/ci.yml
export CI_BEFORE="$tmp/before.yml" CI_AFTER="$tmp/after.yml"
edit 's/chore test:unit$/chore test:unit --quiet/'
decide true "$U/7" "a change to ci.yml outside its cache steps is reused"
edit "s/Cache cargo's downloads/Cache the downloads/; s/# why the key.*/# reworded/"
decide true "$U/7" "a cache step's name or comment is not its key"
edit 's/-unit-cargo-deps-/-unit-cargo-deps-v2-/'
decide false "" "a changed cache key runs in full"
edit 's|~/.cargo/registry|~/.cargo/git|'
decide false "" "a changed cache path runs in full"
edit 's|actions/cache@v4|actions/cache@v5|'
decide false "" "a changed cache action runs in full"
edit '/- name: chore test:unit/i\      - uses: actions/cache@v4\n        with:\n          path: x\n          key: y'
decide false "" "an added cache step runs in full"
unset CI_AFTER
decide false "" "a changed ci.yml whose old version cannot be read runs in full"
unset CI_BEFORE

CHANGED_FILE="$tmp/absent.txt" decide false "" "a push whose change cannot be listed runs in full"

out="$(WORKFLOW=ci.yml bash "$SCRIPT" decide "" "$tmp/runs.json" "$tmp/changed.txt" 2>/dev/null)"
[ "$out" = "$(printf 'reuse=false\nreuse_run=')" ] && ok || bad "an unknown tree is a full run: $out"

# THE WHOLE SCRIPT: the event, the API listing and the tree of each run's head,
# with `gh` a stub that serves a fixture and a git repository made here.
repo="$tmp/repo"; mkdir -p "$repo" "$tmp/bin"
git -C "$repo" init -q && git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
head="$(git -C "$repo" rev-parse HEAD)"
cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
# api <path> --jq <filter>: the fixture for the path, through the filter.
[ "$1" = api ] || exit 1
case "$2" in
  */actions/workflows/ci.yml/runs\?event=merge_group*) f="$GH_FIXTURES/runs.json" ;;
  */git/commits/*) f="$GH_FIXTURES/commit-${2##*/}.json" ;;
  *) exit 1 ;;
esac
[ -f "$f" ] || exit 1
jq -r "$4" "$f"
EOF
chmod +x "$tmp/bin/gh"
mkdir -p "$tmp/gh"
changed src/lib.rs
whole() { # want url label [event] [ref]
  local out
  out="$(cd "$repo" && PATH="$tmp/bin:$PATH" GH_FIXTURES="$tmp/gh" EVENT="${4:-push}" REF="${5:-refs/heads/main}" \
    REPO=o/r WORKFLOW=ci.yml CHANGED="$tmp/changed.txt" WAIT_TRIES=2 WAIT_SECONDS=0 bash "$SCRIPT" 2>/dev/null)"
  if [ "$out" = "$(printf 'reuse=%s\nreuse_run=%s' "$1" "$2")" ]; then ok; else bad "$3: $(echo "$out" | tr '\n' ' ')"; fi
}
api_run() { # id sha status conclusion
  printf '{"id":%s,"html_url":"%s/%s","path":"%s","status":"%s","conclusion":%s,"head_sha":"%s","name":"CI"}' \
    "$1" "$U" "$1" "$WF" "$3" "$( [ "$4" = null ] && echo null || echo "\"$4\"")" "$2"
}
api_runs() { local IFS=,; echo "{\"total_count\":$#,\"workflow_runs\":[$*]}" > "$tmp/gh/runs.json"; }

api_runs "$(api_run 5 "$head" completed success)"
whole true "$U/5" "the queue's commit is main's: its tree is read from the checkout"

other=3333333333333333333333333333333333333333
echo "{\"tree\":{\"sha\":\"$(git -C "$repo" rev-parse 'HEAD^{tree}')\"}}" > "$tmp/gh/commit-$other.json"
api_runs "$(api_run 6 "$other" completed success)"
whole true "$U/6" "a queue commit not in the checkout: its tree comes from the API"

echo '{"tree":{"sha":"4444444444444444444444444444444444444444"}}' > "$tmp/gh/commit-$other.json"
whole false "" "a queue commit with another tree is not reused"

api_runs "$(api_run 5 "$head" in_progress null)"
whole false "" "a run that never finishes is waited for, then the push runs in full"

rm -f "$tmp/gh/runs.json"
whole false "" "a listing that fails is a full run"

api_runs "$(api_run 5 "$head" completed success)"
whole false "" "a pull request runs in full" pull_request refs/pull/1/merge
whole false "" "the merge queue runs in full" merge_group refs/heads/gh-readonly-queue/main/pr-1-abc
whole false "" "a tag runs in full" push refs/tags/v1.0.0
whole false "" "a push to another branch runs in full" push refs/heads/other
whole false "" "a manual run runs in full" workflow_dispatch refs/heads/main

# THE WIRING: the changes job asks, may read the runs, and every job but the
# decision and the verdict skips on reuse.
grep -q 'bash scripts/ci-reuse-queue-result.sh >> "$GITHUB_OUTPUT"' .github/workflows/ci.yml && ok ||
  bad "the changes job runs scripts/ci-reuse-queue-result.sh into its outputs"
grep -q '^      actions: read$' .github/workflows/ci.yml && ok || bad "the changes job may read the runs (actions: read)"

if [ "$fail" -eq 0 ]; then
  echo "ci-reuse-queue-result: $pass passed"
else
  echo "ci-reuse-queue-result: $pass passed, $fail FAILED"
  exit 1
fi

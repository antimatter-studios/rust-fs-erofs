#!/usr/bin/env bash
#
# read-benchmarks-workflow.sh -- THE READ BENCHMARK HISTORY STAYS ON OUR OWN
# RUNNERS, AND THE PUBLISHED SITE HAS A FRONT PAGE (#304).
#
# The steps of read-benchmarks.yml are RUN here, in a scratch directory, with
# stubs for the tools that reach outside it:
#
#   - on main the runner is one of ours, never what the gate would fall back to
#   - the history is restored from and saved to the runners' cache at the same
#     path the benchmark writes
#   - the cached copy and the newest main checkpoint are merged, and a
#     checkpoint from another branch or a fork is never read
#   - the published directory has an index.html linking both pages
#
# One line when every check passes, for test:scripts' output budget; each
# failing check prints its own `not ok` line.
#
#   bash tests/scripts/read-benchmarks-workflow.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WF="$REPO/.github/workflows/read-benchmarks.yml"
fails=0
passed=0
ok()   { passed=$(( passed + 1 )); }
fail() { echo "not ok $*" >&2; fails=$(( fails + 1 )); }
die()  { echo "not ok $*" >&2; exit 1; }

command -v python3 >/dev/null || die "python3 is required"
python3 -c 'import yaml' 2>/dev/null || die "python3's yaml module is required (pip install pyyaml)"
command -v jq >/dev/null || die "jq is required"

work="$(mktemp -d "${TMPDIR:-/tmp}/read-benchmarks-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# query EXPRESSION -> the value of a Python expression over the parsed
# workflow `wf`; `step(job, name)` and `uses(job, action)` find steps.
query() {
    python3 - "$WF" "$1" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
def steps(job):
    return wf["jobs"][job]["steps"]
def step(job, name):
    found = [s for s in steps(job) if s.get("name", s.get("id")) == name]
    if len(found) != 1:
        sys.exit(f"jobs.{job} needs exactly one step {name!r}")
    return found[0]
def uses(job, action):
    return [s for s in steps(job) if str(s.get("uses", "")).split("@")[0] == action]
print(eval(sys.argv[2]))
PY
}

mkdir -p "$work/bin"
export PATH="$work/bin:$PATH"

# --- The runner of a main run. ----------------------------------------------
cat >"$work/bin/runner-gate" <<'EOF'
#!/usr/bin/env bash
echo "runner=ubuntu-24.04" >>"$GITHUB_OUTPUT"
EOF
chmod +x "$work/bin/runner-gate"
query 'step("report-gate", "pick")["run"]' >"$work/pick.sh" || die "no gate step"

for ref in refs/heads/main:homelab-linux-x64 refs/pull/1/merge:ubuntu-24.04; do
    : >"$work/output"
    GITHUB_REF="${ref%:*}" GITHUB_OUTPUT="$work/output" bash -e "$work/pick.sh"
    got="$(cat "$work/output")"
    if [ "$got" = "runner=${ref#*:}" ]; then ok; else
        fail "${ref%:*} runs on '${got#runner=}', expected ${ref#*:}"
    fi
done

# --- The history is cached on our runners. ----------------------------------
history="$(query 'step("report", "Checkpoint main history for the next runner")["with"]["path"]')"
for action in actions/cache/restore actions/cache/save; do
    got="$(query "[(s['with']['path'], s.get('if')) for s in uses('report', '$action')]")"
    if [ "$got" = "[('$history', \"github.ref == 'refs/heads/main'\")]" ]; then ok; else
        fail "main must $action $history once; found $got"
    fi
done
if grep -qF -- "--history \"\$out/${history##*/}\"" "$WF"; then ok; else
    fail "the benchmark does not write the history that is kept"
fi

# --- The merge: cache plus the newest main checkpoint, nothing else. --------
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = api ]; then
    cat "$STUB/artifacts.json"
    exit
fi
# gh run download ID --repo R --name N --dir D
id="$3"
while [ "$1" != --dir ]; do shift; done
mkdir -p "$2"
cp "$STUB/run-$id.json" "$2/history.json"
EOF
chmod +x "$work/bin/gh"
query 'step("report", "Restore the previous main history checkpoint")["run"]' >"$work/merge.sh" ||
    die "no restore step"

artifact() { # run, created, branch, head repository
    printf '{"expired":false,"created_at":"%s","workflow_run":{"id":%s,"head_branch":"%s","repository_id":1,"head_repository_id":%s}}' \
        "$2" "$1" "$3" "$4"
}
merge() { # directory -> runs the step there
    ( cd "$1" && STUB="$work/stub" GH_TOKEN=x GITHUB_REPOSITORY=o/r RUNNER_ENVIRONMENT=self-hosted \
        XDG_STATE_HOME="$1/state" bash "$work/merge.sh" >"$1/step.log" 2>&1 )
}
mkdir -p "$work/stub" "$work/both/$(dirname "$history")" "$work/none"
printf '{"artifacts":[%s,%s,%s]}' \
    "$(artifact 20 2026-01-02T00:00:00Z main 1)" \
    "$(artifact 30 2026-01-03T00:00:00Z feature 1)" \
    "$(artifact 40 2026-01-04T00:00:00Z main 2)" >"$work/stub/artifacts.json"
echo '[{"id":10,"number":1},{"id":20,"number":2}]' >"$work/stub/run-20.json"
echo '[{"id":30,"number":3}]' >"$work/stub/run-30.json"
echo '[{"id":40,"number":4}]' >"$work/stub/run-40.json"
echo '[{"id":20,"number":2},{"id":25,"number":5}]' >"$work/both/$history"

if merge "$work/both"; then
    got="$(jq -c '[.[].id]' "$work/both/$history")"
    if [ "$got" = "[10,20,25]" ]; then ok; else
        fail "the merged history holds runs $got, expected [10,20,25]"
    fi
else
    fail "the merge failed: $(tail -3 "$work/both/step.log")"
fi
echo '{"artifacts":[]}' >"$work/stub/artifacts.json"
if merge "$work/none" && [ ! -e "$work/none/$history" ]; then ok; else
    fail "a first run, with no history anywhere, must start empty"
fi

# --- The published directory. ------------------------------------------------
site="$work/site/repo"
mkdir -p "$site/docs" "$site/features.d" "$work/site/rust-fs-core/scripts"
echo '# Features' >"$site/docs/features.md"
echo 'exit 0' >"$work/site/rust-fs-core/scripts/features-gather.sh"
cat >"$work/bin/python3" <<'EOF'
#!/usr/bin/env bash
while [ "$1" != --report ]; do shift; done
echo '# EROFS read benchmarks' >"$2"
EOF
cat >"$work/bin/pandoc" <<'EOF'
#!/usr/bin/env bash
while [ "$1" != --output ]; do input="$1"; shift; done
cp "$input" "$2"
EOF
query 'step("report", "Benchmark the reader and generate both Markdown pages")["run"]' >"$work/pages.sh" ||
    die "no page step"
chmod +x "$work/bin/python3" "$work/bin/pandoc"
if ( cd "$site" && GITHUB_STEP_SUMMARY="$work/summary" GITHUB_SERVER_URL=https://example.invalid \
        GITHUB_REPOSITORY=o/r GITHUB_SHA=abc bash "$work/pages.sh" >"$work/pages.log" 2>&1 ); then
    index="$site/tmp/read-benchmarks/docs/index.html"
    if grep -qF 'features.html' "$index" 2>/dev/null && grep -qF 'benchmarks.html' "$index"; then ok; else
        fail "the published site has no index.html linking features.html and benchmarks.html"
    fi
else
    fail "the page step failed: $(tail -3 "$work/pages.log")"
fi
rm "$work/bin/python3"

[ "$fails" -eq 0 ] && echo "read-benchmarks-workflow: all $passed checks passed"

#!/usr/bin/env bash
#
# test-jq-newest.sh -- NO WORKFLOW, ACTION OR SCRIPT FIXES A JQ VERSION (#487,
# rust-fs-core#687).
#
# External tools are not pinned: rust-fs-core's install-jq action resolves the
# newest jq release at run time and checks it against the checksums that
# release publishes. A version, a versioned release URL or a SHA-256 written
# here would hold the jobs on an old jq again.
#
# Every file under .github and scripts is read. A line that is only a comment
# pins nothing and is not judged, and neither is the ref of the install-jq
# action, which is a version of the action and not of jq. A SHA-256 counts as
# jq's when its line, or the workflow step holding it, names jq.
#
# The check is proven on samples before it is trusted, and it fails when it
# finds no mention of jq at all: that is a check reading the wrong files.
#
#   bash tests/scripts/test-jq-newest.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
fail() { echo "FAIL  $*" >&2; fails=$(( fails + 1 )); }

python3 -c 'import yaml' \
    || { echo "FAIL  python3 with its yaml module is required (scripts/tools.sh)" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/jq-newest.XXXXXX")" || { echo "FAIL  no sandbox" >&2; exit 1; }
trap 'rm -rf "$work"' EXIT

# check ROOT -> prints `file:line: what: text` for each pin under ROOT/.github
# and ROOT/scripts. Exits 0 with none, 1 with any, 2 when nothing read mentions
# jq.
check() {
    python3 - "$1" <<'PY'
import pathlib, re, sys, yaml

root = pathlib.Path(sys.argv[1])
JQ = re.compile(r"(?<![a-z0-9])jq(?![a-z0-9])", re.I)
ACTION_REF = re.compile(r"install-jq@[^\s\"']+")
SHA256 = re.compile(r"(?<![0-9a-f])[0-9a-f]{64}(?![0-9a-f])", re.I)
URL = re.compile(r"/jq/releases/(?:download|tags?)/[^/\s\"']*\d", re.I)
VERSION = re.compile(
    r"(?<![a-z0-9])jq(?:[-_ ]?version)?[^\w\n]{0,4}v?\d+\.\d+"
    r"|(?<![a-z0-9])jq(?![a-z0-9]).*--version[ =]+[\"']?v?\d", re.I)
INPUT = re.compile(r"^\s*(?:jq[-_])?version:\s*[\"']?(?:jq-)?v?\d", re.I)

def steps(node):
    """The (first, last) line of every step in a parsed workflow or action."""
    if isinstance(node, yaml.MappingNode):
        for key, value in node.value:
            if key.value == "steps" and isinstance(value, yaml.SequenceNode):
                for step in value.value:
                    yield step.start_mark.line, step.end_mark.line
            yield from steps(value)
    elif isinstance(node, yaml.SequenceNode):
        for item in node.value:
            yield from steps(item)

mentions, found = 0, []
for top in (".github", "scripts"):
    base = root / top
    if not base.exists():
        continue
    for path in sorted(base.rglob("*")):
        if not path.is_file():
            continue
        text = path.read_text()
        lines = ["" if l.lstrip().startswith("#") else l for l in text.splitlines()]
        mentions += sum(bool(JQ.search(l)) for l in lines)
        near = set()  # the lines of every step that names jq
        if path.suffix in (".yml", ".yaml"):
            for first, last in steps(yaml.compose(text + "\n")):
                # A block ends where the next token starts, so the last line
                # belongs to the step only when the step ends inside it.
                last = max(last, first + 1)
                if any(JQ.search(l) for l in lines[first:last]):
                    near.update(range(first, last))
        elif any(JQ.search(l) for l in lines):
            near.update(range(len(lines)))
        for n, line in enumerate(lines):
            judged = ACTION_REF.sub("", line)
            what = []
            if URL.search(judged):
                what.append("a versioned jq URL")
            elif VERSION.search(judged) or (n in near and INPUT.search(judged)):
                what.append("a fixed jq version")
            if SHA256.search(judged) and (n in near or JQ.search(judged)):
                what.append("a hard-coded jq SHA-256")
            for w in what:
                found.append(f"{path.relative_to(root)}:{n + 1}: {w}: {line.strip()}")
print("\n".join(found))
sys.exit(1 if found else 0 if mentions else 2)
PY
}

# --- The check refuses each way of pinning, and names its line. --------------
SHA=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

# sample FILE: a .github holding only FILE, read from stdin.
sample() {
    rm -rf "$work/s"
    mkdir -p "$(dirname "$work/s/.github/$1")"
    cat > "$work/s/.github/$1"
}
# refused WHERE WHAT: the sample is refused at WHERE, for WHAT and nothing else.
refused() {
    local out status=0
    out="$(check "$work/s" 2>&1)" || status=$?
    [ "$status" -eq 1 ] && [ "$(wc -l <<< "$out")" -eq 1 ] && [[ "$out" == ".github/$1: $2: "* ]] \
        || fail "control: $2 at $1 was not what the check refused (exit $status): $out"
}
# step LINE...: a workflow with one step, whose first line is line 4.
step() {
    { printf 'jobs:\n  cli:\n    steps:\n'; printf '%s\n' "$@"; } | sample workflows/ci.yml
}

step '      - run: curl -fLO https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-windows-amd64.exe'
refused workflows/ci.yml:4 "a versioned jq URL"
step '      - env:' '          JQ_VERSION: "1.8.2"' '        run: ./fetch'
refused workflows/ci.yml:5 "a fixed jq version"
step '      - run: choco install jq --version=1.7.1'
refused workflows/ci.yml:4 "a fixed jq version"
step '      - uses: someone/install-jq@v3' '        with:' '          version: 1.7.1'
refused workflows/ci.yml:6 "a fixed jq version"
step '      - run: |' '          curl -fLo jq.exe "$URL"' "          echo '$SHA *tool.exe' | sha256sum -c"
refused workflows/ci.yml:6 "a hard-coded jq SHA-256"
sample actions/jq/action.yml <<EOF
runs:
  using: composite
  steps:
    - shell: bash
      env:
        JQ_SHA256: $SHA
      run: ./fetch
EOF
refused actions/jq/action.yml:6 "a hard-coded jq SHA-256"
printf 'v=jq-1.7.1\n' | sample scripts/install-jq.sh
refused scripts/install-jq.sh:1 "a fixed jq version"

# --- It accepts the install-jq action, and a checksum that is not jq's. ------
accepted() {
    local out
    out="$(check "$work/s" 2>&1)" || fail "control: $1 was refused: $out"
}
for ref in v0.8.0 latest '0057852bfaa89a56745cba8c7296529d2fc39830 # v0.8.0'; do
    step '      # jq 1.7.1 had no arm64 build.' \
        '      - name: jq, which the suite reads every report with' \
        "        uses: antimatter-studios/rust-fs-core/.github/actions/install-jq@$ref" \
        '      - run: jq --version' \
        "      - run: echo '$SHA *other.exe' | sha256sum -c"
    accepted "install-jq@$ref"
done

# --- Reading nothing about jq is a failure, not a pass. ----------------------
step '      - run: "true"'
check "$work/s" > /dev/null 2>&1
[ $? -eq 2 ] || fail "control: a tree that never mentions jq was accepted"

# --- The real workflows, actions and scripts. --------------------------------
status=0
out="$(check "$REPO")" || status=$?
case "$status" in
    0) ;;
    1) while IFS= read -r pin; do fail "$pin"; done <<< "$out" ;;
    *) fail "the check could not read this repository's use of jq (exit $status)" ;;
esac

[ "$fails" -eq 0 ] || exit 1
echo "PASS  no jq version is fixed"

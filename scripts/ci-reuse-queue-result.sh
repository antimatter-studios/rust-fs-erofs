#!/usr/bin/env bash
# Whether a push to main may reuse the merge queue's green run of the same tree.
#
#   ci-reuse-queue-result.sh
#       prints `reuse=true|false` and `reuse_run=<url of the run reused>`,
#       and the reason on stderr; the changes job writes them to its outputs
#   ci-reuse-queue-result.sh decide <tree> <runs.json> <changed.txt>
#       the decision alone, from files, with no network: what the test runs
#
# THE QUEUE SKIPS ONLY IDENTICAL CODE. The merge queue tests main plus the
# queued pull requests with every leg, and main then moves to that tree. The
# push to main that follows tested the same tree again: all 16 pushes in the
# 48 h measured on 2026-12-04, about 290 job-minutes and 44 GB a day. So a push
# to main reuses a merge_group run of this workflow when, and only when:
#
#   * that run concluded `success`;
#   * its head commit has the SAME git tree as this push (`HEAD^{tree}`). The
#     tree holds .github/workflows/ci.yml, so the workflow file is the same
#     too, and the run's `path` must be that file. Never "close enough";
#   * this push changes nothing a cache saved from main is keyed on:
#     Cargo.lock, chores.yml (the harness ref, which picks the Vagrant box),
#     or an `actions/cache` step of this workflow (any other change to
#     ci.yml is fine). Main is the only cache scope every pull request and
#     queue branch can read, so a push that changes a key runs in full and
#     saves the new caches as before. The fixtures main serves are saved by
#     fixtures-main.yml, not here.
#
# Anything else is a full run: a pull request, the merge queue, a tag, a manual
# run, a push whose change cannot be listed, and every failure to ask GitHub.
# A run that cannot tell is a full run, never a skipped one.
#
# A queue run that is still finishing (main can move a few seconds before its
# run is marked complete) is waited for: up to WAIT_TRIES checks, WAIT_SECONDS
# apart.
#
# Inputs, from the workflow's environment:
#   EVENT        github.event_name
#   REF          github.ref
#   REPO         owner/name
#   WORKFLOW     this workflow's file name (ci.yml)
#   CHANGED      a file listing the paths the push changed; absent when the
#                push cannot be diffed
#   BEFORE       the commit main was at before the push (github.event.before),
#                to compare this workflow's cache steps with
#   GH_TOKEN     a token with actions: read and contents: read
set -uo pipefail

WORKFLOW_PATH_PREFIX=".github/workflows/"

# Paths that decide the key of a cache saved from main. A push touching one
# runs in full.
cache_key_path() { # path
  case "$1" in
    Cargo.lock|*/Cargo.lock|chores.yml) return 0 ;;
  esac
  return 1
}

# The `actions/cache` steps of a workflow file: each from its `uses:` line to
# the next step or job, whatever the step's name, without comment lines.
cache_steps() { # file
  awk '
    /uses: *actions\/cache/ { on = 1; print; next }
    on && (/^ *- / || /^  [^ ]/ || /^[^ ]/) { on = 0 }
    on && !/^ *#/ { print }
  ' "$1"
}

say() { # reuse url reason
  echo "reuse=$1"
  echo "reuse_run=$2"
  echo "ci-reuse-queue-result: reuse=$1${2:+ $2} ($3)" >&2
  exit 0
}

# decide <tree> <runs.json> <changed.txt>
# runs.json: [{id, html_url, path, status, conclusion, tree}], newest first.
# When changed.txt names this workflow, CI_BEFORE and CI_AFTER are its two
# versions' files.
# Prints the say() lines and exits 0, or prints nothing and exits 3 when a
# run of this tree is still going: the caller asks again.
decide() {
  local tree="$1" runs="$2" changed="$3" p match pending
  [ -n "$tree" ] || say false "" "this commit's tree is unknown"
  [ -f "$changed" ] || say false "" "the push's change cannot be listed"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if cache_key_path "$p"; then
      say false "" "the push changes $p, which keys a cache main saves"
    fi
    if [ "$p" = "${WORKFLOW_PATH_PREFIX}${WORKFLOW:-ci.yml}" ]; then
      [ -f "${CI_BEFORE:-}" ] && [ -f "${CI_AFTER:-}" ] ||
        say false "" "the push changes $p, and its cache steps cannot be compared"
      [ "$(cache_steps "$CI_BEFORE")" = "$(cache_steps "$CI_AFTER")" ] ||
        say false "" "the push changes a cache step of $p, which keys a cache main saves"
    fi
  done < "$changed"
  jq -e 'type == "array"' "$runs" >/dev/null 2>&1 ||
    say false "" "the merge queue's runs cannot be read"
  match="$(jq -r --arg tree "$tree" --arg wf "${WORKFLOW_PATH_PREFIX}${WORKFLOW:-ci.yml}" '
    [.[] | select(.tree == $tree and .path == $wf
                  and .status == "completed" and .conclusion == "success")]
    | first | if . == null then "" else "\(.id) \(.html_url)" end' "$runs")"
  if [ -n "$match" ]; then
    say true "${match#* }" "merge_group run ${match%% *} passed tree $tree"
  fi
  pending="$(jq -r --arg tree "$tree" --arg wf "${WORKFLOW_PATH_PREFIX}${WORKFLOW:-ci.yml}" '
    [.[] | select(.tree == $tree and .path == $wf and .status != "completed")] | length' "$runs")"
  if [ "${pending:-0}" != 0 ]; then
    echo "ci-reuse-queue-result: a merge_group run of tree $tree is still going" >&2
    exit 3
  fi
  say false "" "no successful merge_group run of tree $tree"
}

if [ "${1:-}" = decide ]; then
  [ $# -eq 4 ] || { echo "usage: ci-reuse-queue-result.sh decide <tree> <runs.json> <changed.txt>" >&2; exit 2; }
  command -v jq >/dev/null || { echo "ci-reuse-queue-result: jq is required" >&2; exit 2; }
  decide "$2" "$3" "$4"
fi
[ $# -eq 0 ] || { echo "usage: ci-reuse-queue-result.sh   (configured by its environment)" >&2; exit 2; }

case "${EVENT:-}:${REF:-}" in
  push:refs/heads/main) ;;
  :*) echo "ci-reuse-queue-result: EVENT is empty" >&2; exit 2 ;;
  *) say false "" "event ${EVENT} on ${REF:-?}: every leg runs" ;;
esac
[ -n "${REPO:-}" ] && [ -n "${WORKFLOW:-}" ] || say false "" "REPO or WORKFLOW is empty"
command -v jq >/dev/null || say false "" "jq is missing"
tree="$(git rev-parse --verify -q 'HEAD^{tree}')" || say false "" "this commit's tree cannot be read"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
wf="${WORKFLOW_PATH_PREFIX}${WORKFLOW}"
if [ -n "${BEFORE:-}" ] && git show "$BEFORE:$wf" > "$tmp/ci-before.yml" 2>/dev/null; then
  export CI_BEFORE="$tmp/ci-before.yml" CI_AFTER="$wf"
fi

# Each run's head commit's tree: from this checkout when the commit is here
# (the queue's commit is the one main moves to), else from the API.
tree_of() { # sha
  git rev-parse --verify -q "$1^{tree}" 2>/dev/null ||
    gh api "repos/$REPO/git/commits/$1" --jq '.tree.sha' 2>/dev/null
}

tries="${WAIT_TRIES:-8}"
while :; do
  gh api "repos/$REPO/actions/workflows/$WORKFLOW/runs?event=merge_group&per_page=20" \
    --jq '[.workflow_runs[] | {id, html_url, path, status, conclusion, head_sha}]' \
    > "$tmp/raw.json" 2>/dev/null || say false "" "the merge queue's runs cannot be listed"
  echo '[]' > "$tmp/runs.json"
  while IFS=$'\t' read -r i sha; do
    [ -n "$sha" ] || continue
    t="$(tree_of "$sha")" || t=""
    jq --slurpfile raw "$tmp/raw.json" --argjson i "$i" --arg t "$t" \
      '. + [$raw[0][$i] + {tree: $t}]' "$tmp/runs.json" > "$tmp/next.json" &&
      mv "$tmp/next.json" "$tmp/runs.json"
  # Only a green run, or one still going, can be reused: the others' trees
  # are not asked for.
  done < <(jq -r 'to_entries[] | select(.value.status != "completed" or .value.conclusion == "success")
    | "\(.key)\t\(.value.head_sha)"' "$tmp/raw.json")
  ( decide "$tree" "$tmp/runs.json" "${CHANGED:-/nonexistent}" )
  rc=$?
  [ $rc -eq 3 ] || exit "$rc"
  tries=$((tries - 1))
  if [ "$tries" -le 0 ]; then
    say false "" "the merge_group run of tree $tree did not finish in time"
  fi
  sleep "${WAIT_SECONDS:-15}"
done

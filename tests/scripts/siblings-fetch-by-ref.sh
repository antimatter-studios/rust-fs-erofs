#!/usr/bin/env bash
# `chore siblings` fetches the harness through the ref the pin names, never
# by a bare commit id (rust-fs-core#628).
#
# A remote that serves its refs but refuses a reachable commit asked for by
# id -- a mirror with uploadpack.allowReachableSHA1InWant off -- answers
# "upload-pack: not our ref <sha>". The fixtures job of rust-fs-bcachefs
# died that way (job 150418846514) while the same commit fetched fine from
# GitHub. LINUX_HARNESS_SHA is a commit resolved from refs/tags/latest, so
# the task fetches that tag, proves the commit is in its history, and checks
# the commit out. A commit the tag does not carry fails naming both.
#
# This runs the real `siblings` body out of chores.yml in a sandbox whose
# upstream refuses bare commits (protocol v0, where the refusal is enforced).
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHORES="$REPO/chores.yml"

fails=0
# Quiet on success: test:scripts has an output budget, and a guard that
# prints a line per check spends it. A failure prints what failed.
ok()   { :; }
fail() { echo "not ok $*" >&2; fails=$((fails + 1)); }

sandbox="$(mktemp -d)"
trap 'rm -rf "$sandbox"' EXIT

export GIT_CONFIG_GLOBAL="$sandbox/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main
git config --global commit.gpgsign false
git config --global tag.gpgsign false
git config --global protocol.version 0
unset LINUX_HARNESS_SHA

body="$(awk '
    $0 == "  siblings:" { task = 1; next }
    task && /^  [a-z][a-z:_-]*:$/ { exit }
    task && /^      - \|$/ { inside = 1; next }
    task && inside && /^      - / { exit }
    task && inside { sub(/^        /, ""); print }
' "$CHORES")"
[ -n "$body" ] || { fail "chores.yml has a siblings task with a script body"; exit 1; }

# One upstream for both siblings: older, then latest (tagged), then a commit
# on a side branch that the tag does not carry.
origin="$sandbox/origin"
git init -q "$origin"
git -C "$origin" commit -q --allow-empty -m older
older="$(git -C "$origin" rev-parse HEAD)"
git -C "$origin" commit -q --allow-empty -m tagged
git -C "$origin" tag -a -m latest latest
tagged="$(git -C "$origin" rev-parse HEAD)"
git -C "$origin" checkout -q -b side "$older"
git -C "$origin" commit -q --allow-empty -m side
side="$(git -C "$origin" rev-parse HEAD)"
git -C "$origin" checkout -q main
git -C "$origin" config uploadpack.allowReachableSHA1InWant false
git -C "$origin" config uploadpack.allowAnySHA1InWant false
git -C "$origin" config uploadpack.allowTipSHA1InWant false

script="$(printf '%s\n' "$body" \
    | sed -E "s#\{\{\.[A-Z_]+_URL\}\}#$origin#g; s#\{\{\.[A-Z_]+_REF\}\}#latest#g")"

root="$sandbox/root"
git init -q "$root/this"
git -C "$root/this" commit -q --allow-empty -m this
harness="$root/fs-linux-test-harness"

run() { (cd "$root/this" && env "$@" bash -c "$script") 2>&1; }

# The mirror really does refuse a bare commit, or this test proves nothing.
probe="$sandbox/probe"
git init -q "$probe"
if git -C "$probe" fetch --quiet "$origin" "$older" 2>/dev/null; then
    fail "the sandbox upstream refuses a commit asked for by id"
else
    ok "the sandbox upstream refuses a commit asked for by id"
fi

# --- A fresh harness at a commit the tag has moved past. -------------------
out="$(run LINUX_HARNESS_SHA="$older")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(git -C "$harness" rev-parse HEAD 2>/dev/null)" = "$older" ]; then
    ok "a fresh harness lands on LINUX_HARNESS_SHA, fetched through refs/tags/latest"
else
    fail "a fresh harness lands on LINUX_HARNESS_SHA (rc=$rc): $out"
fi

# --- The same run again, on the existing checkout. -------------------------
out="$(run LINUX_HARNESS_SHA="$older")"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "an existing harness at LINUX_HARNESS_SHA passes without a bare-commit fetch"
else
    fail "an existing harness at LINUX_HARNESS_SHA passes (rc=$rc): $out"
fi

# --- A commit the tag does not carry fails, naming both. -------------------
out="$(run LINUX_HARNESS_SHA="$side")"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "$side" &&
   printf '%s' "$out" | grep -q "$tagged"; then
    ok "a commit refs/tags/latest does not carry fails naming the expected and the tagged commit"
else
    fail "a commit refs/tags/latest does not carry fails naming both $side and $tagged (rc=$rc): $out"
fi

# --- Without LINUX_HARNESS_SHA a fresh harness lands on the tag. -----------
rm -rf "$harness"
out="$(run)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(git -C "$harness" rev-parse HEAD 2>/dev/null)" = "$tagged" ]; then
    ok "without LINUX_HARNESS_SHA a fresh harness lands on refs/tags/latest"
else
    fail "without LINUX_HARNESS_SHA a fresh harness lands on refs/tags/latest (rc=$rc): $out"
fi

if [ "$fails" -gt 0 ]; then
    echo "FAIL  $fails siblings fetch-by-ref violation(s)" >&2
    exit 1
fi
echo "PASS  the harness sibling is fetched through refs/tags/latest"

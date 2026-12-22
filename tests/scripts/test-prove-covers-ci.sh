#!/usr/bin/env bash
# Keep the local prove task list in step with the Linux CI job commands.
set -euo pipefail
cd "$(dirname "$0")/../.."
python3 - "${1:-chores.yml}" <<'PY'
from pathlib import Path
import re
import shlex
import sys

try:
    import yaml
except ImportError:
    sys.exit("prove coverage needs PyYAML (run chore tools)")

tasks = yaml.safe_load(Path(sys.argv[1]).read_text())["tasks"]
jobs = yaml.safe_load(Path(".github/workflows/ci.yml").read_text())["jobs"]
runner = "bash scripts/prove.sh "
chore = re.compile(r'(?<![\w/.-])(?:chore|"\{\{\.CHORE_EXE\}\}")\s+([\w:-]+)')
raw = re.compile(
    r'(?:^|[;&|]\s*)(?:bash\s+)?('
    r'cargo\s+(?:\+\S+\s+)?(?:bench|build|check|clippy|doc|fmt|nextest|package|run|test)\b[^;&|<>]*?(?=\s+\d*[<>]|[;&|<>]|$)'
    r'|(?:[.\w/-]+/)?(?:tests/scripts/[^\s]+|scripts/(?:check[\w-]*|test[\w-]*|tier|package-cli)\.sh))'
)


def lines(script):
    return [line.strip() for line in script.replace("\\\n", " ").splitlines()
            if line.strip() and not line.lstrip().startswith("#")]


def raw_checks(script_lines):
    return {"scripts/package-cli.sh" if command.endswith("/scripts/package-cli.sh")
            else " ".join(command.split())
            for line in script_lines for command in raw.findall(line)}


calls = [cmd for cmd in tasks["prove"]["cmds"] if cmd.startswith(runner)]
if len(calls) != 1:
    sys.exit("prove must call the shared runner once")

args = iter(shlex.split(calls[0][len(runner):]))
excluded, listed = set(), []
for arg in args:
    if arg == "--not-covered":
        name, _, reason = next(args, "").partition(": ")
        if listed or not name or not reason.strip() or name in excluded:
            sys.exit("prove must name each exclusion and its reason before the tiers")
        excluded.add(name)
    else:
        listed.append(arg)
if not listed or len(listed) != len(set(listed)):
    sys.exit("prove must list distinct tasks")

reached, local_checks = set(), set()
pending = list(listed)
while pending:
    task = pending.pop()
    if task in reached:
        continue
    if task not in tasks:
        sys.exit(f"prove names unknown task {task}")
    reached.add(task)
    for cmd in tasks[task].get("cmds", []):
        if isinstance(cmd, dict) and "task" in cmd:
            if task == "test:staged-cli":
                pending.append(cmd["task"])
            continue
        script_lines = lines(cmd["cmd"] if isinstance(cmd, dict) else cmd)
        if task == "test:staged-cli":
            pending.extend(name for line in script_lines for name in chore.findall(line))
        local_checks.update(raw_checks(script_lines))

job_lines = {name: [line for step in job.get("steps", []) for line in lines(step.get("run", ""))]
             for name, job in jobs.items()}
omissions, gaps = set(), []
for name, job in jobs.items():
    script_lines = job_lines[name]
    labels = str(job.get("runs-on", ""))
    gate = re.search(r"needs\.([\w-]+)\.outputs\.runner", labels)
    if gate:
        labels += " " + " ".join(job_lines[gate[1]])

    if name.endswith("-gate") and any(line.startswith("runner-gate pick ") for line in script_lines):
        omissions.add("*-gate")
        continue
    if name in {"changes", "below", "ci-ok", "run-pipeline"} or re.search(r"\b(?:windows|macos)-", labels):
        omissions.add(name)
        continue
    if re.search(r"\blinux-arm64\b", labels):
        omissions.add(name)  # The commands still need local coverage.

    required = {task for line in script_lines for task in chore.findall(line)} - {"siblings"}
    checks = raw_checks(script_lines)
    for command in sorted((required - reached) | (checks - local_checks)):
        gaps.append(f"job {name}: prove does not run {command}")
    if not (required or checks):
        gaps.append(f"job {name}: no matching Linux tier")

gaps.extend(f"{name}: list as --not-covered with a reason" for name in sorted(omissions - excluded))
gaps.extend(f"{name}: stale --not-covered entry" for name in sorted(excluded - omissions))
if gaps:
    sys.exit("\n".join(gaps))
print("PASS  prove covers the Linux CI tiers")
PY

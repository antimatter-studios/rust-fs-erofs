#!/usr/bin/env bash
#
# winget-job-dotnet.sh -- THE WINGET JOB INSTALLS THE .NET RUNTIME BEFORE
# WINGETCREATE (#281).
#
# wingetcreate.exe is a framework-dependent .NET application. The v0.9.0
# release run failed with "You must install .NET to run this application"
# and "Failed to resolve hostfxr.dll" before wingetcreate could even ask
# winget-pkgs for the package. The release job must install the runtime
# on the runner and put it on PATH/DOTNET_ROOT, recording the version it
# resolved, before invoking wingetcreate update --submit.
#
# The job must still fail while the package is missing: the token guard
# stays, and wingetcreate update --submit is still the command run.
#
# One line when every check passes; each failing check prints its own
# `not ok` line.
#
#   bash tests/scripts/winget-job-dotnet.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WF="$REPO/.github/workflows/release.yml"
fails=0
passed=0
ok()   { passed=$(( passed + 1 )); }
fail() { echo "not ok $*" >&2; fails=$(( fails + 1 )); }
die()  { echo "not ok $*" >&2; exit 1; }

command -v python3 >/dev/null || die "python3 is required"
python3 -c 'import yaml' 2>/dev/null || die "python3's yaml module is required (pip install pyyaml)"

# scan FILE... -> every violation, one per line; nothing when clean.
scan() {
    python3 - "$@" <<'PY'
import sys, yaml

def violations(path):
    doc = yaml.safe_load(open(path)) or {}
    job = (doc.get("jobs") or {}).get("winget")
    if not isinstance(job, dict):
        return ["no jobs.winget job"]
    steps = job.get("steps") or []
    runs = [str(s.get("run", "")) for s in steps]
    out = []

    installer = [i for i, r in enumerate(runs) if "dotnet-install.ps1" in r]
    if len(installer) != 1:
        out.append(f"expected exactly one dotnet-install.ps1 step, found {len(installer)}")
        return out
    i = installer[0]
    r = runs[i]
    if "https://dot.net/v1/dotnet-install.ps1" not in r:
        out.append("the .NET installer step does not download https://dot.net/v1/dotnet-install.ps1")
    if "-Runtime dotnet" not in r:
        out.append("the .NET installer step does not install the dotnet runtime")
    if "-Channel " not in r:
        out.append("the .NET installer step does not resolve a runtime channel at run time")
    if "--list-runtimes" not in r:
        out.append("the .NET installer step does not record the runtime version it installed")
    if "DOTNET_ROOT" not in r or "GITHUB_ENV" not in r:
        out.append("the .NET installer step does not export DOTNET_ROOT to later steps")
    if "GITHUB_PATH" not in r:
        out.append("the .NET installer step does not export its dotnet directory on PATH")

    updates = [j for j, r in enumerate(runs) if "wingetcreate.exe update" in r]
    if len(updates) != 1:
        out.append(f"expected exactly one wingetcreate update step, found {len(updates)}")
        return out
    u_idx = updates[0]
    if i >= u_idx:
        out.append("the .NET runtime is installed after wingetcreate runs")
    u = runs[u_idx]
    if "AntimatterStudios.rust-fs-erofs" not in u:
        out.append("wingetcreate does not update AntimatterStudios.rust-fs-erofs")
    if "--submit" not in u:
        out.append("wingetcreate does not submit the update")
    if "WINGET_TOKEN" not in u:
        out.append("wingetcreate does not use WINGET_TOKEN")
    if "if (-not $env:WINGET_TOKEN)" not in u:
        out.append("the winget job no longer skips cleanly when WINGET_TOKEN is absent")
    return out

for path in sys.argv[1:]:
    for v in violations(path):
        print(f"{path}: {v}")
PY
}

work="$(mktemp -d "${TMPDIR:-/tmp}/winget-dotnet-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT

cat > "$work/good.yml" <<'EOF'
on: push
jobs:
  winget:
    runs-on: windows-latest
    steps:
      - name: Install .NET runtime for wingetcreate
        shell: pwsh
        run: |
          Invoke-WebRequest https://dot.net/v1/dotnet-install.ps1 -OutFile dotnet-install.ps1
          .\dotnet-install.ps1 -Runtime dotnet -Channel 9.0 -InstallDir $dir
          "DOTNET_ROOT=$dir" | Out-File -FilePath $env:GITHUB_ENV -Append
          $dir | Out-File -FilePath $env:GITHUB_PATH -Append
          & "$dir\dotnet.exe" --list-runtimes
      - name: submit, or say why not
        shell: pwsh
        run: |
          $ErrorActionPreference = 'Stop'
          if (-not $env:WINGET_TOKEN) {
            Write-Host "not configured"
            exit 0
          }
          .\wingetcreate.exe update AntimatterStudios.rust-fs-erofs --version $version --submit --token $env:WINGET_TOKEN
EOF

found="$(scan "$work/good.yml")" || die "the scan itself failed on a good workflow"
if [[ -z "$found" ]]; then ok; else fail "the guard refused a good workflow: $found"; fi

# --- The guard refuses each missing piece. ---------------------------------
mutate() { # label, sed expression
    label="$1"; expr="$2"
    sed "$expr" "$work/good.yml" > "$work/$label.yml"
    found="$(scan "$work/$label.yml")" || die "the scan itself failed on $label"
    if [[ -n "$found" ]]; then ok; else fail "the guard accepted a workflow with $label"; fi
}
mutate "no-installer" '/dotnet-install/d'
mutate "no-download" 's#https://dot.net/v1/dotnet-install.ps1#https://example.invalid/dotnet-install.ps1#'
mutate "no-runtime" 's/-Runtime dotnet/-Runtime aspnetcore/'
mutate "no-channel" 's/-Channel 9.0 //'
mutate "no-record" '/--list-runtimes/d'
mutate "no-dotnet-root" '/DOTNET_ROOT/d'
mutate "no-path" '/GITHUB_PATH/d'
mutate "no-token-guard" '/if (-not \$env:WINGET_TOKEN)/,+3d'
mutate "no-submit" 's/ --submit//'

# --- 2. The real release workflow. -----------------------------------------
if [[ ! -f "$WF" ]]; then fail "missing $WF"; else
    found="$(scan "$WF")" || die "the scan itself failed on release.yml"
    if [[ -z "$found" ]]; then ok; else
        fail "the winget job does not install .NET for wingetcreate:"$'\n'"${found//$REPO\//}"
    fi
fi

[ "$fails" -eq 0 ] && echo "winget-job-dotnet: all $passed checks passed"
exit $(( fails > 0 ))

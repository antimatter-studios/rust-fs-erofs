#!/usr/bin/env python3
# scripts/wait-for-engine.sh waits a bounded time for the container engine, and
# FAILS when none answers, naming the runner and the engine's state (#461).
#
# The fixtures job started on a homelab runner with no docker socket, and
# failed inside scripts/oracle/build.sh with nothing saying which runner it was
# or what state its engine was in.
#
# The script runs here against a stub `docker`, alone on PATH with the few
# tools the script needs, so the machine's own engine is never asked.
#
# tests/scripts/fixtures-reuse.sh runs it, and so does the unit job, which is
# where a break shows first. It prints nothing when every check passes.
#
#   python3 tests/scripts/wait-for-engine.py
import os, shutil, socket, subprocess, sys, tempfile, time

REPO = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../.."))
SCRIPT = os.path.join(REPO, "scripts/wait-for-engine.sh")
RUNNER = "runner-under-test"
REFUSED = "failed to connect to the docker API: connect: no such file or directory"
NEVER = 10**6

if not os.path.exists(SCRIPT):
    sys.exit("FAIL  scripts/wait-for-engine.sh does not exist: a job on a runner whose container "
             "engine is not answering fails at once, naming neither the runner nor the engine's state (#461)")

failures = []


def check(good, what, out=""):
    if not good:
        failures.append(what + (":\n" + out if out else ""))


# The stub. Every question to the server is one line in `calls`; the first
# $STUB_FAILURES of them fail as the real client did, or hang. A question only
# the client answers (`docker context`) is not counted.
STUB = f"""#!/bin/sh
[ "$1" != context ] || {{ echo "$DOCKER_HOST"; exit 0; }}
echo "$*" >> "$STUB_DIR/calls"
if [ "$(wc -l < "$STUB_DIR/calls")" -le "$STUB_FAILURES" ]; then
    [ -z "$STUB_HANGS" ] || exec sleep 60
    echo "{REFUSED}" >&2
    exit 1
fi
echo 29.0.0-stub
"""


def run(tmp, failing, limit, poll="0", hangs="", client=True, listening=False):
    case = tempfile.mkdtemp(dir=tmp)
    tools = os.path.join(case, "bin")
    os.mkdir(tools)
    for name in ("bash", "sh", "env", "sleep", "timeout", "wc", "hostname", "cat", "tr", "head", "tail", "sed", "date"):
        path = shutil.which(name)
        if not path:
            sys.exit(f"FAIL  {name} is required")
        os.symlink(path, os.path.join(tools, name))
    if client:
        with open(os.path.join(tools, "docker"), "w") as f:
            f.write(STUB)
        os.chmod(os.path.join(tools, "docker"), 0o755)
    sock = os.path.join(case, "docker.sock")
    server = socket.socket(socket.AF_UNIX)
    if listening:
        server.bind(sock)
    env = {"PATH": tools, "HOME": case, "RUNNER_NAME": RUNNER, "DOCKER_HOST": "unix://" + sock,
           "STUB_DIR": case, "STUB_FAILURES": str(failing), "STUB_HANGS": hangs,
           "ENGINE_WAIT_SECS": limit, "ENGINE_WAIT_POLL_SECS": poll, "ENGINE_WAIT_CALL_SECS": "1"}
    began = time.monotonic()
    try:
        done = subprocess.run([os.path.join(tools, "bash"), SCRIPT], env=env, text=True, timeout=30,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        status, out = done.returncode, done.stdout
    except subprocess.TimeoutExpired:
        status, out = None, "still waiting after 30 s"
    server.close()
    calls = os.path.join(case, "calls")
    asked = len(open(calls).readlines()) if os.path.exists(calls) else 0
    return status, out, asked, time.monotonic() - began, sock


tmp = tempfile.mkdtemp()
try:
    # An engine that answers at once is asked once.
    status, out, asked, _, _ = run(tmp, 0, "20", poll="5")
    check(status == 0, "an engine that answers at once failed the job", out)
    check(asked == 1, f"an engine that answers at once was asked {asked} times, not once", out)

    # One that answers late is waited for.
    status, out, asked, _, _ = run(tmp, 3, "20")
    check(status == 0, "an engine that answers late failed the job", out)
    check(asked == 4, f"an engine that answers the 4th question was asked {asked} times", out)

    # One that never answers fails the job, after waiting and within a bound.
    status, out, asked, took, sock = run(tmp, NEVER, "2", poll="1")
    check(status not in (0, None), f"an engine that never answers did not fail the job (status {status})", out)
    check(asked >= 2, f"an engine that never answers was asked {asked} time(s): nothing waited", out)
    check(2 <= took < 15, f"a wait of 2 s took {took:.1f} s", out)
    check(RUNNER in out, "the failure does not name the runner", out)
    check(sock in out and "does not exist" in out, "the failure does not say the engine's socket does not exist", out)
    check(REFUSED in out, "the failure does not give the engine's last answer", out)

    # One that takes the question and says nothing cannot hold the job.
    status, out, _, took, sock = run(tmp, NEVER, "2", hangs="yes", listening=True)
    check(status not in (0, None), f"an engine that hangs did not fail the job (status {status})", out)
    check(took < 15, f"a wait of 2 s for an engine that hangs took {took:.1f} s", out)
    check(RUNNER in out, "the failure of a hanging engine does not name the runner", out)
    check(sock in out and "does not exist" not in out, "a socket that is there is reported missing", out)

    # No client at all is a failure too, never a pass.
    status, out, _, _, _ = run(tmp, 0, "2", client=False)
    check(status not in (0, None), "a runner with no docker client did not fail the job", out)
    check(RUNNER in out and "docker" in out, "the failure without a client does not name the runner and docker", out)

    # A bound that is not a number is refused rather than read as none.
    status, out, _, _, _ = run(tmp, 0, "soon")
    check(status not in (0, None), "a wait of 'soon' seconds was accepted", out)
finally:
    shutil.rmtree(tmp, ignore_errors=True)

if failures:
    sys.exit("\n".join("FAIL  " + f for f in failures))

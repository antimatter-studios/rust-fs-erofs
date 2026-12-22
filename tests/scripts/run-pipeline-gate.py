#!/usr/bin/env python3
# A draft pull request runs CI only while it carries `run-pipeline:true`, and
# its `ci-ok` fails rather than skips when it does not (#457; the owner's
# decision of 2026-12-17, rust-fs-core#640).
#
# In every workflow that runs on a pull request, one job, `run-pipeline`,
# decides whether the run does the work, and every other job reads its answer.
# GitHub counts a skipped required check as passing, so `ci-ok` runs on a
# held-back draft too, and fails.
#
# `labeled` and `unlabeled` fire for ANY label. A run started by another label
# decides nothing: it does no work, holds a concurrency group of its own so it
# cancels nothing, and reports under a name that is not the required check, so
# the verdict on the commit stays the one the real run gave.
#
# The workflows are read as data, their expressions are evaluated as GitHub
# evaluates them, and the decide step and ci-ok's own step are run for each
# event, so they are judged by what they do. Then each rule is shown to refuse
# a workflow that breaks it.
#
# tests/scripts/ci-verdict.sh runs it, in the unit job and in test:scripts. It
# prints nothing when every check passes.
#
#   python3 tests/scripts/run-pipeline-gate.py
import copy, glob, json, os, re, shutil, subprocess, sys, tempfile

try:
    import yaml
except ImportError:
    sys.exit("FAIL  the python3 yaml module is required (pip install pyyaml)")

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), "../.."))
if not shutil.which("jq"):
    sys.exit("FAIL  jq is required: ci-ok's verdict uses it")

LABEL = "run-pipeline:true"
RUN = "needs.run-pipeline.outputs.run == 'true'"
TYPES = ("opened", "synchronize", "reopened", "ready_for_review", "converted_to_draft",
         "labeled", "unlabeled")


# --- GitHub's expressions. --------------------------------------------------
def lookup(ctx, path):
    for key in path.split("."):
        if key == "*":
            continue
        if isinstance(ctx, list):
            ctx = [x.get(key) for x in ctx]
        else:
            ctx = ctx.get(key) if isinstance(ctx, dict) else None
    return ctx


def text(value):
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def evaluate(expr, ctx):
    out = []
    for part in re.split(r"('[^']*')", expr):
        if not part.startswith("'"):
            part = re.sub(r"\b(?:github|needs|steps)(?:\.[\w*-]+)+",
                          lambda m: "_g(%r)" % m.group(0), part)
            part = part.replace("&&", " and ").replace("||", " or ")
            part = re.sub(r"!(?!=)", " not ", part)
        out.append(part)
    return eval("".join(out).strip(), {
        "__builtins__": {}, "needs": ctx["needs"], "_g": lambda p: lookup(ctx, p),
        "toJSON": json.dumps, "contains": lambda a, b: b in (a or []),
        "startsWith": lambda s, p: text(s).lower().startswith(p.lower()),
        "format": lambda t, *a: re.sub(r"\{(\d+)\}", lambda m: text(a[int(m.group(1))]), t)})


def render(template, ctx):
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: text(evaluate(m.group(1), ctx)), text(template))


# --- The events. ------------------------------------------------------------
runs = 0


def github(event, action=None, draft=False, labels=(), label=None):
    global runs
    runs += 1
    gh = {"event_name": event, "workflow": "CI", "sha": "a" * 40, "run_id": 1000 + runs,
          "ref": "refs/heads/main", "event": {}}
    if event == "pull_request":
        gh["ref"] = "refs/pull/7/merge"
        gh["event"] = {"action": action, "pull_request": {
            "number": 7, "title": "the run-end bound is checked", "draft": draft,
            "head": {"sha": "b" * 40, "repo": {"fork": False}},
            "labels": [{"name": n} for n in labels]}}
        if label:
            gh["event"]["label"] = {"name": label}
    return gh


PR = "pull_request"
SCENARIOS = [  # what happened, what the run must be, and the event
    ("a draft opened without the label", "held", (PR, "opened", True)),
    ("a push to a draft without the label", "held", (PR, "synchronize", True, ("claimed",))),
    ("a pull request turned back into a draft", "held", (PR, "converted_to_draft", True)),
    ("the label taken off a draft", "held", (PR, "unlabeled", True, (), LABEL)),
    ("the label added to a draft", "runs", (PR, "labeled", True, (LABEL,), LABEL)),
    ("a push to a labelled draft", "runs", (PR, "synchronize", True, ("claimed", LABEL))),
    ("a push to a ready pull request", "runs", (PR, "synchronize")),
    ("a draft marked ready", "runs", (PR, "ready_for_review")),
    ("another label added to a labelled draft", "ignored",
     (PR, "labeled", True, (LABEL, "claimed"), "claimed")),
    ("another label taken off a labelled draft", "ignored",
     (PR, "unlabeled", True, (LABEL,), "claimed")),
    ("another label added to a held-back draft", "ignored",
     (PR, "labeled", True, ("claimed",), "claimed")),
    ("another label added to a ready pull request", "ignored",
     (PR, "labeled", False, ("claimed",), "claimed")),
    ("a push to main", "runs", ("push",)),
    ("a merge group", "runs", ("merge_group",)),
    ("a manual dispatch", "runs", ("workflow_dispatch",)),
]


def needs_of(job):
    needs = job.get("needs") or []
    return [needs] if isinstance(needs, str) else needs


def run_step(step, ctx):
    """Exit status, what it said and what it wrote to GITHUB_OUTPUT."""
    with tempfile.TemporaryDirectory() as tmp:
        out = os.path.join(tmp, "output")
        open(out, "w").close()
        env = {k: render(v, ctx) for k, v in (step.get("env") or {}).items()}
        ran = subprocess.run(["bash", "-e", "-c", render(step["run"], ctx)],
                             capture_output=True, text=True,
                             env={**os.environ, "GITHUB_STEP_SUMMARY": os.path.join(tmp, "summary"),
                                  "GITHUB_OUTPUT": out, **env})
        written = dict(l.split("=", 1) for l in open(out).read().splitlines() if "=" in l)
        return ran.returncode, ran.stdout + ran.stderr, written


def judge(ci_ok, gh, decided, result, code):
    """ci-ok on a run whose other jobs all ended as `result`, bar any named in it."""
    results = result if isinstance(result, dict) else {}
    needs = {n: {"result": results.get(n, "success" if results or n == "run-pipeline" else result),
                 "outputs": {}} for n in needs_of(ci_ok)}
    needs["run-pipeline"]["outputs"] = decided
    if "changes" in needs:
        needs["changes"]["outputs"] = {"code": code, "reuse": "false", "reuse_run": ""}
    ctx = {"github": gh, "needs": needs, "steps": {}}
    step = next(s for s in ci_ok["steps"] if "toJSON(needs)" in str(s.get("env", "")))
    status, said, _ = run_step(step, ctx)
    return render(ci_ok.get("name", "ci-ok"), ctx), status, said


def problems_of(doc, thorough=True):
    on, jobs, bad = doc.get("on", doc.get(True)), doc["jobs"], []
    types = (on["pull_request"] or {}).get("types") or []
    bad += [f"pull_request.types lacks `{t}`" for t in TYPES if t not in types]
    gate = jobs.get("run-pipeline")
    if gate is None:
        return bad + ["no `run-pipeline` job decides whether a run does the work"]
    if "if" in gate or needs_of(gate):
        bad.append("run-pipeline must run on every event, with no `if:` and no `needs:`")
    if gate.get("runs-on") != "ubuntu-latest":
        bad.append("run-pipeline takes one of our runners for a draft that is held back")

    for name, job in jobs.items():
        if name in ("run-pipeline", "ci-ok"):
            continue
        condition = str(job.get("if", ""))
        if "run-pipeline" not in needs_of(job) or \
                not (condition == RUN or condition.startswith(f"({RUN}) && ")):
            bad.append(f"{name} does not need run-pipeline and carry `if: {RUN}`")
        if "github.event" in condition:
            bad.append(f"{name} decides about the event itself")
    ci_ok = jobs.get("ci-ok")
    if ci_ok:
        if ci_ok.get("if") != "always()":
            bad.append("ci-ok does not carry exactly `if: always()`, so it can be skipped, "
                       "and a skipped required check passes")
        if set(needs_of(ci_ok)) != set(jobs) - {"ci-ok"}:
            bad.append("ci-ok does not need every other job")
            return bad

    decide = [s for s in gate.get("steps") or [] if s.get("id") == "decide"]
    if len(decide) != 1:
        return bad + ["run-pipeline has no one `decide` step"]
    conc = doc.get("concurrency") or {}
    ordinary = None
    for what, want, event in SCENARIOS:
        if event[0] not in on:
            continue
        gh = github(*event)
        ctx = {"github": gh, "needs": {}, "steps": {}}
        status, said, written = run_step(decide[0], ctx)
        ctx["steps"] = {"decide": {"outputs": written}}
        decided = {k: render(v, ctx) for k, v in (gate.get("outputs") or {}).items()}
        if status or decided.get("run") != ("true" if want == "runs" else "false"):
            bad.append(f"{what}: run-pipeline answers {decided} (status {status}), "
                       f"but the run must be {want}")
        group = render(conc.get("group", ""), ctx)
        if want == "ignored":
            if render(conc.get("cancel-in-progress", ""), ctx) == "true" and group == ordinary:
                bad.append(f"{what}: its run cancels the one in progress")
        elif event[0] == PR:
            if ordinary not in (None, group):
                bad.append(f"{what}: its run does not supersede the pull request's earlier one")
            ordinary = group
        if not ci_ok:
            continue
        if want == "runs":
            name, status, said = judge(ci_ok, gh, decided, "success", "true")
            if name != "ci-ok" or status:
                bad.append(f"{what}: `{name}` fails although every job succeeded: {said.strip()}")
            name, status, _ = judge(ci_ok, gh, decided, "skipped", "true")
            if name != "ci-ok" or not status:
                bad.append(f"{what}: `{name}` passes although every job was skipped")
            continue
        for result, code in (("skipped", ""), ("success", "true"), ("skipped", "false")):
            name, status, said = judge(ci_ok, gh, decided, result, code)
            if want == "held" and (name != "ci-ok" or not status or LABEL not in said):
                bad.append(f"{what}: `{name}` exits {status}; the required check must fail "
                           f"and name {LABEL}")
            if want == "ignored" and (name == "ci-ok" or status):
                bad.append(f"{what}: `{name}` exits {status}; the run decides nothing, so it "
                           "must not report as the required check, nor fail")
    if ci_ok:
        gh = github(PR, "synchronize")
        for run in ("", "maybe", "false"):  # the decision itself failed, or is garbled
            name, status, said = judge(ci_ok, gh, {"run": run} if run else {}, "success", "true")
            if name != "ci-ok" or not status:
                bad.append(f"`{name}` exits {status} when run-pipeline answered {run!r}")
        for job in needs_of(ci_ok) if thorough else ():
            for state in ("failure", "cancelled", "skipped"):
                if not judge(ci_ok, gh, {"run": "true"}, {job: state}, "true")[1]:
                    bad.append(f"ci-ok passes although {job} ended as {state}")
    return bad


problems, checked = [], {}
for path in sorted(glob.glob(".github/workflows/*.y*ml")):
    doc = yaml.safe_load(open(path)) or {}
    on = doc.get("on", doc.get(True)) or {}
    on = {on: None} if isinstance(on, str) else on if isinstance(on, dict) else dict.fromkeys(on)
    if PR not in on or set((on[PR] or {}).get("types") or ["any"]) <= {"closed"}:
        continue
    doc.pop(True, None)
    doc["on"] = on
    name = os.path.basename(path)
    checked[name] = doc
    problems += [f"{name}: {p}" for p in problems_of(doc)]
if "ci.yml" not in checked:
    problems.append("ci.yml does not run on pull requests")
elif "ci-ok" not in checked["ci.yml"]["jobs"]:
    problems.append("ci.yml has no ci-ok")
if problems:
    sys.exit("\n".join(f"FAIL  {p}" for p in dict.fromkeys(problems)))


# --- Each of these breaks one rule, and must be refused. --------------------
def step(doc, job, has):
    return next(s for s in doc["jobs"][job]["steps"] if has in str(s))


def rewrite(where, key, old, new):
    where[key] = where[key].replace(old, new)


OLD = "github.event_name != 'pull_request' || !github.event.pull_request.draft"
MUTANTS = {
    "labeled not listened for": lambda d: d["on"][PR]["types"].remove("labeled"),
    "another label read": lambda d: rewrite(step(d, "run-pipeline", "decide")["env"], "LABELLED",
                                            LABEL, "claimed"),
    "every draft run": lambda d: rewrite(step(d, "run-pipeline", "decide"), "run",
                                         "run=false", "run=true"),
    "the old draft guard on a job": lambda d: d["jobs"]["unit"].update({"if": OLD}),
    "a job that does not ask": lambda d: d["jobs"]["changes-gate"].pop("if"),
    "ci-ok skipped on a draft": lambda d: d["jobs"]["ci-ok"].update({"if": f"({RUN}) && always()"}),
    "ci-ok passing a held-back run": lambda d: rewrite(step(d, "ci-ok", "toJSON(needs)"), "run",
                                                       "exit 1", "exit 0"),
    "an ignored run reporting as ci-ok": lambda d: d["jobs"]["ci-ok"].update({"name": "ci-ok"}),
    "an ignored run in the pull request's group": lambda d: d["concurrency"].update(
        {"group": "ci-${{ github.event.pull_request.number || github.sha }}"}),
}
for name, mutate in MUTANTS.items():
    broken = copy.deepcopy(checked["ci.yml"])
    mutate(broken)
    if broken == checked["ci.yml"]:
        problems.append(f"the mutant changed nothing: {name}")
    elif not problems_of(broken, thorough=False):
        problems.append(f"the mutant is accepted: {name}")
if problems:
    sys.exit("\n".join(f"FAIL  {p}" for p in problems))

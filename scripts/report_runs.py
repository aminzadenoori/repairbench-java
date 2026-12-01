#!/usr/bin/env python3
"""What did each model do on each task, and why did it pass or fail? Readable records of the
LLM's solutions, from the files every run already keeps.

    python3 scripts/report_runs.py <runs>/<experiment> [model ...]

For every model folder (or the ones named) writes:
  <model>/<task>/SOLUTION.md   the task, what the agent did (stop reason, steps, its summary),
                               the outcome and why, failing tests or the build error, and the
                               full patch the LLM produced
  <model>/REPORT.md            one table row per task, grouped by outcome
  <model>/report.csv           the same as CSV
Raw files stay where they are in <model>/<task>/: candidate.patch, trajectory.jsonl (every
model message and tool call), agent.json, eval.log, apply.log, result.json.
"""
import csv
import json
import re
import sys
from collections import Counter
from pathlib import Path

exp = Path(sys.argv[1])
models = sys.argv[2:] or sorted(p.name for p in exp.iterdir() if p.is_dir())

OUTCOMES = {
    "resolved": "The patch fixes the bug: every fail-to-pass and pass-to-pass test passes.",
    "unresolved": "The patch builds, but some target tests still fail or it breaks other tests.",
    "build_failed": "The build with the patch fails before any test runs (compile error, a build check, or a build file it broke).",
    "patch_apply_failed": "The patch does not apply to a clean checkout of the repository.",
    "empty_patch": "The agent changed nothing.",
    "eval_no_test_results": "No test results for an infrastructure reason (kept missing, not a failure).",
    "missing_validation": "The task did not pass the gold check (not part of the benchmark).",
    "missing_candidate": "The agent produced no patch file (run failed).",
    "not_evaluated": "No result yet.",
}
STOPS = {
    "finished": "the agent called finish",
    "max_steps": "the agent used all its steps",
    "time_budget": "the agent ran out of time",
    "repetition_loop": "stopped: the same tool call repeated 10 times in a row",
    "no_tool_calls": "the model stopped calling tools",
    "context_or_request_error": "the request was rejected (context too long?)",
    "model_server_error": "the model server failed",
}
BUILD_ERR = re.compile(r"COMPILATION ERROR|Compilation failure|\.java:\[?\d+[,\]]|\.java:\d+: error:|cannot find symbol"
                       r"|> Task \S+ FAILED|Failed to execute goal|What went wrong|BUILD FAILURE|FAILURE: Build failed")


def jload(p, default=None):
    try:
        return json.loads(p.read_text())
    except (OSError, ValueError):
        return default


def text(p):
    try:
        return p.read_text(errors="replace")
    except OSError:
        return ""


def build_errors(log, n=8):
    """The decisive lines of a failed build: compiler errors and the failing goal/task."""
    keep = []
    for ln in log.splitlines():
        if BUILD_ERR.search(ln) and not re.fullmatch(r"\[ERROR\]\s*", ln.strip()):
            s = ln.strip()[:300]
            if s not in keep:
                keep.append(s)
        if len(keep) >= n:
            break
    return keep


def patch_stats(patch):
    files = re.findall(r"^\+\+\+ b/(\S+)", patch, re.M)
    add = sum(1 for ln in patch.splitlines() if ln.startswith("+") and not ln.startswith("+++"))
    rem = sum(1 for ln in patch.splitlines() if ln.startswith("-") and not ln.startswith("---"))
    return files, add, rem


for m in models:
    mdir = exp / m
    rows = []
    for td in sorted(p for p in mdir.iterdir() if p.is_dir()):
        res = jload(td / "result.json", {"outcome": "not_evaluated"})
        ag = jload(td / "agent.json", {}) or {}
        patch = text(td / "candidate.patch")
        files, add, rem = patch_stats(patch)
        outcome = res.get("outcome", "not_evaluated")
        why = OUTCOMES.get(outcome, outcome)
        detail = []
        if outcome in ("resolved", "unresolved") or res.get("f2p_total") is not None:
            if res.get("f2p_total") is not None:
                detail.append(f"fail-to-pass passed {res.get('f2p_passed')}/{res.get('f2p_total')}, "
                              f"pass-to-pass passed {res.get('p2p_passed')}/{res.get('p2p_total')}")
            if res.get("f2p_failing"):
                detail.append("still failing (target): " + ", ".join(res["f2p_failing"][:10]))
            if res.get("p2p_failing"):
                detail.append("broken by the patch: " + ", ".join(res["p2p_failing"][:10]))
        errs = build_errors(text(td / "eval.log")) if outcome in ("build_failed", "eval_no_test_results") else []
        if outcome == "patch_apply_failed":
            errs = [ln.strip() for ln in text(td / "apply.log").splitlines() if ln.strip()][:5]
        stop = ag.get("stop_reason", "")
        specific = [e for e in errs if re.search(r"\.java:|cannot find symbol|Failed to execute goal|What went wrong|> Task", e)]
        key = (specific or errs or [""])[0] if errs else (detail[-1] if outcome == "unresolved" and detail else "")
        rows.append({"task": td.name, "outcome": outcome, "counts": res.get("counts_in_pass_at_1", False),
                     "stop_reason": stop, "steps": ag.get("steps", ""), "seconds": ag.get("seconds", ""),
                     "files_changed": len(files), "lines_added": add, "lines_removed": rem,
                     "f2p": f"{res.get('f2p_passed')}/{res.get('f2p_total')}" if res.get("f2p_total") is not None else "",
                     "key_evidence": key, "summary": (ag.get("summary") or "").strip().replace("\n", " ")[:300]})

        problem = text(td / "problem_statement.md").strip()
        sol = [f"# {td.name}: {outcome}", "",
               f"**Model:** {m}  ", f"**Outcome:** `{outcome}`. {why}  ",
               "**Counts in Pass@1:** " + ("yes" if res.get("counts_in_pass_at_1") else "no (missing)"), ""]
        if detail:
            sol += ["## Tests", ""] + [f"- {d}" for d in detail] + [""]
        if errs:
            sol += ["## Why the build failed" if outcome != "patch_apply_failed" else "## Why the patch did not apply",
                    "", "```"] + errs + ["```", f"Full log: `{td / ('eval.log' if outcome != 'patch_apply_failed' else 'apply.log')}`", ""]
        sol += ["## What the agent did", "",
                f"- Stop: `{stop}` ({STOPS.get(stop, stop)}), {ag.get('steps', '?')} steps, {ag.get('seconds', '?')} s",
                f"- Tokens: {(ag.get('usage') or {}).get('prompt_tokens', '?')} prompt, "
                f"{(ag.get('usage') or {}).get('completion_tokens', '?')} completion"]
        if ag.get("calls_not_repeated"):
            sol.append(f"- Loop guard: {ag['calls_not_repeated']} repeated calls not run again")
        if ag.get("summary"):
            sol += ["- Agent's own summary:", "", "> " + ag["summary"].strip().replace("\n", "\n> ")]
        sol += ["", f"Every model message and tool call: `{td / 'trajectory.jsonl'}`", "",
                f"## The patch ({len(files)} files, +{add} -{rem})", ""]
        sol += (["```diff", patch.rstrip(), "```"] if patch.strip() else ["(empty: the agent changed nothing)"])
        if problem:
            sol += ["", "## The task (issue)", "", problem[:4000] + ("\n\n[... cut ...]" if len(problem) > 4000 else "")]
        (td / "SOLUTION.md").write_text("\n".join(sol) + "\n")

    fields = list(rows[0].keys()) if rows else []
    with open(mdir / "report.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        w.writerows(rows)
    c = Counter(r["outcome"] for r in rows)
    order = ["resolved", "unresolved", "build_failed", "patch_apply_failed", "empty_patch",
             "eval_no_test_results", "missing_candidate", "not_evaluated", "missing_validation"]
    md = [f"# {m}: what the model did on each task", "",
          ", ".join(f"{c[o]} {o}" for o in order if c[o]), "",
          "Each task folder has a SOLUTION.md (outcome and why, build errors or failing tests, the full patch) "
          "and the raw files (candidate.patch, trajectory.jsonl, eval.log).", ""]
    for o in order + sorted(set(c) - set(order)):
        group = [r for r in rows if r["outcome"] == o]
        if not group or o == "missing_validation":
            continue
        md += [f"## {o} ({len(group)})", "", f"_{OUTCOMES.get(o, o)}_", "",
               "| Task | Stop | Steps | Files | +/- | F2P | Evidence |", "|---|---|---:|---:|---|---|---|"]
        for r in group:
            ev = r["key_evidence"].replace("|", "\\|").replace("`", "'")[:200]
            md.append(f"| [{r['task']}]({r['task']}/SOLUTION.md) | {r['stop_reason']} | {r['steps']} | "
                      f"{r['files_changed']} | +{r['lines_added']} -{r['lines_removed']} | {r['f2p']} | "
                      + (f"`{ev}`" if ev else "") + " |")
        md.append("")
    (mdir / "REPORT.md").write_text("\n".join(md) + "\n")
    print(f"{m}: {len(rows)} tasks ({', '.join(f'{c[o]} {o}' for o in order if c[o])})")
    print(f"  written: {mdir}/REPORT.md, report.csv, <task>/SOLUTION.md")

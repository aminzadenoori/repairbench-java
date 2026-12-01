#!/usr/bin/env python3
"""Everything about every task in one spreadsheet: the problem, the gold patch, the gold tests,
the gold check (verdict and why), and for each model what it did and the patch it generated.

    python3 scripts/export_spreadsheet.py <out_dir> <runs>/<experiment> [model ...] [--xlsx FILE]

Default file: <runs>/<experiment>/repairbench_<experiment>.xlsx (needs openpyxl:
`pip install openpyxl`; without it a .csv per sheet is written instead).

Sheets
  Summary   gold check counts; per model: Pass@1 and the outcomes
  Tasks     one row per task of the dataset (all 250): metadata, problem statement, gold patch,
            test patch, test command, gold check (status, verdict, cause, evidence, fail-to-pass
            tests), then per model: outcome and why, agent stop reason/steps/time, tests passed,
            target tests still failing, tests broken, build error, the agent's summary, and the
            LLM-generated patch
  <model>   per model: the same model columns next to the problem and gold patch, only the
            benchmark tasks, for reading the LLM patch beside the gold patch
Cells are cut at Excel's 32,767-character limit; a cut cell says where the full text is.
"""
import csv
import json
import os
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

args = sys.argv[1:]
xlsx = None
if "--xlsx" in args:
    i = args.index("--xlsx"); xlsx = Path(args[i + 1]); del args[i:i + 2]
out, exp = Path(args[0]), Path(args[1])
models = args[2:] or sorted(p.name for p in exp.iterdir() if p.is_dir()) if exp.exists() else args[2:]
xlsx = xlsx or exp / f"repairbench_{exp.name}.xlsx"
HERE = Path(__file__).resolve().parent

# the gold check's reason per task (status, cause, evidence) comes from report_gold.py
subprocess.run([sys.executable, "-I", str(HERE / "report_gold.py"), str(out)], check=False,
               stdout=subprocess.DEVNULL)
gold = {}
if (out / "gold_report.csv").exists():
    gold = {r["instance_id"]: r for r in csv.DictReader(open(out / "gold_report.csv"))}

LIMIT = 32000


def text(p):
    try:
        return Path(p).read_text(errors="replace")
    except OSError:
        return ""


def jload(p, default=None):
    try:
        return json.loads(Path(p).read_text())
    except (OSError, ValueError):
        return default


def cut(s, where=""):
    s = "" if s is None else str(s)
    if len(s) <= LIMIT:
        return s
    return s[:LIMIT] + f"\n[... cut at {LIMIT} of {len(s)} characters; full text: {where}]"


def lst(x):
    return "\n".join(map(str, x)) if isinstance(x, (list, tuple)) else ("" if x is None else str(x))


BUILD_ERR = re.compile(r"\.java:\[?\d+[,\]]|\.java:\d+: error:|cannot find symbol|Failed to execute goal|What went wrong"
                       r"|> Task \S+ FAILED|COMPILATION ERROR|BUILD FAILURE|FAILURE: Build failed|could not be resolved")


def build_errors(log, n=10):
    keep = []
    for ln in log.splitlines():
        s = ln.strip()
        if BUILD_ERR.search(s) and not re.fullmatch(r"\[ERROR\]\s*", s) and s[:300] not in keep:
            keep.append(s[:300])
        if len(keep) >= n:
            break
    return "\n".join(keep)


def patch_stats(p):
    files = re.findall(r"^\+\+\+ b/(\S+)", p, re.M)
    add = sum(1 for ln in p.splitlines() if ln.startswith("+") and not ln.startswith("+++"))
    rem = sum(1 for ln in p.splitlines() if ln.startswith("-") and not ln.startswith("---"))
    return files, add, rem


OUTCOME_WHY = {
    "resolved": "fixes the bug: all fail-to-pass and pass-to-pass tests pass",
    "unresolved": "builds, but target tests still fail or other tests break",
    "build_failed": "the build with the patch fails before any test runs",
    "patch_apply_failed": "the patch does not apply to the repository",
    "empty_patch": "the agent changed nothing",
    "eval_no_test_results": "no test results for an infrastructure reason (missing, not a failure)",
    "missing_validation": "task not validated by the gold check (not in the benchmark)",
    "missing_candidate": "no patch file: the agent run failed",
    "not_run": "not run",
}


def model_cols(m, iid):
    d = exp / m / iid
    if not d.exists():
        return {f"{m}: outcome": "not_run", f"{m}: why": OUTCOME_WHY["not_run"]}
    res = jload(d / "result.json", {}) or {}
    ag = jload(d / "agent.json", {}) or {}
    patch = text(d / "candidate.patch")
    files, add, rem = patch_stats(patch)
    o = res.get("outcome", "not_evaluated")
    err = ""
    if o in ("build_failed", "eval_no_test_results"):
        err = build_errors(text(d / "eval.log"))
    elif o == "patch_apply_failed":
        err = "\n".join(text(d / "apply.log").strip().splitlines()[:5])
    usage = ag.get("usage") or {}
    return {
        f"{m}: outcome": o,
        f"{m}: counts in Pass@1": "yes" if res.get("counts_in_pass_at_1") else "no",
        f"{m}: why": OUTCOME_WHY.get(o, o),
        f"{m}: agent stop": ag.get("stop_reason", ""),
        f"{m}: steps": ag.get("steps", ""),
        f"{m}: seconds": ag.get("seconds", ""),
        f"{m}: tokens (prompt / completion)": f"{usage.get('prompt_tokens', '')} / {usage.get('completion_tokens', '')}" if usage else "",
        f"{m}: repeated calls blocked": ag.get("calls_not_repeated", ""),
        f"{m}: fail-to-pass passed": f"{res.get('f2p_passed')}/{res.get('f2p_total')}" if res.get("f2p_total") is not None else "",
        f"{m}: pass-to-pass passed": f"{res.get('p2p_passed')}/{res.get('p2p_total')}" if res.get("p2p_total") is not None else "",
        f"{m}: target tests still failing": lst(res.get("f2p_failing")),
        f"{m}: tests broken by the patch": lst(res.get("p2p_failing")),
        f"{m}: build / apply error": err,
        f"{m}: files changed": lst(files),
        f"{m}: lines + / -": f"+{add} -{rem}" if patch.strip() else "",
        f"{m}: agent summary": cut(ag.get("summary", "")),
        f"{m}: LLM patch": cut(patch, d / "candidate.patch"),
        f"{m}: run folder": str(d),
    }


manifest = json.load(open(out / "manifest.json"))
rows, per_model = [], {m: [] for m in models}
for t in manifest:
    iid, td = t["instance_id"], out / t["task_dir"]
    md = jload(td / "metadata.json", {}) or {}
    env, tests = md.get("environment") or {}, md.get("tests") or {}
    vj = jload(td / "validation" / "verdict.json", {}) or {}
    g = gold.get(iid, {})
    repo = md.get("repository") or t.get("repository", "")
    pr = md.get("pull_number")
    gp, tp = text(td / "gold.patch"), text(td / "test.patch")
    base = {
        "instance_id": iid,
        "repository": repo,
        "pull request": f"https://github.com/{repo}/pull/{pr}" if repo and pr else "",
        "linked issues": ", ".join(map(str, md.get("linked_issues") or [])),
        "base commit": md.get("base_commit", ""),
        "created": md.get("created_at", ""),
        "source benchmark": md.get("source_benchmark", ""),
        "JDK": env.get("jdk", ""),
        "build tool": env.get("build_tool", ""),
        "image": env.get("frozen_image", ""),
        "review flags": ", ".join(md.get("review_flags") or []),
        "gold status": g.get("status", ""),
        "gold verdict": g.get("verdict", ""),
        "gold cause": g.get("cause", ""),
        "gold why": g.get("explanation", ""),
        "gold evidence": g.get("evidence", ""),
        "gold log": g.get("log", ""),
        "fail-to-pass tests (validated)": lst(vj.get("fail_to_pass")),
        "pass-to-pass tests (count)": len(vj.get("pass_to_pass") or []) if vj else "",
        "tests failing with gold": lst(vj.get("oracle_failures")),
        "test classes": lst(tests.get("classes")),
        "test command": tests.get("test_command", ""),
        "problem statement": cut(text(td / "problem_statement.md").strip(), td / "problem_statement.md"),
        "gold files": lst((md.get("gold") or {}).get("files")),
        "gold changed lines": (md.get("gold") or {}).get("changed_lines", ""),
        "gold patch": cut(gp, td / "gold.patch"),
        "gold test patch": cut(tp, td / "test.patch"),
        "task folder": str(td),
    }
    row = dict(base)
    for m in models:
        mc = model_cols(m, iid)
        row.update(mc)
        if g.get("status") == "validated":
            per_model[m].append({k: base[k] for k in ("instance_id", "repository", "pull request", "problem statement",
                                                      "fail-to-pass tests (validated)", "gold patch", "gold test patch")}
                                | {k.split(": ", 1)[1]: v for k, v in mc.items()})
    rows.append(row)

# Summary sheet
gc = Counter(r.get("gold status") or "not_checked" for r in rows)
summary = [["Gold check", "", ""], ["status", "tasks", ""]]
summary += [[s, gc[s], ""] for s in ("validated", "gold_failed", "image_failed", "not_checked") if gc[s]]
summary += [["", "", ""], ["Model", "Pass@1 (resolved / counted)", "outcomes"]]
for m in models:
    oc = Counter(r[f"{m}: outcome"] for r in rows if r.get("gold status") == "validated")
    counted = sum(1 for r in rows if r.get("gold status") == "validated" and r.get(f"{m}: counts in Pass@1") == "yes")
    pa = f"{100 * oc['resolved'] / counted:.1f}% ({oc['resolved']} / {counted})" if counted else "n/a"
    summary.append([m, pa, ", ".join(f"{n} {o}" for o, n in oc.most_common())])
summary += [["", "", ""], ["Outcomes", "meaning", ""]] + [[o, w, ""] for o, w in OUTCOME_WHY.items()]

cols = list(dict.fromkeys(k for r in rows for k in r))
try:
    from openpyxl import Workbook
    from openpyxl.cell.cell import ILLEGAL_CHARACTERS_RE
    from openpyxl.styles import Alignment, Font, PatternFill
    from openpyxl.utils import get_column_letter
except ImportError:
    base_csv = xlsx.with_suffix("")
    for name, header, data in [("tasks", cols, [[r.get(c, "") for c in cols] for r in rows]),
                               ("summary", None, summary)]:
        with open(f"{base_csv}_{name}.csv", "w", newline="") as f:
            w = csv.writer(f)
            if header:
                w.writerow(header)
            w.writerows(data)
    print(f"openpyxl not installed (pip install openpyxl): wrote {base_csv}_tasks.csv and {base_csv}_summary.csv")
    sys.exit(0)

clean = lambda v: ILLEGAL_CHARACTERS_RE.sub("", v) if isinstance(v, str) else v
FILL = {"resolved": "C6EFCE", "unresolved": "FFEB9C", "build_failed": "F8CBAD", "patch_apply_failed": "F8CBAD",
        "empty_patch": "D9D9D9", "validated": "C6EFCE", "gold_failed": "F8CBAD", "image_failed": "D9D9D9"}
WIDE = ("problem statement", "gold patch", "gold test patch", "LLM patch", "agent summary", "gold evidence",
        "build / apply error", "gold why", "why")


def sheet(wb, title, header, data, color_cols=()):
    ws = wb.create_sheet(title[:31])
    ws.append(header)
    for r in data:
        ws.append([clean(v) for v in r])
    for c in ws[1]:
        c.font = Font(bold=True, color="FFFFFF")
        c.fill = PatternFill("solid", fgColor="305496")
        c.alignment = Alignment(wrap_text=True, vertical="top")
    for j, h in enumerate(header, 1):
        ws.column_dimensions[get_column_letter(j)].width = 60 if any(h.endswith(w) for w in WIDE) else 22
    for row in ws.iter_rows(min_row=2):
        for c in row:
            c.alignment = Alignment(vertical="top", wrap_text=False)
    for j, h in enumerate(header, 1):
        if h in color_cols or h.endswith(": outcome") or h == "outcome":
            for (c,) in ws.iter_rows(min_row=2, min_col=j, max_col=j):
                if c.value in FILL:
                    c.fill = PatternFill("solid", fgColor=FILL[c.value])
    ws.freeze_panes = "B2"
    ws.auto_filter.ref = ws.dimensions
    return ws


wb = Workbook()
wb.remove(wb.active)
ws = wb.create_sheet("Summary")
for r in summary:
    ws.append([clean(v) for v in r])
for r in (1, 5):
    ws.cell(row=r, column=1).font = Font(bold=True)
for c in ("A", "B", "C"):
    ws.column_dimensions[c].width = 45
for r in ws.iter_rows():
    if r[0].value in ("status", "Model", "Outcomes"):
        for c in r:
            c.font = Font(bold=True)
sheet(wb, "Tasks", cols, [[r.get(c, "") for c in cols] for r in rows], color_cols=("gold status",))
for m in models:
    if per_model[m]:
        h = list(per_model[m][0].keys())
        sheet(wb, m, h, [[r.get(c, "") for c in h] for r in per_model[m]])
xlsx.parent.mkdir(parents=True, exist_ok=True)
wb.save(xlsx)
print(f"{len(rows)} tasks, models: {', '.join(models) or '(none)'}")
print(f"written: {xlsx}")

#!/usr/bin/env python3
"""Why is each task in or out of the benchmark? One line per task of the dataset (all 250),
with the reason in words and the evidence (the decisive error line, or the tests).

    python3 scripts/report_gold.py <out_dir>

Writes <out_dir>/GOLD_REPORT.md (grouped, readable) and <out_dir>/gold_report.csv (one row per
task: instance_id, repository, status, verdict, cause, explanation, evidence, log).

status:  validated     the gold patch fixes the bug: in the benchmark
         gold_failed   the gold check ran but the task is not usable (verdict says why)
         image_failed  the task's image could not be used (pull, caches, build tool)
         not_checked   no gold check and no image check result yet
Read from: <out>/eval_logs/<id>_result.json, <task>/validation/ (verdict.json, oracle-*.json,
base-*.json, oracle-*-1.log), <out>/image_check/<id>.json and .log.
"""
import csv
import glob
import json
import os
import re
import sys

out = sys.argv[1]
tasks = json.load(open(f"{out}/manifest.json"))

VERDICTS = {
    "valid_fail_to_pass": "The gold patch makes the new tests pass and they fail without it, the same in every repetition.",
    "bug_not_reproduced": "The new tests already pass WITHOUT the fix, so they cannot tell a fix from no fix.",
    "oracle_failed": "With the gold patch some tests still fail or error.",
    "oracle_no_test_results": "With the gold patch the build produced no test results (the tests never ran).",
    "unstable": "The test results differ between the repetitions (flaky tests).",
    "validation_error": "The validation produced no verdict (e.g. the task has no test command).",
}
# kind of failure in a build log: (cause, explanation, pattern)
CAUSES = [
    ("offline: dependency not in cache", "A dependency or plugin the build needs is not in the offline cache.",
     r"Could not resolve|Could not transfer|offline mode|not been downloaded|Could not find artifact|Could not GET"
     r"|Could not download|No cached version|Non-resolvable|Failure to find"),
    ("compile error", "The code does not compile.",
     r"COMPILATION ERROR|Compilation failure|compileJava FAILED|compileTestJava FAILED|cannot find symbol|\.java:\d+: error:"),
    ("wrong JDK", "The build needs a different Java version than the image provides.",
     r"UnsupportedClassVersion|invalid target release|release version \d+ not supported|class file major version"
     r"|Unsupported class file|requires Java|toolchain"),
    ("out of memory", "The build ran out of memory or was killed.", r"OutOfMemoryError|Killed|exit code 137"),
    ("no tests matched", "The test command selected no tests.",
     r"No tests to run|No tests found|No tests were executed|No tests matching|did not match any"),
    ("build tool missing", "Maven/Gradle is not available in the image.",
     r"mvn: command not found|gradlew: No such file|command not found"),
    ("build check failed", "A build check (enforcer, checkstyle, license, rat...) stopped the build before the tests.",
     r"enforcer|checkstyle|Checkstyle|apache-rat|license-maven|spotless|PluginResolutionException"),
    ("timeout", "The build timed out.", r"timed out|Timeout"),
    ("test failures", "Tests ran and failed.", r"Tests run:.*Failures: [1-9]|Tests run:.*Errors: [1-9]|tests completed, \d+ failed"),
]
IMAGE_CAUSES = [
    ("image not public (403)", "The image registry refuses the download (HTTP 403: the image is private or does not exist).",
     r"403 Forbidden"),
    ("image not found", "The image does not exist in the registry.", r"manifest unknown|not found"),
    ("rate limited", "The registry rate-limited the download.", r"toomanyrequests|429"),
    ("disk full", "No disk space for the image.", r"no space left|quota"),
]


def read(path):
    try:
        return open(path, errors="replace").read()
    except OSError:
        return ""


def line_of(text, pattern):
    """The first log line matching the pattern, or else the first meaningful error line."""
    lines = text.splitlines()
    for ln in lines:
        if re.search(pattern, ln):
            return ln.strip()[:300]
    for ln in lines:
        s = re.sub(r"^\[ERROR\]\s*", "", ln.strip())
        if ("[ERROR]" in ln or "FAILED" in ln or "FATAL" in ln) and len(s) > 15:
            return ln.strip()[:300]
    return ""


def classify(text, causes):
    for cause, expl, pat in causes:
        if re.search(pat, text):
            return cause, expl, line_of(text, pat)
    return ("other", "See the log.", line_of(text, r"$^")) if text.strip() else ("no log", "No log was written.", "")


def tests(names, n=5):
    names = list(names)
    return ", ".join(names[:n]) + (f" (+{len(names) - n} more)" if len(names) > n else "")


rows = []
for t in tasks:
    iid, td = t["instance_id"], f"{out}/{t['task_dir']}"
    V = f"{td}/validation"
    row = {"instance_id": iid, "repository": t.get("repository", "?"), "status": "", "verdict": "", "cause": "",
           "explanation": "", "evidence": "", "log": ""}
    try:
        r = json.load(open(f"{out}/eval_logs/{iid}_result.json"))
        r = r[0] if isinstance(r, list) else r
    except (OSError, ValueError, IndexError):
        r = None
    if r is None:
        img = {}
        try:
            img = json.load(open(f"{out}/image_check/{iid}.json"))
        except (OSError, ValueError):
            pass
        if img and not img.get("ok"):
            log = f"{out}/image_check/{iid}.log"
            text = read(log)
            failed = img.get("failed") or "?"
            if failed == "image_present":
                cause, expl, ev = classify(text, IMAGE_CAUSES)
                if cause in ("other", "no log"):
                    cause, expl = "image not pulled", "The image could not be downloaded."
            elif failed == "caches_ready":
                cause, expl, ev = "caches not extracted", "The Maven/Gradle caches could not be taken from the image.", line_of(text, r"$^")
            elif failed == "build_tool":
                cause, expl, ev = "build tool missing", "Maven/Gradle is not on the image's PATH.", line_of(text, r"command not found")
            else:
                cause, expl, ev = f"image check: {failed}", f"The image check failed at '{failed}'.", line_of(text, r"$^")
            row.update(status="image_failed", verdict=f"image:{failed}", cause=cause, explanation=expl, evidence=ev, log=log)
        else:
            row.update(status="not_checked", explanation="No gold check result yet.")
        rows.append(row)
        continue

    v = r.get("verdict", "?")
    vj = {}
    try:
        vj = json.load(open(f"{V}/verdict.json"))
    except (OSError, ValueError):
        pass
    logs = sorted(glob.glob(f"{V}/oracle-*-1.log"))
    log = logs[0] if logs else ""
    row.update(verdict=v, log=log or V, explanation=VERDICTS.get(v, v))
    if v == "valid_fail_to_pass":
        f2p = vj.get("fail_to_pass", r.get("fail_to_pass", []))
        row.update(status="validated", cause="ok",
                   evidence=f"{len(f2p)} fail-to-pass: {tests(f2p, 3)}; {len(vj.get('pass_to_pass', []))} pass-to-pass")
    else:
        row["status"] = "gold_failed"
        if v == "oracle_no_test_results":
            cause, expl, ev = classify(read(log), CAUSES)
            row.update(cause=cause, explanation=f"{VERDICTS[v]} {expl}", evidence=ev)
        elif v == "oracle_failed":
            bad = vj.get("oracle_failures", r.get("oracle_failures", []))
            if bad:
                row.update(cause="tests fail with the gold patch", evidence=f"failing with gold: {tests(bad)}")
            else:   # failed before any test result
                cause, expl, ev = classify(read(log), CAUSES)
                row.update(cause=cause, explanation=f"{VERDICTS[v]} {expl}", evidence=ev)
        elif v == "bug_not_reproduced":
            row.update(cause="tests pass without the fix",
                       evidence=f"{len(vj.get('pass_to_pass', []))} tests pass on base and with gold; 0 fail-to-pass")
        elif v == "unstable":
            prof = vj.get("jdk") or "*"
            runs = [json.load(open(p)) for p in sorted(glob.glob(f"{V}/oracle-{prof}-[0-9]*.json"))]
            diff = sorted({k for a in runs for b in runs for k in set(a) | set(b) if a.get(k) != b.get(k)})
            row.update(cause="flaky tests", evidence=f"differs between repetitions: {tests(diff)}" if diff else
                       "the base runs differ between repetitions")
        else:
            text = read(log)
            if not glob.glob(f"{V}/*.log"):
                try:
                    cmd = json.load(open(f"{td}/metadata.json"))["tests"].get("test_command")
                except (OSError, ValueError, KeyError):
                    cmd = None
                row.update(cause="no test command" if not cmd else "no validation log",
                           evidence="the task's metadata.json has no tests.test_command" if not cmd
                           else f"no logs in {V}")
            else:
                cause, expl, ev = classify(text, CAUSES)
                row.update(cause=cause, evidence=ev)
    rows.append(row)

fields = ["instance_id", "repository", "status", "verdict", "cause", "explanation", "evidence", "log"]
with open(f"{out}/gold_report.csv", "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields)
    w.writeheader()
    w.writerows(rows)

order = ["validated", "gold_failed", "image_failed", "not_checked"]
by = {s: [r for r in rows if r["status"] == s] for s in order}
md = ["# Gold check: why each task is in or out", "",
      f"{len(rows)} tasks: " + ", ".join(f"{len(by[s])} {s}" for s in order), "",
      "Columns: verdict of the gold check; cause in a few words; evidence = the decisive log line or the tests.",
      "Full logs: the path in gold_report.csv. Verdicts:", ""]
md += [f"- `{k}`: {e}" for k, e in VERDICTS.items()]
for s in ["gold_failed", "image_failed", "not_checked"]:
    if not by[s]:
        continue
    md += ["", f"## {s} ({len(by[s])})", "", "| Task | Verdict | Cause | Evidence |", "|---|---|---|---|"]
    for r in sorted(by[s], key=lambda r: (r["cause"], r["instance_id"])):
        ev = r["evidence"].replace("|", "\\|").replace("`", "'")
        md.append(f"| {r['instance_id']} | {r['verdict']} | {r['cause']} | `{ev}` |" if ev else
                  f"| {r['instance_id']} | {r['verdict']} | {r['cause']} | |")
md += ["", f"## validated ({len(by['validated'])})", "", "| Task | Fail-to-pass tests |", "|---|---|"]
md += [f"| {r['instance_id']} | {r['evidence']} |" for r in sorted(by["validated"], key=lambda r: r["instance_id"])]
open(f"{out}/GOLD_REPORT.md", "w").write("\n".join(md) + "\n")
print(f"{len(rows)} tasks: " + ", ".join(f"{len(by[s])} {s}" for s in order))
print(f"written: {out}/GOLD_REPORT.md and {out}/gold_report.csv")

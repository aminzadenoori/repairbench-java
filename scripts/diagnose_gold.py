#!/usr/bin/env python3
"""Why did gold checks fail? Groups the not-resolved tasks by repository and by the error
found in their build/test log (the first ORACLE run: base + gold patch + tests).

    python3 scripts/diagnose_gold.py <out_dir> [verdict ...]     (default: every failed verdict)
    python3 scripts/diagnose_gold.py "$OUT" oracle_no_test_results

Prints one line per (repository, verdict, kind of error) with a count and an example log.
"""
import collections
import glob
import json
import re
import sys

out = sys.argv[1]
only = set(sys.argv[2:])
tasks = {t["instance_id"]: t for t in json.load(open(f"{out}/manifest.json"))}
PATTERNS = [
    ("offline: dependency not in cache", r"Could not resolve|Could not transfer|offline mode|not been downloaded"
                                         r"|Could not find artifact|Could not GET|Could not download|No cached version"),
    ("compile error", r"COMPILATION ERROR|compileJava FAILED|compileTestJava FAILED|cannot find symbol"),
    ("wrong JDK", r"UnsupportedClassVersion|invalid target release|release version \d+ not supported"
                  r"|class file major version|Unsupported class file|requires Java|toolchain"),
    ("out of memory", r"OutOfMemoryError|Killed|exit code 137"),
    ("no tests matched", r"No tests to run|No tests found|No tests were executed|No tests matching"),
    ("build tool missing", r"mvn: command not found|gradlew: No such file|command not found|not found in PATH"),
    ("permission / read-only", r"Permission denied|Read-only file system"),
    ("timeout", r"timed out|Timeout"),
    ("plugin / enforcer", r"enforcer|maven-surefire-plugin.*(failed|error)|PluginResolutionException"),
]
count, example = collections.Counter(), {}
for iid, t in tasks.items():
    try:
        r = json.load(open(f"{out}/eval_logs/{iid}_result.json"))
        r = r[0] if isinstance(r, list) else r
    except (OSError, ValueError, IndexError):
        continue
    v = r.get("verdict")
    if r.get("resolved") or (only and v not in only):
        continue
    logs = sorted(glob.glob(f"{out}/{t['task_dir']}/validation/oracle-*-1.log"))
    text = open(logs[0], errors="replace").read() if logs else ""
    kind = next((k for k, p in PATTERNS if re.search(p, text)), "other" if text.strip() else "empty or no log")
    key = (t.get("repository", "?"), v, kind)
    count[key] += 1
    example.setdefault(key, logs[0] if logs else f"(no log) {out}/{t['task_dir']}/validation/")
if not count:
    print("no failed gold checks found (has run_gold.sh written out/eval_logs/*_result.json?)")
for (repo, v, kind), n in sorted(count.items()):
    print(f"{n:4}  {repo:32} {v:24} {kind:34} e.g. {example[(repo, v, kind)]}")

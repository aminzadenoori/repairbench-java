#!/usr/bin/env python3
"""Summarize the image check (scripts/check_task_image.sh) over all tasks.

    python3 summarize_image_check.py <out_dir> [--allow-failures]

Writes <out>/image_check/summary.json and <out>/images_ok.txt (the tasks whose image passed),
prints counts per check and per repository, and exits 1 if any task failed or has no result
yet, so the benchmark is not started on broken images (scripts/run_benchmark.sh). With
--allow-failures it exits 0 as long as at least one image passed: the benchmark then runs on
the passing ones only.
"""
import json
import sys
from collections import Counter, defaultdict
from pathlib import Path

out = Path(sys.argv[1])
allow = "--allow-failures" in sys.argv[2:]
manifest = {t["instance_id"]: t for t in json.loads((out / "manifest.json").read_text())}
results = {}
for f in sorted((out / "image_check").glob("*.json")):
    if f.name == "summary.json":
        continue
    r = json.loads(f.read_text())
    results[r["instance_id"]] = r

passed = sorted(i for i, r in results.items() if r["ok"])
failed = sorted(i for i, r in results.items() if not r["ok"])
missing = sorted(set(manifest) - set(results))
by_check = Counter(results[i]["failed"] for i in failed)
per_repo = defaultdict(Counter)
for i in manifest:
    repo = manifest[i].get("repository", "?")
    per_repo[repo]["passed" if i in passed else "failed" if i in failed else "missing"] += 1

(out / "images_ok.txt").write_text("".join(i + "\n" for i in passed))
summary = {"tasks": len(manifest), "passed": len(passed), "failed": len(failed), "missing": len(missing),
           "failed_at": dict(by_check), "failed_tasks": failed, "missing_tasks": missing,
           "per_repository": {k: dict(v) for k, v in sorted(per_repo.items())}}
(out / "image_check" / "summary.json").write_text(json.dumps(summary, indent=1))

print(f"image check: {len(passed)} passed, {len(failed)} failed, {len(missing)} not checked, of {len(manifest)}")
for check, n in by_check.most_common():
    print(f"  failed at {check}: {n}")
for repo, c in sorted(per_repo.items()):
    print(f"  {repo:40} " + "  ".join(f"{k} {v}" for k, v in sorted(c.items())))
for i in failed[:20]:
    print(f"  FAILED {i}: {results[i]['failed']}  (log: {out}/image_check/{i}.log)")
print(f"passing tasks: {out}/images_ok.txt")

if failed or missing:
    if allow and passed:
        print("some images failed; continuing with the passing ones (--allow-failures)")
        sys.exit(0)
    print("NOT ALL IMAGES WORK: fix them (or rerun with --allow-failures) before the benchmark")
    sys.exit(1)
print("ALL IMAGES WORK")

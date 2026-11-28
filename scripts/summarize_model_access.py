#!/usr/bin/env python3
"""Did every task image reach every model? (results of scripts/check_model_access.sh)

    python3 summarize_model_access.py <out_dir> <model> [<model> ...]

Reads <out>/model_access/<model>/*.json for the tasks in <out>/images_ok.txt (else all tasks),
prints one line per model, writes <out>/model_access/summary.json, and exits 1 unless every
image reached every model, so the benchmark does not start (scripts/run_benchmark.sh).
"""
import json
import sys
from pathlib import Path

out, models = Path(sys.argv[1]), sys.argv[2:]
ok_list = out / "images_ok.txt"
if ok_list.exists() and ok_list.read_text().strip():
    tasks = ok_list.read_text().split()
else:
    tasks = [t["instance_id"] for t in json.loads((out / "manifest.json").read_text())]
summary, all_ok = {}, True
for m in models:
    d = out / "model_access" / m
    rs = {p.stem: json.loads(p.read_text()) for p in d.glob("*.json")} if d.is_dir() else {}
    passed = [t for t in tasks if rs.get(t, {}).get("ok")]
    failed = [t for t in tasks if t in rs and not rs[t]["ok"]]
    missing = [t for t in tasks if t not in rs]
    via = {}
    for t in passed:
        via[rs[t]["via"]] = via.get(rs[t]["via"], 0) + 1
    summary[m] = {"passed": len(passed), "failed": failed, "missing": missing, "via": via}
    all_ok &= not failed and not missing
    print(f"{m:24} {len(passed)}/{len(tasks)} images reach it"
          f"  ({', '.join(f'{k} {v}' for k, v in sorted(via.items())) or '-'})"
          + (f"  FAILED {len(failed)}" if failed else "") + (f"  NOT CHECKED {len(missing)}" if missing else ""))
    for t in failed[:10]:
        print(f"    FAILED {t}: {rs[t].get('detail')}  (log: {d}/{t}.log)")
(out / "model_access").mkdir(exist_ok=True)
(out / "model_access" / "summary.json").write_text(json.dumps(summary, indent=1))
if not all_ok:
    print("NOT EVERY IMAGE REACHES EVERY MODEL: the benchmark will not start")
    sys.exit(1)
print(f"ALL {len(tasks)} IMAGES REACH ALL {len(models)} MODELS")

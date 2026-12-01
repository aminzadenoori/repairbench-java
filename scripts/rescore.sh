#!/usr/bin/env bash
# Score every run of one model again from its existing eval.log / eval_tests.json, without a new
# agent run or build (e.g. after a change to the scoring rules in evaluate_candidate.sh).
#   scripts/rescore.sh <out_dir> <runs>/<experiment>/<model>
# Runs that were never built (missing_validation, missing_candidate, patch_apply_failed,
# empty_patch) are left as they are. Prints old -> new outcome counts.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$(cd "${1:?out_dir}" && pwd); M=$(cd "${2:?<runs>/<experiment>/<model>}" && pwd)
python3 -I - "$OUT/manifest.json" "$M" <<'PY' | while read -r td run; do
import json, sys, pathlib
m = {t["instance_id"]: t["task_dir"] for t in json.load(open(sys.argv[1]))}
for d in sorted(pathlib.Path(sys.argv[2]).iterdir()):
    if d.is_dir() and (d / "eval.log").exists() and d.name in m:
        print(pathlib.Path(sys.argv[1]).parent / m[d.name], d)
PY
  old=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("outcome"))' "$run/result.json" 2>/dev/null || echo none)
  new=$(RB_RESCORE=1 "$HERE/evaluate_candidate.sh" "$td" "$run" "${IMAGES:-.}" "${CACHE:-.}" | tail -1)
  echo "$old -> $new"
done | sort | uniq -c

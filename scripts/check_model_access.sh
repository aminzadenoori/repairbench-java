#!/usr/bin/env bash
# Does every task image reach the running vLLM server? For each task, start its image
# sealed exactly like the agent's container (--network none --containall, the model's socket
# folder at /rb/sock, the agent code at /rb/agent) and ask the model one short question
# through the same forwarder the agent uses (agent/in_container.sh --ping).
#
#   [RB_RUNTIME=frozen|built] scripts/check_model_access.sh <out_dir> <images_dir> <cache_dir> \
#                                                             <model-name> <model-socket> [task_list]
# task_list: instance ids, one per line (default: out/images_ok.txt, else every task).
# PARALLEL (default 8) images are checked at once. Images without python3 >= 3.7 cannot run
# the forwarder; the agent then runs on the host (run_agent.sh fallback), so for them the
# host's access is checked instead and recorded as "via": "host_fallback".
# Writes <out_dir>/model_access/<model>/<instance_id>.json; exit 0 only if every task passed.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export RB_RUNTIME=${RB_RUNTIME:-frozen}
. "$HERE/lib.sh"

if [[ ${1:-} == --one ]]; then    # internal: one task
  shift; OUT=$1 IMAGES=$2 CACHE=$3 MODEL=$4 SOCK=$5 ID=$6
  D=$OUT/model_access/$MODEL; RES=$D/$ID.json; LOG=$D/$ID.log
  TD=$(python3 -I -c 'import json,sys; print({t["instance_id"]: t["task_dir"] for t in json.load(open(sys.argv[1]))}.get(sys.argv[2], ""))' "$OUT/manifest.json" "$ID")
  T=$OUT/$TD
  if [[ $RB_RUNTIME == frozen ]]; then IMG=$(image_for "$IMAGES" frozen "$T")
  else IMG=$(image_for "$IMAGES" "$(jdk_profiles "$T" "$IMAGES" | head -1)" "$T"); fi
  SEALED=(apptainer exec --net --network none --containall --no-home --pwd /
          --bind "$HERE/../agent:/rb/agent:ro" --bind "$(dirname "$SOCK"):/rb/sock" "$IMG")
  VIA=container; OK=false; ANSWER=""
  if [[ -z $TD || ! -s $IMG ]]; then
    VIA=none; ANSWER='{"error": "no image"}'
  elif ! "${SEALED[@]}" python3 -I -c 'import sys, asyncio; sys.exit(sys.version_info < (3, 7))' >"$LOG" 2>&1; then
    VIA=host_fallback        # the agent will run on the host for this image
    ANSWER=$(curl -s --max-time 600 --unix-socket "$SOCK" http://localhost/v1/chat/completions \
      -H 'Content-Type: application/json' \
      -d "{\"model\":\"$MODEL\",\"max_tokens\":32,\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the single word OK.\"}]}" 2>>"$LOG")
    python3 -I -c 'import json,sys; m=json.loads(sys.argv[1])["choices"][0]["message"]; sys.exit(0 if (m.get("role") == "assistant" or m.get("content") or m.get("reasoning_content") or m.get("reasoning") or m.get("tool_calls")) else 1)' "$ANSWER" 2>>"$LOG" && OK=true
    ANSWER=$(python3 -I -c 'import json,sys; print(json.dumps({"raw": sys.argv[1][:200]}))' "$ANSWER")
  else
    ANSWER=$(timeout 900 "${SEALED[@]}" bash /rb/agent/in_container.sh "/rb/sock/$(basename "$SOCK")" 8000 -- --ping "$MODEL" 2>>"$LOG" | tail -1)
    python3 -I -c 'import json,sys; sys.exit(0 if json.loads(sys.argv[1]).get("ok") else 1)' "$ANSWER" 2>>"$LOG" && OK=true
  fi
  [[ -n $ANSWER ]] || ANSWER='{}'
  python3 -I - "$RES" "$ID" "$MODEL" "$IMG" "$VIA" "$OK" "$ANSWER" <<'EOF'
import json, sys
res, iid, model, img, via, ok, answer = sys.argv[1:8]
try: detail = json.loads(answer)
except Exception: detail = {"raw": answer[:200]}
json.dump({"instance_id": iid, "model": model, "image": img, "via": via, "ok": ok == "true",
           "detail": detail}, open(res, "w"), indent=1)
EOF
  [[ $OK == true ]] && echo "  ok    $ID ($VIA)" || echo "  FAIL  $ID ($VIA)  log: $LOG"
  [[ $OK == true ]]
  exit
fi

OUT=$(cd "${1:?out_dir}" && pwd); IMAGES=${2:?images_dir}; CACHE=${3:?cache_dir}
MODEL=${4:?model-name}; SOCK=${5:?model socket}; LIST=${6:-}
[[ -S $SOCK ]] || die "no model socket at $SOCK"
[[ -n $LIST ]] || { [[ -s $OUT/images_ok.txt ]] && LIST=$OUT/images_ok.txt; }
mkdir -p "$OUT/model_access/$MODEL"
if [[ -n $LIST ]]; then IDS=$(grep . "$LIST")
else IDS=$(python3 -I -c 'import json,sys; print("\n".join(t["instance_id"] for t in json.load(open(sys.argv[1]))))' "$OUT/manifest.json"); fi
echo "model $MODEL: checking $(grep -c . <<<"$IDS") images, ${PARALLEL:-8} at a time"
printf '%s\n' "$IDS" | xargs -P "${PARALLEL:-8}" -I{} "$HERE/check_model_access.sh" --one "$OUT" "$IMAGES" "$CACHE" "$MODEL" "$SOCK" {}
STATUS=$?
python3 -I - "$OUT/model_access/$MODEL" <<'EOF'
import json, sys
from pathlib import Path
rs = [json.loads(p.read_text()) for p in Path(sys.argv[1]).glob("*.json")]
ok = [r for r in rs if r["ok"]]
via = {}
for r in ok: via[r["via"]] = via.get(r["via"], 0) + 1
print(f"{len(ok)} of {len(rs)} images reach the model ({', '.join(f'{k}: {v}' for k, v in sorted(via.items()))})")
EOF
exit $STATUS

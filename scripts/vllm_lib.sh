#!/usr/bin/env bash
# Shared by scripts/slurm_check_model_access.sh and scripts/run_all_models.sh (source it after
# scripts/env.sh). One vLLM server at a time, in its sealed Apptainer container (serve_model.sh).
#
#   vllm_start <model> [tp]   start it in the background; sets SOCK VINST VLOG VLLM_PID RUN_ID
#   vllm_wait                 wait until it answers on its socket (max 40 min); 1 if it died
#   vllm_test <model> <tp> [task_list]
#                             the model test, on the running server; prints each step, writes
#                             logs/model-test-<model>-<id>.json; returns 0 only if all passed:
#                               vllm_sealed       the vLLM container cannot reach the internet
#                               tensor_parallel   vLLM runs with tensor_parallel_size = tp
#                               all_gpus_loaded   every GPU it was given holds >= 50% memory
#                               model_answers     one question gets an answer
#                               images_reach_model every task image, sealed like the agent's
#                                                 container, gets an answer through the agent's proxy
#   vllm_stop                 stop the server and remove its socket

vllm_start() {
  local model=$1 tp=${2:-}
  [[ -n $tp ]] || tp=$(scripts/models.py get "$model" tensor_parallel)
  RUN_ID=$(scripts/new_id.sh)
  SOCK=/tmp/$USER-rb/$RUN_ID/vllm.sock
  VINST=rbvllm_$RUN_ID
  VLOG=logs/vllm-$model-$RUN_ID.log
  mkdir -p logs
  scripts/serve_model.sh "$model" "$SOCK" "$tp" "$VINST" >"$VLOG" 2>&1 &
  VLLM_PID=$!
  echo "vLLM: $model on $tp GPU(s) [${CUDA_VISIBLE_DEVICES:-all}], log $VLOG"
}

vllm_ready() { curl -sf --unix-socket "$SOCK" http://localhost/v1/models >/dev/null 2>&1; }

vllm_wait() {
  local i
  for i in $(seq 1 160); do
    vllm_ready && { echo "vLLM ready after $(( (i - 1) * 15 / 60 )) min"; return 0; }
    kill -0 "$VLLM_PID" 2>/dev/null || break
    (( i % 4 == 0 )) && echo "  ... still loading ($(( i * 15 / 60 )) min): $(grep -v '^\s*$' "$VLOG" | tail -1 | cut -c1-150)"
    sleep 15
  done
  vllm_ready && return 0
  echo "vLLM did not start. Last lines of $VLOG:"; tail -40 "$VLOG" | cut -c1-250
  return 1
}

vllm_stop() {
  kill "$VLLM_PID" 2>/dev/null || true
  apptainer instance stop "$VINST" >/dev/null 2>&1 || true
  wait "$VLLM_PID" 2>/dev/null || true
  rm -rf "$(dirname "$SOCK")"
}

vllm_test() {
  local model=$1 tp=$2 tasks=${3:-}
  local report=logs/model-test-$model-$RUN_ID.json
  local steps=() line idx used total pct loaded=0 detail="" answer
  _step() { steps+=("$1=$2"); echo "  $([[ $2 == ok* ]] && echo 'OK  ' || echo 'FAIL') $1: $2"; }

  if apptainer exec "instance://$VINST" python3 -c "import socket; socket.create_connection(('huggingface.co', 443), 10)" >/dev/null 2>&1 \
     || apptainer exec "instance://$VINST" python3 -c "import socket; socket.create_connection(('140.82.112.3', 443), 10)" >/dev/null 2>&1; then
    _step vllm_sealed "FAIL: the vLLM container can reach the internet"
  else _step vllm_sealed ok; fi

  if grep -Eq "tensor_parallel_size(=|': )$tp\b" "$VLOG"; then _step tensor_parallel "ok ($tp)"
  else _step tensor_parallel "FAIL: the log does not show tensor_parallel_size=$tp"; fi

  local sel=(); [[ -n ${CUDA_VISIBLE_DEVICES:-} ]] && sel=(-i "$CUDA_VISIBLE_DEVICES")
  while IFS=, read -r idx used total; do
    pct=$(( used * 100 / total )); detail+="GPU$idx ${pct}% "
    (( pct >= 50 )) && loaded=$((loaded + 1))
  done < <(nvidia-smi "${sel[@]}" --query-gpu=index,memory.used,memory.total --format=csv,noheader,nounits | tr -d ' ' | head -n "$tp")
  if (( loaded == tp )); then _step all_gpus_loaded "ok ($detail)"
  else _step all_gpus_loaded "FAIL: only $loaded of $tp GPUs hold part of the model ($detail)"; fi

  answer=$(python3 -I - "$SOCK" "$model" <<'EOF'
import http.client, json, socket, sys
class C(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX); self.sock.settimeout(600); self.sock.connect(sys.argv[1])
c = C("localhost")
c.request("POST", "/v1/chat/completions", json.dumps({"model": sys.argv[2], "max_tokens": 32,
          "messages": [{"role": "user", "content": "Reply with the single word OK."}]}), {"Content-Type": "application/json"})
m = json.loads(c.getresponse().read())["choices"][0]["message"]
print((m.get("content") or m.get("reasoning_content") or "").strip()[:60] or ("tool call" if m.get("tool_calls") else ""))
EOF
) || answer=""
[[ -n $answer ]] && _step model_answers "ok ($answer)" || _step model_answers "FAIL: no answer"

  rm -rf "$OUT/model_access/$model"
  if RB_RUNTIME=${RB_RUNTIME:-frozen} scripts/check_model_access.sh "$OUT" "$IMAGES" "$CACHE" "$model" "$SOCK" "$tasks"; then
    _step images_reach_model "ok ($(ls "$OUT/model_access/$model"/*.json 2>/dev/null | wc -l) images)"
  else
    _step images_reach_model "FAIL: see python3 scripts/summarize_model_access.py \$OUT $model"
  fi

  python3 -I - "$report" "$model" "$tp" "$(hostname)" "${CUDA_VISIBLE_DEVICES:-}" "${steps[@]}" <<'EOF'
import json, sys
out, model, tp, node, gpus, *steps = sys.argv[1:]
s = dict(x.split("=", 1) for x in steps)
json.dump({"model": model, "tensor_parallel": int(tp), "node": node, "gpus": gpus, "steps": s,
           "ok": bool(s) and all(v.startswith("ok") for v in s.values())}, open(out, "w"), indent=1)
EOF
  if printf '%s\n' "${steps[@]}" | grep -q '=FAIL'; then echo "MODEL TEST FAILED: $model ($report)"; return 1; fi
  echo "MODEL TEST PASSED: $model on $tp GPU(s), every image reaches it ($report)"
}

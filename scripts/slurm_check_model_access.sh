#!/bin/bash
# Test for ONE model, as a Slurm job on its GPUs (scripts/run_benchmark.sh runs this for the
# models ONE AFTER THE OTHER, so only one vLLM server runs at a time):
#   1. start the model in the sealed vLLM container (scripts/serve_model.sh: Apptainer,
#      --network none, socket file), on all the GPUs the model needs (tensor parallel)
#   2. the vLLM container has no internet
#   3. the model really runs across all its GPUs: vLLM reports tensor_parallel_size = N, and
#      EVERY GPU of the job holds a large part of the model (>= 50% of its memory)
#   4. every task image, started sealed exactly like the agent's container, gets an answer from
#      the model through the agent's own proxy (scripts/check_model_access.sh)
# Then the server is stopped.
#
#   sbatch --export=ALL,MODEL=qwen3-coder-next-fp8 --gres=gpu:h200:2 scripts/slurm_check_model_access.sh
# --gres must ask for the model's GPU count (scripts/models.py get <model> tensor_parallel).
# Results: logs/model-test-<model>-<id>.json and out/model_access/<model>/<instance_id>.json;
# the job fails unless every step passed.
#
#SBATCH --account=aqua_login
#SBATCH --job-name=rb-access
#SBATCH --partition=gpuq
#SBATCH --gres=gpu:h200:1
#SBATCH --cpus-per-task=16
#SBATCH --mem=128G
#SBATCH --time=06:00:00
#SBATCH --output=logs/%x-%j.out
set -euo pipefail
command -v apptainer >/dev/null || { echo "apptainer not found on $(hostname)"; exit 1; }
cd "${SLURM_SUBMIT_DIR:-$HOME/repairbench-java}"
mkdir -p logs
source scripts/env.sh
export APPTAINER_TMPDIR=/tmp/$USER/apptainer-tmp && mkdir -p "$APPTAINER_TMPDIR"

MODEL=${MODEL:?set MODEL, e.g. --export=ALL,MODEL=gemma-4-31b-it}
TP=${TP:-$(scripts/models.py get "$MODEL" tensor_parallel)}
RUN_ID=$(scripts/new_id.sh)
SOCK=/tmp/$USER-rb/$RUN_ID/vllm.sock
VINST=rbvllm_$RUN_ID
VLOG=logs/vllm-$MODEL-$RUN_ID.log
REPORT=logs/model-test-$MODEL-$RUN_ID.json
STEPS=()                                        # name=ok|FAIL detail
step() { STEPS+=("$1=$2"); echo "  $([[ $2 == ok* ]] && echo 'OK  ' || echo 'FAIL') $1: $2"; }
report() {
  python3 -I - "$REPORT" "$MODEL" "$TP" "$(hostname)" "${CUDA_VISIBLE_DEVICES:-}" "${STEPS[@]}" <<'EOF'
import json, sys
out, model, tp, node, gpus, *steps = sys.argv[1:]
s = dict(x.split("=", 1) for x in steps)
json.dump({"model": model, "tensor_parallel": int(tp), "node": node, "gpus": gpus, "steps": s,
           "ok": bool(s) and all(v.startswith("ok") for v in s.values())}, open(out, "w"), indent=1)
EOF
}
echo "node $(hostname)  model $MODEL  tensor-parallel $TP  GPUs ${CUDA_VISIBLE_DEVICES:-<unset>}"
nvidia-smi -L

# 1. start the sealed vLLM container on the model's GPUs
scripts/serve_model.sh "$MODEL" "$SOCK" "$TP" "$VINST" >"$VLOG" 2>&1 &
VLLM=$!
trap 'report; kill $VLLM 2>/dev/null || true; apptainer instance stop "$VINST" >/dev/null 2>&1 || true; rm -rf "$(dirname "$SOCK")"' EXIT
ready() { curl -sf --unix-socket "$SOCK" http://localhost/v1/models >/dev/null 2>&1; }
for _ in $(seq 1 160); do                       # up to 40 minutes to load the weights
  ready && break
  kill -0 $VLLM 2>/dev/null || break
  sleep 15
done
if ! ready; then
  step vllm_starts "FAIL: see $VLOG"; echo "last lines of $VLOG:"; tail -40 "$VLOG" | cut -c1-250; exit 1
fi
step vllm_starts "ok ($VLOG)"

# 2. the vLLM container has no internet
if apptainer exec "instance://$VINST" python3 -c "import socket; socket.create_connection(('huggingface.co', 443), 10)" >/dev/null 2>&1 \
   || apptainer exec "instance://$VINST" python3 -c "import socket; socket.create_connection(('140.82.112.3', 443), 10)" >/dev/null 2>&1; then
  step vllm_sealed "FAIL: the vLLM container can reach the internet"; exit 1
fi
step vllm_sealed ok

# 3. the model runs across all its GPUs
if grep -Eq "tensor_parallel_size(=|': )$TP\b" "$VLOG"; then step tensor_parallel "ok ($TP)"
else step tensor_parallel "FAIL: the log does not show tensor_parallel_size=$TP"; fi
SEL=(); [[ -n ${CUDA_VISIBLE_DEVICES:-} ]] && SEL=(-i "$CUDA_VISIBLE_DEVICES")
LOADED=0; DETAIL=""
while IFS=, read -r idx used total; do
  pct=$(( used * 100 / total )); DETAIL+="GPU$idx ${pct}% "
  (( pct >= 50 )) && LOADED=$((LOADED + 1))
done < <(nvidia-smi "${SEL[@]}" --query-gpu=index,memory.used,memory.total --format=csv,noheader,nounits | tr -d ' ' | head -n "$TP")
if (( LOADED == TP )); then step all_gpus_loaded "ok ($DETAIL)"
else step all_gpus_loaded "FAIL: only $LOADED of $TP GPUs hold part of the model ($DETAIL)"; fi
ANSWER=$(python3 -I - "$SOCK" "$MODEL" <<'EOF'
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
) || ANSWER=""
[[ -n $ANSWER ]] && step model_answers "ok ($ANSWER)" || step model_answers "FAIL: no answer"

# 4. every task image reaches it, sealed, through the agent's proxy
rm -rf "$OUT/model_access/$MODEL"
if RB_RUNTIME=${RB_RUNTIME:-frozen} scripts/check_model_access.sh "$OUT" "$IMAGES" "$CACHE" "$MODEL" "$SOCK" "${TASKS:-}"; then
  step images_reach_model "ok ($(ls "$OUT/model_access/$MODEL"/*.json 2>/dev/null | wc -l) images)"
else
  step images_reach_model "FAIL: see python3 scripts/summarize_model_access.py \$OUT $MODEL"
fi

printf '%s\n' "${STEPS[@]}" | grep -q '=FAIL' && { echo "MODEL TEST FAILED: $REPORT"; exit 1; }
echo "MODEL TEST PASSED: $MODEL on $TP GPU(s), every image reaches it ($REPORT)"

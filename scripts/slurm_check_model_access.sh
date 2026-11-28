#!/bin/bash
# Test for ONE model, as a Slurm job: start its vLLM server (plain `vllm serve`, no
# container, no internet: its own network namespace), then check that EVERY task image, started sealed like the agent's container,
# gets an answer from it (scripts/check_model_access.sh), then stop the server.
# scripts/run_benchmark.sh runs this for the models ONE AFTER THE OTHER (one vLLM at a time).
#
#   sbatch --export=ALL,MODEL=gemma-4-31b-it --gres=gpu:h200:1 scripts/slurm_check_model_access.sh
# --gres must ask for the model's GPU count (scripts/models.py get <model> tensor_parallel).
# Results: out/model_access/<model>/<instance_id>.json; the job fails unless all images passed.
#
#SBATCH --account=aqua_login
#SBATCH --job-name=rb-access
#SBATCH --partition=gpuq
#SBATCH --gres=gpu:h200:1
#SBATCH --cpus-per-task=16
#SBATCH --mem=64G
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
VLOG=logs/vllm-$MODEL-$RUN_ID.log
echo "node $(hostname)  model $MODEL  tensor-parallel $TP"; nvidia-smi -L

scripts/serve_model.sh "$MODEL" "$SOCK" "$TP" >"$VLOG" 2>&1 &
VLLM=$!
trap 'kill $VLLM 2>/dev/null || true; wait $VLLM 2>/dev/null || true; rm -rf "$(dirname "$SOCK")"' EXIT
ready() { curl -sf --unix-socket "$SOCK" http://localhost/v1/models >/dev/null 2>&1; }
for _ in $(seq 1 240); do                      # up to 60 minutes to load (and maybe download) the weights
  ready && break
  kill -0 $VLLM 2>/dev/null || { echo "vLLM exited:"; tail -40 "$VLOG"; exit 1; }
  sleep 15
done
ready || { echo "vLLM not ready after 60 min:"; tail -40 "$VLOG"; exit 1; }
cp "$(dirname "$SOCK")/vllm-selftest.json" "logs/vllm-selftest-$MODEL-$RUN_ID.json"
python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["vllm_network_sealed"] else 1)' \
  "logs/vllm-selftest-$MODEL-$RUN_ID.json" || { echo "ABORT: vLLM can reach the internet"; exit 1; }
echo "vLLM ready: $MODEL on $SOCK, no internet"

rm -rf "$OUT/model_access/$MODEL"              # a fresh result for this server
RB_RUNTIME=${RB_RUNTIME:-frozen} scripts/check_model_access.sh "$OUT" "$IMAGES" "$CACHE" "$MODEL" "$SOCK" "${TASKS:-}"

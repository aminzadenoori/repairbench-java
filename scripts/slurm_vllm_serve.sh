#!/bin/bash
# A long-running vLLM server for one model as its own Slurm job: plain `vllm serve` from the
# venv, no container. Agent jobs (scripts/slurm_run_model.sh with VLLM_URL=...) on any node
# then use it, through their own bridge, while their agent containers stay sealed.
#
#   sbatch --export=ALL,MODEL=qwen3-coder-next-fp8 --gres=gpu:h200:2 scripts/slurm_vllm_serve.sh
# --gres must ask for the model's GPU count (scripts/models.py get <model> tensor_parallel).
# The server's address is written to logs/vllm-<model>-<jobid>.url as soon as it answers:
#   VLLM_URL=$(cat logs/vllm-qwen3-coder-next-fp8-<jobid>.url)
#
# vLLM listens on the node's network (RB_VLLM_HOST=0.0.0.0) on a free port, so agent jobs on
# other nodes can reach it. Anyone on the cluster network who knows the port can too: stop
# the job (scancel) when the experiment is done.
#
#SBATCH --account=aqua_login
#SBATCH --job-name=vllm_serve
#SBATCH --partition=gpuq
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=16
#SBATCH --mem=32G
#SBATCH --gres=gpu:h200:2
#SBATCH --time=04-04:00:00
#SBATCH --output=logs/vllm_serve_out_%x_%j.log
set -euo pipefail
cd "${SLURM_SUBMIT_DIR:-$HOME/repairbench-java}"
mkdir -p logs
source scripts/env.sh >/dev/null
MODEL=${MODEL:?set MODEL, e.g. --export=ALL,MODEL=qwen3-coder-next-fp8}

pwd; hostname; date
export RB_VLLM_HOST=0.0.0.0
export RB_VLLM_PORT=${RB_VLLM_PORT:-$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("", 0)); print(s.getsockname()[1])')}
URLFILE=logs/vllm-$MODEL-${SLURM_JOB_ID:-local}.url
NODE=$(hostname)

scripts/serve_model.sh "$MODEL" auto "${TP:-}" &
SERVER=$!
trap 'kill $SERVER 2>/dev/null || true; rm -f "$URLFILE"' EXIT
until curl -sf "http://127.0.0.1:$RB_VLLM_PORT/v1/models" >/dev/null 2>&1; do
  kill -0 $SERVER 2>/dev/null || { echo "vLLM exited"; exit 1; }
  sleep 15
done
echo "http://$NODE:$RB_VLLM_PORT/v1" > "$URLFILE"
echo "vLLM ready: $(cat "$URLFILE")   (address in $URLFILE)"
wait $SERVER
date

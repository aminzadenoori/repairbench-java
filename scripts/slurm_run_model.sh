#!/bin/bash
# Stages 2+3 for ONE model as a Slurm job on the Foundry GPU nodes: start vLLM (plain
# `vllm serve` from the venv, no container) on the allocated GPUs, wait until it answers,
# run agent + evaluation over a task list in sealed containers, stop vLLM.
# Results go to $RUNS/$RB_EXPERIMENT/<model>/; without RB_EXPERIMENT the job makes a new unique
# one (printed at the top of its log). Resubmit with the same RB_EXPERIMENT to resume:
# finished tasks are skipped.
#
#   sbatch --export=ALL,MODEL=qwen3-coder-next-fp8 --gres=gpu:h200:2 scripts/slurm_run_model.sh
#   sbatch --export=ALL,MODEL=gemma-4-31b-it       --gres=gpu:h200:1 scripts/slurm_run_model.sh
# --gres must ask for the model's GPU count: scripts/models.py get <model> tensor_parallel
# (or set TP). scripts/run_benchmark.sh submits these for you, after the image check.
#
# Using a vLLM server that already runs (scripts/slurm_vllm_serve.sh): give its address and
# no GPUs, e.g.  sbatch --export=ALL,MODEL=...,VLLM_URL=$(cat logs/vllm-<model>-<job>.url) \
#                       --gres=none scripts/slurm_run_model.sh
# Optional: RB_EXPERIMENT=<name> (default: a new <user>_<timestamp>_<random>),
#           TASKS=<file with instance ids> (default: out/validated_tasks.txt),
#           WORKERS=<agents in parallel against the one vLLM server> (default 4)
#
#SBATCH --account=aqua_login
#SBATCH --job-name=rb-model
#SBATCH --partition=gpuq
#SBATCH --gres=gpu:h200:1         # the Foundry needs the GPU type (aiq partition: gpu:b200:N)
#SBATCH --cpus-per-task=32
#SBATCH --mem=256G
#SBATCH --time=24:00:00
#SBATCH --output=logs/%x-%j.out
set -euo pipefail

command -v apptainer >/dev/null || { echo "apptainer not found on $(hostname)"; exit 1; }   # on the PATH, no module needed

cd "${SLURM_SUBMIT_DIR:-$HOME/repairbench-java}"
mkdir -p logs
source scripts/env.sh
export APPTAINER_TMPDIR=/tmp/$USER/apptainer-tmp && mkdir -p "$APPTAINER_TMPDIR"

MODEL=${MODEL:?set MODEL, e.g. --export=ALL,MODEL=qwen3-coder-next-fp8}
TP=${TP:-$(scripts/models.py get "$MODEL" tensor_parallel)}
TASKS=${TASKS:-$OUT/validated_tasks.txt}
# vLLM runs on this node outside any container, on a TCP port of its own; a bridge makes it
# answer on a socket file too. Every agent container is sealed (--network none), mounts that
# socket's folder and reaches the model through its own forwarder at 127.0.0.1:8000.
# Unique names (scripts/new_id.sh: <user>_<timestamp>_<random>) for this job's server,
# and for the experiment folder unless RB_EXPERIMENT names one (same name = resume / add a model).
RUN_ID=$(scripts/new_id.sh)
SOCK=/tmp/$USER-rb/$RUN_ID/vllm.sock
VLOG=logs/vllm-$MODEL-$RUN_ID.log
export RB_EXPERIMENT=${RB_EXPERIMENT:-$(scripts/new_id.sh)}
echo "experiment $RB_EXPERIMENT  ->  results in $RUNS/$RB_EXPERIMENT/$MODEL/   (job ${SLURM_JOB_ID:-local}, run id $RUN_ID)"
echo "node $(hostname)  model $MODEL  tasks $(grep -c . "$TASKS")"

if [[ -n ${VLLM_URL:-} ]]; then                 # a server that already runs elsewhere
  echo "using the running vLLM server $VLLM_URL"
  scripts/connect_model.sh "$VLLM_URL" "$SOCK" >"$VLOG" 2>&1 &
else
  echo "starting vLLM here: tensor-parallel $TP"; nvidia-smi -L
  scripts/serve_model.sh "$MODEL" "$SOCK" "$TP" >"$VLOG" 2>&1 &
fi
VLLM=$!
trap 'kill $VLLM 2>/dev/null || true; wait $VLLM 2>/dev/null || true; rm -rf "$(dirname "$SOCK")"' EXIT

ready() { curl -sf --unix-socket "$SOCK" http://localhost/v1/models >/dev/null 2>&1; }
for _ in $(seq 1 240); do                      # up to 60 minutes to load (and maybe download) the weights
  ready && break
  kill -0 $VLLM 2>/dev/null || { echo "vLLM exited:"; tail -40 "$VLOG"; exit 1; }
  sleep 15
done
ready || { echo "vLLM not ready after 60 min:"; tail -40 "$VLOG"; exit 1; }
SERVED=$(curl -s --unix-socket "$SOCK" http://localhost/v1/models | python3 -I -c 'import json,sys; print(" ".join(m["id"] for m in json.load(sys.stdin)["data"]))')
[[ " $SERVED " == *" $MODEL "* ]] || { echo "the server answers as '$SERVED', not $MODEL"; exit 1; }
echo "vLLM ready: $MODEL via $SOCK ($(cat "$(dirname "$SOCK")/vllm.url"))"

# WORKERS agents share the one vLLM server: the task list is split into WORKERS parts and
# each part runs in its own process (each builds Java, so keep WORKERS <= cpus / 8).
WORKERS=${WORKERS:-4}
PARTS=$(mktemp -d)
split -n "l/$WORKERS" "$TASKS" "$PARTS/part_"
for P in "$PARTS"/part_*; do
  [[ -s $P ]] || continue
  RB_RUNTIME=${RB_RUNTIME:-frozen} scripts/run_experiment.sh \
    "$MODEL" "$SOCK" "$P" "$OUT" "$IMAGES" "$CACHE" "$RUNS" \
    >"logs/agents-$MODEL-$RUN_ID-$(basename "$P").log" 2>&1 &
done
wait
python3 -I scripts/summarize.py "$OUT" "$RUNS/$RB_EXPERIMENT"
echo "experiment $RB_EXPERIMENT done: $RUNS/$RB_EXPERIMENT/STATS.md"

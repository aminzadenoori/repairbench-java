#!/bin/bash
# Test for ONE model: start it in the sealed vLLM container on all the GPUs it needs, then
# check (scripts/vllm_lib.sh: vllm_test) that the container has no internet, the model really
# runs across all its GPUs, it answers, and EVERY task image, started sealed like the agent's
# container, reaches it through the agent's proxy. Then stop it.
# Works as a Slurm job (sbatch) or interactively inside srun:
#   MODEL=gemma-4-31b-it TASKS=$PWD/one.txt bash scripts/slurm_check_model_access.sh
#   sbatch --export=ALL,MODEL=qwen3-coder-next-fp8 --gres=gpu:h200:2 scripts/slurm_check_model_access.sh
# To test AND run the benchmark for every model, one at a time: scripts/run_all_models.sh
#
#SBATCH --account=aqua_login
#SBATCH --job-name=rb-access
#SBATCH --partition=gpuq
#SBATCH --gres=gpu:h200:1
#SBATCH --cpus-per-task=16
#SBATCH --mem=128G
#SBATCH --time=06:00:00
#SBATCH --output=logs/%x-%j.out
set -uo pipefail
command -v apptainer >/dev/null || { echo "apptainer not found on $(hostname)"; exit 1; }
cd "${SLURM_SUBMIT_DIR:-$HOME/repairbench-java}"
mkdir -p logs
source scripts/env.sh
source scripts/vllm_lib.sh
export APPTAINER_TMPDIR=/tmp/$USER/apptainer-tmp && mkdir -p "$APPTAINER_TMPDIR"

MODEL=${MODEL:?set MODEL, e.g. MODEL=gemma-4-31b-it}
TP=${TP:-$(scripts/models.py get "$MODEL" tensor_parallel)}
echo "node $(hostname)  model $MODEL  tensor-parallel $TP  GPUs ${CUDA_VISIBLE_DEVICES:-<unset>}"
nvidia-smi -L

vllm_start "$MODEL" "$TP"
trap vllm_stop EXIT
if ! vllm_wait; then echo "  FAIL vllm_starts"; exit 1; fi
echo "  OK   vllm_starts: ok ($VLOG)"
vllm_test "$MODEL" "$TP" "${TASKS:-}"

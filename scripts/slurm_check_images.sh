#!/bin/bash
# Image check of all tasks as a Slurm array: one element per task (line of out/manifest.json),
# offline, no GPU. Pulls missing images first, then checks that each one starts sealed, has no
# internet, and has Java and the task's build tool (scripts/check_task_image.sh).
#   sbatch scripts/slurm_check_images.sh                   # all 250, at most 20 at a time
#   sbatch --array=1-10 scripts/slurm_check_images.sh      # only the first ten
# Then: python3 scripts/summarize_image_check.py "$OUT"    (or let scripts/run_benchmark.sh do it)
#
#SBATCH --account=aqua_login
#SBATCH --job-name=rb-imgcheck
#SBATCH --partition=gpuq
#SBATCH --array=1-250%20
#SBATCH --cpus-per-task=4
#SBATCH --mem=16G
#SBATCH --time=01:00:00
#SBATCH --output=logs/%x-%A_%a.out
set -euo pipefail
command -v apptainer >/dev/null || { echo "apptainer not found on $(hostname)"; exit 1; }
cd "${SLURM_SUBMIT_DIR:-$HOME/repairbench-java}"
mkdir -p logs
source scripts/env.sh
export APPTAINER_TMPDIR=/tmp/$USER/apptainer-tmp && mkdir -p "$APPTAINER_TMPDIR"

K=${SLURM_ARRAY_TASK_ID:?run with sbatch --array}
ID=$(python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); k=int(sys.argv[2]); print(m[k-1]["instance_id"] if k <= len(m) else "")' "$OUT/manifest.json" "$K")
[[ -n $ID ]] || { echo "no task $K in $OUT/manifest.json"; exit 0; }
echo "array element $K -> $ID on $(hostname)"
scripts/check_task_image.sh "$OUT" "$IMAGES" "$CACHE" "$ID"

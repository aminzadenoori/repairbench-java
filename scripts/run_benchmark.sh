#!/bin/bash
# The whole benchmark from the login node, in a safe order, as Slurm jobs that wait for each
# other (sbatch --dependency):
#   1. image check of every task          (scripts/slurm_check_images.sh, array)
#   2. its summary: STOP here unless every image works (scripts/summarize_image_check.py)
#   3. gold check of every task           (scripts/slurm_gold.sh, array)      [skip: RB_SKIP_GOLD=1]
#   4. its score -> out/validated_tasks.txt (scripts/score_gold.py)
#   5. one job per model of the round     (scripts/slurm_run_model.sh), all in ONE experiment
# If a step fails, the later jobs are cancelled by Slurm (--kill-on-invalid-dep=yes).
#
#   scripts/run_benchmark.sh                 round 1 models (configs/models.json)
#   scripts/run_benchmark.sh --dry-run       print the sbatch commands, submit nothing
#   MODELS="gemma-4-31b-it" scripts/run_benchmark.sh      only these models
#   ROUND=2 scripts/run_benchmark.sh         the later models
# Knobs: RB_EXPERIMENT (default <user>_<timestamp>_<random>, printed), RB_ALLOW_IMAGE_FAILURES=1
#        (run on the passing images only), RB_SKIP_GOLD=1 (use the existing validated_tasks.txt),
#        PARTITION (gpuq), GPU_TYPE (h200), ACCOUNT (aqua_login), WORKERS (4), TIME (24:00:00).
set -euo pipefail
cd "$(dirname "$0")/.."
DRY=0; [[ ${1:-} == --dry-run ]] && DRY=1
source scripts/env.sh >/dev/null
mkdir -p logs

ROUND=${ROUND:-1}
MODELS=${MODELS:-$(scripts/models.py list "$ROUND" | tr '\n' ' ')}
PARTITION=${PARTITION:-gpuq}; GPU_TYPE=${GPU_TYPE:-h200}; ACCOUNT=${ACCOUNT:-aqua_login}
export RB_EXPERIMENT=${RB_EXPERIMENT:-$(scripts/new_id.sh)}
N=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$OUT/manifest.json")
COMMON=(--account="$ACCOUNT" --partition="$PARTITION" --kill-on-invalid-dep=yes --parsable)

submit() {  # submit <description> <sbatch args...> -> prints the job id
  local what=$1; shift
  if (( DRY )); then
    echo "sbatch $*" >&2; echo "JOB[$what]"
  else
    local id; id=$(sbatch "$@"); echo "  $what: job $id" >&2; echo "$id"
  fi
}
wrap() {  # a small step on a CPU node, in this repo, with env.sh
  echo "cd $PWD && source scripts/env.sh >/dev/null && $*"
}

echo "benchmark: $N tasks, models: $MODELS, experiment: $RB_EXPERIMENT"
[[ -n ${MODELS// /} ]] || { echo "no models for round $ROUND" >&2; exit 2; }
for M in $MODELS; do scripts/models.py get "$M" name >/dev/null; done      # unknown model: stop now

# 1-2. image check, then its summary (which fails unless all images work)
ALLOW=""; [[ ${RB_ALLOW_IMAGE_FAILURES:-0} == 1 ]] && ALLOW=--allow-failures
J1=$(submit "image check (array 1-$N)" "${COMMON[@]}" --array="1-$N%20" scripts/slurm_check_images.sh)
J2=$(submit "image check summary" "${COMMON[@]}" --dependency="afterany:$J1" --job-name=rb-imgcheck-sum \
     --cpus-per-task=1 --mem=2G --time=00:15:00 --output=logs/%x-%j.out \
     --wrap="$(wrap python3 -I scripts/summarize_image_check.py "\$OUT" $ALLOW)")
TASKLIST=$OUT/validated_tasks.txt
LAST=$J2

# 3-4. gold check (only the tasks whose image works), then its score
if [[ ${RB_SKIP_GOLD:-0} != 1 ]]; then
  J3=$(submit "gold check (array 1-$N)" "${COMMON[@]}" --dependency="afterok:$J2" --array="1-$N%20" scripts/slurm_gold.sh)
  J4=$(submit "gold check score" "${COMMON[@]}" --dependency="afterany:$J3" --job-name=rb-gold-score \
       --cpus-per-task=1 --mem=2G --time=00:15:00 --output=logs/%x-%j.out \
       --wrap="$(wrap "python3 -I scripts/score_gold.py \"\$OUT\" && test -s \"\$OUT/validated_tasks.txt\"")")
  LAST=$J4
fi

# The models run on tasks that passed BOTH the image check and the gold check.
J5=$(submit "task list" "${COMMON[@]}" --dependency="afterok:$LAST" --job-name=rb-tasklist \
     --cpus-per-task=1 --mem=1G --time=00:05:00 --output=logs/%x-%j.out \
     --wrap="$(wrap "grep -Fxf \"\$OUT/images_ok.txt\" \"$TASKLIST\" > \"\$OUT/benchmark_tasks.txt\" && test -s \"\$OUT/benchmark_tasks.txt\"")")

# 5. the models, all in one experiment
for M in $MODELS; do
  G=$(scripts/models.py get "$M" tensor_parallel)
  submit "model $M ($G GPU)" "${COMMON[@]}" --dependency="afterok:$J5" --job-name="rb-$M" \
    --gres="gpu:$GPU_TYPE:$G" --time="${TIME:-24:00:00}" \
    --export="ALL,MODEL=$M,TP=$G,WORKERS=${WORKERS:-4},RB_EXPERIMENT=$RB_EXPERIMENT,TASKS=$OUT/benchmark_tasks.txt" \
    scripts/slurm_run_model.sh >/dev/null
done

echo "$RB_EXPERIMENT" > logs/benchmark-experiment.txt
cat <<EOF
submitted. Follow with:  squeue -u \$USER
  image check result:  python3 scripts/summarize_image_check.py "\$OUT"
  results (when done): $RUNS/$RB_EXPERIMENT/STATS.md
If the image check fails, the later jobs are cancelled: fix the images, then run this again
(passed checks and finished gold checks are skipped). Same experiment again: RB_EXPERIMENT=$RB_EXPERIMENT
EOF

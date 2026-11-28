#!/bin/bash
# The whole benchmark from the login node, as Slurm jobs that wait for each other. Only ONE
# vLLM server runs at a time: the models go one after the other, each job asking only for
# its own model's GPUs.
#
#   TEST (must pass before anything else runs)
#   1. image check of every task           scripts/slurm_check_images.sh (array, no GPU)
#   2. summary: stop unless every image works                 scripts/summarize_image_check.py
#   3. for each model IN TURN: start its vLLM, check that every image, started sealed like the
#      agent's container, gets an answer from it, stop        scripts/slurm_check_model_access.sh
#   4. summary: stop unless every image reached every model   scripts/summarize_model_access.py
#   BENCHMARK
#   5. gold check of every task (array) + its score -> validated_tasks.txt   [skip: RB_SKIP_GOLD=1]
#   6. for each model IN TURN: agents + evaluation on the tasks that passed   scripts/slurm_run_model.sh
# A failed step cancels everything after it (--kill-on-invalid-dep=yes).
#
#   scripts/run_benchmark.sh               test, then benchmark (round 1 models)
#   scripts/run_benchmark.sh --test-only   only the test (steps 1-4)
#   scripts/run_benchmark.sh --dry-run     print the sbatch commands, submit nothing
#   MODELS="gemma-4-31b-it" ...            only these models;   ROUND=2 ...  the later models
# Knobs: RB_EXPERIMENT (default <user>_<timestamp>_<random>), RB_ALLOW_IMAGE_FAILURES=1 (go on
#        with the images that work), RB_SKIP_GOLD=1, PARTITION (gpuq), GPU_TYPE (h200),
#        ACCOUNT (aqua_login), WORKERS (4), TIME (24:00:00 per model).
set -euo pipefail
cd "$(dirname "$0")/.."
DRY=0; TEST_ONLY=0
for a in "$@"; do
  case $a in --dry-run) DRY=1 ;; --test-only) TEST_ONLY=1 ;; *) echo "unknown option $a" >&2; exit 2 ;; esac
done
source scripts/env.sh >/dev/null
mkdir -p logs

ROUND=${ROUND:-1}
MODELS=${MODELS:-$(scripts/models.py list "$ROUND" | tr '\n' ' ')}
PARTITION=${PARTITION:-gpuq}; GPU_TYPE=${GPU_TYPE:-h200}; ACCOUNT=${ACCOUNT:-aqua_login}
export RB_EXPERIMENT=${RB_EXPERIMENT:-$(scripts/new_id.sh)}
N=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$OUT/manifest.json")
COMMON=(--account="$ACCOUNT" --partition="$PARTITION" --kill-on-invalid-dep=yes --parsable)
SMALL=(--cpus-per-task=1 --mem=2G --time=00:15:00 --output=logs/%x-%j.out)

submit() {  # submit <description> <sbatch args...> -> prints the job id
  local what=$1; shift
  if (( DRY )); then echo "sbatch $*" >&2; echo "JOB[$what]"
  else local id; id=$(sbatch "$@"); echo "  $what: job $id" >&2; echo "$id"; fi
}
wrap() { echo "cd $PWD && source scripts/env.sh >/dev/null && $*"; }

[[ -n ${MODELS// /} ]] || { echo "no models for round $ROUND" >&2; exit 2; }
for M in $MODELS; do scripts/models.py get "$M" name >/dev/null; done      # unknown model: stop now
echo "tasks: $N   models, one at a time: $MODELS   experiment: $RB_EXPERIMENT"

# ---- TEST
ALLOW=""; [[ ${RB_ALLOW_IMAGE_FAILURES:-0} == 1 ]] && ALLOW=--allow-failures
J=$(submit "image check (array 1-$N)" "${COMMON[@]}" --array="1-$N%20" scripts/slurm_check_images.sh)
J=$(submit "image check summary" "${COMMON[@]}" --dependency="afterany:$J" --job-name=rb-imgcheck-sum "${SMALL[@]}" \
    --wrap="$(wrap python3 -I scripts/summarize_image_check.py "\$OUT" $ALLOW)")
DEP="afterok:$J"
for M in $MODELS; do                           # one vLLM at a time: each waits for the one before
  G=$(scripts/models.py get "$M" tensor_parallel)
  J=$(submit "access test $M ($G GPU)" "${COMMON[@]}" --dependency="$DEP" --job-name="rb-access-$M" \
      --gres="gpu:$GPU_TYPE:$G" --export="ALL,MODEL=$M,TP=$G" scripts/slurm_check_model_access.sh)
  DEP="afterany:$J"                            # the next model runs even if this one failed: see every result
done
TEST_OK=$(submit "access test summary" "${COMMON[@]}" --dependency="$DEP" --job-name=rb-access-sum "${SMALL[@]}" \
    --wrap="$(wrap python3 -I scripts/summarize_model_access.py "\$OUT" $MODELS)")

if (( TEST_ONLY )); then
  echo "test submitted (squeue -u \$USER). Results: python3 scripts/summarize_image_check.py \"\$OUT\";" \
       "python3 scripts/summarize_model_access.py \"\$OUT\" $MODELS"
  exit 0
fi

# ---- BENCHMARK (only if the test passed)
LAST=$TEST_OK
if [[ ${RB_SKIP_GOLD:-0} != 1 ]]; then
  J=$(submit "gold check (array 1-$N)" "${COMMON[@]}" --dependency="afterok:$LAST" --array="1-$N%20" scripts/slurm_gold.sh)
  LAST=$(submit "gold check score" "${COMMON[@]}" --dependency="afterany:$J" --job-name=rb-gold-score "${SMALL[@]}" \
      --wrap="$(wrap "python3 -I scripts/score_gold.py \"\$OUT\" && test -s \"\$OUT/validated_tasks.txt\"")")
fi
LAST=$(submit "task list" "${COMMON[@]}" --dependency="afterok:$LAST" --job-name=rb-tasklist "${SMALL[@]}" \
    --wrap="$(wrap "grep -Fxf \"\$OUT/images_ok.txt\" \"\$OUT/validated_tasks.txt\" > \"\$OUT/benchmark_tasks.txt\" && test -s \"\$OUT/benchmark_tasks.txt\"")")
DEP="afterok:$LAST"
for M in $MODELS; do                           # one vLLM at a time again
  G=$(scripts/models.py get "$M" tensor_parallel)
  J=$(submit "benchmark $M ($G GPU)" "${COMMON[@]}" --dependency="$DEP" --job-name="rb-$M" \
      --gres="gpu:$GPU_TYPE:$G" --time="${TIME:-24:00:00}" \
      --export="ALL,MODEL=$M,TP=$G,WORKERS=${WORKERS:-4},RB_EXPERIMENT=$RB_EXPERIMENT,TASKS=$OUT/benchmark_tasks.txt" \
      scripts/slurm_run_model.sh)
  DEP="afterany:$J"
done

echo "$RB_EXPERIMENT" > logs/benchmark-experiment.txt
cat <<EOF
submitted. Follow with:  squeue -u \$USER
  test results:  python3 scripts/summarize_image_check.py "\$OUT"
                 python3 scripts/summarize_model_access.py "\$OUT" $MODELS
  results:       $RUNS/$RB_EXPERIMENT/STATS.md (after the last model)
If the test fails, the benchmark jobs are cancelled: fix it, then run this again (passed image
checks and finished gold checks are skipped). Same experiment again: RB_EXPERIMENT=$RB_EXPERIMENT
EOF

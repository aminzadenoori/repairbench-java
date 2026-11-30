#!/bin/bash
# The whole benchmark INTERACTIVELY, on one GPU node, one model at a time. Run it inside an
# srun with as many GPUs as the largest model needs (2 for round 1), best inside tmux so a
# lost connection does not stop it:
#
#   tmux new -s rb                                             # on the login node
#   srun --account=aqua_login --partition=gpuq --gres=gpu:h200:2 --cpus-per-task=32 \
#        --mem=256G --time=4-00:00:00 --pty bash
#   cd ~/repairbench-java && source scripts/env.sh
#   export RB_EXPERIMENT=replicate-round1
#   scripts/run_all_models.sh                                  # (detach: Ctrl-b d; back: tmux a -t rb)
#
# Steps, with everything printed as it happens:
#   1. image check of every task (skips the ones that passed before); STOP unless all work
#   2. for each model (round 1 by default), ONE AT A TIME:
#        a. start it in the sealed vLLM container on the GPUs it needs
#        b. the model test: no internet, all its GPUs loaded, it answers, every image reaches it;
#           if it fails, this model is skipped (the others still run)
#        c. the benchmark on the same server: agent + evaluation for every task, WORKERS at a
#           time, into $RUNS/$RB_EXPERIMENT/<model>/   (finished tasks are skipped on a rerun)
#        d. stop vLLM; next model
#   3. summary of all models: $RUNS/$RB_EXPERIMENT/STATS.md
#
# Knobs: MODELS="a b" (default: round 1) or ROUND=2; TASKS=<file of instance ids> (default:
#   the tasks whose image works, and that passed the gold check if out/validated_tasks.txt
#   exists); WORKERS (default: cpus / 8, at least 1); RB_EXPERIMENT (default: a new unique
#   name, printed); RB_ALLOW_IMAGE_FAILURES=1 (go on with the images that work);
#   RB_TEST_ONLY=1 (only steps 1 and 2a-2b-2d, no benchmark).
set -uo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
source scripts/vllm_lib.sh
command -v apptainer >/dev/null || { echo "apptainer not found"; exit 1; }
export APPTAINER_TMPDIR=/tmp/$USER/apptainer-tmp && mkdir -p "$APPTAINER_TMPDIR" logs

MODELS=${MODELS:-$(scripts/models.py list "${ROUND:-1}" | tr '\n' ' ')}
for M in $MODELS; do scripts/models.py get "$M" name >/dev/null || exit 2; done
export RB_EXPERIMENT=${RB_EXPERIMENT:-$(scripts/new_id.sh)}
CPUS=${SLURM_CPUS_ON_NODE:-$(nproc)}
WORKERS=${WORKERS:-$(( CPUS / 8 > 0 ? CPUS / 8 : 1 ))}
ALL_GPUS=${CUDA_VISIBLE_DEVICES:-$(nvidia-smi --query-gpu=index --format=csv,noheader | paste -sd,)}
NGPU=$(tr ',' '\n' <<<"$ALL_GPUS" | grep -c .)
MAIN_LOG=logs/run-all-$RB_EXPERIMENT.log
exec > >(tee -a "$MAIN_LOG") 2>&1
banner() { printf '\n==== %s  %s\n' "$(date '+%Y-%m-%d %H:%M')" "$*"; }

banner "experiment $RB_EXPERIMENT on $(hostname): models $MODELS; GPUs $ALL_GPUS; $WORKERS workers"
for M in $MODELS; do
  G=$(scripts/models.py get "$M" tensor_parallel)
  (( G <= NGPU )) || { echo "$M needs $G GPUs, this session has $NGPU: ask srun for --gres=gpu:h200:$G"; exit 2; }
done

# ---- 1. every image works
banner "1. image check of every task"
IDS=$(python3 -I -c 'import json,sys; print("\n".join(t["instance_id"] for t in json.load(open(sys.argv[1]))))' "$OUT/manifest.json")
printf '%s\n' "$IDS" | xargs -P "$WORKERS" -I{} scripts/check_task_image.sh "$OUT" "$IMAGES" "$CACHE" {} \
  | grep -E "image OK|FAILED|passed before" | sed 's/^/  /'
ALLOW=""; [[ ${RB_ALLOW_IMAGE_FAILURES:-0} == 1 ]] && ALLOW=--allow-failures
python3 -I scripts/summarize_image_check.py "$OUT" $ALLOW || { echo "STOP: fix the images above (or RB_ALLOW_IMAGE_FAILURES=1)"; exit 1; }

if [[ -z ${TASKS:-} ]]; then
  TASKS=$OUT/benchmark_tasks.txt
  if [[ -s $OUT/validated_tasks.txt ]]; then grep -Fxf "$OUT/images_ok.txt" "$OUT/validated_tasks.txt" > "$TASKS"
  else cp "$OUT/images_ok.txt" "$TASKS"; fi
fi
echo "benchmark tasks: $(grep -c . "$TASKS") ($TASKS)"

# ---- 2. one model at a time
PASSED=(); FAILED=()
for M in $MODELS; do
  G=$(scripts/models.py get "$M" tensor_parallel)
  export CUDA_VISIBLE_DEVICES=$(tr ',' '\n' <<<"$ALL_GPUS" | head -n "$G" | paste -sd,)   # the first G GPUs
  banner "2. $M: start vLLM on $G GPU(s) [$CUDA_VISIBLE_DEVICES]"
  vllm_start "$M" "$G"
  trap vllm_stop EXIT
  if ! vllm_wait; then FAILED+=("$M (vLLM did not start)"); vllm_stop; trap - EXIT; continue; fi

  banner "2. $M: model test"
  if ! vllm_test "$M" "$G" "$OUT/images_ok.txt"; then
    FAILED+=("$M (model test)"); vllm_stop; trap - EXIT; continue
  fi

  if [[ ${RB_TEST_ONLY:-0} != 1 ]]; then
    banner "2. $M: benchmark, $(grep -c . "$TASKS") tasks, $WORKERS at a time -> $RUNS/$RB_EXPERIMENT/$M/"
    PARTS=$(mktemp -d)
    split -n "l/$WORKERS" "$TASKS" "$PARTS/part_"
    for P in "$PARTS"/part_*; do
      [[ -s $P ]] || continue
      RB_RUNTIME=${RB_RUNTIME:-frozen} scripts/run_experiment.sh "$M" "$SOCK" "$P" "$OUT" "$IMAGES" "$CACHE" "$RUNS" \
        > "logs/agents-$M-$RUN_ID-$(basename "$P").log" 2>&1 &
    done
    while [[ -n $(jobs -rp | grep -v "^$VLLM_PID$") ]]; do       # progress every 5 minutes
      sleep 300
      DONE=$(find "$RUNS/$RB_EXPERIMENT/$M" -name result.json 2>/dev/null | wc -l)
      echo "  $(date '+%H:%M')  $M: $DONE / $(grep -c . "$TASKS") tasks evaluated"
    done
    LEFT=$(jobs -rp | grep -v "^$VLLM_PID$" || true)
    [[ -z $LEFT ]] || wait $LEFT 2>/dev/null
    rm -rf "$PARTS"
  fi
  PASSED+=("$M")
  banner "2. $M: done, stopping vLLM"
  vllm_stop; trap - EXIT
done
unset CUDA_VISIBLE_DEVICES

# ---- 3. summary
banner "3. summary"
python3 -I scripts/summarize_model_access.py "$OUT" $MODELS || true
if [[ ${RB_TEST_ONLY:-0} != 1 && ${#PASSED[@]} -gt 0 ]]; then
  python3 -I scripts/summarize.py "$OUT" "$RUNS/$RB_EXPERIMENT"
  echo "results: $RUNS/$RB_EXPERIMENT/STATS.md"
fi
echo "models done: ${PASSED[*]:-none}"
[[ ${#FAILED[@]} -eq 0 ]] || { echo "models skipped: ${FAILED[*]}"; exit 1; }
echo "log of this run: $MAIN_LOG"

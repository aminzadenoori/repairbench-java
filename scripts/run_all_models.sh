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
#      (RB_ALLOW_IMAGE_FAILURES=1: go on with the ones that work)
#   1b. gold check of those tasks (skips the ones checked before): each task's tests must fail
#      on the original code and pass with the reference fix, offline; only those are benchmarked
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
#   the tasks whose image works AND that passed the gold check); RB_SKIP_GOLD=1 (use the gold
#   results already there); WORKERS (default: cpus / 8, at least 1); RB_EXPERIMENT (default: a new unique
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

# ---- 1b. every task works: the gold check (skips tasks that have a result already)
if [[ ${RB_SKIP_GOLD:-0} != 1 && ${RB_TEST_ONLY:-0} != 1 ]]; then
  banner "1b. gold check of the $(grep -c . "$OUT/images_ok.txt") tasks whose image works ($WORKERS at a time; hours)"
  xargs -P "$WORKERS" -I{} scripts/run_gold.sh "$OUT" "$IMAGES" "$CACHE" {} < "$OUT/images_ok.txt" \
    > "logs/gold-$RB_EXPERIMENT.log" 2>&1
  python3 -I scripts/score_gold.py "$OUT" | tail -25
  python3 -I scripts/report_gold.py "$OUT" || true            # why each task is in or out
fi

if [[ -z ${TASKS:-} ]]; then
  TASKS=$OUT/benchmark_tasks.txt
  grep -Fxf "$OUT/images_ok.txt" "$OUT/validated_tasks.txt" > "$TASKS" 2>/dev/null || true
fi
echo "benchmark tasks (image works + gold check passed): $(grep -c . "$TASKS" 2>/dev/null || echo 0) ($TASKS)"
if [[ ${RB_TEST_ONLY:-0} != 1 && ! -s $TASKS ]]; then
  echo "STOP: no task passed the gold check yet (see python3 scripts/score_gold.py \"\$OUT\")"; exit 1
fi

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
      DONE=0   # only this run's tasks (an older run in the same experiment may have left others)
      while read -r t; do [[ -f $RUNS/$RB_EXPERIMENT/$M/$t/result.json ]] && DONE=$((DONE + 1)); done < "$TASKS"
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
  python3 -I scripts/report_runs.py "$RUNS/$RB_EXPERIMENT" $MODELS || true   # SOLUTION.md per task, REPORT.md
  python3 -I scripts/export_spreadsheet.py "$OUT" "$RUNS/$RB_EXPERIMENT" || true   # everything in one .xlsx
  python3 -I scripts/summarize.py "$OUT" "$RUNS/$RB_EXPERIMENT"
  echo "results: $RUNS/$RB_EXPERIMENT/STATS.md"
fi
echo "models done: ${PASSED[*]:-none}"
[[ ${#FAILED[@]} -eq 0 ]] || { echo "models skipped: ${FAILED[*]}"; exit 1; }
echo "log of this run: $MAIN_LOG"

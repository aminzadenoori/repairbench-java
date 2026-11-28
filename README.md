# TDD-Bench-Java → RepairBench

Runs open LLMs on the 250 Java bug-fix tasks of
[TDD-Bench-Java](https://github.com/IBM/TDD-Bench-Verified) the RepairBench way: the
model gets the issue and the code at the base commit and writes the **fix**; the PR's
tests stay hidden and decide whether it is resolved. This is the Java extension of the
C/C++ pipeline. **Everything runs in Apptainer; no Docker daemon is needed.**

```
Stage 1  Setup         network ON    task folders, images, dependency caches, gold check
Stage 2  Patch         network OFF   open LLM + agent in a sealed Apptainer instance
Stage 3  Evaluation    network OFF   candidate patch + hidden tests -> resolved or not
```

- [Requirements](#requirements)
- [Install](#install)
- [Quick start](#quick-start)
- [Run everything](#run-everything)
- [Where the results are](#where-the-results-are)
- [Troubleshooting](#troubleshooting)
- Further docs: [How it works](docs/PIPELINE.md) · [Reference](docs/REFERENCE.md) ·
  [Relation to TDD-Bench / SWE-PolyBench](docs/TDD_BENCH.md)

## Requirements

| Needed for | What |
|---|---|
| everything | Linux x86_64, bash, git, Python ≥ 3.9 (standard library only) |
| containers | Apptainer ≥ 1.2 (≥ 1.1 if you only use the frozen images) |
| Stage 1 | network to GitHub, `ghcr.io` and Docker Hub (images are pulled by Apptainer) |
| Stage 2 | GPU node; vLLM in a Python venv (default `~/LLM/.venv`, see below); network to Hugging Face once, for the weights |
| disk | a few GB per task for a first try; several hundred GB for all 250 tasks + the models |

**vLLM runs as a plain server, outside any container**, from a venv, like a hand-written
vLLM job (`module load <cuda>; source .venv/bin/activate; vllm serve <model> ...`). Set it up
once; the round 1 models need vLLM ≥ 0.20.0 (DeepSeek-V4-Flash):

```bash
python3 -m venv ~/LLM/.venv && ~/LLM/.venv/bin/pip install -U "vllm>=0.20.0"
# elsewhere: export RB_VLLM_VENV=/path/to/venv ; CUDA module: RB_CUDA_MODULE (default:
# /cm/shared/modulefiles/cuda13.0/toolkit/13.0.2, "" = none)
```

vLLM has **no internet** all the same: `serve_model.sh` starts it in a network namespace of its
own (`unshare --user --net`, a Linux feature, not a container), proves from inside that the
internet is unreachable, and only then starts `vllm serve`, which answers on a socket file
(`--uds`). The agents run in sealed Apptainer containers (`--network none`) that mount that
socket's folder and reach vLLM through their own proxy, as before. Since vLLM cannot download,
**download the weights first** on a node with network: `scripts/download_models.sh` (round 1).

`scripts/check_setup.sh` checks all of this for you (next section).

## Install

Nothing to compile or `pip install` for the pipeline itself.

```bash
git clone <your copy of this repo> repairbench-java && cd repairbench-java

source scripts/env.sh          # default paths: everything inside this folder (work/, out/, runs/)
scripts/check_setup.sh         # checks tools, permissions, disk, GitHub, GHCR, Docker Hub,
                               # Hugging Face, Apptainer (pull, bind, --network none, instances)
```

Run `source scripts/env.sh` in every new shell. The check prints `OK` / `WARN` / `FAIL`
with a hint for each problem, and at the end which stages are ready. Fix the `FAIL` lines
first. Typical ones:

| Check says | Do this |
|---|---|
| scripts are not executable | run the `chmod +x ...` line it prints (happens after a web upload) |
| GHCR / Docker Hub not reachable | ask whether `ghcr.io` and `registry-1.docker.io` are allowed from this node, or use another node |
| `--network none` not allowed | ask the admins to allow it (`allow net networks` in `apptainer.conf`); Stages 2–3 need it |
| apptainer not found | it should be on the PATH of every node (no module needed); check `command -v apptainer` on that node |
| Hugging Face needs a login | accept the model licence on the website, then `hf auth login` |

Large files go to `work/` inside the repo by default, which is fine for a first try. When
you scale up, put them on a bigger disk with `RB_WORK=/big/disk/rb source scripts/env.sh`.

### On the Foundry: one shared copy for the group

The cluster has a group-shared scratch area, `/hpc/home/scratch` (limits for all users: soft
150 TB with 30 days grace, hard 200 TB; lab folders `/hpc/home/<lab>` are limited to 15 TB soft
and 20 TB hard). Keep the large files there once, instead of one copy per person in each clone:

```bash
scripts/setup_shared.sh                                 # once per group, by anyone
scripts/setup_shared.sh --move ~/repairbench-java/work  # optional: move what you already have
echo 'export RB_SHARED=/hpc/home/scratch/repairbench-java' >> ~/.bashrc   # everyone
source ~/.bashrc && source scripts/env.sh               # prints RB_SHARED=...
```

With `RB_SHARED` set, model weights, task images, caches and experiment results live there;
task folders (`out/`), logs and Apptainer's own cache stay in your clone. The folders behave
like the scratch area itself: everyone in the group can read everything and add their own
files, nobody can change, delete or rename another person's files, and other users see
nothing. So a model or image someone already downloaded is reused, two people pulling the same
image at once both end up with the one copy, and an experiment name that someone else already
used is refused with a message. `tests/shared_storage_test.sh` checks this with real users.

Optional: `tests/e2e_fake.sh` runs the whole pipeline on a synthetic task with stand-ins
(no Apptainer, Maven or GPU needed) and ends with `ALL E2E CHECKS PASSED`.

## Quick start

One repository, one task, end to end. Run `source scripts/env.sh` first.

```bash
# 1. prepare the gson tasks (network node)
scripts/prepare_all.sh "$OUT" google/gson

# 2. gold check of one task: old code fails, real fix passes (pulls its image)
scripts/run_gold.sh "$OUT" "$IMAGES" "$CACHE" google__gson-2337
cat "$OUT/eval_logs/google__gson-2337_result.json"        # want "resolved": true

# 3. the model: weights once (network node), then vLLM (GPU node with the model's GPUs).
# vLLM has no internet and answers on a socket file with a unique name
# (<user>_<timestamp>_<random>), which the sealed agents use.
scripts/download_models.sh qwen3-coder-next-fp8
SOCK=/tmp/$USER-rb/$(scripts/new_id.sh)/vllm.sock
scripts/serve_model.sh qwen3-coder-next-fp8 "$SOCK" &      # no internet: weights from $MODELS_ROOT or the HF cache
until curl -sf --unix-socket "$SOCK" http://localhost/v1/models >/dev/null; do sleep 10; done
# several GPUs? check once: scripts/check_multi_gpu.sh qwen3-coder-next-fp8 2

# 4. agent + evaluation on that task (the agent runs inside the sealed task container and
#    reaches the socket through its own forwarder at 127.0.0.1:8000)
echo google__gson-2337 > one.txt
export RB_EXPERIMENT=try-gson                # results go to runs/try-gson/<model>/<task>/
RB_RUNTIME=frozen scripts/run_experiment.sh qwen3-coder-next-fp8 "$SOCK" \
    one.txt "$OUT" "$IMAGES" "$CACHE" "$RUNS"
cat "$RUNS/try-gson/qwen3-coder-next-fp8/google__gson-2337/result.json"   # "outcome": "resolved" or not
```

## Run everything

```bash
source scripts/env.sh

scripts/prepare_all.sh "$OUT"                             # the 250 task folders
scripts/download_models.sh                                # round 1 weights (vLLM itself has no internet)

# On the cluster, ONE command does it all, as Slurm jobs that wait for each other. Only ONE
# vLLM server runs at a time: the models go one after the other.
#   TEST
#   1. image check of every task: pulled, matches its checksum, starts sealed, no internet,
#      Java and the build tool work  (scripts/check_task_image.sh, out/image_check/)
#   2. STOP unless every image works  (RB_ALLOW_IMAGE_FAILURES=1: go on with the good ones)
#   3. each round 1 model in turn: start its vLLM, and every image, started sealed like the
#      agent's container, must get an answer from it  (scripts/check_model_access.sh)
#   4. STOP unless every image reached every model
#   BENCHMARK
#   5. gold check of every task + its score -> out/validated_tasks.txt
#   6. each model in turn: agents + evaluation, all in one experiment
export RB_EXPERIMENT=replicate-round1                     # optional: name the experiment
scripts/run_benchmark.sh --dry-run                        # see the jobs first
scripts/run_benchmark.sh --test-only                      # only the test (steps 1-4)
scripts/run_benchmark.sh                                  # test, then the benchmark
python3 scripts/summarize_image_check.py "$OUT"           # test results, any time
python3 scripts/summarize_model_access.py "$OUT" $(scripts/models.py list 1)
# later models (round 2): ROUND=2 scripts/run_benchmark.sh ; one model: MODELS=gemma-4-31b-it ...

# The same by hand:
#   sbatch scripts/slurm_check_images.sh;  python3 scripts/summarize_image_check.py "$OUT"
#   ./command_run_gold.sh;  python3 scripts/score_gold.py "$OUT"     # -> out/validated_tasks.txt
#   sbatch --export=ALL,MODEL=qwen3-coder-next-fp8 --gres=gpu:h200:2 scripts/slurm_run_model.sh
# or on one GPU node, one round per model:
export RB_EXPERIMENT=main-history-none
for M in $(scripts/models.py list 1); do
  SOCK=/tmp/$USER-rb/$(scripts/new_id.sh)/vllm.sock
  scripts/serve_model.sh "$M" "$SOCK" & VLLM=$!
  until curl -sf --unix-socket "$SOCK" http://localhost/v1/models >/dev/null; do sleep 10; done
  RB_RUNTIME=frozen scripts/run_experiment.sh "$M" "$SOCK" \
      "$OUT/validated_tasks.txt" "$OUT" "$IMAGES" "$CACHE" "$RUNS"
  kill $VLLM; wait                                        # stops vLLM, next model
done

# Results
python3 scripts/summarize.py "$OUT" "$RUNS/$RB_EXPERIMENT"   # STATS.md, metrics.json there
```

Every step skips work already done, so you can stop and restart at any time. For stages
2 + 3 that means: run again with the same `RB_EXPERIMENT`. Without `RB_EXPERIMENT`, each run
gets a new unique experiment folder, so two people (or two of your jobs) never mix results.
An experiment remembers its settings (`settings.json`: runtime, history, step and time limits,
temperature); resuming it with different ones stops with a message.

- **No network on compute nodes:** pull first on a network node
  (`scripts/pull_task_images.sh "$OUT" "$IMAGES" "$CACHE"`), then run the rest on compute nodes.
- **In parallel:** separate experiments just use different `RB_EXPERIMENT` names. To split one
  experiment, give each job its own part of the task list (`split -n l/8 ...`) and the same
  `RB_EXPERIMENT`; the gold-check lines can also run in parallel
  (see [Reference](docs/REFERENCE.md#parallel-runs)).
- **Little disk:** `RB_DELETE_IMAGE=1 ./command_run_gold.sh` keeps one image at a time, but
  Stages 2/3 then pull each image again.

## Where the results are

| What | Where |
|---|---|
| task folders | `out/exports/<repo>/<instance_id>/` (issue, hidden patches, metadata, bundle) |
| overview of the tasks | `out/SUMMARY.md`, `out/manifest.json` |
| gold check per task | `out/eval_logs/<id>_result.json`, details in `<task>/validation/` |
| gold check summary | `out/eval_logs/scoring_results.json`, `out/validated_tasks.txt` |
| one agent run | `runs/<experiment>/<model>/<id>/`: `candidate.patch`, `trajectory.jsonl`, `selftest.json`, `result.json` |
| experiment settings | `runs/<experiment>/<model>/settings.json` |
| final numbers | `runs/<experiment>/STATS.md`, `runs/<experiment>/metrics.json` (Pass@1 per model, per repository) |
| cluster job logs | `logs/` (Slurm output, `vllm-<model>-<id>.log`, `agents-<model>-<id>-*.log`) |

## Troubleshooting

| Symptom | Look at | Usual cause |
|---|---|---|
| anything at the start | `scripts/check_setup.sh` | it names the missing tool, permission or site |
| `Permission denied` running a script | `ls -l scripts/` | executable bits lost: run the `chmod +x` line the check prints |
| `PULL FAILED` | `$IMAGES/tasks/<id>.sif.pull.log` | no access to `ghcr.io` / Docker Hub from this node |
| pull fails with `unpack entry ... invalid argument` | the same log | `APPTAINER_TMPDIR` is on a network file system that rejects names like `:.1.gz`; use local disk: `export APPTAINER_TMPDIR=/tmp/$USER/apptainer-tmp` |
| gold check `oracle_no_test_results` | `<task>/validation/oracle-*-1.log` | build failed offline: missing dependency, wrong JDK |
| `WARNING ... no Maven/Gradle cache` | pull output | `/root` unreadable in the image and `--fakeroot` not allowed |
| run status `leak_selftest_failed` | `runs/<experiment>/<model>/<id>/selftest.json` | the sandbox could reach the network or the image's repo copy |
| agent `model_server_error` | `runs/<experiment>/<model>/<id>/trajectory.jsonl` | vLLM not up, wrong socket or model name |
| out of memory with a 2-GPU model | `scripts/check_multi_gpu.sh <model> 2` | job got 1 GPU (`--gres=gpu:h200:2`?), or the GPU count in `configs/models.json` |
| `RB_SHARED=... is not set up (or not writable for you)` | `scripts/setup_shared.sh <folder>` | folder not created yet, or you are not in its group |
| `experiment X already belongs to Y` | the message | someone else used that `RB_EXPERIMENT` name in the shared runs folder: pick another |
| `... was made with other settings` | the message | resuming an experiment with changed settings: use a new `RB_EXPERIMENT` |
| agent never calls tools | trajectory | tool-parser flag for that model in `configs/models.json` |

What has and has not been run yet is listed in [docs/PIPELINE.md](docs/PIPELINE.md#status).

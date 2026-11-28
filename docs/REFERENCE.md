# Reference

[← README](../README.md)

## Scripts

| Script | Stage | What it does |
|---|---|---|
| `source scripts/env.sh` | — | default paths (see below); run in every new shell |
| `scripts/check_setup.sh` | — | checks tools, permissions, disk, network (GitHub, GHCR, Docker Hub, Hugging Face) and Apptainer features; `QUICK=1` skips the test pull |
| `scripts/prepare_all.sh [out] [repo\|id ...]` | 1 | convert + check patches + infer JDKs + bundles |
| `command_run_gold.sh` | 1 | gold check of all 250 instances, one line each (paths from `env.sh`) |
| `scripts/run_gold.sh out IMAGES CACHE <id>` | 1 | one instance: pull, gold check, `eval_logs/<id>_result.json` |
| `scripts/score_gold.py out` | 1 | gold-check summary + `validated_tasks.txt` |
| `scripts/pull_task_images.sh out IMAGES CACHE [repo\|id ...]` | 1 | frozen runtime: pull images, extract caches |
| `scripts/build_images.sh IMAGES [out]` | 1 | built runtime: JDK 8/11/17/21 + vLLM images, SHA256 into configs |
| `scripts/stage1_all.sh out IMAGES CACHE [repo\|id ...]` | 1 | warm-up (built) / pull (frozen) + validation for many tasks |
| `scripts/validate_task.sh <task> IMAGES CACHE [reps]` | 1 | ORACLE/BASE validation of one task |
| `scripts/warm_dependencies.sh <task> CACHE IMAGES [jdk]` | 1 | built runtime: download one task's dependencies |
| `scripts/download_models.sh [name ...]` | 2 | Hugging Face weights to `MODELS_ROOT` |
| `scripts/serve_model.sh <name> [socket] [tp]` | 2 | `vllm serve` from the venv (no container) on a free port of this node, plus the bridge to a socket file for the sealed agents |
| `scripts/connect_model.sh <url> [socket]` | 2 | bridge to a vLLM server that already runs (e.g. on another node) |
| `scripts/slurm_vllm_serve.sh` | 2 | a long-running vLLM server for one model as its own Slurm job; address in `logs/vllm-<model>-<job>.url` |
| `scripts/models.py list [round] \| get <model> <field> \| args <model>` | — | reads `configs/models.json` |
| `scripts/check_task_image.sh out IMAGES CACHE <id>` | 0 | image check of one task: present, checksum, caches, workspace, starts sealed, no internet, Java, build tool |
| `scripts/slurm_check_images.sh` | 0 | the image check of all tasks as a Slurm array |
| `scripts/summarize_image_check.py out [--allow-failures]` | 0 | `out/image_check/summary.json`, `out/images_ok.txt`; exit 1 unless all images work |
| `scripts/check_model_access.sh out IMAGES CACHE <model> <socket> [list]` | 0 | every task image, started sealed like the agent's container, asks the running model one question through the agent's forwarder |
| `scripts/slurm_check_model_access.sh` | 0 | one model: start vLLM, run the access check over all images, stop |
| `scripts/summarize_model_access.py out <model>...` | 0 | exit 1 unless every image reached every model |
| `scripts/run_benchmark.sh [--test-only] [--dry-run]` | 0–3 | test (image check; each model in turn: access check) → gold check → each model in turn: benchmark, as dependent Slurm jobs; one vLLM at a time |
| `scripts/run_agent.sh <task> <model> <socket> IMAGES CACHE runs` | 2 | one model on one task, with leak self-test; agent inside the sealed container (`RB_AGENT_WHERE=host` to run it outside) |
| `scripts/leak_selftest.sh out.json history hidden -- <exec>` | 2 | the sandbox checks, on their own |
| `scripts/evaluate_candidate.sh <task> <run_dir> IMAGES CACHE` | 3 | score one `candidate.patch` |
| `scripts/run_experiment.sh <model> <socket> list out IMAGES CACHE runs` | 2+3 | agent + evaluation over a task list, into `runs/$RB_EXPERIMENT/<model>/` |
| `scripts/summarize.py out runs/<experiment>` | 3 | `metrics.json` + `STATS.md` |
| `scripts/new_id.sh` | | prints a unique `<user>_<timestamp>_<random>` name |
| `scripts/check_multi_gpu.sh [model] [gpus]` | 2 | on a GPU node: the model runs across all its GPUs in the sealed container |
| `tests/e2e_fake.sh` | — | the whole pipeline with stand-ins |
| `scripts/setup_shared.sh [folder] [--move work]` | — | creates/checks the group's shared folder (default `/hpc/home/scratch/repairbench-java`) |
| `tests/shared_storage_test.sh` | — | as root: the shared folder's permissions, with real test users |

Helpers: `convert_tddbench.py`, `normalize_patches.py`, `detect_jdk.py`, `make_bundles.sh`,
`parse_junit.py`, `lib.sh`.

## Default paths (`scripts/env.sh`)

Each one is kept if already set. For a first try everything stays inside the repository.

| Variable | Default | Holds |
|---|---|---|
| `RB_SHARED` | unset | group-shared folder (`scripts/setup_shared.sh`); when set, `IMAGES`, `CACHE`, `MODELS_ROOT` and `RUNS` default to it and files you create are group-readable (umask 0027) |
| `RB_WORK` | `<repo>/work` | the large files below when `RB_SHARED` is unset; move them all with `RB_WORK=/big/disk/rb source scripts/env.sh` |
| `IMAGES` | `$RB_SHARED/images` or `$RB_WORK/images` | `.sif` images (`tasks/<id>.sif` for the frozen runtime) |
| `CACHE` | `$RB_SHARED/cache` or `$RB_WORK/cache` | Maven/Gradle caches |
| `MODELS_ROOT` | `$RB_SHARED/models` or `$RB_WORK/models` | model weights |
| `RB_VLLM_VENV` | `$HOME/LLM/.venv` | venv with vLLM (vLLM runs outside containers) |
| `RB_CUDA_MODULE` | `/cm/shared/modulefiles/cuda13.0/toolkit/13.0.2` | module loaded before `vllm serve`; `""` = none |
| `APPTAINER_CACHEDIR` | `$RB_WORK/apptainer-cache` | Apptainer's download cache |
| `APPTAINER_TMPDIR` | `/tmp/$USER-rb-apptainer-tmp` | where images are unpacked while pulling; must be a local disk (10–20 GB free) |
| `OUT` | `<repo>/out` | task folders, gold-check results |
| `RUNS` | `$RB_SHARED/runs` or `<repo>/runs` | experiments: `runs/<experiment>/<model>/<task>/`, metrics |
| `RB_EXPERIMENT` | new unique name per run | experiment folder under `RUNS`; same name = resume or add a model |

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `RB_RUNTIME` | `built` (`frozen` in `run_gold.sh`) | `frozen` = per-task registry images, `built` = our JDK images |
| `RB_REPETITIONS` | 3 | ORACLE/BASE repetitions in the gold check |
| `RB_DELETE_IMAGE` | unset (keep) | `1` = delete each image after its gold check, like `--delete-image` |
| `RB_JDK_ORDER` | `11 17 8 21` | built runtime: JDKs to try after the task's own |
| `RB_HISTORY` | `none` | agent workspace: `none` (one commit) or `base` (history up to base) |
| `RB_MAX_STEPS` / `RB_MAX_SECONDS` | 100 / 3600 | agent budget per task |
| `RB_TEMPERATURE` | 0 | sampling temperature |
| `RB_ALLOW_UNVALIDATED` | unset | run the agent on tasks without a valid gold check |
| `KEEP_WORKSPACE` | unset | keep the agent's workspace for debugging |
| `ONLY_PREPARE` / `ONLY_VALIDATE` | unset | `stage1_all.sh`: split network and compute parts |

## Review flags

Set per task in `manifest.json` and `metadata.json`:

`likely_in_training_data`, `date_unknown`, `jdk_inferred`, `no_upstream_test_lists`,
`no_test_class_detected`, `gradle_task_paths_need_review`, `test_patch_touches_main_sources`,
`gold_over_1000_lines`, `gold_over_20_files`, `problem_statement_short`,
`touches_android_variant`, `patch_does_not_apply` (skipped).

## Parallel runs

Every instance and every run uses its own folders, so jobs can share `out/`, `runs/` and the
image folder. Names that could clash carry a unique `<user>_<timestamp>_<random>` id
(`scripts/new_id.sh`): the vLLM socket folder `/tmp/$USER-rb/<id>/` (vLLM itself takes a free port)
and logs, and the experiment folder when `RB_EXPERIMENT` is not set. Two experiments only share
results if they are given the same `RB_EXPERIMENT`, and then their settings must match.

```bash
# gold check, 4 at a time
source scripts/env.sh
grep "^scripts/run_gold" command_run_gold.sh | parallel -j 4

# agent runs, 8 cluster jobs for one model
split -n l/8 out/validated_tasks.txt part_
# job k, all with the same RB_EXPERIMENT:
#   RB_EXPERIMENT=<name> scripts/run_experiment.sh <model> <socket> part_<k> "$OUT" "$IMAGES" "$CACHE" "$RUNS"
```

## Disk

- frozen images: 1–5 GB each (up to several hundred GB for all 250); caches extracted from
  them add more;
- bundles: small for gson and the Jackson repos, hundreds of MB per task for trino, dubbo and
  rocketmq;
- model weights: hundreds of GB (DeepSeek-V4-Flash about 290 GB in FP8, Qwen3-Coder-Next-FP8 about
  80 GB, Gemma-4-31B about 62 GB). vLLM keeps them in the Hugging Face cache, or uses
  `$MODELS_ROOT/<name>` if `scripts/download_models.sh` put them there.

On the Foundry, keep these once for the whole group in `/hpc/home/scratch` (see `RB_SHARED`):
the lab folders `/hpc/home/<lab>` have a 15 TB soft / 20 TB hard limit, the shared scratch area
150 TB soft (30 days grace) / 200 TB hard for all users together.

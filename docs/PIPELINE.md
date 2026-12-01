# How it works

[← README](../README.md)

## Stage 1 — Setup (network ON)

### Tasks: `scripts/prepare_all.sh`

1. **Convert** `data/java.csv` into one folder per task (`convert_tddbench.py`).
2. **Check patches** at each base commit, and re-create those whose whitespace or CRLF
   endings were lost in the CSV, about 1 in 7 (`normalize_patches.py`). The CSV version is
   kept as `*.orig.patch`; patches that still fail are flagged and skipped.
3. **Infer a JDK** for the 93 Multi-SWE-bench rows that don't state one, from the build
   files at the base commit (`detect_jdk.py`). Example: Mockito → 11, from
   `gradle/java-library.gradle`; the Gradle wrapper version caps the newest usable JDK.
4. **Bundle** each task's repository with history up to the base commit only, and no remote
   (`make_bundles.sh`).

Per task, `out/exports/<repo>/<instance_id>/`:

| File | Model sees it? | Used by |
|---|---|---|
| `problem_statement.md` | yes | agent (issue text only; hints are never shown) |
| `repo.bundle` | yes, as the workspace | all stages |
| `test.patch` | no | gold check, evaluation |
| `gold.patch` | no | gold check only |
| `metadata.json` | no | harness: base commit, JDK, build tool, test classes, offline test command, images, flags |
| `validation/verdict.json` | no | frozen profile and the fail-to-pass / pass-to-pass lists |

Test selection comes from the files in `test.patch` (by name, or by `@Test`-style markers
for names like `Issue2096`). The offline test command is, for example,
`mvn -o -B clean verify -pl gson -am -Dtest=JsonReaderTest ...`, or for Gradle
`gradle --offline --continue :module:test --tests <FQCN>` (with the wrapper if present).

### Runtimes: `RB_RUNTIME`

| | `frozen` (used in the README) | `built` |
|---|---|---|
| Image | one per task: the SWE-PolyBench (GHCR) or Multi-SWE-bench (Docker Hub) image, pulled with `apptainer pull docker://...` | ours, `environments/java.def`, one per JDK (8, 11, 17, 21) |
| Dependencies | the image's own Maven/Gradle cache, extracted once | one shared cache, `warm_dependencies.sh` |
| JDK | what the image was built with | stated or inferred; ORACLE-first search over JDKs |
| Pick it when | you want environments already verified by SWE-PolyBench | you want full control, as for the C/C++ repos |

`built` setup: `scripts/build_images.sh "$IMAGES" out`, then
`scripts/stage1_all.sh out "$IMAGES" "$CACHE"`.

### Gold check (validation): `run_gold.sh` / `validate_task.sh`

Offline, in the task's image:

- **ORACLE** = base + gold.patch + test.patch → all selected tests must pass;
- **BASE** = base + test.patch → used to find the tests the fix makes pass;
- **fail-to-pass** = pass in ORACLE, not in BASE; **pass-to-pass** = pass in both;
- repeated 3 times; the lists must be identical every time.

Verdicts: `valid_fail_to_pass` (goes to the agent), `bug_not_reproduced`, `oracle_failed`,
`oracle_no_test_results` (build or environment problem), `unstable`.
With `RB_RUNTIME=built`, if ORACLE fails on the task's JDK the next JDK is tried
(ORACLE-first, as in the C/C++ pipeline).

## Stage 2 — Patch creation (network OFF for the model)

Four open-weight models from Hugging Face (`configs/models.json`):

| Name | Hugging Face repo |
|---|---|
| deepseek-v4-flash (round 1) | `deepseek-ai/DeepSeek-V4-Flash` |
| qwen3-coder-next-fp8 (round 1) | `Qwen/Qwen3-Coder-Next-FP8` |
| gemma-4-31b-it (round 1) | `google/gemma-4-31B-it` |
| glm-flash, glm-5.3, gpt-oss-120b (round 2, to be confirmed) | see `configs/models.json` |

One vLLM server per GPU node and model (`serve_model.sh`): an Apptainer instance with
`--net --network none`, weights mounted read-only, Hugging Face offline. Having no network,
it answers on a Unix socket file on the node's local `/tmp`. All agent containers of the
round share it; then it is stopped and the next model is loaded. For each task, `run_agent.sh`:

1. builds a fresh workspace from `repo.bundle`: no remote, a single commit
   (`RB_HISTORY=base` keeps the history up to base instead);
2. starts an Apptainer instance with `--net --network none --containall` (the socket folder
   mounted at `/rb/sock`, the agent code read-only at `/rb/agent`) on the profile
   frozen by the gold check; the dependency cache is read-only; Maven and Gradle are forced
   offline; for frozen images an empty folder is mounted over the image's own repo copy, so
   its git history cannot be read;
3. runs the **leak self-test** in that instance. TCP to Maven Central and GitHub, DNS, curl,
   an online Maven download and `git fetch` must all fail; there must be no git remote and a
   single commit; the image's repo copy must be hidden. If anything fails, the agent is not
   started;
4. runs the agent **inside that sealed instance** (`agent/in_container.sh`): the forwarder
   `agent/uds_proxy.py` listens on the container's own `127.0.0.1:8000` and passes bytes to
   the socket, so `agent/agent.py` (or any OpenAI-compatible agent) uses
   `http://127.0.0.1:8000/v1`; its tool calls (`bash`, `str_replace`, `write_file`,
   `finish`) run right there. If the image has no `python3` >= 3.7, the agent loop runs on
   the host instead, talks to the socket directly and sends each tool call into the
   instance; `run.json` records `agent_location` (`container` or `host`);
5. saves `candidate.patch` (the full workspace diff) and the run records.

## Stage 3 — Evaluation (network OFF)

`evaluate_candidate.sh`: fresh base checkout → apply `candidate.patch` → restore the files
`test.patch` touches (SWE-bench convention) → apply `test.patch` → run the task's tests →
**resolved** if every fail-to-pass and every pass-to-pass test passes.

| Outcome | Counts in Pass@1? |
|---|---|
| `resolved`, `unresolved`, `patch_apply_failed`, `empty_patch` | yes |
| `build_failed`: the build with the candidate fails before any test result (compile error, checkstyle or another build check, a build file it changed) | yes (a failure: the gold check ran the same build on the same image and caches) |
| `missing_validation`, `missing_candidate`, `eval_no_test_results` (no test results because of infrastructure: timeout, out of memory, a dependency missing offline with no build file changed) | no, kept missing (never counted as failures) |

Rescoring after a change to these rules needs no new agent run or build:
`scripts/rescore.sh <out_dir> <runs>/<experiment>/<model>` scores every run again from its `eval.log`.

`summarize.py` reports Pass@1 per model over all validated tasks, over the tasks every model
was scored on, and per repository.

## Status

Checked where this repo was written (no real Apptainer, registries, Maven Central or GPUs
available there):

- conversion of all 250 rows; bundles and patch checks for all 34 gson tasks;
- JDK inference on jackson-core (8) and Mockito (11);
- the whole pipeline on a synthetic task with `tests/e2e_fake.sh`: fake `apptainer` with real
  bind mounts and a real empty network namespace, fake `mvn`, scripted model server; both
  runtimes; correct, wrong and empty patches scored as expected; the leak self-test fails
  when a remote, extra history or the image's repo copy is visible.

Not yet run for real; expect adjustments on the first task: image pulls and cache extraction
(`/root` permissions), the `java.def` download URLs, vLLM tool-parser flags for your vLLM
version, Gradle task paths in multi-project builds (`gradle_task_paths_need_review`), and
GLM-4.7-Flash's licence and size on its model card.

All dated tasks are from 2016–2024 (`likely_in_training_data`): use them to bring up the Java
runtime and harness, not for contamination-safe Pass@1.

## Reports: why each task is in or out, and what each LLM did

Written automatically by `run_all_models.sh`; run them by hand at any time:

```bash
python3 scripts/report_gold.py "$OUT"                              # gold check
python3 scripts/report_runs.py "$RUNS/<experiment>" [model ...]    # LLM runs
```

| File | What it holds |
|---|---|
| `$OUT/GOLD_REPORT.md`, `$OUT/gold_report.csv` | every task of the dataset: validated, gold_failed, image_failed or not_checked; the reason in words; the evidence (the decisive log line, the failing or flaky tests, the HTTP error of the image pull); the log path |
| `<model>/REPORT.md`, `<model>/report.csv` | one row per task: outcome, why the agent stopped, steps, files and lines changed, fail-to-pass tests passed, the key build error |
| `<runs>/<experiment>/repairbench_<experiment>.xlsx` (`scripts/export_spreadsheet.py "$OUT" "$RUNS/<experiment>"`) | everything in one spreadsheet. **Tasks** sheet: one row per task (all 250) with the metadata, problem statement, gold patch, gold test patch, test command, gold check status/verdict/cause/evidence, fail-to-pass tests, and per model the outcome and why, agent stop reason/steps/tokens, tests passed/failing/broken, build error, the agent's summary and the LLM-generated patch. **Summary** sheet: counts and Pass@1. One sheet per model with its patch next to the gold patch (benchmark tasks only). Needs `pip install openpyxl` (CSV otherwise) |
| `<model>/<task>/SOLUTION.md` | the LLM's solution for one task: outcome and why, failing tests or build errors, what the agent did (stop reason, steps, tokens, its own summary), the full patch, the issue |

The raw files stay next to them: `candidate.patch`, `trajectory.jsonl` (every model message and
tool call), `agent.json`, `eval.log`, `apply.log`, `result.json`; for the gold check
`<task>/validation/` (`verdict.json`, `oracle-*`/`base-*` logs and test results per repetition).

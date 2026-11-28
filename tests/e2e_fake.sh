#!/usr/bin/env bash
# End-to-end test of the pipeline WITHOUT Apptainer, Maven or a GPU.
# A fake `apptainer`, a fake `mvn` and a scripted model server drive one synthetic Java
# task through:
#   validate (ORACLE/BASE x3) -> agent run with leak self-test -> evaluation -> metrics,
# for both runtimes (built and frozen). Works as a normal user; the network is cut with
# `unshare -rn` when user namespaces are allowed (see tests/fake/apptainer for the modes).
#   tests/e2e_fake.sh            (E2E_DIR=<dir> keeps the test folder for inspection)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=${E2E_DIR:-$(mktemp -d)}; trap 'kill $SRV 2>/dev/null || true; [[ -n ${E2E_DIR:-} ]] || rm -rf "$T"' EXIT
export PATH="$ROOT/tests/fake:$PATH" FAKE_APPTAINER_STATE="$T/state"
OUT="$T/out"; TASK="$OUT/exports/demo/demo__calc-1"; mkdir -p "$TASK" "$T/images/tasks" "$T/cache"

# --- a tiny repository with a bug, and its fix/test patches
R="$T/src"; mkdir -p "$R/src/main/java/demo" "$R/src/test/java/demo"
printf 'package demo;\npublic class Calc {\n  public static int add(int a, int b) {\n    return a - b;\n  }\n}\n' > "$R/src/main/java/demo/Calc.java"
printf 'package demo;\npublic class CalcTest {\n  @Test public void testSub() {}\n}\n' > "$R/src/test/java/demo/CalcTest.java"
git -C "$R" init -q -b main; git -C "$R" add -A
git -C "$R" -c user.name=t -c user.email=t@t commit -qm base
cp -r "$R" "$T/fix"; sed -i 's/return a - b;/return a + b;/' "$T/fix/src/main/java/demo/Calc.java"
git -C "$T/fix" diff > "$TASK/gold.patch"; git -C "$T/fix" checkout -q .
sed -i 's|  @Test public void testSub() {}|  @Test public void testSub() {}\n  @Test public void testAdd() { /* 2+3 == 5 */ }|' "$T/fix/src/test/java/demo/CalcTest.java"
git -C "$T/fix" diff > "$TASK/test.patch"
git -C "$R" branch -q repairbench-base
git -C "$R" bundle create -q "$TASK/repo.bundle" repairbench-base
echo "Calc.add(2, 3) returns -1 instead of 5. Addition is broken in demo.Calc." > "$TASK/problem_statement.md"
cat > "$TASK/metadata.json" <<'EOF'
{"instance_id": "demo__calc-1", "repository": "demo/calc", "base_commit": "",
 "environment": {"jdk": "11", "build_tool": "maven",
                 "frozen_image": "docker://example/demo:1", "frozen_image_repo_path": "/testbed",
                 "frozen_java_home": null},
 "tests": {"test_command": "mvn -o -B clean verify -Dtest=CalcTest -DfailIfNoTests=false",
           "test_report_globs": ["**/target/surefire-reports/TEST-*.xml"]},
 "review_flags": []}
EOF
echo '[{"instance_id": "demo__calc-1", "repository": "demo/calc", "task_dir": "exports/demo/demo__calc-1", "review_flags": []}]' > "$OUT/manifest.json"
touch "$T/images/java-ubuntu22.04-jdk11.sif" "$T/images/tasks/demo__calc-1.sif"
mkdir -p /testbed 2>/dev/null || true; mkdir -p /testbed/.git 2>/dev/null || true   # "image's" own repo copy

SOCK="$T/model.sock"                      # the model is reached over a Unix socket, as on the cluster
python3 -I "$ROOT/tests/fake/model_server.py" "$SOCK" & SRV=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -S $SOCK ]] && break; sleep 0.5; done

MODE=$(apptainer fake-mode)
echo "fake apptainer mode: $MODE"
[[ $MODE == plain ]] && echo "note: user namespaces are not available here, so the network can't be cut; the leak self-test will fail if this node has internet access"

show_logs() {  # print what is needed to see why a check failed
  echo "----- diagnostics ($T kept) -----"
  for f in "$TASK"/validation/*.log "$T"/runs/*/demo__calc-1/*.log "$T"/runs/*/demo__calc-1/*.json; do
    [[ -f $f ]] || continue
    echo "== $f"; tail -n 25 "$f"
  done
  E2E_DIR=keep
}
check() {
  if [[ ! -f $1 ]]; then echo "missing: $1"; show_logs; exit 1; fi
  python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); v=eval(sys.argv[2],{},{'d':d}); print(sys.argv[1].split('/')[-1], '->', v); sys.exit(0 if v else 1)" "$1" "$2" \
    || { show_logs; exit 1; }
}

for RT in built frozen; do
  echo "=== runtime: $RT"
  export RB_RUNTIME=$RT
  rm -rf "$TASK/validation" "$T/runs"
  "$ROOT/scripts/validate_task.sh" "$TASK" "$T/images" "$T/cache" 3 >/dev/null
  check "$TASK/validation/verdict.json" 'd["verdict"]=="valid_fail_to_pass" and d["fail_to_pass"]==["demo.CalcTest::testAdd"] and d["pass_to_pass"]==["demo.CalcTest::testSub"]'
  for WHERE in container host; do      # agent inside the sealed container (forwarder), or the host fallback
    rm -rf "$T/runs/fake-model"
    RB_AGENT_WHERE=$WHERE "$ROOT/scripts/run_agent.sh" "$TASK" fake-model "$SOCK" "$T/images" "$T/cache" "$T/runs"
    RD="$T/runs/fake-model/demo__calc-1"
    check "$RD/run.json" "d['status']=='ok' and d['agent_location']=='$WHERE'"
    check "$RD/selftest.json" 'd["passed"]'
    check "$RD/agent.json" 'd["stop_reason"]=="finished"'
    grep -q '^+    return a + b;' "$RD/candidate.patch" && echo "candidate.patch contains the fix"
    "$ROOT/scripts/evaluate_candidate.sh" "$TASK" "$RD" "$T/images" "$T/cache" >/dev/null
    check "$RD/result.json" 'd["outcome"]=="resolved"'
  done
  # A wrong patch must be scored unresolved, an empty one as empty_patch
  mkdir -p "$T/runs/bad-model/demo__calc-1" "$T/runs/empty-model/demo__calc-1"
  sed 's/a + b/a * b/' "$RD/candidate.patch" > "$T/runs/bad-model/demo__calc-1/candidate.patch"
  : > "$T/runs/empty-model/demo__calc-1/candidate.patch"
  "$ROOT/scripts/evaluate_candidate.sh" "$TASK" "$T/runs/bad-model/demo__calc-1" "$T/images" "$T/cache" >/dev/null
  "$ROOT/scripts/evaluate_candidate.sh" "$TASK" "$T/runs/empty-model/demo__calc-1" "$T/images" "$T/cache" >/dev/null
  check "$T/runs/bad-model/demo__calc-1/result.json" 'd["outcome"]=="unresolved" and d["f2p_failing"]==["demo.CalcTest::testAdd"]'
  check "$T/runs/empty-model/demo__calc-1/result.json" 'd["outcome"]=="empty_patch"'
  python3 -I "$ROOT/scripts/summarize.py" "$OUT" "$T/runs" | grep -E '^\| (fake|bad|empty)'
done
# Experiments: an unnamed run gets its own results folder, a named one resumes, and changed
# settings stop instead of mixing results.
echo demo__calc-1 > "$T/one.txt"
X=("$SOCK" "$T/one.txt" "$OUT" "$T/images" "$T/cache" "$T/xruns")
RB_RUNTIME=built "$ROOT/scripts/run_experiment.sh" fake-model "${X[@]}" > "$T/x1.log" 2>&1
RB_RUNTIME=built "$ROOT/scripts/run_experiment.sh" fake-model "${X[@]}" > "$T/x2.log" 2>&1
[[ $(find "$T/xruns" -mindepth 1 -maxdepth 1 -type d | wc -l) == 2 ]] && echo "two unnamed runs -> two experiment folders" || { echo "FAIL: two unnamed runs -> two experiment folders"; exit 1; }
RB_RUNTIME=built RB_EXPERIMENT=e1 "$ROOT/scripts/run_experiment.sh" fake-model "${X[@]}" > "$T/x3.log" 2>&1
check "$T/xruns/e1/fake-model/demo__calc-1/result.json" 'd["outcome"]=="resolved"'
check "$T/xruns/e1/fake-model/settings.json" 'd["runtime"]=="built" and d["max_steps"]=="100"'
RB_RUNTIME=built RB_EXPERIMENT=e1 "$ROOT/scripts/run_experiment.sh" fake-model "${X[@]}" > "$T/x4.log" 2>&1
grep -q "done already: demo__calc-1" "$T/x4.log" && echo "same experiment name -> resumed, task skipped" || { echo "FAIL: same experiment name -> resumed, task skipped"; exit 1; }
if RB_RUNTIME=built RB_EXPERIMENT=e1 RB_MAX_STEPS=5 "$ROOT/scripts/run_experiment.sh" fake-model "${X[@]}" > "$T/x5.log" 2>&1; then
  echo "FAIL: resuming e1 with other settings should stop"; exit 1
fi
grep -q "other settings" "$T/x5.log" && echo "same name, other settings -> stopped" || { echo "FAIL: same name, other settings -> stopped"; exit 1; }

# vLLM outside any container: serve_model.sh runs `vllm serve` from a venv (here a stand-in
# venv whose vllm serves the scripted model on TCP), plus the bridge to a socket file; the
# sealed agent container reaches it through that socket.
cat > "$T/models.json" <<'EOF'
{"models": [{"name": "fake-model", "round": 1, "hf_repo": "fake/model", "tensor_parallel": 1,
             "vllm_args": ["--enable-auto-tool-choice", "--tool-call-parser", "fake"]}]}
EOF
export RB_MODELS_CONFIG=$T/models.json
SRV=$T/srv/vllm.sock
RB_VLLM_VENV="$ROOT/tests/fake/venv" RB_CUDA_MODULE="" CUDA_VISIBLE_DEVICES=0 FAKE_VLLM_ARGS="$T/vllm-args.jsonl" \
  "$ROOT/scripts/serve_model.sh" fake-model "$SRV" > "$T/serve.log" 2>&1 &
SERVE=$!
for _ in $(seq 1 50); do curl -sf --unix-socket "$SRV" http://localhost/v1/models >/dev/null 2>&1 && break; sleep 0.2; done
curl -sf --unix-socket "$SRV" http://localhost/v1/models | grep -q '"fake-model"' && echo "vLLM (venv, no container) answers through the bridge socket" || { echo "FAIL: serve_model.sh"; cat "$T/serve.log"; exit 1; }
python3 -I - "$T/vllm-args.jsonl" <<'EOF' && echo "vllm serve got --host 127.0.0.1, a free port, TP 1 and the model's flags" || { echo "FAIL: vllm args"; exit 1; }
import json, sys
a = json.loads(open(sys.argv[1]).readline())
v = lambda f: a[a.index(f) + 1]
assert a[:2] == ["serve", "fake/model"], a
assert v("--host") == "127.0.0.1" and int(v("--port")) > 1024 and v("--tensor-parallel-size") == "1", a
assert v("--served-model-name") == "fake-model" and v("--tool-call-parser") == "fake", a
EOF
grep -q '^http://127.0.0.1:[0-9]*/v1$' "$T/srv/vllm.url" && echo "address written to vllm.url" || { echo "FAIL: vllm.url"; exit 1; }
rm -rf "$T/runs/fake-model"
RB_AGENT_WHERE=container "$ROOT/scripts/run_agent.sh" "$TASK" fake-model "$SRV" "$T/images" "$T/cache" "$T/runs"
check "$T/runs/fake-model/demo__calc-1/run.json" "d['status']=='ok' and d['agent_location']=='container'"
"$ROOT/scripts/evaluate_candidate.sh" "$TASK" "$T/runs/fake-model/demo__calc-1" "$T/images" "$T/cache" >/dev/null
check "$T/runs/fake-model/demo__calc-1/result.json" 'd["outcome"]=="resolved"'
# every image reaches the running model, sealed, through the agent's own forwarder
echo demo__calc-1 > "$T/access-list.txt"
RB_RUNTIME=frozen "$ROOT/scripts/check_model_access.sh" "$OUT" "$T/images" "$T/cache" fake-model "$SRV" "$T/access-list.txt" >/dev/null
check "$OUT/model_access/fake-model/demo__calc-1.json" "d['ok'] and d['via']=='container' and d['detail']['ok']"
echo demo__calc-1 > "$OUT/images_ok.txt"
python3 -I "$ROOT/scripts/summarize_model_access.py" "$OUT" fake-model | grep -q "ALL 1 IMAGES REACH ALL 1 MODELS" && echo "every image reaches the model" || { echo "FAIL: model access summary"; exit 1; }
if python3 -I "$ROOT/scripts/summarize_model_access.py" "$OUT" fake-model other-model >/dev/null; then echo "FAIL: a model nobody checked must fail the summary"; exit 1; fi
kill $SERVE; wait $SERVE 2>/dev/null || true
[[ ! -e $SRV ]] && echo "stopping serve_model.sh stops vLLM and removes the socket" || { echo "FAIL: socket left behind"; exit 1; }

# A server that already runs elsewhere (slurm_vllm_serve.sh): connect_model.sh bridges to it.
PORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 "$ROOT/tests/fake/model_server.py" "$PORT" & REMOTE=$!
"$ROOT/scripts/connect_model.sh" "http://127.0.0.1:$PORT/v1" "$T/conn/vllm.sock" > "$T/connect.log" 2>&1 & CONN=$!
for _ in $(seq 1 50); do curl -sf --unix-socket "$T/conn/vllm.sock" http://localhost/v1/models >/dev/null 2>&1 && break; sleep 0.2; done
curl -sf --unix-socket "$T/conn/vllm.sock" http://localhost/v1/models | grep -q fake-model && echo "connect_model.sh reaches a running server" || { echo "FAIL: connect_model.sh"; exit 1; }
kill $CONN $REMOTE; wait $CONN $REMOTE 2>/dev/null || true

# Image check of every task before any model runs; a broken image stops the benchmark.
mkdir -p "$T/cache/tasks/demo__calc-1" && touch "$T/cache/tasks/demo__calc-1/.done"   # as pull_task_images.sh leaves it
for RT in frozen built; do
  rm -rf "$OUT/image_check"
  RB_RUNTIME=$RT "$ROOT/scripts/check_task_image.sh" "$OUT" "$T/images" "$T/cache" demo__calc-1 >/dev/null
  check "$OUT/image_check/demo__calc-1.json" "d['ok'] and d['checks']=={'image_present':'ok','caches_ready':'ok','workspace':'ok','starts_sealed':'ok','no_internet':'ok','java':'ok','build_tool':'ok'}"
done
python3 -I "$ROOT/scripts/summarize_image_check.py" "$OUT" > "$T/imgsum.log" && grep -q "ALL IMAGES WORK" "$T/imgsum.log" && echo "all images work -> benchmark may start"
echo broken > "$T/images/tasks/demo__calc-1.sif.sha256"                   # image no longer matches its checksum
rm -rf "$OUT/image_check"
if RB_RUNTIME=frozen "$ROOT/scripts/check_task_image.sh" "$OUT" "$T/images" "$T/cache" demo__calc-1 >/dev/null; then echo "FAIL: broken image passed"; exit 1; fi
check "$OUT/image_check/demo__calc-1.json" "not d['ok'] and d['failed']=='image_present'"
if python3 -I "$ROOT/scripts/summarize_image_check.py" "$OUT" >/dev/null; then echo "FAIL: summary should fail"; exit 1; fi
echo "broken image -> image check fails -> no benchmark"
rm -f "$T/images/tasks/demo__calc-1.sif.sha256"

# The whole chain, as it would be submitted (dry run: nothing is submitted). One model at a time.
cat > "$T/models3.json" <<'EOF'
{"models": [{"name": "m1", "round": 1, "hf_repo": "x/m1", "tensor_parallel": 2, "vllm_args": []},
            {"name": "m2", "round": 1, "hf_repo": "x/m2", "tensor_parallel": 1, "vllm_args": []}]}
EOF
DRY=$(cd "$ROOT" && RB_MODELS_CONFIG=$T/models3.json OUT=$OUT RB_EXPERIMENT=e2e scripts/run_benchmark.sh --dry-run 2>&1)
python3 -I - "$DRY" <<'EOF' && echo "run_benchmark.sh: image check -> access test m1 -> m2 -> summary -> gold -> benchmark m1 -> m2, one vLLM at a time" || { echo "FAIL: run_benchmark.sh"; echo "$DRY"; exit 1; }
import re, sys
lines = [l for l in sys.argv[1].splitlines() if l.startswith("sbatch ")]
what = ["slurm_check_images.sh", "summarize_image_check.py", "rb-access-m1", "rb-access-m2", "summarize_model_access.py",
        "slurm_gold.sh", "score_gold.py", "benchmark_tasks.txt", "rb-m1", "rb-m2"]
assert len(lines) == len(what), lines
for line, w in zip(lines, what):
    assert w in line, (w, line)
dep = lambda l: re.search(r"--dependency=(\S+)", l).group(1)
assert dep(lines[2]) == "afterok:JOB[image check summary]"
assert dep(lines[3]) == "afterany:JOB[access test m1 (2 GPU)]"        # m2 waits for m1
assert dep(lines[4]) == "afterany:JOB[access test m2 (1 GPU)]"
assert dep(lines[5]) == "afterok:JOB[access test summary]"            # benchmark only if the test passed
assert dep(lines[9]) == "afterany:JOB[benchmark m1 (2 GPU)]"           # m2 waits for m1
assert "--gres=gpu:h200:2" in lines[2] and "--gres=gpu:h200:1" in lines[3] and "RB_EXPERIMENT=e2e" in lines[9]
assert all("--kill-on-invalid-dep=yes" in l for l in lines)
EOF
N_TEST=$(cd "$ROOT" && RB_MODELS_CONFIG=$T/models3.json OUT=$OUT scripts/run_benchmark.sh --dry-run --test-only 2>&1 | grep -c '^sbatch')
[[ $N_TEST == 5 ]] && echo "--test-only submits only the test" || { echo "FAIL: --test-only ($N_TEST jobs)"; exit 1; }
unset RB_MODELS_CONFIG

echo "ALL E2E CHECKS PASSED"

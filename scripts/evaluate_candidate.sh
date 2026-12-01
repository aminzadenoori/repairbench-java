#!/usr/bin/env bash
# Stage 3 (network OFF): score one candidate.patch against the hidden tests.
#   [RB_RUNTIME=built|frozen] scripts/evaluate_candidate.sh <task_dir> <run_dir> <images_dir> <cache_dir>
# <run_dir> holds candidate.patch (from run_agent.sh); result.json is written there.
#
# Fresh base checkout -> apply candidate.patch -> restore the files test.patch touches to
# base (SWE-bench convention) -> apply test.patch -> run the task's tests on the JDK frozen
# by validation -> resolved iff every fail-to-pass AND every pass-to-pass test passes.
#
# Outcomes: resolved | unresolved | patch_apply_failed | empty_patch | build_failed
#           (all count in Pass@1; build_failed = the build with the candidate fails before any
#           test result: compile error, a build check such as checkstyle, or a build file the
#           candidate changed. The gold check ran the same build on the same image and caches
#           with the gold patch, so the candidate is the difference)
#           missing_validation | missing_candidate | eval_no_test_results (kept MISSING,
#           never counted as failures: no test results because of infrastructure, e.g.
#           timeout, out of memory, a dependency missing offline with no build file changed)
#
# RB_RESCORE=1: do not build again; score the existing eval.log / eval_tests.json of <run_dir>.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
TASK=$(cd "${1:?task_dir}" && pwd)
RUN=$(cd "${2:?run_dir}" && pwd)
IMAGES=$(cd "${3:?images_dir}" && pwd)
CACHE=$(cd "${4:?cache_dir}" && pwd)
VERDICT="$TASK/validation/verdict.json"
CAND="$RUN/candidate.patch"

write() {  # <outcome> [results.json]
  python3 -I - "$1" "$VERDICT" "${2:-}" "$RUN/result.json" <<'EOF'
import json, os, re, sys
outcome, verdict_path, results_path, out = sys.argv[1:5]
# The gold check ran the SAME test command on the SAME image and caches with the gold patch and
# got test results. So a build that now fails before any test result is the candidate's failure
# (compile error, checkstyle/enforcer/other build check, a build file it broke) unless the log
# shows an infrastructure fault. A dependency missing offline counts as infrastructure, unless
# the candidate changed a build file (it then asked for something the task never needed).
FAILED = re.compile(r"BUILD FAILURE|FAILURE: Build failed|COMPILATION ERROR|Compilation failure"
                    r"|> Task \S+ FAILED|^\S+\.java:\d+: error: ", re.M)
INFRA = re.compile(r"[Tt]imed? ?out|Killed|OutOfMemoryError|No space left|Cannot allocate memory"
                   r"|Could not create the Java Virtual Machine|FATAL: ")
OFFLINE = re.compile(r"offline mode|Could not resolve|Failure to find|Non-resolvable|Could not find artifact"
                     r"|Could not transfer|Could not GET")
BUILD_FILES = re.compile(r"^\+\+\+ b/(\S*/)?(pom\.xml|build\.gradle(\.kts)?|settings\.gradle(\.kts)?"
                         r"|gradle\.properties|\.mvn/\S+)$", re.M)
def candidate_build_failure(run_dir):
    try: text = open(os.path.join(run_dir, "eval.log"), errors="replace").read()
    except OSError: return False
    if not FAILED.search(text) or INFRA.search(text): return False
    if OFFLINE.search(text):
        try: return bool(BUILD_FILES.search(open(os.path.join(run_dir, "candidate.patch"), errors="replace").read()))
        except OSError: return False
    return True
res = {"outcome": outcome}
if results_path and os.path.exists(results_path) and os.path.exists(verdict_path):
    v = json.load(open(verdict_path)); r = json.load(open(results_path))
    f2p, p2p = v["fail_to_pass"], v["pass_to_pass"]
    res["f2p_failing"] = sorted(t for t in f2p if r.get(t) != "passed")
    res["p2p_failing"] = sorted(t for t in p2p if r.get(t) != "passed")
    res["f2p_passed"] = len(f2p) - len(res["f2p_failing"])
    res["p2p_passed"] = len(p2p) - len(res["p2p_failing"])
    res["f2p_total"], res["p2p_total"] = len(f2p), len(p2p)
    if outcome == "scored":
        if not r:
            res["outcome"] = "build_failed" if candidate_build_failure(os.path.dirname(out)) else "eval_no_test_results"
        else:
            res["outcome"] = "resolved" if not res["f2p_failing"] and not res["p2p_failing"] else "unresolved"
res["counts_in_pass_at_1"] = res["outcome"] in ("resolved", "unresolved", "patch_apply_failed", "empty_patch", "build_failed")
json.dump(res, open(out, "w"), indent=1)
print(res["outcome"])
EOF
}

ok_verdict=$(python3 -I -c 'import json,sys
try: print(json.load(open(sys.argv[1]))["verdict"] == "valid_fail_to_pass")
except Exception: print(False)' "$VERDICT")
[[ $ok_verdict == True ]] || { write missing_validation; exit 0; }
if [[ ${RB_RESCORE:-0} == 1 && -f $RUN/eval.log ]]; then   # score the last build again, no rebuild
  write scored "$RUN/eval_tests.json"; exit 0
fi
[[ -f $CAND ]] || { write missing_candidate; exit 0; }
[[ -s $CAND ]] || { write empty_patch; exit 0; }

PROFILE=$(locked_jdk "$TASK"); IMG=$(image_for "$IMAGES" "$PROFILE" "$TASK")
[[ -f $IMG ]] || die "missing image $IMG"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
make_workspace "$TASK" "$W" base
if ! git -C "$W/repo" apply --whitespace=nowarn --binary "$CAND" 2>"$RUN/apply.log"; then
  write patch_apply_failed; exit 0
fi
reset_test_files "$W" "$TASK/test.patch"
apply_patch "$W" "$TASK/test.patch"
rb_setup "$TASK" "$W" "$CACHE"
CMD=$(task_test_command "$TASK" "$W")
run_offline "$IMG" "$W" "$RUN/eval.log" "$CMD" || true
collect_results "$W" "$TASK" "$RUN/eval_tests.json"
write scored "$RUN/eval_tests.json"

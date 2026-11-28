#!/usr/bin/env bash
# Image check for ONE task: is its image usable for the benchmark? Run it for every task
# BEFORE any model runs (scripts/slurm_check_images.sh does all 250 as a Slurm array, and
# scripts/run_benchmark.sh only starts the models if every image passed).
#
#   [RB_RUNTIME=frozen|built] scripts/check_task_image.sh <out_dir> <images_dir> <cache_dir> <instance_id>
#
# Checks, in order (the first failure stops the rest):
#   image_present   the .sif exists (frozen: pulled now if missing) and matches its .sha256
#   caches_ready    the task's dependency caches were extracted from the image
#   workspace       the repository checks out at the task's base commit from its bundle
#   starts_sealed   the image starts with --network none --containall
#   no_internet     inside it: no DNS, no TCP to the internet
#   java            `java -version` works (with the task's JAVA_HOME)
#   build_tool      Maven (`mvn -v`) or the Gradle wrapper / gradle, as the task needs
# Writes <out_dir>/image_check/<instance_id>.json {"ok": true|false, "failed": <check>, ...}
# and exits 0 if ok. Already-passed tasks are skipped (RB_RECHECK=1 checks again).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
export RB_RUNTIME=${RB_RUNTIME:-frozen}
. "$HERE/lib.sh"
OUT=$(cd "${1:?out_dir}" && pwd); IMAGES=${2:?images_dir}; CACHE=${3:?cache_dir}; ID=${4:?instance_id}
mkdir -p "$OUT/image_check" "$IMAGES" "$CACHE"
RES=$OUT/image_check/$ID.json
if [[ ${RB_RECHECK:-0} != 1 && -f $RES ]] && python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["ok"] else 1)' "$RES"; then
  echo "$ID: passed before ($RES)"; exit 0
fi

TD=$(python3 -I -c '
import json, sys
m = {t["instance_id"]: t["task_dir"] for t in json.load(open(sys.argv[1]))}
print(m.get(sys.argv[2], ""))' "$OUT/manifest.json" "$ID")
[[ -n $TD ]] || die "unknown instance $ID (not in $OUT/manifest.json)"
T=$OUT/$TD
LOG=$OUT/image_check/$ID.log; : > "$LOG"
CHECKS=()          # name=ok|fail
FAILED=""
record() { CHECKS+=("$1=$2"); [[ $2 == ok || -n $FAILED ]] || FAILED=$1; echo "  $1: $2" | tee -a "$LOG"; }
step() {  # step <name> <command...>: run, record, stop at the first failure
  local name=$1; shift
  [[ -n $FAILED ]] && return 0
  echo "== $name: $*" >>"$LOG"
  if "$@" >>"$LOG" 2>&1; then record "$name" ok; else record "$name" fail; fi
}

echo "$ID ($RB_RUNTIME)"
if [[ $RB_RUNTIME == frozen ]]; then
  IMG=$(image_for "$IMAGES" frozen "$T")
  [[ -s $IMG ]] || "$HERE/pull_task_images.sh" "$OUT" "$IMAGES" "$CACHE" "$ID" >>"$LOG" 2>&1 || true
else
  IMG=$(image_for "$IMAGES" "$(jdk_profiles "$T" "$IMAGES" | head -1)" "$T")
fi
sha_ok() { [[ -s $IMG ]] || return 1; [[ -s $IMG.sha256 ]] || return 0; [[ $(sha256sum "$IMG" | cut -d' ' -f1) == "$(cat "$IMG.sha256")" ]]; }
step image_present sha_ok
caches_ok() { [[ $RB_RUNTIME != frozen ]] || [[ -f $(task_cache "$T" "$CACHE")/.done ]]; }
step caches_ready caches_ok

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
[[ -f $T/repo.bundle ]] || "$HERE/make_bundles.sh" "$OUT" "$(meta "$T" 'd["repository"]')" >>"$LOG" 2>&1 || true
ws() { make_workspace "$T" "$W" base && rb_setup "$T" "$W" "$CACHE"; }
step workspace ws
inside() {  # run a command in the sealed image, like the gold check and the agent do
  apptainer exec --net --network none --containall --no-home \
    "${RB_BINDS[@]}" --pwd /work/repo "${RB_OFFLINE_ENV[@]}" "$IMG" bash -lc "$*"
}
step starts_sealed inside true
noinet() {
  ! inside "getent hosts github.com" &&
  ! inside "(exec 3<>/dev/tcp/140.82.112.3/443)" &&
  ! inside "python3 -c \"import socket; socket.create_connection(('repo1.maven.org', 443), 10)\""
}
step no_internet noinet
step java inside 'if [ -n "${JAVA_HOME:-}" ]; then "$JAVA_HOME/bin/java" -version; else java -version; fi'
TOOL=$(meta "$T" 'd["environment"].get("build_tool") or "maven"')
if [[ $TOOL == gradle ]]; then step build_tool inside 'test -x ./gradlew || command -v gradle'
else step build_tool inside 'mvn -v'; fi

OK=true; [[ -z $FAILED ]] || OK=false
python3 -I - "$RES" "$ID" "$RB_RUNTIME" "$IMG" "$OK" "$FAILED" "$TOOL" "${CHECKS[@]}" <<'EOF'
import json, sys
res, iid, runtime, img, ok, failed, tool, *checks = sys.argv[1:]
json.dump({"instance_id": iid, "ok": ok == "true", "failed": failed or None, "runtime": runtime,
           "image": img, "build_tool": tool,
           "checks": dict(c.split("=", 1) for c in checks)}, open(res, "w"), indent=1)
EOF
if [[ $OK == true ]]; then echo "$ID: image OK"; exit 0; fi
echo "$ID: FAILED at $FAILED (log: $LOG)"; exit 1

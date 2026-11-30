#!/usr/bin/env bash
# Stage 1 (network ON) for a frozen image: download everything the task's tests need into its
# cache, so the later runs (gold check, agent, evaluation), which are all OFFLINE, find it.
#   [RB_RUNTIME=frozen] scripts/warm_frozen.sh <task_dir> <images_dir> <cache_dir>
#
# The published images hold the dependencies needed to compile, but not what is fetched only
# when tests first run: the Surefire/JUnit providers, Maven extensions from .mvn/extensions.xml
# (e.g. takari-local-repository), snapshot parent POMs, Gradle test dependencies. This runs the
# task's own test command once in its own image, WITH network, with gold.patch and test.patch
# applied, into a copy of its cache, then copies anything new back into
# <cache>/tasks/<instance_id>/{m2,gradle}. Test failures here are expected and ignored.
# Done once per task (<cache>/tasks/<id>/.warm); RB_REWARM=1 does it again.
set -uo pipefail
export RB_RUNTIME=frozen
. "$(dirname "$0")/lib.sh"
TASK=$(cd "${1:?task_dir}" && pwd); IMAGES=${2:?images_dir}; CACHE=${3:?cache_dir}
C=$(task_cache "$TASK" "$CACHE")
ID=$(task_id "$TASK")
[[ ${RB_REWARM:-0} == 1 || ! -f $C/.warm ]] || { echo "$ID: warmed before"; exit 0; }
IMG=$(image_for "$IMAGES" frozen "$TASK")
[[ -s $IMG ]] || die "missing image $IMG (pull it first)"
TOOL=$(meta "$TASK" 'd["environment"]["build_tool"]')

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
make_workspace "$TASK" "$W" base || die "$ID: workspace"
apply_patch "$W" "$TASK/gold.patch"
apply_patch "$W" "$TASK/test.patch"
rb_setup "$TASK" "$W" "$CACHE"                 # copies the image's caches into $W/m2, $W/gradle-home
rm -f "$W/gradle-home/init.d/repairbench-offline.gradle"
# Gradle: also print every project of the build with its folder, so the test command can use
# the real Gradle project names (scripts/lib.sh: task_test_command, <task>/gradle_projects.txt)
cat > "$W/gradle-home/init.d/repairbench-projects.gradle" <<'EOF'
gradle.projectsLoaded { g ->
  def root = g.rootProject.projectDir.toPath()
  g.rootProject.allprojects { p -> println "RBPROJ ${p.path} ${root.relativize(p.projectDir.toPath())}" }
}
EOF
TEST_CMD=$(task_test_command "$TASK" "$W") || die "$ID: no test command"
TEST_CMD=${TEST_CMD//mvn -o /mvn }; TEST_CMD=${TEST_CMD// --offline/}

# The same environment as the offline runs, except: network on, Maven/Gradle not offline.
# RB_OFFLINE_ENV holds pairs: --env KEY=VALUE
ENV=()
for (( i = 0; i < ${#RB_OFFLINE_ENV[@]}; i += 2 )); do
  kv=${RB_OFFLINE_ENV[i+1]}
  case $kv in
    MAVEN_ARGS=*) ENV+=(--env "MAVEN_ARGS=-B -Dmaven.repo.local=/work/m2") ;;
    REPAIRBENCH_OFFLINE=*) ;;
    *) ENV+=("${RB_OFFLINE_ENV[i]}" "$kv") ;;
  esac
done
ONLINE=(apptainer exec --containall --no-home "${RB_BINDS[@]}" --pwd /work/repo "${ENV[@]}" "$IMG" bash -lc)
LOG=$C/warm.log
case $TOOL in
  maven)
    "${ONLINE[@]}" "$TEST_CMD -Dmaven.test.failure.ignore=true" >"$LOG" 2>&1 || true
    # A parent POM "-SNAPSHOT" that no longer exists anywhere (Sonatype deletes old snapshots,
    # e.g. jackson-base:2.16.0-SNAPSHOT): put the RELEASED POM of the same version into the
    # task's cache under the snapshot's name, then build again. Only the cache changes, never
    # the repository; every substitution is listed in <task>/substituted_parents.txt.
    if python3 -I - "$LOG" "$W/m2" "$TASK/substituted_parents.txt" <<'PY'
import os, re, sys, urllib.request
log, m2, record = sys.argv[1:4]
text = open(log, errors="replace").read()
found = set()
for line in text.splitlines():
    if "Non-resolvable parent POM" in line or "Failure to find" in line:
        found.update(re.findall(r"([\w.\-]+):([\w.\-]+):pom:([0-9][\w.\-]*?)-SNAPSHOT\b", line))
done = []
for g, a, v in sorted(found):
    url = f"https://repo.maven.apache.org/maven2/{g.replace('.', '/')}/{a}/{v}/{a}-{v}.pom"
    try:
        pom = urllib.request.urlopen(url, timeout=60).read().decode("utf-8")
    except Exception as e:
        print(f"  no released {g}:{a}:{v} to stand in for the snapshot ({type(e).__name__})"); continue
    # the project's own <version>: the first <version>V</version> after the <parent> block
    # (whatever the order of the other elements)
    par = re.search(r"<parent>.*?</parent>", pom, re.S)
    start = par.end() if par else 0
    m = re.compile(rf"<version>\s*{re.escape(v)}\s*</version>").search(pom, start)
    if m:
        pom2 = pom[:m.start()] + f"<version>{v}-SNAPSHOT</version>" + pom[m.end():]
    elif par:   # the version is inherited from the parent: state it explicitly
        pom2 = pom[:par.end()] + f"\n  <version>{v}-SNAPSHOT</version>" + pom[par.end():]
    else:
        am = re.search(rf"<artifactId>\s*{re.escape(a)}\s*</artifactId>", pom)
        pom2 = pom[:am.end()] + f"\n  <version>{v}-SNAPSHOT</version>" + pom[am.end():] if am else pom
    if pom2 == pom:
        print(f"  could not set the version in {a}-{v}.pom; skipped"); continue
    d = os.path.join(m2, *g.split("."), a, f"{v}-SNAPSHOT")
    os.makedirs(d, exist_ok=True)
    for f in os.listdir(d):
        if f.endswith(".lastUpdated") or f == "resolver-status.properties":
            os.remove(os.path.join(d, f))
    open(os.path.join(d, f"{a}-{v}-SNAPSHOT.pom"), "w").write(pom2)
    done.append(f"{g}:{a}:{v}-SNAPSHOT  <-  released {g}:{a}:{v}  ({url})")
if done:
    with open(record, "a") as f:
        f.write("".join(x + "\n" for x in done))
    for x in done: print("  substituted parent POM " + x)
sys.exit(0 if done else 1)
PY
    then
      "${ONLINE[@]}" "$TEST_CMD -Dmaven.test.failure.ignore=true" >"$LOG" 2>&1 || true
    fi ;;
  gradle)
    G=gradle; [[ -x $W/repo/gradlew ]] && G=./gradlew
    "${ONLINE[@]}" "$G --version; $TEST_CMD --continue" >"$LOG" 2>&1 || true ;;
  *) die "$ID: unknown build tool $TOOL" ;;
esac

if [[ $TOOL == gradle ]]; then
  grep -E '^RBPROJ :' "$LOG" | sort -u | sed 's/^RBPROJ //' > "$TASK/gradle_projects.txt"
  echo "$ID: $(grep -c . "$TASK/gradle_projects.txt") Gradle projects listed ($TASK/gradle_projects.txt)"
fi

# keep what was downloaded (new files only; the image's own files stay as they were)
NEW=0
if [[ -d $W/m2 ]]; then
  mkdir -p "$C/m2"; B=$(find "$C/m2" -type f | wc -l)
  cp -rn "$W/m2/." "$C/m2/" 2>/dev/null || true
  NEW=$(( $(find "$C/m2" -type f | wc -l) - B ))
fi
if [[ -d $W/gradle-home/caches ]]; then
  mkdir -p "$C/gradle"
  cp -rn "$W/gradle-home/caches" "$W/gradle-home/wrapper" "$C/gradle/" 2>/dev/null || true
  rm -rf "$C/gradle/caches"/*/*.lock 2>/dev/null || true
fi
# Mark the task warmed only if nothing is still missing; otherwise the next run tries again.
MISSING='Non-resolvable parent POM|Failure to find|could not be resolved|Could not resolve|Could not transfer|Could not find artifact|Could not GET|UnknownHost|Unknown host|Network is unreachable|Connection refused|Connect timed out|in offline mode|^Error for command|FATAL: '
if grep -qE "$MISSING" "$LOG"; then
  echo "$ID: NOT warmed: downloads failed ($NEW new Maven files). First errors in $LOG:"
  grep -m4 -E "$MISSING" "$LOG" | cut -c1-220 | sed 's/^/    /'
  exit 1
fi
touch "$C/.warm"
echo "$ID: warmed with network ($NEW new Maven files; log $LOG)"
exit 0

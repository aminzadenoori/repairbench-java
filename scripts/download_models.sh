#!/usr/bin/env bash
# Download models from configs/models.json to shared storage (network node), once for the group.
#   MODELS_ROOT=/shared/models scripts/download_models.sh [model-name ...]   (default: round 1)
# Optional: vLLM can also load a model straight from the Hugging Face cache (serve_model.sh
# uses $MODELS_ROOT/<name> when it is here, else the model's Hugging Face id).
# Needs: pip install -U "huggingface_hub[cli]"; HF_TOKEN set if a model is gated.
set -euo pipefail
MODELS_ROOT=${MODELS_ROOT:?set MODELS_ROOT to the shared weights folder}
HERE=$(cd "$(dirname "$0")/.." && pwd)
python3 -I - "$HERE/configs/models.json" "$@" <<'EOF' |
import json, sys
want = set(sys.argv[2:])
for m in json.load(open(sys.argv[1]))["models"]:
    if m["name"] in want or (not want and m.get("round", 1) == 1):
        print(m["name"], m["hf_repo"])
EOF
while read -r NAME REPO; do
  D=$MODELS_ROOT/$NAME
  if [[ -d $D && ! -w $D ]]; then          # shared folder: someone else downloaded it
    if [[ -s $D.sha256 ]]; then echo "$NAME: already downloaded by $(stat -c %U "$D"); skipping"
    else echo "$NAME: $(stat -c %U "$D") is downloading it (or stopped halfway); skipping"; fi
    continue
  fi
  echo "downloading $REPO -> $MODELS_ROOT/$NAME"
  hf download "$REPO" --local-dir "$MODELS_ROOT/$NAME"
  (cd "$MODELS_ROOT/$NAME" && find . -type f ! -path './.cache/*' -print0 | sort -z | xargs -0 sha256sum) \
      > "$MODELS_ROOT/$NAME.sha256"
done
echo "done; record the .sha256 files with the run artifacts"

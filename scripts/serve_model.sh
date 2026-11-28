#!/usr/bin/env bash
# Start ONE vLLM server for one model: plain `vllm serve` from a Python venv, outside any
# container, exactly like a hand-written vLLM job:
#     module load <cuda>; source <venv>/bin/activate; vllm serve <model> --port ... <flags>
# The flags and the GPU count come from configs/models.json.
#
#   scripts/serve_model.sh <model-name> [socket-path|auto] [tensor-parallel]
#
# vLLM listens on TCP 127.0.0.1:<port> of this node (a free port, so two servers on one node
# never clash). The sealed agent containers have no network, so this script also starts a
# small bridge, agent/uds_proxy.py --to-tcp, that answers on a socket file and passes every
# request to that port: agent containers mount the socket's folder and reach the model that
# way, and still cannot reach anything else.
#   socket-path: "" or "auto" makes a unique one, /tmp/$USER-rb/<id>/vllm.sock
#                (<id> = <user>_<timestamp>_<random>, scripts/new_id.sh)
#   tensor-parallel (= number of GPUs): default from configs/models.json
# Writes <socket folder>/vllm.url (http://127.0.0.1:<port>/v1). Stays in the foreground while
# the server runs; stopping it stops vLLM and the bridge.
#
# Settings (environment):
#   RB_VLLM_VENV    venv with vLLM          (default $HOME/LLM/.venv)
#   RB_CUDA_MODULE  module to load first    (default /cm/shared/modulefiles/cuda13.0/toolkit/13.0.2;
#                                            "" = load none)
#   RB_VLLM_HOST    address vLLM listens on (default 127.0.0.1: only this node; 0.0.0.0 lets
#                                            agent jobs on other nodes connect, see
#                                            scripts/slurm_vllm_serve.sh)
#   RB_VLLM_PORT    port                    (default: a free one)
#   RB_VLLM_OFFLINE=1  never download: weights must be in $MODELS_ROOT/<name> or the HF cache
# Weights: $MODELS_ROOT/<name> if downloaded there (scripts/download_models.sh), else the
# model's Hugging Face id (vLLM uses the Hugging Face cache, downloading on first use).
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${1:?usage: serve_model.sh <model-name> [socket-path|auto] [tensor-parallel]}
SOCK=${2:-auto}
TP=${3:-}
[[ -z $SOCK || $SOCK == auto ]] && SOCK=/tmp/${USER:-$(id -un)}-rb/$("$HERE/scripts/new_id.sh")/vllm.sock
SOCKDIR=$(dirname "$SOCK")
mkdir -p "$SOCKDIR"; chmod 700 "$SOCKDIR"; rm -f "$SOCK"

M="$HERE/scripts/models.py"
HF_REPO=$("$M" get "$NAME" hf_repo)                       # fails for an unknown model
[[ -n $TP ]] || TP=$("$M" get "$NAME" tensor_parallel)
mapfile -t ARGS < <("$M" args "$NAME")
SRC=$HF_REPO
[[ -n ${MODELS_ROOT:-} && -f $MODELS_ROOT/$NAME/config.json ]] && SRC=$MODELS_ROOT/$NAME

# --- the same steps as a hand-written vLLM job
CUDA_MODULE=${RB_CUDA_MODULE-/cm/shared/modulefiles/cuda13.0/toolkit/13.0.2}
if [[ -n $CUDA_MODULE ]]; then
  if type module >/dev/null 2>&1; then module load "$CUDA_MODULE"
  else echo "warning: no 'module' command here; not loading $CUDA_MODULE" >&2; fi
fi
VENV=${RB_VLLM_VENV:-$HOME/LLM/.venv}
[[ -f $VENV/bin/activate ]] || { echo "no venv at $VENV (set RB_VLLM_VENV; see README: vLLM)" >&2; exit 2; }
# shellcheck disable=SC1091
source "$VENV/bin/activate"
command -v vllm >/dev/null || { echo "vllm is not installed in $VENV" >&2; exit 2; }

# --- GPUs: Slurm's choice (CUDA_VISIBLE_DEVICES), at least TP of them
if [[ -n ${CUDA_VISIBLE_DEVICES:-} ]]; then NGPU=$(tr ',' '\n' <<<"$CUDA_VISIBLE_DEVICES" | grep -c .)
else NGPU=$(nvidia-smi -L 2>/dev/null | grep -c '^GPU' || true); fi
echo "model $NAME ($SRC), GPUs ${CUDA_VISIBLE_DEVICES:-<all on node>} ($NGPU), tensor-parallel $TP"
(( NGPU >= TP )) || { echo "need $TP GPUs for tensor-parallel $TP, this job has $NGPU" >&2; exit 2; }

HOST=${RB_VLLM_HOST:-127.0.0.1}
PORT=${RB_VLLM_PORT:-$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')}
BRIDGE_HOST=$HOST; [[ $HOST == 0.0.0.0 ]] && BRIDGE_HOST=127.0.0.1
echo "http://$BRIDGE_HOST:$PORT/v1" > "$SOCKDIR/vllm.url"
echo "socket: $SOCK   vLLM: http://$HOST:$PORT/v1"

export VLLM_NO_USAGE_STATS=1 DO_NOT_TRACK=1
[[ ${RB_VLLM_OFFLINE:-0} == 1 ]] && export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1

python3 -I "$HERE/agent/uds_proxy.py" --to-tcp "$SOCK" "$BRIDGE_HOST:$PORT" &
BRIDGE=$!
vllm serve "$SRC" --served-model-name "$NAME" --host "$HOST" --port "$PORT" \
  --tensor-parallel-size "$TP" "${ARGS[@]}" &
VLLM=$!
trap 'kill $VLLM $BRIDGE 2>/dev/null || true; wait $VLLM 2>/dev/null || true; rm -f "$SOCK"' EXIT
trap 'exit 143' TERM INT
wait $VLLM

#!/usr/bin/env bash
# Start ONE vLLM server for one model: plain `vllm serve` from a Python venv, no container,
# like a hand-written vLLM job (module load <cuda>; source <venv>/bin/activate; vllm serve ...),
# but WITHOUT INTERNET: vLLM runs in a network namespace of its own (unshare --user --net),
# which has nothing but its own loopback. It answers on a Unix socket file (--uds) on the
# node's local disk, exactly as before; the sealed agent containers mount that file's folder
# and reach it through their own proxy (agent/uds_proxy.py). No TCP port is opened at all.
#
#   scripts/serve_model.sh <model-name> [socket-path|auto] [tensor-parallel]
#   socket-path: "" or "auto" makes a unique one, /tmp/$USER-rb/<id>/vllm.sock
#                (<id> = <user>_<timestamp>_<random>, scripts/new_id.sh)
#   tensor-parallel (= number of GPUs): default from configs/models.json
#
# Before vLLM starts, the script proves from inside that namespace that there is no internet
# (DNS and TCP to the internet must fail) and writes <socket folder>/vllm-selftest.json; it
# stops if the internet is reachable. Since vLLM cannot download, the weights must be on disk:
# $MODELS_ROOT/<name> (scripts/download_models.sh, on a node with network) or the Hugging Face
# cache (HF_HOME). Stays in the foreground; stopping it stops vLLM and removes the socket.
#
# Settings (environment):
#   RB_VLLM_VENV    venv with vLLM          (default $HOME/LLM/.venv)
#   RB_CUDA_MODULE  module to load first    (default /cm/shared/modulefiles/cuda13.0/toolkit/13.0.2;
#                                            "" = load none)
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
if [[ -n ${MODELS_ROOT:-} && -f $MODELS_ROOT/$NAME/config.json ]]; then SRC=$MODELS_ROOT/$NAME
else SRC=$HF_REPO; fi                                     # must then be in the Hugging Face cache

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

# --- weights must be on disk: vLLM will have no internet
if [[ $SRC == "$HF_REPO" ]]; then
  HF_HOME=${HF_HOME:-$HOME/.cache/huggingface} \
    python3 -I -c 'import sys
try:
    from huggingface_hub import snapshot_download
    snapshot_download(sys.argv[1], local_files_only=True)
except Exception as e:
    sys.exit(f"{sys.argv[1]} is not in the Hugging Face cache ({type(e).__name__})")' "$HF_REPO" ||
  { echo "download it first, on a node with network: scripts/download_models.sh $NAME" >&2; exit 2; }
fi

# --- GPUs: Slurm's choice (CUDA_VISIBLE_DEVICES), at least TP of them
if [[ -n ${CUDA_VISIBLE_DEVICES:-} ]]; then NGPU=$(tr ',' '\n' <<<"$CUDA_VISIBLE_DEVICES" | grep -c .)
else NGPU=$(nvidia-smi -L 2>/dev/null | grep -c '^GPU' || true); fi
echo "model $NAME ($SRC), GPUs ${CUDA_VISIBLE_DEVICES:-<all on node>} ($NGPU), tensor-parallel $TP"
(( NGPU >= TP )) || { echo "need $TP GPUs for tensor-parallel $TP, this job has $NGPU" >&2; exit 2; }
echo "socket: $SOCK"

# --- offline, and the multi-GPU processes meet on the namespace's own loopback
export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 VLLM_NO_USAGE_STATS=1 DO_NOT_TRACK=1
export VLLM_HOST_IP=127.0.0.1 GLOO_SOCKET_IFNAME=lo NCCL_SOCKET_IFNAME=lo

# Inside the new network namespace: bring up loopback, prove there is no internet, then vLLM.
SEALED=$(cat <<'EOS'
set -euo pipefail
python3 -I -c "import fcntl,socket,struct; s=socket.socket(); f=struct.unpack('16sH14x', fcntl.ioctl(s, 0x8913, struct.pack('16sH14x', b'lo', 0)))[1]; fcntl.ioctl(s, 0x8914, struct.pack('16sH14x', b'lo', f | 1))"
python3 -I - "$RB_SELFTEST" <<'PY'
import json, socket, sys
probes = {}
def probe(name, fn):
    try:
        fn(); probes[name] = "REACHABLE"
    except OSError:
        probes[name] = "blocked"
probe("dns_huggingface", lambda: socket.getaddrinfo("huggingface.co", 443))
probe("tcp_internet_ip", lambda: socket.create_connection(("140.82.112.3", 443), 5).close())
probe("tcp_dns_server", lambda: socket.create_connection(("8.8.8.8", 53), 5).close())
sealed = all(v == "blocked" for v in probes.values())
json.dump({"vllm_network_sealed": sealed, "probes": probes}, open(sys.argv[1], "w"), indent=1)
print("vLLM network namespace:", "no internet" if sealed else f"INTERNET REACHABLE {probes}", flush=True)
sys.exit(0 if sealed else 1)
PY
exec vllm serve "$@"
EOS
)
export RB_SELFTEST=$SOCKDIR/vllm-selftest.json
unshare --user --map-root-user --net bash -c "$SEALED" vllm-sealed \
  "$SRC" --served-model-name "$NAME" --uds "$SOCK" --tensor-parallel-size "$TP" "${ARGS[@]}" &
VLLM=$!
trap 'kill $VLLM 2>/dev/null || true; wait $VLLM 2>/dev/null || true; rm -f "$SOCK"' EXIT
trap 'exit 143' TERM INT
wait $VLLM

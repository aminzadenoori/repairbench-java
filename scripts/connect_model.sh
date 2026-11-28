#!/usr/bin/env bash
# Make a vLLM server that is ALREADY running (e.g. started by scripts/slurm_vllm_serve.sh,
# possibly on another node) reachable for the sealed agent containers on THIS node: a bridge
# that answers on a socket file and passes every request to the server's address.
#
#   scripts/connect_model.sh <http://host:port/v1 | host:port> [socket-path|auto]
#
# Stays in the foreground; stopping it removes the socket. Prints the socket path first.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
URL=${1:?usage: connect_model.sh <http://host:port/v1> [socket-path|auto]}
SOCK=${2:-auto}
[[ -z $SOCK || $SOCK == auto ]] && SOCK=/tmp/${USER:-$(id -un)}-rb/$("$HERE/scripts/new_id.sh")/vllm.sock
TARGET=${URL#http://}; TARGET=${TARGET%%/*}
[[ $TARGET == *:* ]] || { echo "need host:port, got $URL" >&2; exit 2; }
mkdir -p "$(dirname "$SOCK")"; chmod 700 "$(dirname "$SOCK")"
echo "http://$TARGET/v1" > "$(dirname "$SOCK")/vllm.url"
echo "socket: $SOCK   ->   http://$TARGET/v1"
python3 -I "$HERE/agent/uds_proxy.py" --to-tcp "$SOCK" "$TARGET" &
BRIDGE=$!
trap 'kill $BRIDGE 2>/dev/null || true; rm -f "$SOCK"' EXIT
trap 'exit 143' TERM INT
wait $BRIDGE

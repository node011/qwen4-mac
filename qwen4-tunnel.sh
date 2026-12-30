#!/usr/bin/env bash
# qwen4-tunnel.sh — reach the local qwen4 oMLX API (127.0.0.1:9090 on the Mac) from another
# machine (VSI / VM / laptop) over SSH, without exposing the model server to the network.
#
# MODES
#   client    (run on the VSI/remote machine)
#             ssh -L LOCAL_PORT:127.0.0.1:LLM_PORT  MAC_USER@MAC_HOST
#             Result on VSI: http://127.0.0.1:LOCAL_PORT/v1
#
#   reverse   (run on the Mac, if the VSI cannot SSH into the Mac — NAT etc.)
#             ssh -R REMOTE_PORT:127.0.0.1:LLM_PORT VSI_USER@VSI_HOST
#             Result on VSI: http://127.0.0.1:REMOTE_PORT/v1
#
#   check     curl the local endpoint to verify the tunnel/model
#
# CONFIG (env vars or flags)
#   MAC_HOST=192.168.1.2       Mac address/hostname (client mode)
#   MAC_USER=joyojoyalappat    SSH user on the Mac (client mode)
#   VSI_HOST=                  hostname/IP of VSI (reverse mode, required)
#   VSI_USER=                  SSH user on VSI (reverse mode, default: $USER)
#   LLM_PORT=9090              oMLX port on the Mac
#   LOCAL_PORT=9090            local forwarded port (client mode)
#   REMOTE_PORT=19090          remote forwarded port (reverse mode)
#
# Examples:
#   # on the VSI:
#   MAC_HOST=192.168.1.2 ./qwen4-tunnel.sh client
#   # then: base URL http://127.0.0.1:9090/v1  model Qwen4-35B-A3B-Uncensored-oQ4e-MTP
#
#   # on the Mac (fallback if Mac cannot accept SSH):
#   VSI_HOST=10.0.0.5 VSI_USER=me ./qwen4-tunnel.sh reverse
#
# NOTES
#   - Needs Remote Login enabled on the Mac (client mode):  sudo systemsetup -setremotelogin on
#   - Keeps the tunnel alive: auto-reconnects after drops; Ctrl-C cleans up.
#   - Keep the Mac awake while used:  caffeinate -dis &
#   - The model server stays loopback-only on the Mac; do not bind it to 0.0.0.0 (no auth).
set -u

MODE="${1:-client}"
if [ "$MODE" = "-h" ] || [ "$MODE" = "--help" ]; then
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0
fi
shift || true

CHECK_ARG=""
if [ "$MODE" = "check" ] && [ $# -gt 0 ] && [[ "$1" =~ ^[0-9]+$ ]]; then
  CHECK_ARG="$1"; shift
fi

MAC_HOST="${MAC_HOST:-192.168.1.2}"
MAC_USER="${MAC_USER:-$(whoami)}"
VSI_HOST="${VSI_HOST:-}"
VSI_USER="${VSI_USER:-$(whoami)}"
LLM_PORT="${LLM_PORT:-9090}"
LOCAL_PORT="${LOCAL_PORT:-9090}"
REMOTE_PORT="${REMOTE_PORT:-19090}"

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --mac-host) MAC_HOST="$2"; shift 2 ;;
    --mac-user) MAC_USER="$2"; shift 2 ;;
    --vsi-host) VSI_HOST="$2"; shift 2 ;;
    --vsi-user) VSI_USER="$2"; shift 2 ;;
    --llm-port) LLM_PORT="$2"; shift 2 ;;
    --local-port) LOCAL_PORT="$2"; shift 2 ;;
    --remote-port) REMOTE_PORT="$2"; shift 2 ;;
    *) echo "unknown argument: $1 (use --help)"; exit 2 ;;
  esac
done

SSH_OPTS=(-N -o ServerAliveInterval=30 -o ServerAliveCountMax=3
          -o ExitOnForwardFailure=yes -o ConnectTimeout=10)

url_check() {
  local port="$1"
  curl -s -m 3 "http://127.0.0.1:${port}/v1/models" 2>/dev/null \
    | grep -q "Qwen4-35B-A3B" 2>/dev/null
}

check() {
  local port="${1:-$LOCAL_PORT}"
  if url_check "$port"; then
    echo "OK — model reachable at http://127.0.0.1:${port}/v1"
    curl -s -m 3 "http://127.0.0.1:${port}/v1/models" \
      | python3 -c "import json,sys; d=json.load(sys.stdin)['data']; print('models:', ', '.join(m['id'] for m in d))" 2>/dev/null || true
    return 0
  else
    echo "NOT reachable at http://127.0.0.1:${port}/v1"
    return 1
  fi
}

if [ "$MODE" = "check" ]; then
  check "${CHECK_ARG:-$LOCAL_PORT}"
  exit $?
fi

if [ "$MODE" != "client" ] && [ "$MODE" != "reverse" ]; then
  echo "usage: $0 {client|reverse|check} [flags]  (see --help)"
  exit 2
fi

SSH_PID=""
cleanup() {
  [ -n "$SSH_PID" ] && kill "$SSH_PID" 2>/dev/null || true
  exit 0
}
trap cleanup INT TERM

if [ "$MODE" = "client" ]; then
  TARGET="${MAC_USER}@${MAC_HOST}"
  FWD=(-L "${LOCAL_PORT}:127.0.0.1:${LLM_PORT}")
  CHECK_PORT="$LOCAL_PORT"
  WHAT="http://127.0.0.1:${LOCAL_PORT}/v1"
  echo "qwen4-tunnel: client mode — forwarding local :${LOCAL_PORT} → ${MAC_HOST}:${LLM_PORT} (via ${TARGET})"
  echo "  endpoint: ${WHAT}   model: Qwen4-35B-A3B-Uncensored-oQ4e-MTP"
  if lsof -nP -iTCP:"${LOCAL_PORT}" -sTCP:LISTEN >/dev/null 2>&1; then
    echo "ERROR: local port ${LOCAL_PORT} is already in use. Set LOCAL_PORT=19090." >&2
    exit 1
  fi
else
  if [ -z "$VSI_HOST" ]; then
    echo "ERROR: reverse mode needs VSI_HOST (e.g. VSI_HOST=10.0.0.5 $0 reverse)" >&2
    exit 2
  fi
  TARGET="${VSI_USER}@${VSI_HOST}"
  FWD=(-R "${REMOTE_PORT}:127.0.0.1:${LLM_PORT}")
  CHECK_PORT="$REMOTE_PORT"
  WHAT="http://127.0.0.1:${REMOTE_PORT}/v1"
  echo "qwen4-tunnel: reverse mode — forwarding ${VSI_HOST} :${REMOTE_PORT} → this Mac's :${LLM_PORT} (via ${TARGET})"
  echo "  endpoint ON THE VSI: ${WHAT}   model: Qwen4-35B-A3B-Uncensored-oQ4e-MTP"
fi

while true; do
  echo "[$(date '+%H:%M:%S')] connecting: ssh ${SSH_OPTS[*]} ${FWD[*]} ${TARGET}"
  ssh "${SSH_OPTS[@]}" "${FWD[@]}" "$TARGET" &
  SSH_PID=$!

  if [ "$MODE" = "client" ]; then
    ok=""
    for _ in $(seq 1 15); do
      sleep 1
      if url_check "$CHECK_PORT"; then ok=1; break; fi
      kill -0 "$SSH_PID" 2>/dev/null || break
    done
    if [ -n "$ok" ]; then
      echo "[$(date '+%H:%M:%S')] tunnel UP — endpoint ${WHAT}  (Ctrl-C to stop)"
    else
      echo "[$(date '+%H:%M:%S')] tunnel connected but model not answering yet — check qwen4 status on the Mac." >&2
    fi
  else
    sleep 3
    echo "[$(date '+%H:%M:%S')] reverse tunnel active — on VSI use ${WHAT}  (Ctrl-C to stop)"
  fi

  wait "$SSH_PID"
  echo "[$(date '+%H:%M:%S')] ssh exited ($?) — reconnecting in 5s"
  SSH_PID=""
  sleep 5
done

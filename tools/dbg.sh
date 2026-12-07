#!/bin/bash
# Talk to an app's debug server from the Mac.
#   tools/dbg.sh <ChatGPT|Claude> info|log [from]|tail|logfile|cookies|snap [out.png]|snapview [out.png]|eval <js|->|cmd <command...>
# Env: IPHONE_IP (default 192.168.29.234), DBG_TIMEOUT (curl seconds, default 60)
set -euo pipefail
cd "$(dirname "$0")/.."
A=${1:?app}; shift; OP=${1:?op}; shift || true
case $A in ChatGPT) PORT=8777;; Claude) PORT=8778;; *) echo "unknown app"; exit 2;; esac
BASE="http://${IPHONE_IP:-192.168.29.234}:$PORT"
H=(-sS --max-time ${DBG_TIMEOUT:-60} -H "X-Token: $(cat .debug-token)")
case $OP in
  info|cookies|logfile) curl "${H[@]}" "$BASE/$OP";;
  log) curl "${H[@]}" "$BASE/log?from=${1:-1}";;
  tail) # follow the log
    N=${1:-1}
    while true; do
      OUT=$(curl "${H[@]}" "$BASE/log?from=$N" || true)
      [ -n "$OUT" ] || { sleep 2; continue; }
      NEXT=$(printf '%s\n' "$OUT" | head -1 | sed -n 's/^X-Next: //p')
      printf '%s\n' "$OUT" | tail -n +2
      [ -n "$NEXT" ] && N=$NEXT
      sleep 1
    done;;
  snap) curl "${H[@]}" -o "${1:-snap.png}" "$BASE/snap" && echo "saved ${1:-snap.png}";;
  snapview) curl "${H[@]}" -o "${1:-snapview.png}" "$BASE/snapview" && echo "saved ${1:-snapview.png}";;
  eval) if [ "${1:-}" = "-" ]; then curl "${H[@]}" --data-binary @- "$BASE/eval"; else curl "${H[@]}" --data-binary "$*" "$BASE/eval"; fi;;
  cmd) curl "${H[@]}" --data-binary "$*" "$BASE/cmd";;
  *) echo "unknown op $OP"; exit 2;;
esac

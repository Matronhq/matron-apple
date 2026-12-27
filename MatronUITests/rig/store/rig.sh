#!/bin/bash
# App Store screenshot rig: a throwaway local matron-journal seeded with
# invented work for a demo user, and the iOS simulator app signed in to it.
# Nothing real is touched.
#
#   RIG_UDID=<iPhone 17 Pro Max sim>  RIG_JOURNAL=<matron-journal checkout> \
#     MatronUITests/rig/store/rig.sh
#
# Prereqs (see MatronUITests/rig/store/README.md):
#   - the iOS app built for testing into /tmp/matron-shots-dd (signed, so the
#     app group exists for the session injection);
#   - $RIG_JOURNAL has node_modules with 'ws' (npm ci there).
# Everything disposable lives in $DEMO. The journal is started on its own
# port and tracked by pidfile — other local journals are never killed.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DEMO="${RIG_DEMO:-/tmp/shots-demo}"
JOURNAL="${RIG_JOURNAL:-$HOME/Dev/matron-journal}"
UDID="${RIG_UDID:?set RIG_UDID to the iPhone 17 Pro Max simulator udid}"
APP="${RIG_APP:-/tmp/matron-shots-dd/Build/Products/Debug-iphonesimulator/Matron.app}"
# RIG_PORT moves the rig off 9810 when another rig already holds it.
PORT="${RIG_PORT:-9810}"
export RIG_PORT="$PORT" RIG_DEMO="$DEMO"
# RIG_CLOCK: the status-bar time; message times are placed before it. The
# default 9:41 is Apple's convention but leaves relative labels reading
# hours ago by the afternoon; RIG_CLOCK=now uses the real clock instead.
CLOCK="${RIG_CLOCK:-9:41}"
# RIG_APPEARANCE=light|dark sets the simulator appearance (the app follows it).
APPEARANCE="${RIG_APPEARANCE:-light}"
# The date goes with the clock, resolved once, so a setup that crosses
# midnight doesn't stamp messages on the wrong day.
DAY="$(date +%Y-%m-%d)"
if [[ "$CLOCK" == now ]]; then
  STAMP="$(date +%Y-%m-%d\ %-H:%M)"
  DAY="${STAMP% *}"; CLOCK="${STAMP#* }"
fi
mkdir -p "$DEMO"
# Each run starts its journal and responder with a fresh random RIG_TOKEN,
# saved in rig.token beside the pidfiles. A saved pid is only signalled if
# it is still one of those node processes and carries that token: a pid
# left by an earlier run may since belong to something else.
token="$(cat "${DEMO:?}/rig.token" 2>/dev/null || true)"
for p in journal responder; do
  if [[ -f "${DEMO:?}/${p:?}.pid" ]]; then
    pid="$(cat "${DEMO:?}/${p:?}.pid")"
    if [[ "$token" =~ ^[0-9A-F-]{36}$ ]] &&
       ps -o command= -p "$pid" 2>/dev/null | grep -Eq '^node (src/server\.js|responder\.mjs)' &&
       ps eww -o command= -p "$pid" 2>/dev/null | grep -Fq " RIG_TOKEN=$token"; then
      kill "$pid" 2>/dev/null || true
    fi
    rm -f "${DEMO:?}/${p:?}.pid"
  fi
done
rm -f "${DEMO:?}/rig.token"
RIG_TOKEN="$(uuidgen)"
export RIG_TOKEN
echo "$RIG_TOKEN" > "$DEMO/rig.token"
sleep 1
if curl -s -m 1 "http://127.0.0.1:$PORT/snapshot" >/dev/null 2>&1; then
  echo "rig: something else is already listening on $PORT" >&2; exit 1
fi
rm -rf "${DEMO:?}/matron.db" "${DEMO:?}/matron.db-shm" "${DEMO:?}/matron.db-wal" "${DEMO:?}/media"
cp "$HERE/seed.mjs" "$HERE/responder.mjs" "$DEMO/"
ln -sfn "$JOURNAL/node_modules" "$DEMO/node_modules"

cd "$JOURNAL"
MATRON_DB="$DEMO/matron.db" MATRON_PORT=$PORT nohup node src/server.js > "$DEMO/journal.log" 2>&1 &
echo $! > "$DEMO/journal.pid"
sleep 2; grep -q listening "$DEMO/journal.log"
MATRON_DB="$DEMO/matron.db" MATRON_PASSWORD=matron-demo-2026 node bin/matron-admin.js user add demo
for a in mac-studio homelab cloud-dev; do
  MATRON_DB="$DEMO/matron.db" node bin/matron-admin.js agent add demo "$a" > "$DEMO/agent-$a.txt"
done
curl -s -X POST "http://127.0.0.1:$PORT/login" -H 'content-type: application/json' \
  -d '{"username":"demo","password":"matron-demo-2026","device_name":"iPhone"}' > "$DEMO/login-client.json"

cd "$DEMO"
node seed.mjs
# Back-date so every time on screen reads before the 9:41 status bar.
# The clock resolved once above, so message times and the status bar agree
# even when seeding crosses a minute.
python3 "$HERE/backdate.py" "$DEMO/matron.db" "$CLOCK" "$DAY"
nohup node responder.mjs > "$DEMO/responder.log" 2>&1 &
echo $! > "$DEMO/responder.pid"
sleep 2; grep -q connected "$DEMO/responder.log"

# The session file for the iOS app group container.
python3 - "$DEMO" "$PORT" <<'PY'
import json, sys, os
d = sys.argv[1]
l = json.load(open(f'{d}/login-client.json'))
s = {'userID': 'demo', 'deviceID': str(l['device_id']), 'homeserverURL': f'http://127.0.0.1:{sys.argv[2]}', 'accessToken': l['token']}
json.dump(s, open(f'{d}/session.json', 'w'))
PY
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl uninstall "$UDID" chat.matron.app || true
xcrun simctl install "$UDID" "$APP"
C=$(xcrun simctl get_app_container "$UDID" chat.matron.app groups | grep group.chat.matron | awk '{print $2}')
mkdir -p "$C/sessions"; cp "$DEMO/session.json" "$C/sessions/matron.journal.session.json"
xcrun simctl ui "$UDID" appearance "$APPEARANCE"
xcrun simctl status_bar "$UDID" override --time "$CLOCK" --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 --dataNetwork wifi
# Warm launch: first boot does the notification alert + initial sync.
xcrun simctl launch "$UDID" chat.matron.app >/dev/null; sleep 8
xcrun simctl terminate "$UDID" chat.matron.app 2>/dev/null || true
echo "store rig ready: journal pid $(cat "$DEMO/journal.pid"), demo dir $DEMO"

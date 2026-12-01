#!/usr/bin/env bash
# Rebuilds the screenshot rig from zero: journal DB, identities, seed,
# back-dating, responder, sim app state. Idempotent — run whenever the seed
# content changes.
set -euo pipefail

DEMO=/tmp/matron-demo
# RIG_JOURNAL points at another checkout (e.g. a /tmp export of master when
# ~/Dev/matron-journal is parked on a feature branch).
JOURNAL="${RIG_JOURNAL:-$HOME/Dev/matron-journal}"
UDID="${RIG_UDID:-E55664EB-2F33-4238-B360-38C616A43EE8}"
APP="${RIG_APP:-${RIG_DD:-/tmp/matron-dd}/Build/Products/Debug-iphonesimulator/Matron.app}"

pkill -f 'node src/server.js' 2>/dev/null || true
pkill -f 'node responder.mjs' 2>/dev/null || true
pkill -f "$DEMO/responder.mjs" 2>/dev/null || true
sleep 1
rm -f "$DEMO"/matron.db*

cd "$JOURNAL"
# Two-factor needs a token key; RIG_TWO_FACTOR=1 makes a throwaway one so
# Settings → Security shows its two-factor rows (SecuritySettingsUITests).
TOKEN_KEY=""
if [[ "${RIG_TWO_FACTOR:-0}" == "1" ]]; then
  TOKEN_KEY=$(openssl rand -hex 32)
fi
# Fleet shots: the Coordinator's starter routines would fire on their real
# schedule and fail (no bridge answers them), so the sweep stays off.
ROUTINES=1
if [[ "${RIG_FLEET:-0}" == "1" ]]; then
  ROUTINES=0
fi
(MATRON_DB="$DEMO/matron.db" MATRON_TOKEN_KEY="$TOKEN_KEY" MATRON_ROUTINES="$ROUTINES" nohup node src/server.js > "$DEMO/journal.log" 2>&1 &)
sleep 2
grep -q listening "$DEMO/journal.log"

MATRON_DB="$DEMO/matron.db" MATRON_PASSWORD=matron-demo-2026 node bin/matron-admin.js user add demo
MATRON_DB="$DEMO/matron.db" node bin/matron-admin.js agent add demo mac-studio > "$DEMO/agent-mac-studio.txt"
MATRON_DB="$DEMO/matron.db" node bin/matron-admin.js agent add demo homelab > "$DEMO/agent-homelab.txt"
curl -s -X POST http://127.0.0.1:9810/login -H 'content-type: application/json' \
  -d '{"username":"demo","password":"matron-demo-2026","device_name":"seed-client"}' > "$DEMO/login-client.json"

cd "$DEMO"
# The invite target must be homelab's real row id — it's an autoincrement
# that only happens to be 2 today; reordering the `agent add` lines or
# seeding an unwiped DB would silently aim the invite at the wrong device
# and surface as "consent card never rendered" in the capture test.
HOMELAB_DEVICE_ID=$(sqlite3 "$DEMO/matron.db" \
  "SELECT id FROM devices WHERE name='homelab' AND kind='agent'")
# An empty lookup must stop here, not reach seed.mjs as "" (which
# Number() reads as 0): `agent add` above failed or the DB wasn't wiped.
if [[ ! "$HOMELAB_DEVICE_ID" =~ ^[1-9][0-9]*$ ]]; then
  echo "rebuild-rig: no homelab agent row in $DEMO/matron.db (got '$HOMELAB_DEVICE_ID')" >&2
  exit 1
fi
HOMELAB_DEVICE_ID="$HOMELAB_DEVICE_ID" node seed.mjs
# UIKit timeline UI tests + perf gate.
# Opt-in: the extra conversation would otherwise appear in marketing shots.
if [[ "${RIG_TIMELINE:-0}" == "1" ]]; then
  node seed-timeline.mjs
fi
# Fleet shots (projects, missions, For you, routines, memories). Opt-in:
# it also makes a Coordinator, which changes the tab bar.
if [[ "${RIG_FLEET:-0}" == "1" ]]; then
  node seed-fleet.mjs
fi
# Item thread UI tests. Opt-in for the same reason.
if [[ "${RIG_ITEM:-0}" == "1" ]]; then
  node seed-item.mjs
fi
# For you scroll measurements. Opt-in for the same reason.
if [[ "${RIG_FORYOU:-0}" == "1" ]]; then
  node seed-foryou.mjs
fi
# Image viewer UI tests. Opt-in for the same reason.
if [[ "${RIG_PHOTOS:-0}" == "1" ]]; then
  node seed-photos.mjs
fi
# Animated GIF checks (timeline, item thread, viewer). Opt-in likewise.
if [[ "${RIG_GIFS:-0}" == "1" ]]; then
  node seed-gifs.mjs
fi
# Coordinator back UI tests. Opt-in for the same reason.
if [[ "${RIG_COORDINATOR:-0}" == "1" ]]; then
  node seed-coordinator.mjs
  sqlite3 "$DEMO/matron.db" "INSERT INTO user_settings(user_id, coordinator_convo_id, updated_at)
    VALUES((SELECT id FROM users WHERE name='demo'), 'demo-coordinator', strftime('%s','now')*1000)
    ON CONFLICT(user_id) DO UPDATE SET coordinator_convo_id=excluded.coordinator_convo_id"
fi

python3 - <<'PYEOF'
import sqlite3, time
now = int(time.time()*1000)
MIN = 60_000; H = 3_600_000
plan = {
  'perf-timeline':         now - 1*MIN,
  'fleet-checkout':        now - 3*MIN,
  'fleet-checkout-load':   now - 8*MIN,
  'fleet-coordinator':     now - 25*MIN,
  'fleet-docs':            now - 50*MIN,
  'fleet-ci-cache':        now - 3*H,
  'demo-fix-flaky-upload': now - 6*MIN,
  'demo-pairing-room':     now - 11*MIN,
  'demo-auth-refactor':    now - 18*MIN,
  'demo-auth-explore':     now - 16*MIN,
  'demo-homelab-nightly':  now - 40*MIN,
  'demo-dark-mode':        now - 2*H,
  'demo-release-notes':    now - 20*H,
  'demo-memory-spike':     now - 26*H,
}
db = sqlite3.connect('/tmp/matron-demo/matron.db')
for convo, endts in plan.items():
    rows = db.execute("SELECT seq FROM events WHERE convo_id=? ORDER BY seq", (convo,)).fetchall()
    n = len(rows)
    for i, (seq,) in enumerate(rows):
        ts = endts - (n-1-i)*int(4*MIN/max(1,n-1)) if n > 1 else endts
        db.execute("UPDATE events SET ts=? WHERE convo_id=? AND seq=?", (ts, convo, seq))
    db.execute("UPDATE conversations SET created_at=? WHERE id=?", (endts - 5*MIN, convo))
# Fleet shots: a routine list that has run reads better than "Never fired".
for name, ago in {'daily-sweep': 2*H + 36*MIN, 'session-health': 41*MIN, 'project-status': 16*H,
                  'unseen-digest': 21*H, 'deploy-window': 15*H, 'context-over': 52*MIN}.items():
    db.execute("UPDATE routines SET last_fired_at=?, last_outcome='applied now' WHERE name=?", (now - ago, name))
db.commit()
print('back-dated')
PYEOF

(nohup node responder.mjs > responder.log 2>&1 &)
sleep 2
grep -q 'mac-studio. connected' responder.log || grep -q connected responder.log

# Fresh app state on the sim + session injection
xcrun simctl uninstall "$UDID" chat.matron.app || true
xcrun simctl install "$UDID" "$APP"
CONTAINER=$(xcrun simctl get_app_container "$UDID" chat.matron.app groups | grep group.chat.matron | awk '{print $2}')
mkdir -p "$CONTAINER/sessions"
python3 - "$CONTAINER" <<'PYEOF'
import json, sys
login = json.load(open('/tmp/matron-demo/login-client.json'))
session = {'userID':'demo','deviceID':str(login['device_id']),'homeserverURL':'http://127.0.0.1:9810','accessToken':login['token']}
open(sys.argv[1] + '/sessions/matron.journal.session.json','w').write(json.dumps(session))
PYEOF

# Mac demo home too
mkdir -p /tmp/matron-demo-home/sessions
cp "$CONTAINER/sessions/matron.journal.session.json" /tmp/matron-demo-home/sessions/

# Warm launch: first boot does the notification alert + initial sync
xcrun simctl launch "$UDID" chat.matron.app >/dev/null
sleep 6
xcrun simctl terminate "$UDID" chat.matron.app 2>/dev/null || true
echo "rig rebuilt"

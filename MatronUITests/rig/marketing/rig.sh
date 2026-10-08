#!/bin/bash
# Prepare the maintained iPhone rig, then a separate demo session for Mac.
set -euo pipefail
umask 077
HERE="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "${RIG_DEMO:-/tmp/shots-demo}"
DEMO="$(cd "${RIG_DEMO:-/tmp/shots-demo}" && pwd)"
export RIG_DEMO="$DEMO"
PORT="${RIG_PORT:-9810}"
bash "$HERE/../store/rig.sh"

# A separate device keeps the Mac and simulator from replacing each
# other's WebSocket. These are credentials for the local demo user only.
curl --fail --silent --show-error -X POST "http://127.0.0.1:$PORT/login" \
  -H 'content-type: application/json' \
  -d '{"username":"demo","password":"matron-demo-2026","device_name":"Mac screenshots"}' \
  -o "$DEMO/login-mac.json"
python3 - "$DEMO" "$PORT" <<'PY'
import json
import os
import sys
from pathlib import Path

demo = Path(sys.argv[1])
login = json.loads((demo / 'login-mac.json').read_text())
if not login.get('token') or not login.get('device_id'):
    raise SystemExit('Mac demo login did not return a session')
sessions = demo / 'mac-home' / 'sessions'
sessions.mkdir(parents=True, exist_ok=True)
session = {
    'userID': 'demo', 'deviceID': str(login['device_id']),
    'homeserverURL': f'http://127.0.0.1:{sys.argv[2]}',
    'accessToken': login['token'],
}
path = sessions / 'matron.journal.session.json'
path.write_text(json.dumps(session))
os.chmod(path, 0o600)
PY
echo "marketing rig ready"

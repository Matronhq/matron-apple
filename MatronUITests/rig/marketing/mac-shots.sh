#!/bin/bash
# Mac marketing captures against the running marketing rig (rig.sh first).
# Launches the Debug MatronMac through LaunchServices once per shot with the
# DebugSnapshot hooks, which capture the app's own window (no Screen
# Recording grant needed) at 1280×800 points → 2560×1600 px on a 2x display.
#   RIG_MAC_APP=<path to Debug MatronMac.app> MatronUITests/rig/marketing/mac-shots.sh [out dir]
set -euo pipefail
DEMO="${RIG_DEMO:-/tmp/shots-demo}"
APP="${RIG_MAC_APP:-/tmp/matron-shots-mac-dd/Build/Products/Debug/MatronMac.app}"
OUT="${1:-/tmp/shots-out-mac}"
APPEARANCE="${RIG_MAC_APPEARANCE:-light}"
# Seconds before the capture; raise it on a loaded machine (a capture before
# the window has drawn comes out black).
AFTER="${RIG_SNAPSHOT_AFTER:-14}"
[[ "$AFTER" =~ ^[1-9][0-9]*$ ]] || { echo "RIG_SNAPSHOT_AFTER must be a positive integer" >&2; exit 1; }
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
DEMO="$(cd "$DEMO" && pwd)"
[[ -f "$DEMO/mac-home/sessions/matron.journal.session.json" ]] || {
  echo "run marketing/rig.sh to prepare the Mac demo session" >&2; exit 1;
}
ids() { python3 - "$DEMO/matron.db" "$1" "$2" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1]); print(db.execute(f"SELECT id FROM {sys.argv[2]} WHERE title=?", (sys.argv[3],)).fetchone()[0])
PY
}
MISSION=$(ids missions 'Ship release 2.4')
PROJECT=$(ids projects 'Release 2.4')
ITEM=$(ids items 'Which retry policy for uploads?')
shot() { # name, env assignments...
  local name=$1; shift
  local args=()
  for kv in "$@"; do args+=(--env "$kv"); done
  rm -f "${OUT:?}/${name:?}.png"
  # Override the saved app lock only in this process's argument domain.
  open -n --env MATRON_APP_SUPPORT_OVERRIDE="$DEMO/mac-home" --env MATRON_DEBUG_SNAPSHOT_AFTER="$AFTER" \
    --env MATRON_DEBUG_EXIT_AFTER_SNAPSHOT=1 \
    --env MATRON_DEBUG_WINDOW_SIZE=1280x800 --env MATRON_DEBUG_SNAPSHOT_PATH="$OUT/$name.png" \
    "${args[@]}" "$APP" --args -MatronAppearance "$APPEARANCE" -AppLock.enabled NO
  for _ in $(seq 1 $((AFTER * 4 + 60))); do [ -f "$OUT/$name.png" ] && break; sleep 0.5; done
  sleep 2
  if [[ ! -s "$OUT/$name.png" ]]; then
    echo "MISSING $name" >&2; return 1
  fi
  python3 - "$OUT/$name.png" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as image:
    header = image.read(24)
if len(header) != 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
    sys.exit("Capture is not a PNG: " + sys.argv[1])
width, height = struct.unpack(">II", header[16:24])
if (width, height) not in ((1280, 800), (2560, 1600)):
    sys.exit(f"Wrong capture size {width}x{height}: {sys.argv[1]} (expected 1280x800 or 2560x1600)")
PY
  echo "shot $name"
}
shot 01-coordinator MATRON_DEBUG_OPEN_NAV=coordinator
shot 02-release-chat MATRON_DEBUG_OPEN_CONVO=mk-release
shot 03-projects MATRON_DEBUG_OPEN_NAV=missions
shot 04-project-page MATRON_DEBUG_OPEN_NAV=missions MATRON_DEBUG_OPEN_PROJECT="$PROJECT"
shot 04b-mission-page MATRON_DEBUG_OPEN_NAV=missions MATRON_DEBUG_OPEN_MISSION="$MISSION"
shot 05-item-thread MATRON_DEBUG_OPEN_NAV=decisions MATRON_DEBUG_OPEN_ITEM="$ITEM"
shot 06-memories MATRON_DEBUG_OPEN_NAV=memories
shot 07-parent-with-subagent MATRON_DEBUG_OPEN_CONVO=mk-auth

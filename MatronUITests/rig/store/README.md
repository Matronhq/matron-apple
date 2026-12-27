# App Store screenshot rig

Seeds a throwaway local matron-journal with invented work for a demo user
(a Coordinator, three projects, questions in For you, a long chat with a
table, a subagent) and drives `StoreScreenshots.swift` against it. These are
the iPhone pictures on the App Store listing. Nothing real is touched: the
journal, its database and the session the app signs in with all live in
`$RIG_DEMO`.

```bash
RIG_UDID=$(xcrun simctl create "store shots" "iPhone 17 Pro Max" com.apple.CoreSimulator.SimRuntime.iOS-27-0)
xcrun simctl boot "$RIG_UDID"
# Signed (the default): CODE_SIGNING_ALLOWED=NO drops the app group, and
# rig.sh then has no container to put the session in.
xcodebuild build-for-testing -project Matron.xcodeproj -scheme Matron \
  -destination "id=$RIG_UDID" -derivedDataPath /tmp/matron-shots-dd
# A matron-journal checkout of master with its own `npm ci`.
RIG_CLOCK=now RIG_UDID=$RIG_UDID RIG_JOURNAL=<matron-journal checkout> \
  MatronUITests/rig/store/rig.sh
TEST_RUNNER_STORE_SHOTS=1 TEST_RUNNER_SCREENSHOT_DIR=/tmp/shots-out \
xcodebuild test-without-building -project Matron.xcodeproj -scheme Matron \
  -destination "id=$RIG_UDID" -derivedDataPath /tmp/matron-shots-dd \
  -only-testing:MatronUITests/StoreScreenshots
```

On an iPhone 17 Pro Max the PNGs come out at 1320 × 2868, the 6.9" size App
Store Connect takes. The listing uses, in this order: `01-coordinator`,
`03-projects`, `05a-for-you`, `05-item-thread`, `02-chat-pills-table`,
`10a-conversations`, `09-sub-chat`. The rest are spares.

Settings:

- `RIG_PORT` (default 9810) moves the journal to another port when another
  rig already holds 9810. Pass it to the test run as `TEST_RUNNER_RIG_PORT`.
- `RIG_DEMO` (default `/tmp/shots-demo`) is the folder for the database,
  logs and session files.
- `RIG_APP` installs a build from another derived-data folder.
- `RIG_CLOCK` is the status-bar time; every time on screen is placed before
  it. `now` (recommended) uses the real clock, so relative labels stay small.
  The default 9:41 shows "now" everywhere when the run happens before 9:41.
- `RIG_APPEARANCE=light|dark` (default light).

`rig.sh` only stops the journal and responder it started itself (tracked by
pidfile, and checked against a random token each run starts its processes
with), so it never touches another local journal. Stop it afterwards with
`D="${RIG_DEMO:-/tmp/shots-demo}"; kill "$(cat "$D/journal.pid")" "$(cat "$D/responder.pid")" && rm -f "$D/journal.pid" "$D/responder.pid"`.

Notes that cost time to learn:

- Journal ids are random strings, so `backdate.py` orders comments and
  milestones by `created_at`, never by id.
- The seed's agent comments aren't real turns, so `backdate.py` clears the
  items' pending turn; otherwise the item thread shows "Starting…".
- The test skips unless `STORE_SHOTS=1`: other rigs answer on the same
  port, and a full UI-test run against them must not try these captures.
- This rig covers the iPhone listing only. The Mac pictures need debug
  hooks in the Mac app that aren't on main.

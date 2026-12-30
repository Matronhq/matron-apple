# Mac marketing screenshots

The iPhone capture set lives in [the App Store rig](../store/README.md).
This folder adds Mac captures using the same demo journal and seed data.
It keeps a separate Mac login so both apps can stay connected.

Build the iOS app as described in the App Store rig, and a Debug Mac app:

```bash
xcodebuild build -project Matron.xcodeproj -scheme MatronMac \
  -destination 'platform=macOS' -derivedDataPath /tmp/matron-shots-mac-dd
RIG_CLOCK=now RIG_UDID=<simulator-udid> RIG_JOURNAL=<journal-checkout> \
  MatronUITests/rig/marketing/rig.sh
MatronUITests/rig/marketing/mac-shots.sh /tmp/shots-out-mac
```

The capture script opens Coordinator, a chat, Projects, a project, a
mission, a question, memories and a parent chat with a subagent. Each
instance exits after its capture; the script does not stop other apps.
It fails if a capture is missing, is not a PNG, or has the wrong dimensions.
The launch disables app lock for that capture process without changing the
saved preference, so a local lock setting cannot cover the demo content.

`RIG_DEMO`, `RIG_PORT`, `RIG_CLOCK` and `RIG_APPEARANCE` work as in the
App Store rig. Pass the same `RIG_DEMO` to both scripts. `RIG_MAC_APP`
selects the Debug Mac app, `RIG_MAC_APPEARANCE` defaults to light, and
`RIG_SNAPSHOT_AFTER` is the delay in whole seconds (default 14).

The Debug hook resizes the capture window to 1280 × 800 points and checks
its size after layout settles. On a Retina
display that produces 2560 × 1600 pixels. It first tries the window
server's capture of its own window, with view rendering as a fallback.
Check every image for complete window content, correct navigation and
dimensions before using it; fallback rendering may omit glass effects.
Settings and sheet capture hooks continue to work.

The normal app and the existing iPhone screenshot tests are unchanged.
Release builds exclude all of these Mac hooks.

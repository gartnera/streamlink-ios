# Development flow

Every change goes through these steps in order. Don't skip ahead.

1. **Build and test in the local Simulator.** Run the change in the Simulator
   and confirm it works; a successful compile isn't enough.
   - `make project` (after adding/removing files), then `make build`.
   - Headless check: `make smoke` and read the printed `smoke_result.json`.
     It defaults to Apple's public HLS test stream; use Apple HLS example URLs
     (`hls://https://devstreaming-cdn.apple.com/...`) for testing. Delete the
     old result first
     (`rm "$(xcrun simctl get_app_container booted com.agartner.streamlink data)/Documents/smoke_result.json"`),
     or the script may print a stale file from a previous run.
   - App internals (state, navigation, chat JS, logs): launch with
     `--debug-server` and use the HTTP API in `Sources/Core/DebugServer.swift`.
   - Driving the UI (tree, tap, type, drag, screenshot): the `xcui-http` CLI
     (installed; source in `~/workspace/github.com/gartnera/xcui-http`).
     `xcui-http start --app com.agartner.streamlink [-- --debug-server]`, then
     `xcui-http tree`, `tap`, `type`, …, and `xcui-http stop` when done.
     `xcui-http help` lists every command.
   - When adding behavior, extend the smoke test in `SmokeTest.runIfRequested`
     (`Sources/Core/SmokeTest.swift`, shared by the iOS and tvOS apps)
     to record something that proves it works.
   - Don't drive the Simulator with synthetic mouse clicks; it takes over the
     user's cursor.
2. **Run `/code-review`** on the working-tree changes, only after the Simulator
   test passes. Fix the findings, then repeat step 1 to re-test the fixes.
3. **Deploy to the device and/or commit**, only after steps 1 and 2. Never commit
   or deploy code that hasn't been tested in the Simulator and reviewed.

## Device deploy

`project.yml` keeps `DEVELOPMENT_TEAM: ""` on purpose so anyone can sideload.
Pass your team on the command line (`DEVELOPMENT_TEAM=<team>`) and never commit it:

```
xcodebuild -project Streamlink.xcodeproj -scheme Streamlink -configuration Debug \
  -sdk iphoneos -destination "id=$DEVID" -derivedDataPath build \
  DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates build
xcrun devicectl device install app --device "$DEVID" build/Build/Products/Debug-iphoneos/Streamlink.app
xcrun devicectl device process launch --device "$DEVID" com.agartner.streamlink
```

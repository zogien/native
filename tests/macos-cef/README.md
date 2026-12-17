# macOS Chromium page checks

Use a macOS checkout with the pinned CEF runtime in `third_party/cef/macos`.
Run these commands from the repository root.

```sh
zig build cli
zig-out/bin/native cef install  # skip if already installed
node tests/macos-cef/server.mjs
```

In a second terminal, build the probe and launch the signed app. Keep the server
running during the checks. Only use the probe while this server owns port 5173.

```sh
python3 tests/macos-cef/build.py
app=.zig-cache/cef-page-checks/adhoc.app
codesign --verify --strict --deep "$app"
NATIVE_SDK_DATA_DIR="$PWD/.zig-cache/probe-data" "$app/Contents/MacOS/cef-check"
```

Quit between runs. Rebuild with `--downloads downloads_folder --permissions allow`
and then `--downloads deny --permissions deny`. Override individual keys with
`--camera allow --microphone deny` etc. Reuse the data directory to check for stale
grants, or change it for a fresh Chromium profile. This does not reset macOS privacy
decisions. For a distribution build, add `--identity "Developer ID Application: …"`
and use `identity.app` instead. Check the camera and audio-input entitlements with
`codesign -d --entitlements - "$app"`. Launch each build twice and check stderr
for `-67030`.

- Check Ping for `pong`. Test each permission individually. With the default
  settings choose Deny, then reload and choose Allow. Check that no answer
  stays pending. Location may time out with code 3 after a grant. Check
  notification permission, the show event and the system banner separately.
  Test with a non-sensitive clipboard. Camera and microphone checks access
  real devices briefly, reporting frame dimensions and signal presence.
  Test denials both in the app and in macOS. Both requires both grants.
  Foreign frame uses localhost, outside the allowed 127.0.0.1 origin.
- Use each download link once (keyboard shortcuts A, B, D, E, F in order).
  Compare the page and stderr. Look for the same id on started and completed,
  numbered CSV filenames, no data URL payload and one cancelled event with
  an empty path on denial or save cancellation.
- Choose one file, several files, a sample folder and a PNG (keys 1–4).
  Confirm that the PNG filter disables a text file. Cancel a picker. Check
  the returned names and cancel events.
- Exercise Alert, Confirm and Prompt, including cancellation and edited text.
  Choose Before unload (U), stay once and then reload. Open Print and cancel
  the panel without sending a print job.

## Bridge after a browser replacement

Restart the server with `node tests/macos-cef/server.mjs --reload-check` before
launching each signed `ask` build. Use one app per server run. The page changes
the Cross-Origin-Opener-Policy header on successive loads to exercise overlapping
CEF browsers, then stops reloading at `Bridge load 13  "pong"`.

Cancel Print, wait for `afterprint`, choose Before unload and confirm the reload.
Check the next bridge result and click Ping again. Both must return `pong`.
Save Blob and cancel CSV. Compare the page and stderr for matching download IDs,
paths and states (started then completed for Blob, one cancelled event with an
empty path for CSV). Repeat the full sequence at least three times per build.

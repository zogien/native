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
app="$PWD/.zig-cache/cef-page-checks/adhoc.app"
codesign --verify --strict --deep "$app"
run="$(mktemp -d "$PWD/.zig-cache/probe.XXXXXX")"
mkdir "$run/data"
touch "$run/out.log" "$run/err.log"
open -n "$app" --env "NATIVE_SDK_DATA_DIR=$run/data" \
  --stdout "$run/out.log" --stderr "$run/err.log"
```

Quit between runs. Rebuild with `--downloads downloads_folder --permissions allow`
and then `--downloads deny --permissions deny`. Override individual keys with
`--camera allow --microphone deny` etc. Reuse the data directory to check for stale
grants, or change it for a fresh Chromium profile. This does not reset macOS privacy
decisions. For a distribution build, add `--identity "Developer ID Application: …"`
and use `identity.app` instead. Check the camera and audio-input entitlements with
`codesign -d --entitlements - "$app"`. Launch each build twice and check stderr
for `-67030`. Always launch the bundle with `open`. Running the executable from
a terminal or SSH session can change which process macOS holds responsible
for a privacy request.

## Device permissions

Use LaunchServices as above for every test. In a separate terminal, start the
following before launch. Match `AUTHREQ_CTX` (service), `AUTHREQ_SUBJECT`
(`dev.native-sdk.cef-check`) and `AUTHREQ_RESULT` by `msgID`. Check the
requesting process in `AUTHREQ_ATTRIBUTION`. A prompt or an undecided
preflight alone does not establish the result.

```sh
/usr/bin/log stream --level debug --style compact \
  --predicate 'process == "tccd" AND eventMessage CONTAINS "AUTHREQ_"'
```

1. Build a Developer ID app with `--permissions allow --identity "Developer ID Application: …"`.
   Quit the probe. To clear only this test app's camera and microphone decisions, run

   ```sh
   tccutil reset Camera dev.native-sdk.cef-check
   tccutil reset Microphone dev.native-sdk.cef-check
   ```

   Launch `identity.app`. Click Camera (C) and Microphone (M) separately,
   choosing Don't Allow in both system prompts. Confirm `authValue=0` for
   each service. Retry Camera, Microphone and Both (V). All three should
   return `NotAllowedError` promptly.
2. Quit, repeat the two resets, relaunch and allow both devices. Confirm
   `authValue=2`. With an `ask` build, deny Microphone at the SDK prompt,
   then reload and allow it. Expect `NotAllowedError` only on denial.
   Leave one prompt open for over 30 seconds before answering.
3. With `allow`, repeat Microphone five times and Both five times on each
   signature. Recheck system authorization after switching signatures.
   Compare with `http://127.0.0.1:5173/` in Chrome on the same Mac. Record each result
   and `elapsedMs` for the capture request, excluding the signal and frame
   checks. The 15-second notice only reports progress. If a request remains
   pending, record the observation time and reload before the next trial.
4. For a location control, add `--location-probe` to the Developer ID
   `allow` build. Verify `NSLocationUsageDescription` in `Contents/Info.plist`
   and `com.apple.security.personal-information.location` in the signature.
   With Location Services on, press Location (L). Record any system prompt,
   whether a position arrived and the error code on failure. CEF 144 can
   return code 3 after ten seconds without prompting.

## Other page checks

- Click Download both (T) once. With `downloads_folder`, check for two
  distinct IDs, two completed files and two pairs of matching page and Zig
  events. With `ask`, save one and cancel the other. Both panels must be
  reachable, even when a sheet is already open.
- Check Ping for `pong`. Test each permission individually. With the default
  settings choose Deny, then reload and choose Allow. Check notification
  permission and the show event. A system banner is not expected.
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

## In-flight downloads

Start `node tests/macos-cef/server.mjs --slow-download` to hold the CSV
response open for 30 seconds. Leave Blob at normal speed.

- With `ask`, save CSV to a new test path. After `started`, save Blob to the
  same path. Check that Blob reports `started` then `failed`, both with that
  path. CSV should finish with its original contents.
- With `downloads_folder`, start CSV. After `started`, terminate only this
  test app's renderer process. Check stderr for `webview_process_gone`, then
  `completed` for the original ID. Verify both lines of the file, `kind` and
  `link`.

## Stored permissions

Use the same `NATIVE_SDK_DATA_DIR` across restarts. For the bundled page, add
`--env CEF_CHECK_FILE=1` to the `open` command. Omit it for the HTTP page.

1. On each page, use Permission (N) with `ask` and choose Allow. Status (S)
   shows the last request result and the current `Notification.permission`
   separately. On `file:` in CEF 144, check the request result even when
   the current value stays `default`. Quit, rebuild with `--notifications deny`,
   relaunch and check that N returns `denied`. Switch back to `ask`.
2. Press R and leave the prompt unanswered. The page reloads after two
   seconds. Check that the prompt disappears, then press N again. The SDK
   should ask again. Repeat the restart with `--notifications allow` and
   check for `granted`.
3. On HTTP, grant notification permission, then press W. Once the same-origin
   child has loaded, check that the main page still reports `granted`.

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

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d /private/tmp/native-update-test.XXXXXXXX)
# /private/tmp is world-writable, so a caller-owned install is staged under $HOME.
home=$(mktemp -d "$HOME/.native-update-test.XXXXXXXX")
trap 'chmod 700 "$home" 2>/dev/null || true; rm -rf "$tmp" "$home"' EXIT
identity=${NATIVE_TEST_DEVELOPER_ID:--}
zig test src/updater/install_policy.zig
zig build-obj src/updater/install_policy.zig -O ReleaseSmall -lc -fcompiler-rt "-femit-bin=$tmp/policy.o"
xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework Security src/platform/macos/update/helper.m "$tmp/policy.o" -o "$tmp/native-update"
xcrun clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework Security tests/macos-update/install.m "$tmp/policy.o" -o "$tmp/test"
status=0
"$tmp/native-update" || status=$?
[[ $status == 77 ]]
for v in 1 2; do
    app="$tmp/Installed.app"
    if [[ $v == 2 ]]; then app="$tmp/Candidate.app"; fi
    mkdir -p "$app/Contents/"{MacOS,Helpers,Resources}
    echo '<plist version="1.0"><dict><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleExecutable</key><string>probe</string><key>CFBundleIdentifier</key><string>dev.native-sdk.update-test</string><key>CFBundleVersion</key><string>'"$v.0.0"'</string></dict></plist>' > "$app/Contents/Info.plist"
    echo '#include <unistd.h>
int main(void) { pause(); return 0; }' | xcrun clang -x c - -o "$app/Contents/MacOS/probe"
    cp "$tmp/native-update" "$app/Contents/Helpers/native-update"
    touch "$app/Contents/Resources/"{data,executable}
    chmod 4700 "$app/Contents/Resources/executable"
    chmod 0666 "$app/Contents/Resources/data"
    codesign --force --sign "$identity" --identifier dev.native-sdk.update-test.native-update --options runtime "$app/Contents/Helpers/native-update"
    codesign --force --sign "$identity" --options runtime "$app"
done
ditto "$tmp/Installed.app" "$home/Installed.app"
chmod 555 "$home"
"$tmp/test" --check-caller-owned "$home/Installed.app" "$identity"
chmod 700 "$home"
ditto -c -k --keepParent "$tmp/Candidate.app" "$tmp/release.zip"
digest=$(shasum -a 256 "$tmp/release.zip")
"$tmp/test" "$tmp" "$(stat -f %z "$tmp/release.zip")" "${digest%% *}" "$identity"

app="$tmp/Candidate.app"
helper="$app/Contents/Helpers/native-update"
codesign --remove-signature "$app"
"$tmp/test" --check-ineligible certificate "$app"
if [[ "$identity" != "-" ]]; then
    echo '<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>' > "$tmp/sandbox.plist"
    codesign --force --sign "$identity" --options runtime --entitlements "$tmp/sandbox.plist" "$app"
    "$tmp/test" --check-ineligible sandbox "$app"
fi
if [[ -n "${NATIVE_TEST_DEVELOPMENT_ID:-}" ]]; then
    codesign --force --sign "$NATIVE_TEST_DEVELOPMENT_ID" --identifier dev.native-sdk.update-test.native-update "$helper"
    codesign --force --sign "$NATIVE_TEST_DEVELOPMENT_ID" "$app"
    "$tmp/test" --check-ineligible certificate "$app"
fi

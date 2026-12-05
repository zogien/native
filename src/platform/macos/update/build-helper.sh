#!/bin/bash
# Build matching helper slices, each with the same signed release policy as the app.
set -euo pipefail
zig=$1
output=$2
shift 2
src=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [[ $# == 0 ]]; then set -- "$(uname -m)"; fi
slices=()
for arch in "$@"; do
    case "$arch" in
        arm64) cpu=aarch64 ;;
        x86_64) cpu=x86_64 ;;
        *) exit 1 ;;
    esac
    "$zig" build-obj "$src/../../../updater/install_policy.zig" -target "$cpu-macos.11.0" -O ReleaseSmall -lc -fcompiler-rt "-femit-bin=$work/policy.o"
    xcrun clang -arch "$arch" -Os -fobjc-arc -mmacosx-version-min=11.0 -framework Foundation -framework Security \
        "$src/helper.m" "$work/policy.o" -o "$work/$arch"
    slices+=("$work/$arch")
done
xcrun lipo -create "${slices[@]}" -output "$output"

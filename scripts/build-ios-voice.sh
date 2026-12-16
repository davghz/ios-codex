#!/usr/bin/env bash
# Build the native terminal audio library and its CLI signaling proxy for an iOS device.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
source_dir="$root/packaging/rootless/voice"
out="${1:?Provide an empty output directory}"
commit="${2:?Provide the upstream build commit}"
require_claim="${3:-0}"
[[ "$require_claim" == 0 || "$require_claim" == 1 ]] || { echo 'Invalid voice lock mode.' >&2; exit 1; }
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { echo 'Expected the upstream Git commit.' >&2; exit 1; }
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
runtime="$out/voice"
archive="$out/WebRTC-M140.xcframework.zip"
digest=0d61faf67dd145545bf8a0017bdcdbe7a9a1f3a96cce0d501e526655711d98d2
if [[ ! -f "$archive" ]]; then
    curl -fL --retry 3 'https://github.com/stasel/WebRTC/releases/download/140.0.0/WebRTC-M140.xcframework.zip' -o "$archive.tmp"
    mv "$archive.tmp" "$archive"
fi
printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 -c -
unzip -qo "$archive" 'WebRTC.xcframework/ios-arm64/*' 'WebRTC.xcframework/LICENSE' -d "$out"
slice="$out/WebRTC.xcframework/ios-arm64"
framework="$runtime/Frameworks/WebRTC.framework"
mkdir -p "$framework"
cp "$slice/WebRTC.framework/"{WebRTC,Info.plist,PrivacyInfo.xcprivacy} "$framework/"
cp "$out/WebRTC.xcframework/LICENSE" "$out/WebRTC-LICENSE"
compiler=(xcrun --sdk iphoneos clang -target arm64-apple-ios15.0 -isysroot "${SDKROOT:-$(xcrun --sdk iphoneos --show-sdk-path)}"
          -fobjc-arc -Wall -Os "-DSTABLE_GIT_COMMIT=\"$commit\"" -framework Foundation)
"${compiler[@]}" "-DREQUIRE_VOICE_CLAIM=$require_claim" "$source_dir/VoiceProxy.m" -o "$out/codex-voice-host"
"${compiler[@]}" -F"$slice" -framework WebRTC -framework UIKit -framework AVFoundation \
    -dynamiclib -install_name @rpath/libCodexVoice.dylib -Wl,-rpath,@loader_path/Frameworks \
    "$source_dir/VoiceUI.m" "$source_dir/VoiceSession.m" -o "$runtime/libCodexVoice.dylib"
ldid -S "$out/codex-voice-host"
ldid -S "$framework/WebRTC"
ldid -S "$runtime/libCodexVoice.dylib"

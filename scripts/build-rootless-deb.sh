#!/usr/bin/env bash
# Package the native iOS CLI and matching code-mode host without altering versions.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BINARY="${1:?Usage: build-rootless-deb.sh /path/to/native-ios-codex /path/to/native-ios-code-mode-host}"
CODE_MODE_HOST_BINARY="${2:?Provide the native iOS codex-code-mode-host executable}"
TEMPLATE="$ROOT/packaging/rootless"
VERSION="${3:-}"
PROVENANCE="${4:-$TEMPLATE/UPSTREAM.txt}"
OUTPUT_DIR="${CODEX_PACKAGE_OUTPUT_DIR:-$ROOT/dist}"
VOICE_DIR="${5:-}"
case "$#" in
    2) ;;
    4|5)
        [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\+rootless$ ]] || {
            echo 'Invalid rootless Debian version.' >&2; exit 1;
        }
        ;;
    *) echo 'Usage: build-rootless-deb.sh codex code-mode-host [version provenance [voice-directory]]' >&2; exit 1 ;;
esac
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/codex-rootless.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

for tool in dpkg-deb ldid otool xcrun; do
    command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done
# macOS and simulator executables cannot run on a jailbroken iPhone.
for PAYLOAD in "$BINARY" "$CODE_MODE_HOST_BINARY"; do
    [ -f "$PAYLOAD" ] || { echo "Missing native executable: $PAYLOAD" >&2; exit 1; }
    # The macOS otool shim cannot look up tools inside a standalone Theos SDK.
    env -u SDKROOT otool -l "$PAYLOAD" | awk '
    $1 == "cmd" { build = ($2 == "LC_BUILD_VERSION") }
    build && $1 == "platform" && $2 == 2 { ios = 1 }
    END { exit !ios }
' || { echo "Expected an iOS device executable (platform 2): $PAYLOAD" >&2; exit 1; }
done

mkdir -p "$STAGE/DEBIAN" "$STAGE/var/jb/usr/bin" \
    "$STAGE/var/jb/usr/libexec/codex-ios" \
    "$STAGE/var/jb/usr/share/doc/com.openai.codex-ios"
if [ -n "$VERSION" ]; then
    awk -v version="$VERSION" '/^Version:/ {$0 = "Version: " version} {print}' \
        "$TEMPLATE/DEBIAN/control" > "$STAGE/DEBIAN/control"
else
    cp "$TEMPLATE/DEBIAN/control" "$STAGE/DEBIAN/control"
fi
if [ -n "$VOICE_DIR" ]; then
    cp -R "$VOICE_DIR/voice" "$STAGE/var/jb/usr/libexec/codex-ios/"
    cp "$VOICE_DIR/codex-voice-host" "$STAGE/var/jb/usr/libexec/codex-ios/"
    cp "$VOICE_DIR/WebRTC-LICENSE" "$STAGE/var/jb/usr/share/doc/com.openai.codex-ios/"
    sed -i.bak '/^Depends:/s/$/, uikittools/' "$STAGE/DEBIAN/control"
    rm "$STAGE/DEBIAN/control.bak"
fi
cp "$TEMPLATE/codex" "$STAGE/var/jb/usr/libexec/codex-ios/launch.sh"
cp "$TEMPLATE/codex-update" "$STAGE/var/jb/usr/bin/"
xcrun --sdk iphoneos clang -target arm64-apple-ios15.0 -Os "$TEMPLATE/launcher.c" -o "$STAGE/var/jb/usr/bin/codex"
ldid -S "$STAGE/var/jb/usr/bin/codex"
cp "$BINARY" "$STAGE/var/jb/usr/libexec/codex-ios/codex"
cp "$CODE_MODE_HOST_BINARY" "$STAGE/var/jb/usr/libexec/codex-ios/codex-code-mode-host"
cp "$TEMPLATE/LICENSE" "$TEMPLATE/NOTICE" \
    "$STAGE/var/jb/usr/share/doc/com.openai.codex-ios/"
cp "$PROVENANCE" "$STAGE/var/jb/usr/share/doc/com.openai.codex-ios/UPSTREAM.txt"
cp -R "$TEMPLATE/code-mode-host-licenses" \
    "$STAGE/var/jb/usr/share/doc/com.openai.codex-ios/"
ldid -S"$TEMPLATE/entitlements.plist" "$STAGE/var/jb/usr/libexec/codex-ios/codex"
ldid -S"$TEMPLATE/code-mode-host.entitlements.plist" "$STAGE/var/jb/usr/libexec/codex-ios/codex-code-mode-host"
chmod 755 "$STAGE/DEBIAN" "$STAGE/var/jb/usr/bin/"* \
    "$STAGE/var/jb/usr/libexec/codex-ios/"*
chmod 644 "$STAGE/DEBIAN/control"
# The package runs as mobile even when the build host uses a private umask.
# Leave the temporary staging directory private.
chmod -R a+rX "$STAGE/var"
if [ -n "$VOICE_DIR" ]; then
    chmod 755 "$STAGE/var/jb/usr/libexec/codex-ios/voice/"{libCodexVoice.dylib,Frameworks/WebRTC.framework/WebRTC}
fi

VERSION="$(awk '/^Version:/ {print $2; exit}' "$STAGE/DEBIAN/control")"
mkdir -p "$OUTPUT_DIR"
OUTPUT="$OUTPUT_DIR/com.openai.codex-ios_${VERSION}_iphoneos-arm64.deb"
# Rootless bootstrap dpkg supports xz; compress both native executables so the
# distributable stays small enough for repository-hosted package artifacts.
dpkg-deb --root-owner-group -Zxz -z6 -b "$STAGE" "$OUTPUT"
echo "Built: $OUTPUT"

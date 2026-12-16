# Rootless iOS installation

The native package targets `aarch64-apple-ios` with an iOS 15 deployment target.
It installs under `/var/jb` with package architecture `iphoneos-arm64`. The
[latest release](https://github.com/davghz/ios-codex/releases/latest) includes
the `.deb` and its SHA256 checksum. Each package contains its upstream build
provenance at `/var/jb/usr/share/doc/com.openai.codex-ios/UPSTREAM.txt`.

## Install and use

In the download folder, run `sudo apt install ./FILE.deb` using the downloaded
package filename. APT resolves the rootless package dependencies.

Open NewTerm as `mobile` and verify the installation.

```sh
codex --version
codex login --device-auth
codex
```

For future native iOS packages, use `codex-update /absolute/path/to/package.deb`.
The helper checks package identity and rootless architecture and uses sudo if
needed. npm updates do not rebuild the native iOS executable. Upstream startup
update checks are disabled because official binary updates do not target iOS.
The launcher reports the actual compiled CLI version.

The launcher supplies the rootless bootstrap's maintained CA bundle at
`/var/jb/etc/ssl/cert.pem` when no certificate override is configured. This
lets both WebSocket and HTTPS transports verify their peer certificates.
Explicit `CODEX_CA_CERTIFICATE`, `SSL_CERT_FILE`, and `SSL_CERT_DIR` settings
remain unchanged.

## Build Codex 0.168.0 from source

The pinned release tag, commit, archive checksum, and Rust version are recorded
in `UPSTREAM.txt`. On macOS, install Xcode, rustup, `dpkg-deb`, and `ldid`. Set
`SDKROOT` to an iPhoneOS device SDK such as Theos `iPhoneOS18.5.sdk`.

```sh
export SDKROOT=/path/to/iPhoneOS18.5.sdk
bash scripts/build-rootless-ios-from-source.sh
bash scripts/build-ios-code-mode-host.sh .build/codex-rust-v0.168.0
bash scripts/build-rootless-deb.sh \
  .build/codex-rust-v0.168.0/codex-rs/target/aarch64-apple-ios/release/codex \
  .build/codex-rust-v0.168.0/codex-rs/target/aarch64-apple-ios/release/codex-code-mode-host
```

The package is written to `dist/com.openai.codex-ios_0.168.0-2+rootless_iphoneos-arm64.deb`.
The build verifies the pinned source checksums and uses Rust 1.95.0. The
earlier 0.103.0 package is archived in `dist`.

## Build 0.178.0 with Voice

On macOS, install Xcode, rustup, the GitHub CLI, Python 3.11 or newer,
`dpkg-deb` and `ldid`. Sign in with `gh auth login` if needed.

```sh
export SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)"
python3 scripts/build-rootless-release.py rust-v0.178.0 dist
```

The builder checks the pinned WebRTC SDK, tests the Voice handshake and
compiles the CLI, Code Mode host and Voice helper for the same upstream commit.
It writes the package, its SHA256 checksum and build provenance to `dist`.
Use `rust-v0.173.0` or `rust-v0.177.4` for the optional revision 2 builds with
Voice. Scheduled releases leave the original revision 1 packages in place.

Run `codex --version` in a new terminal session after installation. For
GPT-6.3-Astra, open `/model` and choose **Persistent** in the reasoning list
when the account's model catalog offers it. Press **s** to try it in the
current session or **Enter** to save it as the default. **More reasoning…**
opens the Max and Ultra choices.

## Platform features

On iOS, Codex polls watched paths every five seconds. Recursive skill and
workspace watches can cover more files than the shell's open-file limit.
Polling lets Codex monitor those trees while retaining the shell's limit.

The complete package requires the matching native iOS `codex-code-mode-host`
executable alongside the CLI, because modern model catalogs can require code
mode even when experimental feature flags are disabled. The package builder
checks that both inputs target iOS and installs them as sibling executables.
The helper uses a separate entitlement plist enabling extended virtual
addressing, which its V8 heap reservation requires on the tested iPhone X.
The foreground terminal handles the iOS pasteboard. NewTerm's iOS 15 input
build sends text as a bracketed paste and passes pasted images to the composer
as local PNG paths. The port does not provide macOS
Seatbelt sandboxing on iOS.

No TLS certificate-validation bypass or binary version-string replacement is
used by this build.

Codex 0.168.0 version/help output and recognition of existing ChatGPT
authentication were verified as `mobile` on an iPhone X running rootless
iOS 15.6.1. A live
authenticated model request completed without WebSocket certificate errors or
HTTPS fallback. A read-only tool request executed `python3 --version` and a
fixed marker command successfully through the native Code Mode host. The
helper also passed JavaScript, persistent-state, and asynchronous tool callback
protocol tests on that device; see `CODE-MODE-HOST.md`.

### Voice in t3rm

Codex 0.178.0 and the optional 0.173.0 and 0.177.4 revision 2 builds include
an iOS WebRTC audio library. In 0.178.0, the Voice helper holds an exclusive
lock while a session owns the microphone. Install a
compatible rootless terminal (t3rm 0.2.0 alpha 2 revision 6 or t3rm Agent
0.4.6) and open a signed-in Codex chat. Press **F8** on the terminal’s **fn**
keyboard shelf to start a live Voice conversation. Confirm in the terminal and
allow microphone access when iOS asks. F8 again ends the conversation. The terminal follows the
iPhone’s current audio route and ends the call when it enters the background.

To dictate a draft, tap the prompt in the pane you want to use. Choose **Voice
Dictation** above **Split Pane** or tap the microphone button in landscape.
Words appear in the focused prompt as you speak and update as recognition
corrects them. Tap the microphone again to finish. You can edit the draft and
press Return to send it. At an idle shell prompt, dictating the single word
**Codex** opens the CLI in that pane. Exiting Codex restores the shell. Other
panes keep their sessions.
iOS manages speech recognition and microphone permissions separately for each app.

The local interactive CLI uses its embedded app server. Explicit remote server
connections still use the supplied endpoint. To smoke-test the installed CLI
as `mobile`, run `python3 scripts/smoke-ios-cli.py --live` on the phone. The
live check uses the signed-in account and a temporary workspace.

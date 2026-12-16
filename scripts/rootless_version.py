"""Debian revisions for upstream versions rebuilt after their first release."""

# Existing local Voice builds are available for explicit rebuilds. Keep the
# scheduled job from reissuing their already-published revision 1 packages.
VOICE_BACKPORTS = {"0.173.0", "0.177.4"}


def package_revision(version):
    return 2 if version == "0.171.0" or version in VOICE_BACKPORTS else 1


def package_name(version, revision):
    return f"com.openai.codex-ios_{version}-{revision}+rootless_iphoneos-arm64.deb"

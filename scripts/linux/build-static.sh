#!/bin/bash
# Builds photonmail for Linux on a Mac: one static program without TLS, for any distribution (docs/LINUX.md).
#
#   scripts/linux/build-static.sh [x86_64|aarch64 ...]     both by default
#
# It needs, already installed, both of the same version (Xcode's own Swift can't use the SDK):
#   - the toolchain from swift.org, swift-6.4.3-RELEASE
#   - the Swift SDK swift-6.4.3-RELEASE_static-linux-0.1.0
# See https://www.swift.org/documentation/articles/static-linux-getting-started.html
#
# It installs nothing and writes only below .build/linux-ARCH, which can be deleted. If the package
# PhotonHTTP isn't there yet, it is downloaded to that folder, in the version that Package.resolved names.
#
# SWIFT       path of the toolchain's swift, if it is somewhere else
# CHECK_JOBS  build jobs (default 2)
set -euo pipefail
cd "$(dirname "$0")/../.."

VERSION=6.4.3
SDK="swift-${VERSION}-RELEASE_static-linux-0.1.0"
SWIFT="${SWIFT:-$HOME/Library/Developer/Toolchains/swift-${VERSION}-RELEASE.xctoolchain/usr/bin/swift}"
fail() { echo "build-static: $*" >&2; exit 1; }

[ -x "$SWIFT" ] || fail "there is no $SWIFT; install Swift $VERSION from swift.org or set SWIFT"
"$SWIFT" --version 2>&1 | grep -F "swift-$VERSION-RELEASE" >/dev/null || fail "$SWIFT isn't Swift $VERSION from swift.org"
"$SWIFT" sdk list | grep -Fx "$SDK" >/dev/null || fail "the Swift SDK $SDK isn't installed"

[ $# -gt 0 ] || set -- x86_64 aarch64
for arch in "$@"; do
  case "$arch" in x86_64|aarch64) ;; *) fail "unknown architecture $arch: use x86_64 or aarch64" ;; esac
done

for arch in "$@"; do
  # Without the trait OpenSSL, because PhotonHTTP needs the system's for it. musl gives threads only 128 KiB of stack
  # unless the program asks for more, and tasks run on such threads, so it asks for 8 MiB.
  options=(
    -c release --product photonmail --swift-sdk "$arch-swift-linux-musl" --disable-default-traits
    --scratch-path ".build/linux-$arch" --disable-dependency-cache --manifest-cache local
    --only-use-versions-from-resolved-file -Xlinker -z -Xlinker stack-size=8388608
  )
  "$SWIFT" build -j "${CHECK_JOBS:-2}" "${options[@]}"
  program="$("$SWIFT" build "${options[@]}" --show-bin-path)/photonmail"
  # A static program names no loader and no libraries.
  headers=$("$(dirname "$SWIFT")/llvm-objdump" -p "$program")
  case "$headers" in *INTERP*|*NEEDED*) fail "$program isn't static" ;; esac
  case "$headers" in *STACK*) ;; *) fail "$program has no stack size" ;; esac
  echo "$program: $(file -b "$program" | cut -d, -f1-2,4), $(stat -f %z "$program") bytes"
done

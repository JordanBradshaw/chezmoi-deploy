#!/usr/bin/env bash
#
# Build a static GNU make (musl, zig cc) for the portable bundles.
#
# Usage: make.sh ARCH OUT
#
#   Without Guile and NLS (messages in English only). See lib.sh.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MAKE_VERSION=4.4.1
MAKE_SHA256=dd16fb1d67bfab79a72f5e8390735c49e3e8e70b4945a15ab1f81ddb78658fb3

arch=${1:?usage: make.sh ARCH OUT}
out=${2:?usage: make.sh ARCH OUT}
static_target "$arch" >/dev/null

static_fetch "make-$MAKE_VERSION.tar.gz" \
    "https://ftp.gnu.org/gnu/make/make-$MAKE_VERSION.tar.gz" "$MAKE_SHA256"

echo "make: building $MAKE_VERSION for $arch" >&2
static_run "$arch" "$out" "MAKE_VERSION=$MAKE_VERSION" <<'EOF'
tar -xzf "$SRC/make-$MAKE_VERSION.tar.gz"
cd "make-$MAKE_VERSION"
quiet ./configure --host="$TARGET" --without-guile --disable-nls \
    CFLAGS="-O2 -fno-sanitize=undefined" LDFLAGS="-static -s"
quiet make -j"$JOBS"
cp make "$OUT_FILE"
EOF

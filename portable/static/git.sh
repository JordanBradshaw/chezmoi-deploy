#!/usr/bin/env bash
#
# Build a static git with https (musl, zig cc) for yuppssh-proxy-shell.
#
# Usage: git.sh ARCH OUT
#
#   OUT is a gzipped tar of a relocatable install tree, not an ELF:
#
#     bin/git
#     libexec/git-core/   git-remote-http, git-remote-https (link to it),
#                         the shell-script commands (git-submodule, ...)
#     share/git-core/templates/
#     share/yuppssh/cacert.pem   Mozilla CA bundle from curl.se, for hosts
#                                without one of their own
#
#   Unpack it anywhere: RUNTIME_PREFIX finds the exec-path and templates
#   relative to bin/git. Members are relative (./bin/git, ...).
#
#   https through a static libcurl, OpenSSL and zlib from deps.sh, with no CA
#   bundle built in: set GIT_SSL_CAINFO. patches/git makes git hand curl
#   only the protocols this libcurl has, so protocol.allow holds for
#   redirects. No dashed built-ins, Perl, Python, Tcl/Tk, gettext (English
#   only), expat (no http push over WebDAV), PCRE or Rust; no git-daemon,
#   http-backend or imap-send. bin/ holds git alone (upload-pack and friends
#   are links in libexec/git-core). Needs perl (OpenSSL) and patch.
#
#   STATIC_RUNNER's static check passes OUT because readelf fails on a
#   non-ELF file (it prints "Not an ELF file"); this recipe checks bin/git,
#   git-remote-http and git-http-fetch itself. See lib.sh.

set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GIT_VERSION=2.56.1
GIT_SHA256=f0b0bf89264b9bd2e1c640363e7529643989da76281600473c50745cd34a607f
CACERT_DATE=2026-11-05
CACERT_SHA256=427c064216761a1e72a8b30f0d954d08cb6e4435a82091fb865afd20c8497285

arch=${1:?usage: git.sh ARCH OUT}
out=${2:?usage: git.sh ARCH OUT}
static_target "$arch" >/dev/null

static_fetch "git-$GIT_VERSION.tar.xz" \
    "https://mirrors.edge.kernel.org/pub/software/scm/git/git-$GIT_VERSION.tar.xz" "$GIT_SHA256"
static_fetch "cacert-$CACERT_DATE.pem" "https://curl.se/ca/cacert-$CACERT_DATE.pem" "$CACERT_SHA256"
static_fetch_zlib
static_fetch_openssl
static_fetch_curl

echo "git: building $GIT_VERSION for $arch" >&2
STATIC_TOOLS="perl patch" static_run "$arch" "$out" "GIT_VERSION=$GIT_VERSION" "CACERT_DATE=$CACERT_DATE" <<'EOF'
source "$DEPS"
build_zlib
build_openssl
build_curl
tar -xJf "$SRC/git-$GIT_VERSION.tar.xz"
for p in "$PATCHES"/git/*.patch; do
    patch -s -p0 <"$p"
done
echo "static: building git $GIT_VERSION" >&2
# musl: no REG_STARTEND, and an iconv that writes no BOM (as Alpine builds it).
opts=(
    prefix=/ gitexecdir=libexec/git-core template_dir=share/git-core/templates
    RUNTIME_PREFIX=YesPlease SKIP_DASHED_BUILT_INS=YesPlease INSTALL_SYMLINKS=YesPlease
    NO_INSTALL_HARDLINKS=YesPlease NO_PERL=YesPlease NO_PYTHON=YesPlease NO_TCLTK=YesPlease
    NO_GETTEXT=YesPlease NO_EXPAT=YesPlease NO_RUST=YesPlease NO_OPENSSL=YesPlease
    NO_BASH_COMPLETION=YesPlease NO_REGEX=YesPlease NO_SYS_POLL_H=YesPlease ICONV_OMITS_BOM=YesPlease
    LINK_FUZZ_PROGRAMS= uname_S=Linux CC="$CC" AR="$AR" ZLIB_PATH="$PREFIX" CURL_CONFIG="$PREFIX/bin/curl-config"
    CFLAGS="-O2 -fno-sanitize=undefined" LDFLAGS="-static -s"
)
quiet make -C "git-$GIT_VERSION" -j"$JOBS" "${opts[@]}" all
quiet make -C "git-$GIT_VERSION" "${opts[@]}" DESTDIR="$work/tree" install

cd "$work/tree"
rm -rf share/man share/perl5 share/gitweb share/git-gui share/gitk
find bin -mindepth 1 ! -name git -exec rm -rf {} +
# Server side and imap (curl has no imap or ftp): 2.5 to 8 MB each,
# statically linked.
rm -f libexec/git-core/{git-daemon,git-http-backend,git-imap-send,git-remote-ftp,git-remote-ftps}
# git runs upload-pack, receive-pack and upload-archive as dashed programs
# (file:// clones, push to a local repo), looked up next to bin/git and in
# the exec-path; bin/ is git alone, so link them here.
for p in git-upload-pack git-receive-pack git-upload-archive; do
    ln -sfn ../../bin/git "libexec/git-core/$p"
done
find libexec -xtype l -delete
mkdir -p share/yuppssh
cp "$SRC/cacert-$CACERT_DATE.pem" share/yuppssh/cacert.pem

case $TARGET in
    x86_64-*) machine=X86-64 ;;
    aarch64-*) machine=AArch64 ;;
    arm-*) machine=ARM ;;
esac
for f in bin/git libexec/git-core/git-remote-http libexec/git-core/git-http-fetch; do
    if readelf -lW "$f" | grep -q INTERP; then
        echo "static: $f is not statically linked" >&2
        exit 1
    fi
    if ! readelf -h "$f" | grep -Eq "Machine: +.*\b$machine\b"; then
        echo "static: $f is not $machine" >&2
        exit 1
    fi
done
[[ -L libexec/git-core/git-remote-https ]] || { echo "static: no git-remote-https" >&2; exit 1; }
tar --owner=0 --group=0 --numeric-owner -czf "$OUT_FILE" .
EOF

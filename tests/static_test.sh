#!/usr/bin/env bash
#
# Tests for portable/static/: static musl builds from source (static:NAME
# rows in the app manifest).
#
# docker, curl and zig are stubs on a sandboxed PATH, so nothing is
# downloaded or built. STATIC_E2E=1 adds real builds of every static/*.sh
# recipe for x86_64, aarch64 and armv7l in the builder image, run in a bare
# debian:12 container (arm through qemu binfmt, when registered).

set -uo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATIC_LIB="$REPO_DIR/portable/static/lib.sh"
BASH_BIN="$(command -v bash)"
PASS=0
FAIL=0

setup() {
    SANDBOX="$(mktemp -d)"
    STUBS="$SANDBOX/stubs"
    STUB_LOG="$SANDBOX/calls.log"
    export SANDBOX STUBS STUB_LOG
    mkdir -p "$STUBS"
    : >"$STUB_LOG"
    local tool
    for tool in cat chmod chown cp cut dirname grep head id install mkdir mktemp mv nproc readelf rm sed sh sha256sum tail tar tr; do
        ln -s "$(command -v "$tool")" "$STUBS/$tool"
    done
    unset STATIC_IMAGE STATIC_NATIVE STATIC_TOOLS STATIC_ALPINE STATIC_APK XDG_CACHE_HOME
    export ZSH_PORTABLE_CACHE="$SANDBOX/cache"
    OUTPUT=""
    STATUS=0
}

teardown() {
    rm -rf "$SANDBOX"
}

CURRENT=""

fail() {
    echo "  FAIL [$CURRENT]: $*"
    FAIL=$((FAIL + 1))
    return 1
}

assert_eq() { [[ $1 == "$2" ]] || fail "expected '$2', got '$1'"; }

assert_output_matches() {
    grep -Eq -- "$1" <<<"$OUTPUT" || fail "output does not match: $1
$OUTPUT"
}

run_test() {
    CURRENT="$1"
    setup
    local before=$FAIL
    "$1"
    [[ $FAIL -eq $before ]] && PASS=$((PASS + 1)) && echo "  ok   $1"
    teardown
}

# stub NAME BODY: an executable on the sandboxed PATH.
stub() {
    rm -f "$STUBS/$1"
    printf '#!%s\n%s\n' "$BASH_BIN" "$2" >"$STUBS/$1"
    chmod +x "$STUBS/$1"
}

# sl CODE: run CODE in bash on the sandboxed PATH after sourcing static/lib.sh.
sl() {
    OUTPUT="$(PATH="$STUBS" "$BASH_BIN" -c "set -euo pipefail; source '$STATIC_LIB'; $1" 2>&1)"
    STATUS=$?
}

# static_elf FILE: copy a statically linked ELF (built by the host's zig or
# found on the host) to FILE; skip the caller if there is none.
STATIC_ELF=""
find_static_elf() {
    local f
    for f in /usr/bin/busybox /bin/busybox "$(command -v ldconfig 2>/dev/null)" /sbin/ldconfig; do
        [[ -f $f ]] && ! readelf -lW "$f" 2>/dev/null | grep -q INTERP && readelf -h "$f" >/dev/null 2>&1 \
            && { STATIC_ELF=$f; return 0; }
    done
    return 1
}

# ---------------------------------------------------------------------------
# Targets and sources
# ---------------------------------------------------------------------------

test_target_per_arch() {
    sl 'for a in x86_64 aarch64 armv7l; do static_target $a; done'
    assert_eq "$OUTPUT" "x86_64-linux-musl
aarch64-linux-musl
arm-linux-musleabihf"
}

test_target_unknown_arch_fails() {
    sl 'static_target riscv64'
    [[ $STATUS -ne 0 ]] || fail "riscv64 accepted"
    assert_output_matches "no static build for riscv64"
}

stub_curl() {
    stub curl 'echo "curl $*" >>"$STUB_LOG"
while (( $# )); do [[ $1 == -o ]] && out=$2; shift; done
printf "source\n" >"$out"'
}

SOURCE_SHA=$(printf 'source\n' | sha256sum | cut -d' ' -f1)

test_fetch_downloads_once() {
    stub_curl
    sl "static_fetch t.tar.gz https://example.com/t.tar.gz $SOURCE_SHA; static_fetch t.tar.gz https://example.com/t.tar.gz $SOURCE_SHA"
    assert_eq "$STATUS" 0
    assert_eq "$(grep -c '^curl' "$STUB_LOG")" 1
    assert_eq "$(cat "$SANDBOX/cache/static-src/t.tar.gz")" source
}

test_fetch_rejects_bad_checksum() {
    stub_curl
    sl 'static_fetch t.tar.gz https://example.com/t.tar.gz 0000'
    [[ $STATUS -ne 0 ]] || fail "bad checksum accepted"
    assert_output_matches "checksum mismatch for t.tar.gz"
    [[ ! -e $SANDBOX/cache/static-src/t.tar.gz ]] || fail "bad download kept"
}

test_fetch_rechecks_cached_source() {
    stub_curl
    mkdir -p "$SANDBOX/cache/static-src"
    echo tampered >"$SANDBOX/cache/static-src/t.tar.gz"
    sl "static_fetch t.tar.gz https://example.com/t.tar.gz $SOURCE_SHA"
    assert_eq "$STATUS" 0
    assert_eq "$(cat "$SANDBOX/cache/static-src/t.tar.gz")" source
}

# ---------------------------------------------------------------------------
# Running a build
# ---------------------------------------------------------------------------

test_native_run_gets_environment() {
    find_static_elf || { echo "  skip $CURRENT (no static ELF on host)"; return 0; }
    sl "STATIC_NATIVE=1 static_run aarch64 '$SANDBOX/out/tool' FOO=bar <<'EOF'
printf '%s|' \"\$TARGET\" \"\$CC\" \"\$AR\" \"\$SRC\" \"\$FOO\" \"\$JOBS\" >&2
[[ \$PWD != '$PWD' ]] || exit 9
cp '$STATIC_ELF' \"\$OUT_FILE\"
EOF"
    assert_eq "$STATUS" 0
    assert_output_matches "^aarch64-linux-musl\|zig cc -target aarch64-linux-musl\|zig ar\|$SANDBOX/cache/static-src\|bar\|[0-9]+\|"
    [[ -x $SANDBOX/out/tool ]] || fail "no output"
}

test_run_rejects_dynamic_binary() {
    sl "STATIC_NATIVE=1 static_run x86_64 '$SANDBOX/out/tool' <<'EOF'
cp \"\$(PATH=/usr/bin:/bin command -v ls)\" \"\$OUT_FILE\"
EOF"
    [[ $STATUS -ne 0 ]] || fail "dynamic binary accepted"
    assert_output_matches "not statically linked"
    [[ ! -e $SANDBOX/out/tool ]] || fail "dynamic binary kept"
}

test_run_fails_when_script_fails() {
    sl "STATIC_NATIVE=1 static_run x86_64 '$SANDBOX/out/tool' <<'EOF'
exit 3
EOF"
    [[ $STATUS -ne 0 ]] || fail "failure ignored"
    [[ ! -e $SANDBOX/out/tool ]] || fail "output left"
}

test_quiet_shows_log_tail_on_failure() {
    sl "STATIC_NATIVE=1 static_run x86_64 '$SANDBOX/out/tool' <<'EOF'
quiet sh -c 'echo hidden-ok; echo boom >&2; exit 1'
EOF"
    [[ $STATUS -ne 0 ]] || fail "failure ignored"
    assert_output_matches "boom"
}

test_native_needs_static_tools() {
    sl "STATIC_NATIVE=1 STATIC_TOOLS=bison static_run x86_64 '$SANDBOX/out/tool' </dev/null"
    [[ $STATUS -ne 0 ]] || fail "missing bison accepted"
    assert_output_matches "needs bison"
}

# stub_docker: logs every call; `image inspect` reports $STUB_IMAGE_PLATFORM
# (default: the platform last pulled), `run` saves its stdin.
stub_docker() {
    stub docker 'echo "docker $*" >>"$STUB_LOG"
case $1 in
    pull) while (( $# )); do [[ $1 == --platform ]] && echo "$2" >"$SANDBOX/pulled"; shift; done ;;
    image) echo "${STUB_IMAGE_PLATFORM:-$(cat "$SANDBOX/pulled" 2>/dev/null)}" ;;
    run) cat >"$SANDBOX/docker-stdin" ;;
esac'
}

test_docker_run_mounts_and_env() {
    stub_docker
    stub id 'case $1 in -u) echo 1234 ;; -g) echo 99 ;; esac'
    sl "STATIC_NATIVE=0 STATIC_TOOLS=bison static_run aarch64 '$SANDBOX/out/tool' FOO=bar <<'EOF'
echo the-recipe
EOF"
    local call
    call="$(grep '^docker' "$STUB_LOG")"
    [[ $call == "docker run --rm -i "* ]] || fail "not docker run: $call"
    [[ $call == *"-v $SANDBOX/cache/static-src:/src:ro"* ]] || fail "no source mount: $call"
    [[ $call == *"-v $SANDBOX/out:/out"* ]] || fail "no output mount: $call"
    [[ $call == *"-e TARGET=aarch64-linux-musl"* ]] || fail "no TARGET: $call"
    [[ $call == *"-e FOO=bar"* ]] || fail "no FOO: $call"
    [[ $call == *"-e OUT_FILE=/out/tool"* ]] || fail "no OUT_FILE: $call"
    [[ $call == *"-e STATIC_TOOLS=bison"* ]] || fail "no STATIC_TOOLS: $call"
    [[ $call == *"-e OWNER=1234:99"* ]] || fail "no OWNER: $call"
    [[ $call == *" ghcr.io/jordanbradshaw/zsh-builder:latest bash -c "* ]] || fail "image: $call"
    grep -q '^echo the-recipe$' "$SANDBOX/docker-stdin" || fail "recipe not on stdin"
}

test_docker_image_override() {
    stub_docker
    sl "STATIC_NATIVE=0 STATIC_IMAGE=zsh-builder:local static_run x86_64 '$SANDBOX/out/tool' </dev/null"
    grep -q ' zsh-builder:local bash -c ' "$STUB_LOG" || fail "image not overridden: $(cat "$STUB_LOG")"
}

test_auto_mode_prefers_native_zig() {
    stub_docker
    find_static_elf || { echo "  skip $CURRENT (no static ELF on host)"; return 0; }
    stub zig 'exit 0'
    stub bison 'exit 0'
    sl "STATIC_TOOLS=bison static_run x86_64 '$SANDBOX/out/tool' <<'EOF'
cp '$STATIC_ELF' \"\$OUT_FILE\"
EOF"
    assert_eq "$STATUS" 0
    grep -q '^docker' "$STUB_LOG" && fail "docker used despite zig and bison"
    return 0
}

test_auto_mode_uses_docker_without_tools() {
    stub_docker
    stub zig 'exit 0'
    sl "STATIC_TOOLS=bison static_run x86_64 '$SANDBOX/out/tool' </dev/null"
    grep -q '^docker run' "$STUB_LOG" || fail "docker not used without bison"
}

# Recipes needing a native musl toolchain (below: Rust plus Alpine's static
# libelf) run in rust:alpine for the target platform, never natively.
test_alpine_run_uses_target_platform() {
    stub_docker
    stub zig 'exit 0'
    sl "STATIC_NATIVE=1 STATIC_ALPINE=1 STATIC_APK='clang llvm' static_run aarch64 '$SANDBOX/out/tool' FOO=bar <<'EOF'
echo the-recipe
EOF"
    local call
    call="$(cat "$STUB_LOG")"
    [[ $call == *"--platform linux/arm64"* ]] || fail "no platform: $call"
    [[ $call == *" rust:"*"-alpine"*" sh -c "* ]] || fail "not rust alpine: $call"
    [[ $call == *"apk add"*"bash binutils clang llvm"* ]] || fail "no apk add: $call"
    [[ $call == *"-e FOO=bar"* && $call == *"-e OUT_FILE=/out/tool"* ]] || fail "env: $call"
    [[ $call != *"-e CC="* ]] || fail "zig CC passed to Alpine: $call"
    grep -q '^echo the-recipe$' "$SANDBOX/docker-stdin" || fail "recipe not on stdin"
}

# The classic docker image store keeps one platform per tag: the image must
# be pulled for the target platform before every run, and the run refused if
# the tag still points at another one (offline, say).
test_alpine_pulls_target_platform_first() {
    stub_docker
    sl "STATIC_ALPINE=1 static_run aarch64 '$SANDBOX/out/tool' </dev/null"
    assert_eq "$STATUS" 0
    local calls
    calls="$(cut -d' ' -f1-4 "$STUB_LOG")"
    [[ $calls == "docker pull -q --platform"*"docker image inspect"*"docker run --rm -i"* ]] || fail "order: $calls"
    grep -q '^docker pull -q --platform linux/arm64 rust:' "$STUB_LOG" || fail "pull: $(cat "$STUB_LOG")"
}

# The containerd image store keeps every pulled platform under one tag and
# inspect without --platform reports the host's: ask for the target one.
test_alpine_inspects_target_platform() {
    stub_docker
    sl "STATIC_ALPINE=1 static_run aarch64 '$SANDBOX/out/tool' </dev/null"
    grep -q '^docker image inspect --platform linux/arm64 ' "$STUB_LOG" || fail "inspect: $(cat "$STUB_LOG")"
}

test_alpine_refuses_image_for_other_platform() {
    stub_docker
    STUB_IMAGE_PLATFORM=linux/arm/v7 sl "STATIC_ALPINE=1 static_run aarch64 '$SANDBOX/out/tool' </dev/null"
    [[ $STATUS -ne 0 ]] || fail "ran an arm/v7 image for aarch64"
    assert_output_matches "is linux/arm/v7, not linux/arm64"
    grep -q '^docker run' "$STUB_LOG" && fail "docker run happened"
    return 0
}

test_alpine_accepts_arm64_v8() {
    stub_docker
    STUB_IMAGE_PLATFORM=linux/arm64/v8 sl "STATIC_ALPINE=1 static_run aarch64 '$SANDBOX/out/tool' </dev/null"
    assert_eq "$STATUS" 0
}

test_alpine_platforms() {
    sl 'static_platform x86_64; static_platform aarch64; static_platform armv7l'
    assert_eq "$OUTPUT" "linux/amd64
linux/arm64
linux/arm/v7"
}

# ---------------------------------------------------------------------------
# Recipes
# ---------------------------------------------------------------------------

# Every recipe pins a version and a sha256 and uses the shared helpers.
test_recipes_pin_sources() {
    local r
    for r in "$REPO_DIR"/portable/static/*.sh; do
        [[ ${r##*/} == lib.sh || ${r##*/} == deps.sh ]] && continue
        grep -Eq '^[A-Z0-9_]+_VERSION=[0-9]' "$r" || fail "${r##*/}: no pinned version"
        grep -Eq '^[A-Z0-9_]+_SHA256=[0-9a-f]{64}$' "$r" || fail "${r##*/}: no sha256"
        grep -q 'static_fetch ' "$r" || fail "${r##*/}: no static_fetch"
        grep -q 'static_run ' "$r" || fail "${r##*/}: no static_run"
        [[ -x $r ]] || fail "${r##*/}: not executable"
    done
    for r in ss nstat ip tc lsof nethogs iftop below tcpdump ethtool strace iperf3 socat make git; do
        [[ -f $REPO_DIR/portable/static/$r.sh ]] || fail "missing recipe $r"
    done
}

# ss, nstat, ip and tc all come from iproute2: same pinned tarball.
test_iproute2_recipes_agree() {
    local a b r
    a="$(grep -E '^IPROUTE2_(VERSION|SHA256)=' "$REPO_DIR/portable/static/ss.sh")"
    [[ -n $a ]] || fail "ss.sh pins nothing"
    for r in nstat ip tc; do
        b="$(grep -E '^IPROUTE2_(VERSION|SHA256)=' "$REPO_DIR/portable/static/$r.sh" 2>/dev/null)"
        [[ $b == "$a" ]] || fail "$r.sh pins differ from ss.sh"
    done
}

test_below_has_no_armv7l() {
    OUTPUT="$("$REPO_DIR/portable/static/below.sh" armv7l "$SANDBOX/below" 2>&1)"
    STATUS=$?
    [[ $STATUS -ne 0 ]] || fail "armv7l accepted"
    assert_output_matches "no static build for armv7l"
}

test_recipe_rejects_unknown_arch() {
    OUTPUT="$("$REPO_DIR/portable/static/lsof.sh" riscv64 "$SANDBOX/lsof" 2>&1)"
    STATUS=$?
    [[ $STATUS -ne 0 ]] || fail "riscv64 accepted"
    assert_output_matches "no static build for riscv64"
}

test_git_recipe_rejects_unknown_arch() {
    OUTPUT="$("$REPO_DIR/portable/static/git.sh" riscv64 "$SANDBOX/git.tar.gz" 2>&1)"
    STATUS=$?
    [[ $STATUS -ne 0 ]] || fail "riscv64 accepted"
    assert_output_matches "no static build for riscv64"
}

# git's libraries: pinned in lib.sh like ncurses, fetched from upstream.
test_git_deps_pinned_and_fetched() {
    stub_curl
    sl 'for v in ZLIB OPENSSL CURL; do
            n=${v}_VERSION s=${v}_SHA256
            [[ ${!n} =~ ^[0-9] && ${!s} =~ ^[0-9a-f]{64}$ ]] || echo "bad pin $v"
        done
        static_fetch_zlib || true; static_fetch_openssl || true; static_fetch_curl || true'
    [[ $OUTPUT != *"bad pin"* ]] || fail "$OUTPUT"
    grep -q "https://zlib.net/.*zlib-" "$STUB_LOG" || fail "zlib: $(cat "$STUB_LOG")"
    grep -q "https://github.com/openssl/openssl/releases/download/openssl-3\." "$STUB_LOG" || fail "openssl: $(cat "$STUB_LOG")"
    grep -q "https://curl.se/download/curl-8\." "$STUB_LOG" || fail "curl: $(cat "$STUB_LOG")"
}

# OpenSSL's Configure is Perl and git is patched: a host with zig but no
# perl or patch builds in docker.
test_git_recipe_needs_perl() {
    stub_curl
    stub_docker
    stub zig 'exit 0'
    # Every pinned source "matches" its sha256.
    stub sha256sum "grep -hoE '[0-9a-f]{64}' '$REPO_DIR/portable/static/lib.sh' '$REPO_DIR/portable/static/git.sh' | sed \"s|\$|  \$1|\""
    OUTPUT="$(PATH="$STUBS" "$BASH_BIN" "$REPO_DIR/portable/static/git.sh" x86_64 "$SANDBOX/out/git.tar.gz" 2>&1)"
    local call
    call="$(grep '^docker run' "$STUB_LOG")" || fail "docker not used without perl: $OUTPUT"
    local tools=${call#*-e STATIC_TOOLS=}
    tools=" ${tools%% -e *} "
    [[ $tools == *" perl "* ]] || fail "perl not in STATIC_TOOLS:$tools"
    [[ $tools == *" patch "* ]] || fail "patch not in STATIC_TOOLS:$tools"
}

# curl in deps.sh: HTTP and HTTPS only (no file:// either).
test_curl_http_only() {
    local f
    for f in file ftp ldap ldaps dict telnet tftp pop3 imap smtp gopher mqtt smb rtsp ipfs websockets; do
        grep -q -- "--disable-$f\b" "$REPO_DIR/portable/static/deps.sh" || fail "curl: no --disable-$f"
    done
}

# git lists for curl only the schemes this libcurl has (see the patch).
test_git_patches_apply_in_recipe() {
    [[ -n $(compgen -G "$REPO_DIR/portable/static/patches/git/*.patch") ]] || fail "no git patches"
    grep -q 'PATCHES"/git/\*.patch' "$REPO_DIR/portable/static/git.sh" || fail "git.sh applies no patches"
}

test_run_passes_git_dep_versions() {
    stub_docker
    sl "STATIC_NATIVE=0 static_run x86_64 '$SANDBOX/out/tool' </dev/null"
    local call
    call="$(grep '^docker run' "$STUB_LOG")"
    [[ $call == *"-e ZLIB_VERSION=1"* ]] || fail "no ZLIB_VERSION: $call"
    [[ $call == *"-e OPENSSL_VERSION=3."* ]] || fail "no OPENSSL_VERSION: $call"
    [[ $call == *"-e CURL_VERSION=8."* ]] || fail "no CURL_VERSION: $call"
}

# ---------------------------------------------------------------------------
# Real builds (STATIC_E2E=1)
# ---------------------------------------------------------------------------

# e2e_check ARCH PLATFORM NAME ARGS...: build NAME for ARCH and run it with
# ARGS in a bare debian:12 for PLATFORM.
e2e_check() {
    local arch=$1 platform=$2 name=$3
    shift 3
    local out="$E2E_OUT/$arch/$name"
    if [[ ! -x $out ]]; then
        "$REPO_DIR/portable/static/$name.sh" "$arch" "$out" || { fail "$name $arch: build failed"; return; }
    fi
    readelf -lW "$out" | grep -q INTERP && fail "$name $arch: not static"
    # zig cc's default UBSan runtime aborts the tool on harmless overflows.
    grep -qa 'cannot be represented in type' "$out" && fail "$name $arch: built with UBSan"
    # shellcheck disable=SC2086 # extra docker options
    docker run --rm ${E2E_DOCKER_ARGS:-} --platform "$platform" -v "$E2E_OUT/$arch:/t:ro" debian:12 "/t/$name" "$@" >"$SANDBOX/run.out" 2>&1 \
        || fail "$name $arch: '$name $*' failed: $(cat "$SANDBOX/run.out")"
    return 0
}

# e2e_git ARCH PLATFORM: build git.sh's install tree for ARCH, unpack it and
# run it from a read-only mount in a bare debian:12 (no ca-certificates):
# exec-path scripts and templates must be found relative to bin/git, and on
# x86_64 https must work with the shipped CA bundle and only with it.
e2e_git() {
    local arch=$1 platform=$2
    local tgz="$E2E_OUT/$arch/git.tar.gz" tree="$E2E_OUT/$arch/git" f machine
    if [[ ! -s $tgz ]]; then
        "$REPO_DIR/portable/static/git.sh" "$arch" "$tgz" || { fail "git $arch: build failed"; return; }
    fi
    tar -tzf "$tgz" | grep -Eq '^/|(^|/)\.\./' && fail "git $arch: absolute or .. members in tar"
    rm -rf "$tree"
    mkdir -p "$tree"
    tar -xzf "$tgz" -C "$tree" || { fail "git $arch: unpack failed"; return; }
    case $arch in
        x86_64) machine=X86-64 ;;
        aarch64) machine=AArch64 ;;
        armv7l) machine=ARM ;;
    esac
    # git-http-fetch: the client side of packfile-URI fetches.
    for f in bin/git libexec/git-core/git-remote-http libexec/git-core/git-http-fetch; do
        [[ -f $tree/$f ]] || { fail "git $arch: no $f"; continue; }
        readelf -lW "$tree/$f" | grep -q INTERP && fail "git $arch: $f not static"
        readelf -h "$tree/$f" | grep -Eq "Machine: +.*\b$machine\b" || fail "git $arch: $f not $machine"
        grep -qa 'cannot be represented in type' "$tree/$f" && fail "git $arch: $f built with UBSan"
    done
    [[ -L $tree/libexec/git-core/git-remote-https ]] || fail "git $arch: no git-remote-https link"
    [[ -f $tree/libexec/git-core/git-submodule ]] || fail "git $arch: no git-submodule script"
    [[ -s $tree/share/yuppssh/cacert.pem ]] || fail "git $arch: no cacert.pem"
    [[ -d $tree/share/git-core/templates ]] || fail "git $arch: no templates"
    [[ -e $tree/libexec/git-core/git-add ]] && fail "git $arch: dashed builtins shipped"
    [[ -e $tree/libexec/git-core/git-imap-send ]] && fail "git $arch: server/imap programs shipped"
    [[ -e $tree/share/man || -e $tree/share/perl5 || -e $tree/share/gitweb ]] && fail "git $arch: man/perl/gitweb shipped"
    for f in "$tree"/bin/*; do
        [[ ${f##*/} == git ]] || fail "git $arch: extra bin/${f##*/}"
    done

    local -a run=(docker run --rm --platform "$platform" -v "$tree:/t/git:ro" debian:12)
    OUTPUT="$("${run[@]}" /t/git/bin/git --version 2>&1)"
    assert_output_matches '^git version '
    # git-submodule is a shell script in the exec-path (git-sh-setup's -h
    # prints the usage and exits 0); description comes from the templates.
    OUTPUT="$("${run[@]}" sh -c 'cd /tmp && /t/git/bin/git init -q r && test -f r/.git/HEAD &&
        test -f r/.git/description && /t/git/bin/git -C r submodule -h' 2>&1)"
    STATUS=$?
    assert_eq "$STATUS" 0
    assert_output_matches 'usage: git submodule'
    # file:// runs git-upload-pack as a dashed program.
    OUTPUT="$("${run[@]}" sh -c 'cd /tmp && g=/t/git/bin/git && $g init -q r &&
        $g -C r -c user.name=t -c user.email=t@t commit -q --allow-empty -m first &&
        $g clone -q file:///tmp/r c && $g -C c log --format=%s' 2>&1)"
    assert_eq "$OUTPUT" first

    [[ $arch == x86_64 ]] || return 0
    OUTPUT="$("${run[@]}" env GIT_SSL_CAINFO=/t/git/share/yuppssh/cacert.pem \
        /t/git/bin/git ls-remote https://github.com/git/git HEAD 2>&1)"
    assert_output_matches '^[0-9a-f]{40}\s+HEAD$'
    OUTPUT="$("${run[@]}" env GIT_SSL_CAINFO=/dev/null \
        /t/git/bin/git ls-remote https://github.com/git/git HEAD 2>&1)"
    STATUS=$?
    [[ $STATUS -ne 0 ]] || fail "git x86_64: https worked without CA certificates: $OUTPUT"

    # Redirects obey protocol.allow even when it names schemes this libcurl
    # lacks (ftp): an https -> http redirect is refused, and the http server
    # never sees a request. Offline, in the builder image (python3, openssl).
    OUTPUT="$(docker run --rm --network none -v "$tree:/t/git:ro" \
        "${STATIC_IMAGE:-ghcr.io/jordanbradshaw/zsh-builder:latest}" bash -c "$E2E_GIT_REDIRECT" 2>&1)"
    assert_output_matches '^https: .*Protocol "http" (is disabled|not supported)'
    assert_output_matches '^https: http hits: 0$'
    assert_output_matches '^https:ftp: .*Protocol "http" (is disabled|not supported)'
    assert_output_matches '^https:ftp: http hits: 0$'
    assert_output_matches '^https:http: http hits: 1$'
    # Nothing allowed for redirects (https only "user"): no redirect at all.
    assert_output_matches '^redirect-none: .*([Mm]aximum \(0\) redirects|redirect)'
    assert_output_matches '^redirect-none: http hits: 0$'
    # Nothing allowed at all (ssh only, as for a packfile URI in an ssh
    # fetch): http-fetch must not reach the server.
    assert_output_matches '^ssh-only: http hits: 0$'
    return 0
}

# Run by e2e_git: an https server on localhost:4443 that redirects every
# request to http://localhost:8080, which counts the requests it gets; then
# git ls-remote through it for several GIT_ALLOW_PROTOCOL values.
# shellcheck disable=SC2016 # expanded in the container
E2E_GIT_REDIRECT='
set -e
cd /tmp
openssl req -x509 -newkey rsa:2048 -nodes -keyout k.pem -out c.pem -days 1 -subj /CN=localhost \
    -addext subjectAltName=DNS:localhost >/dev/null 2>&1
python3 - <<"PY" &
import http.server, ssl, threading
class Redirect(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(302)
        self.send_header("Location", "http://localhost:8080" + self.path)
        self.end_headers()
    def log_message(self, *a): pass
class Count(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open("/tmp/hits", "a").write(self.path + "\n")
        self.send_response(404)
        self.end_headers()
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 4443), Redirect)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
c.load_cert_chain("c.pem", "k.pem")
s.socket = c.wrap_socket(s.socket, server_side=True)
threading.Thread(target=s.serve_forever, daemon=True).start()
http.server.HTTPServer(("127.0.0.1", 8080), Count).serve_forever()
PY
for i in $(seq 30); do (exec 3<>/dev/tcp/127.0.0.1/8080) 2>/dev/null && break; sleep 0.2; done
for allow in https https:ftp https:http; do
    rm -f /tmp/hits
    GIT_ALLOW_PROTOCOL=$allow GIT_SSL_CAINFO=/tmp/c.pem /t/git/bin/git ls-remote https://localhost:4443/r 2>&1 |
        sed "s/^/$allow: /" || true
    echo "$allow: http hits: $(cat /tmp/hits 2>/dev/null | wc -l)"
done
rm -f /tmp/hits
GIT_SSL_CAINFO=/tmp/c.pem /t/git/bin/git -c protocol.https.allow=user -c protocol.http.allow=user \
    ls-remote https://localhost:4443/r 2>&1 | sed "s/^/redirect-none: /" || true
echo "redirect-none: http hits: $(cat /tmp/hits 2>/dev/null | wc -l)"
rm -f /tmp/hits
/t/git/bin/git init -q /tmp/repo
(cd /tmp/repo && GIT_ALLOW_PROTOCOL=ssh /t/git/bin/git http-fetch \
    --packfile=0123456789012345678901234567890123456789 --index-pack-arg=index-pack \
    --index-pack-arg=--stdin http://localhost:8080/p.pack 2>&1 | sed "s/^/ssh-only: /") || true
echo "ssh-only: http hits: $(cat /tmp/hits 2>/dev/null | wc -l)"
'

test_e2e_x86_64() {
    e2e_check x86_64 linux/amd64 ss -tln
    e2e_check x86_64 linux/amd64 lsof -v
    e2e_check x86_64 linux/amd64 lsof -p 1
    e2e_check x86_64 linux/amd64 nstat -V
    e2e_check x86_64 linux/amd64 nstat -az
    e2e_check x86_64 linux/amd64 nethogs -V
    e2e_check x86_64 linux/amd64 iftop -h
    E2E_DOCKER_ARGS="--cap-add NET_ADMIN --cap-add NET_RAW" e2e_check x86_64 linux/amd64 iftop -t -s 1 -n
    e2e_check x86_64 linux/amd64 below --help
    e2e_check x86_64 linux/amd64 ip -s link
    e2e_check x86_64 linux/amd64 ip route
    e2e_check x86_64 linux/amd64 tc -s qdisc
    E2E_DOCKER_ARGS="--cap-add NET_ADMIN --cap-add NET_RAW" e2e_check x86_64 linux/amd64 tcpdump -D
    e2e_check x86_64 linux/amd64 tcpdump -d "udp port 53 or icmp"
    e2e_check x86_64 linux/amd64 ethtool --version
    e2e_check x86_64 linux/amd64 ethtool lo
    E2E_DOCKER_ARGS="--cap-add SYS_PTRACE" e2e_check x86_64 linux/amd64 strace -f -e trace=network -o /dev/null /t/ss -tln
    e2e_check x86_64 linux/amd64 iperf3 --version
    e2e_check x86_64 linux/amd64 socat -V
    e2e_check x86_64 linux/amd64 socat -u SYSTEM:"echo hi" STDOUT
    e2e_check x86_64 linux/amd64 make --version
    local built
    if [[ -x $E2E_OUT/x86_64/make ]]; then
        built="$(docker run --rm --platform linux/amd64 -v "$E2E_OUT/x86_64:/t:ro" debian:12 \
            sh -c 'cd /tmp && printf "all:\n\t@echo built\n" >Makefile && /t/make' 2>&1)"
        assert_eq "$built" built
    fi
    e2e_git x86_64 linux/amd64
}

test_e2e_aarch64() {
    if [[ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then
        echo "  skip $CURRENT (no qemu-aarch64 binfmt)"
        return 0
    fi
    # qemu-user has no netlink, so ss can only print its version.
    e2e_check aarch64 linux/arm64 ss -V
    e2e_check aarch64 linux/arm64 lsof -v
    e2e_check aarch64 linux/arm64 nstat -V
    e2e_check aarch64 linux/arm64 nethogs -V
    e2e_check aarch64 linux/arm64 iftop -h
    e2e_check aarch64 linux/arm64 ip -V
    e2e_check aarch64 linux/arm64 tc -V
    e2e_check aarch64 linux/arm64 tcpdump --version
    e2e_check aarch64 linux/arm64 ethtool --version
    e2e_check aarch64 linux/arm64 strace -V
    e2e_check aarch64 linux/arm64 iperf3 --version
    e2e_check aarch64 linux/arm64 socat -V
    e2e_check aarch64 linux/arm64 below --help
    e2e_check aarch64 linux/arm64 make --version
    e2e_git aarch64 linux/arm64
}

test_e2e_armv7l() {
    if [[ ! -e /proc/sys/fs/binfmt_misc/qemu-arm ]]; then
        echo "  skip $CURRENT (no qemu-arm binfmt)"
        return 0
    fi
    e2e_check armv7l linux/arm/v7 ss -V
    e2e_check armv7l linux/arm/v7 lsof -v
    e2e_check armv7l linux/arm/v7 nstat -V
    e2e_check armv7l linux/arm/v7 nethogs -V
    e2e_check armv7l linux/arm/v7 iftop -h
    e2e_check armv7l linux/arm/v7 ip -V
    e2e_check armv7l linux/arm/v7 tc -V
    e2e_check armv7l linux/arm/v7 tcpdump --version
    e2e_check armv7l linux/arm/v7 ethtool --version
    e2e_check armv7l linux/arm/v7 strace -V
    e2e_check armv7l linux/arm/v7 iperf3 --version
    e2e_check armv7l linux/arm/v7 socat -V
    e2e_check armv7l linux/arm/v7 make --version
    e2e_git armv7l linux/arm/v7
}

# ---------------------------------------------------------------------------

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
    [[ $t == test_e2e_* && -z ${STATIC_E2E:-} ]] && continue
    if [[ $t == test_e2e_* ]]; then
        E2E_OUT=${E2E_OUT:-$(mktemp -d)}
    fi
    run_test "$t"
done
echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]

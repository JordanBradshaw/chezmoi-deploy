# Static libraries for static/*.sh recipes, sourced by a recipe inside
# static_run (as "$DEPS"). Each builds into $PREFIX from its tarball in $SRC,
# which the recipe fetches on the host first (static_fetch_ncurses,
# static_fetch_libpcap, ... in lib.sh).

PREFIX=$PWD/deps
mkdir -p "$PREFIX"
export CPPFLAGS="-I$PREFIX/include -I$PREFIX/include/ncursesw" LDFLAGS="-L$PREFIX/lib"

# The host's terminfo dirs; ncurses has no database of its own here. Wide
# character only, also linkable as -lncurses and -lcurses.
build_ncurses() {
    echo "static: building ncurses $NCURSES_VERSION" >&2
    tar -xzf "$SRC/ncurses-$NCURSES_VERSION.tar.gz"
    (cd "ncurses-$NCURSES_VERSION" &&
        quiet ./configure --host="$TARGET" --prefix="$PREFIX" --without-shared --with-normal \
            --without-debug --without-ada --without-cxx --without-cxx-binding \
            --without-progs --without-tests --without-manpages --enable-widec \
            --disable-db-install --disable-stripping \
            --with-terminfo-dirs=/etc/terminfo:/usr/share/terminfo:/lib/terminfo:/usr/lib/terminfo \
            --with-default-terminfo-dir=/usr/share/terminfo &&
        quiet make -j"$JOBS" libs && quiet make install.libs install.includes)
    ln -sf libncursesw.a "$PREFIX/lib/libncurses.a"
    ln -sf libncursesw.a "$PREFIX/lib/libcurses.a"
}

# Without D-Bus, RDMA, Bluetooth and netfilter capture: interfaces only.
build_libpcap() {
    echo "static: building libpcap $LIBPCAP_VERSION" >&2
    tar -xJf "$SRC/libpcap-$LIBPCAP_VERSION.tar.xz"
    (cd "libpcap-$LIBPCAP_VERSION" &&
        quiet ./configure --host="$TARGET" --prefix="$PREFIX" --disable-shared \
            --disable-usb --disable-netmap --disable-bluetooth --disable-dbus --disable-rdma \
            --without-libnl --without-dpdk &&
        quiet make -j"$JOBS" && quiet make install)
}

# zlib, OpenSSL and libcurl for git's https (build in that order). Static
# libraries only.
build_zlib() {
    echo "static: building zlib $ZLIB_VERSION" >&2
    tar -xzf "$SRC/zlib-$ZLIB_VERSION.tar.gz"
    (cd "zlib-$ZLIB_VERSION" &&
        CFLAGS="-O2 -fno-sanitize=undefined" quiet ./configure --static --prefix="$PREFIX" &&
        quiet make -j"$JOBS" libz.a && quiet make install)
}

# libssl and libcrypto, without modules, engines' DSOs, docs and tests. The
# default OPENSSLDIR (/usr/local/ssl) is kept: nothing there on the hosts, so
# no foreign openssl.cnf gets loaded; callers name their CA bundle. Configure
# is Perl and needs its core modules (perl-base alone lacks IPC::Cmd): list
# perl in the recipe's STATIC_TOOLS.
build_openssl() {
    local target
    case $TARGET in
        x86_64-*) target=linux-x86_64 ;;
        aarch64-*) target=linux-aarch64 ;;
        arm-*) target=linux-armv4 ;;
        *) echo "static: no OpenSSL target for $TARGET" >&2; return 1 ;;
    esac
    if ! perl -MIPC::Cmd -MFile::Compare -MFile::Copy -MFindBin -e 1 2>/dev/null; then
        echo "static: OpenSSL needs perl with its core modules (IPC::Cmd, File::Compare, ...)" >&2
        return 1
    fi
    echo "static: building OpenSSL $OPENSSL_VERSION" >&2
    tar -xzf "$SRC/openssl-$OPENSSL_VERSION.tar.gz"
    (cd "openssl-$OPENSSL_VERSION" &&
        quiet ./Configure "$target" no-shared no-tests no-docs no-module no-dso \
            --prefix="$PREFIX" --libdir=lib -fno-sanitize=undefined &&
        quiet make -j"$JOBS" build_libs && quiet make install_dev)
}

# HTTP and HTTPS only, with OpenSSL and zlib from $PREFIX; no CA bundle or
# path built in (the caller sets one, e.g. GIT_SSL_CAINFO).
build_curl() {
    echo "static: building curl $CURL_VERSION" >&2
    tar -xJf "$SRC/curl-$CURL_VERSION.tar.xz"
    (cd "curl-$CURL_VERSION" &&
        quiet ./configure --host="$TARGET" --prefix="$PREFIX" --disable-shared --enable-static \
            --with-openssl="$PREFIX" --with-zlib="$PREFIX" \
            --without-libpsl --without-nghttp2 --without-nghttp3 --without-ngtcp2 \
            --without-brotli --without-zstd --without-libidn2 --without-libssh2 --without-libssh \
            --without-librtmp --without-libgsasl --without-gssapi \
            --disable-file --disable-ldap --disable-ldaps --disable-ftp --disable-rtsp --disable-dict \
            --disable-telnet --disable-tftp --disable-pop3 --disable-imap --disable-smtp \
            --disable-gopher --disable-mqtt --disable-smb --disable-ipfs --disable-websockets \
            --enable-http --without-ca-bundle --without-ca-path --disable-docs --disable-manual \
            CFLAGS="-O2 -fno-sanitize=undefined" &&
        quiet make -j"$JOBS" -C lib && quiet make -C lib install && quiet make -C include install &&
        quiet make install-binSCRIPTS install-pkgconfigDATA)
    local protocols
    protocols="$("$PREFIX/bin/curl-config" --protocols | sort | tr '\n' ' ')"
    if [[ $protocols != "HTTP HTTPS " ]]; then
        echo "static: curl has protocols $protocols, not HTTP HTTPS only" >&2
        return 1
    fi
}

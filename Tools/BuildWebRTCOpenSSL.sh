#!/bin/sh
set -eu

# Build the pinned OpenSSL source for Browser's WebRTC DTLS backend.
version=4.1.1
sha256=cb6a1080edd2f71fd0cf785d57df479fe67998aa166151f407cb50e50db8fc62
repository_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
build_root="$repository_root/.build/webrtc-openssl"
prefix="$build_root/$version/$(uname -m)"
archive="$build_root/openssl-$version.tar.gz"
source="$build_root/openssl-$version"

if [ -f "$prefix/lib/libssl.a" ] && [ -f "$prefix/lib/libcrypto.a" ] \
    && [ -f "$prefix/include/openssl/ssl.h" ] && [ -f "$source/LICENSE.txt" ]; then
    printf '%s\n' "$prefix"
    exit 0
fi

mkdir -p "$build_root"
if [ ! -f "$archive" ]; then
    curl --fail --location --show-error --silent \
        "https://github.com/openssl/openssl/releases/download/openssl-$version/openssl-$version.tar.gz" \
        --output "$archive"
fi
printf '%s  %s\n' "$sha256" "$archive" | shasum --algorithm 256 --check
if [ ! -d "$source" ]; then
    tar -xzf "$archive" -C "$build_root"
fi

case "$(uname -m)" in
    arm64) target=darwin64-arm64-cc ;;
    x86_64) target=darwin64-x86_64-cc ;;
    *) printf '%s\n' "Unsupported macOS architecture" >&2; exit 1 ;;
esac

(
    cd "$source"
    ./Configure "$target" no-shared no-apps no-tests --prefix="$prefix" --openssldir="$prefix/ssl"
    if ! make -j "${OPENSSL_JOBS:-4}" build_libs > "$build_root/build.log" 2>&1; then
        tail -n 80 "$build_root/build.log" >&2
        exit 1
    fi
    if ! make install_sw >> "$build_root/build.log" 2>&1; then
        tail -n 80 "$build_root/build.log" >&2
        exit 1
    fi
)
printf '%s\n' "$prefix"

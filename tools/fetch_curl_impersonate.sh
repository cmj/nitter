#!/bin/sh
set -eu

version=2.3.3
libdir="${1:-/usr/local/lib}"
libc=gnu
if ldd --version 2>&1 | grep -qi musl; then libc=musl; fi

case "$(uname -m)-$libc" in
  x86_64-gnu)   sha=5148bed592cd55ac6850634054d3a13233d4697cd36bb3147d026885fbfa4552 ;;
  x86_64-musl)  sha=e18a6f634c5588ab75e4bfe9a971beae08b494283c62800d6b077a1f7c500b08 ;;
  aarch64-gnu)  sha=c6b7a6c81f2c9968a84fff28bd8856d630a12b278884748d914627f03b78c8ef ;;
  aarch64-musl) sha=9ffc8d94f9eef1c483002b9b4d9a83dea0868a3525cb32d59694858ddab33337 ;;
  *) echo "unsupported platform: $(uname -m)-$libc" >&2; exit 1 ;;
esac

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
asset="libcurl-impersonate-v$version.$(uname -m)-linux-$libc.tar.gz"
wget -q -O "$tmp/lib.tar.gz" \
  "https://github.com/lexiforest/curl-impersonate/releases/download/v$version/$asset"
echo "$sha  $tmp/lib.tar.gz" | sha256sum -c - >/dev/null
tar -xzf "$tmp/lib.tar.gz" -C "$tmp"
mkdir -p "$libdir"
cp -P "$tmp"/libcurl-impersonate.so* "$libdir/"
echo "installed libcurl-impersonate $version to $libdir"

#!/bin/sh
# Build the static decoder for the same deployment target as Dose. All build
# dependencies stay under .build; the app never downloads or runs a decoder.
set -eu
cd "$(dirname "$0")"
version=1.5.7
archive=".build/zstd-$version.tar.gz"
dest=".build/zstd-$version-$(uname -m)-macos13"
if [ -f "$dest/lib/libzstd.a" ] && [ -f "$dest/include/zstd_errors.h" ]; then
    printf '%s\n' "$dest"
    exit 0
fi
mkdir -p .build
work=$(mktemp -d .build/zstd-build.XXXXXX)
trap 'rm -rf "$work"' EXIT
if [ ! -f "$archive" ]; then
    curl -fsSL "https://github.com/facebook/zstd/archive/refs/tags/v$version.tar.gz" -o "$work/source.tar.gz"
    mv "$work/source.tar.gz" "$archive"
fi
printf '%s  %s\n' 37d7284556b20954e56e1ca85b80226768902e2edabd3b649e9e72c0c9012ee3 "$archive" | shasum -a 256 -c - >&2
tar -xf "$archive" -C "$work"
source_dir="$work/zstd-$version"
make -s -j4 -C "$source_dir/lib" libzstd.a CC=clang CFLAGS="-O2 -mmacosx-version-min=13.0" >&2
mkdir -p "$dest/include" "$dest/lib"
cp "$source_dir/lib/zstd.h" "$source_dir/lib/zstd_errors.h" "$dest/include/"
cp "$source_dir/LICENSE" "$dest/"
# Publish the archive last, so an interrupted build is retried.
mv "$source_dir/lib/libzstd.a" "$dest/lib/libzstd.a"
printf '%s\n' "$dest"

#!/bin/sh
# Runs the BoGo test suite of BoringSSL against the native TLS layer of
# Lus. The script fetches BoringSSL at a pinned commit, builds the Go test
# runner of ssl/test/runner, builds the shim of runtime/src/tls_bogo_shim.zig,
# and runs every test of the suite that the shim implements. The settings
# in tests/bogo/config.json disable the tests of features that Lus leaves
# out on purpose, each with its reason.
#
# Usage: tools/bogo.sh [RUNNER FLAGS...]
#
# Flags go to the runner, so `tools/bogo.sh -test 'Basic-*'` runs one group
# of tests. LUS_BOGO_DIR holds the checkout and the runner, by default
# ~/.cache/lus-bogo. LUS_BOGO_WORKERS sets the number of shims that run at
# once, 2 by default. The run needs Go and the network on its first use.
set -eu

commit=9c0e2c3d9b4a4ba34906f49a611514e32a2a422b
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
dir=${LUS_BOGO_DIR:-$HOME/.cache/lus-bogo}
workers=${LUS_BOGO_WORKERS:-2}
src=$dir/boringssl

mkdir -p "$dir"
if [ ! -d "$src/.git" ]; then
    git init -q "$src"
fi
if [ "$(git -C "$src" rev-parse HEAD 2>/dev/null || true)" != "$commit" ]; then
    git -C "$src" fetch -q --depth 1 https://boringssl.googlesource.com/boringssl "$commit"
    git -C "$src" checkout -q FETCH_HEAD
fi

runner=$dir/runner-$commit.test
if [ ! -x "$runner" ]; then
    (
        cd "$src/ssl/test/runner"
        GOPATH=$dir/gopath GOMODCACHE=$dir/gopath/mod GOCACHE=$dir/gocache \
            go test -c -o "$runner" .
    )
fi

(cd "$root/runtime" && sh "$here/with-build-lock.sh" zig build bogo-shim -j2 -Doptimize=ReleaseSafe)

cd "$src/ssl/test/runner"
exec "$runner" \
    -shim-path "$root/runtime/zig-out/bin/lus-bogo-shim" \
    -shim-config "$root/tests/bogo/config.json" \
    -allow-unimplemented \
    -loose-errors \
    -num-workers "$workers" \
    "$@"

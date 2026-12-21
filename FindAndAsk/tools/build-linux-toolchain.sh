#!/bin/sh
#
#  build-linux-toolchain.sh
#  Skim - Find and Ask
#
#  Builds the Linux toolchain used by FindAndAsk/Tests/Makefile: clang +
#  libobjc2 (GNUstep Objective-C runtime: ARC, blocks) + gnustep-make +
#  libdispatch + gnustep-base, all installed under one prefix. Tested on
#  Ubuntu 24.04 with clang 18 (2 cores: about 5 minutes).
#
#  Usage (as root, or with write access to the prefix):
#      FindAndAsk/tools/build-linux-toolchain.sh [prefix] [source-dir]
#  Defaults: prefix /opt/skask-gnustep, sources in /opt/src.
#  Then: make -C FindAndAsk/Tests test GNUSTEP_PREFIX=<prefix>

set -eu

PREFIX=${1:-/opt/skask-gnustep}
SRC=${2:-/opt/src}
JOBS=$(nproc 2>/dev/null || echo 2)

if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        clang lld cmake ninja-build git make pkg-config \
        libffi-dev libxml2-dev libxslt1-dev libgnutls28-dev libicu-dev libcurl4-gnutls-dev
fi

mkdir -p "$SRC"
cd "$SRC"
for repo in libobjc2 tools-make libs-base; do
    [ -d "$repo" ] || git clone --depth 1 "https://github.com/gnustep/$repo.git"
done
[ -d swift-corelibs-libdispatch ] || git clone --depth 1 https://github.com/swiftlang/swift-corelibs-libdispatch.git

export CC=clang CXX=clang++

# 1. libobjc2 (fetches its robin-map dependency from GitHub via CMake)
cmake -S libobjc2 -B libobjc2/build -G Ninja -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
    -DCMAKE_ASM_COMPILER=clang -DTESTS=OFF -DGNUSTEP_INSTALL_TYPE=NONE
ninja -C libobjc2/build install

# 2. gnustep-make for the ng-gnu-gnu combo (libobjc2, gnustep-2.x ABI)
(cd tools-make && \
    LDFLAGS="-fuse-ld=lld" CPPFLAGS="-I$PREFIX/include" ./configure --prefix="$PREFIX" \
        --with-layout=fhs --with-library-combo=ng-gnu-gnu --enable-objc-arc \
        --enable-native-objc-exceptions --with-objc-lib-flag="-L$PREFIX/lib -lobjc" && \
    make install)

# 3. libdispatch (GCD). It also installs a BlocksRuntime; libobjc2's
#    Block.h is reinstalled afterwards, and the Makefile links -lobjc before
#    -ldispatch so libobjc2's blocks runtime is the one used.
cmake -S swift-corelibs-libdispatch -B swift-corelibs-libdispatch/build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ -DBUILD_TESTING=OFF -DINSTALL_PRIVATE_HEADERS=YES
ninja -C swift-corelibs-libdispatch/build install
ninja -C libobjc2/build install

# 4. gnustep-base
set +u  # GNUstep.sh reads unset variables
# shellcheck disable=SC1091
. "$PREFIX/share/GNUstep/Makefiles/GNUstep.sh"
set -u
(cd libs-base && \
    LDFLAGS="-fuse-ld=lld -L$PREFIX/lib -Wl,-rpath,$PREFIX/lib" CPPFLAGS="-I$PREFIX/include" \
        ./configure --prefix="$PREFIX" --disable-importing-config-file \
        --with-dispatch-include="$PREFIX/include" --with-dispatch-library="$PREFIX/lib" && \
    make -j"$JOBS" messages=no && make install messages=no)

echo "toolchain installed in $PREFIX"

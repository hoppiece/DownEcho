#!/bin/bash
# Input is the verified SpeexDSP source archive from Dependencies.lock.
# Compile only the floating-point echo canceller and preprocessor, using
# the bundled smallft implementation. No Homebrew or runtime dylib.
set -euo pipefail
mkdir -p "$2"
tar -xzf "$1" -C "$2" --strip-components 1
cd "$2"
sed -e 's/@INCLUDE_STDINT@/#include <stdint.h>/' \
    -e 's/@SIZE16@/int16_t/g;s/@USIZE16@/uint16_t/g' \
    -e 's/@SIZE32@/int32_t/g;s/@USIZE32@/uint32_t/g' \
    include/speex/speexdsp_config_types.h.in > include/speex/speexdsp_config_types.h
cat > include/module.modulemap <<'MAP'
module CSpeexDSP {
    header "speex/speex_echo.h"
    header "speex/speex_preprocess.h"
    export *
}
MAP
xcrun clang -target arm64-apple-macosx15.0 -O3 -fvisibility=hidden \
    -DFLOATING_POINT -DUSE_SMALLFT -DEXPORT= -Iinclude -c \
    libspeexdsp/{mdf,preprocess,filterbank,fftwrap,smallft}.c
xcrun libtool -static -o libspeexdsp.a mdf.o preprocess.o filterbank.o fftwrap.o smallft.o

# Preserve both the project license and the notices in the compiled units.
cp COPYING LICENSE-speexdsp.txt
for unit in mdf preprocess filterbank fftwrap smallft; do
    printf '\n--- libspeexdsp/%s.c ---\n' "$unit" >> LICENSE-speexdsp.txt
    if [[ "$unit" == smallft ]]; then
        sed -n '1,16p' libspeexdsp/smallft.c >> LICENSE-speexdsp.txt
    else
        sed -n '1,/POSSIBILITY OF SUCH DAMAGE\./p' "libspeexdsp/$unit.c" >> LICENSE-speexdsp.txt
        echo '*/' >> LICENSE-speexdsp.txt
    fi
done

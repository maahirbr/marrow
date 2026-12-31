#!/bin/bash
# Builds Marrow into build/. `./build.sh engine|test|app|clap|vst3|all`. Installs nothing.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.blood/toolchains/v0.0.25:$PATH" BLOOD_JOBS="${BLOOD_JOBS:-4}" BLOOD_THREADS="${BLOOD_THREADS:-4}"
mkdir -p build
MIN=15.0 # what Blood 0.0.25 builds for
FLAGS=(-arch arm64 -O2 -g -Wall -Wextra -Werror "-mmacosx-version-min=$MIN" -fobjc-arc -fvisibility=hidden -Ibuild -Ishell/shared -Ishell/test)
SHARED=(shell/shared/marrow_core.m shell/shared/marrow_decoder.m)
LIB=(build/libmarrow_engine.a -framework AudioToolbox -framework Foundation -framework CoreFoundation)

engine() {
    (cd engine && blood build marrow --release --emit staticlib --emit-header ../build/marrow_engine.h --rt-prefix marrow_rt -o ../build/libmarrow_engine.a)
}
# The core's test three ways. The sanitizers watch the C half; the Blood half has its own tests.
core_tests() {
    clang "${FLAGS[@]}" shell/test/core_test.m "${SHARED[@]}" "${LIB[@]}" -o build/core_test &
    for san in thread address; do clang "${FLAGS[@]}" -fsanitize=$san shell/test/core_test.m "${SHARED[@]}" "${LIB[@]}" -o build/core_test_$san & done
    wait
    local ok=0
    for t in core_test core_test_thread core_test_address; do ./build/$t >build/$t.log 2>&1 & done
    for job in $(jobs -p); do wait "$job" || ok=1; done
    tail -n 4 build/core_test.log build/core_test_thread.log build/core_test_address.log
    return $ok
}

case "${1:-all}" in
engine) engine ;;
core-test) engine; core_tests ;;
esac

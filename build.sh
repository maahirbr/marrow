#!/bin/bash
# Builds Marrow into build/: `./build.sh engine|app|clap|vst3|test|all`. Installs nothing.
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
    local ok=0
    for job in $(jobs -p); do wait "$job" || ok=1; done
    [ $ok = 0 ] || return 1 # or the last build's tests would run
    for t in core_test core_test_thread core_test_address; do ./build/$t >build/$t.log 2>&1 & done
    for job in $(jobs -p); do wait "$job" || ok=1; done
    tail -n 4 build/core_test.log build/core_test_thread.log build/core_test_address.log
    return $ok
}

ID="${MARROW_SIGN:-Developer ID Application: Maahir Bharat Ram (TZ2L7GL263)}" # never ad hoc, so macOS keeps its permissions between builds
sign() { codesign --force --options runtime --timestamp --sign "$ID" "$1" && codesign --verify --strict "$1"; }
UI=(shell/shared/marrow_window.m -framework Cocoa -framework WebKit -framework UniformTypeIdentifiers)
page() { (cd ui && xxd -i -n ui_index_html index.html >../build/ui_html.h); }

window_test() {
    page
    clang "${FLAGS[@]}" shell/test/window_test.m "${UI[@]}" "${SHARED[@]}" "${LIB[@]}" -o build/window_test
    build/window_test build/window.png
}
app() {
    page
    local out=build/Marrow.app
    mkdir -p $out/Contents/MacOS $out/Contents/Resources
    clang "${FLAGS[@]}" -g0 shell/standalone/main.m "${UI[@]}" "${SHARED[@]}" "${LIB[@]}" -o $out/Contents/MacOS/Marrow
    cp shell/standalone/Info.plist $out/Contents/
    cp shell/standalone/Marrow.icns $out/Contents/Resources/
    sign $out
}

clap() {
    page
    local out=build/Marrow.clap
    mkdir -p $out/Contents/MacOS
    clang "${FLAGS[@]}" -g0 -Ithird_party/clap/include -bundle -Wl,-exported_symbol,_clap_entry shell/clap/marrow_clap.m "${UI[@]}" "${SHARED[@]}" "${LIB[@]}" -o $out/Contents/MacOS/Marrow
    cp shell/clap/Info.plist $out/Contents/
    sign $out
}

vst3() { # after clap
    cmake -S shell/vst3 -B build/vst3 -G Ninja -DCMAKE_BUILD_TYPE=Release "-DCLAP=$PWD/build/Marrow.clap" >build/vst3.log
    cmake --build build/vst3 >>build/vst3.log
    sign build/Marrow.vst3/Contents/PlugIns/Marrow.clap
    sign build/Marrow.vst3
}
VALIDATOR="$HOME/.cache/clap-vst3/vst3build/bin/Release/validator" # Steinberg's own
plugin_test() {
    clang "${FLAGS[@]}" -Ithird_party/clap/include shell/test/plugin_test.m -framework Cocoa -framework AudioToolbox -o build/plugin_test
    build/plugin_test build/Marrow.clap/Contents/MacOS/Marrow
}
vst3_test() { MARROW_HOME=$(mktemp -d) "$VALIDATOR" build/Marrow.vst3 >build/validator.log 2>&1; local ok=$?; tail -n 3 build/validator.log; return $ok; }

tests() { # side by side, each into its own log
    local ok=0 pids=()
    core_tests & pids+=($!)
    window_test >build/window_test.log 2>&1 & pids+=($!)
    plugin_test & pids+=($!)
    vst3_test & pids+=($!)
    for job in "${pids[@]}"; do wait "$job" || ok=1; done
    tail -n 1 build/window_test.log
    return $ok
}

case "${1:-all}" in
engine) engine ;;
app) engine; app ;;
clap) engine; clap ;;
vst3) engine; clap; vst3 ;;
test) tests ;; # what was built last
all) engine; app; clap; vst3; tests ;;
*) echo "engine, app, clap, vst3, test or all" && exit 2 ;;
esac

#!/bin/sh
# Builds the thread test three ways and runs it. The last run is broken on purpose and must be caught.
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
for san in thread address; do
    clang -std=c17 -O2 -g -Wall -Wextra -Wno-format -fsanitize=$san native/swap_stress.c -o build/swap_$san
    echo "== $san sanitizer"
    ./build/swap_$san
done
echo "== freeing at once, must be caught"
if NAIVE=1 ./build/swap_address >build/naive.log 2>&1; then
    echo "FAIL: not caught"
    exit 1
fi
grep -m1 "ERROR: AddressSanitizer" build/naive.log
echo "PASS"

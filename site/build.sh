#!/bin/bash
# Makes the parts of site/public that come from Marrow itself: the live window, the phrases it shows, the icon and the zip.
# Needs ./build.sh all and ./package.sh first. `site/build.sh phrases` also records new phrases.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "${1:-}" = phrases ]; then
    clang -arch arm64 -O2 -Wall -Wextra -Werror -Wno-unused-function -mmacosx-version-min=15.0 -fobjc-arc -Ibuild -Ishell/shared -Ishell/test site/tools/capture.m shell/shared/*.m build/libmarrow_engine.a \
        -framework Cocoa -framework WebKit -framework UniformTypeIdentifiers -framework AudioToolbox -o build/site_capture
    build/site_capture site/public/phrases.js
fi
python3 - <<'P'
import re
s = open('ui/index.html').read()
css = re.search(r'<style>(.*?)</style>', s, re.S)
code = re.search(r'<script>(.*?)</script>', s, re.S)
open('site/public/window.css', 'w').write(css.group(1))
open('site/public/window.js', 'w').write(code.group(1))
s = s.replace(css.group(0), '<link rel="stylesheet" href="window.css">').replace(code.group(0), '<script src="phrases.js"></script><script src="demo.js"></script><script src="window.js"></script>')
open('site/public/window.html', 'w').write(s)
P
V=$(plutil -extract CFBundleShortVersionString raw shell/clap/Info.plist)
grep -q "Marrow-$V-mac.zip" site/public/index.html || { echo "index.html links another version than $V" && exit 1; }
cp "build/Marrow-$V-mac.zip" site/public/
sips -s format png -Z 180 shell/standalone/Marrow.icns --out site/public/icon.png >/dev/null
ls -l site/public

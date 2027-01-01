#!/bin/bash
# Makes build/Marrow-VERSION-mac.zip from what `./build.sh all` built: `./package.sh [KEYCHAIN_PROFILE]`.
# With a profile (from `xcrun notarytool store-credentials`) Apple checks it first, so it opens without a warning.
set -euo pipefail
cd "$(dirname "$0")"
V=$(plutil -extract CFBundleShortVersionString raw shell/clap/Info.plist)
[ "$V" = "$(plutil -extract CFBundleShortVersionString raw shell/standalone/Info.plist)" ]
for f in ui/index.html:"Marrow $V\." packaging/README.txt:"MARROW $V" CHANGELOG.md:"## $V" shell/vst3/CMakeLists.txt:"BUNDLE_VERSION $V"; do
    grep -q "${f#*:}" "${f%%:*}" || { echo "${f%%:*} has another version than $V" && exit 1; }
done

TOP=$(mktemp -d) OUT="Marrow $V"
mkdir "$TOP/$OUT"
for b in Marrow.app Marrow.clap Marrow.vst3; do
    codesign --verify --strict --deep "build/$b"
    ditto "build/$b" "$TOP/$OUT/$b"
done
cp packaging/README.txt "$TOP/$OUT/"

BLOOD="$HOME/.blood/toolchains/v$(sed -n 's/.*toolchain: "\(.*\)".*/\1/p' engine/package.blood)" SRC="$HOME/.cache/clap-vst3"
part() { printf '\n\n======== %s ========\n\n' "$1"; cat "$2"; }
{
    cat LICENSE
    printf '\n\nMarrow is built with the software below. Each part keeps its own licence.\n'
    part "Blood, its standard library and its audio package" "$BLOOD/LICENSE"
    part "Third parties named by Blood" "$BLOOD/THIRD-PARTY-NOTICES.md"
    part "Unicode data in Blood" "$BLOOD/UNICODE-LICENSE.txt"
    part "CLAP" third_party/clap/LICENSE
    part "clap-wrapper (in the VST3)" "$SRC/clap-wrapper/LICENSE"
    part "VST3 SDK (in the VST3)" "$SRC/vst3sdk/LICENSE.txt"
    part "fmt (in the VST3)" <(sed '/\*\//q' "$SRC/clap-wrapper/libs/fmt/fmt/format.h")
} >"$TOP/$OUT/Licences.txt"

if [ -n "${1:-}" ]; then
    ditto -c -k --keepParent "$TOP/$OUT" "$TOP/check.zip"
    xcrun notarytool submit "$TOP/check.zip" --keychain-profile "$1" --wait | tee "$TOP/apple.log"
    grep -q "status: Accepted" "$TOP/apple.log"
    for b in Marrow.app Marrow.clap Marrow.vst3; do xcrun stapler staple -q "$TOP/$OUT/$b" && xcrun stapler validate -q "$TOP/$OUT/$b"; done
    spctl --assess --type execute "$TOP/$OUT/Marrow.app"
fi
ditto -c -k --keepParent --norsrc "$TOP/$OUT" "build/Marrow-$V-mac.zip"
ls -l "build/Marrow-$V-mac.zip"

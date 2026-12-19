#!/bin/zsh
# Builds MacRunner for iOS and packages an ad-hoc signed .ipa ready for sideloading.
set -e
IOS="$(cd "$(dirname "$0")/.." && pwd)"
TROLLSTORE=false
for arg in "$@"; do
    case "$arg" in
        --trollstore) TROLLSTORE=true ;;
        *) echo "Usage: $0 [--trollstore]" >&2; exit 2 ;;
    esac
done

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$IOS/MacRunner/Info.plist")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$IOS/MacRunner/Info.plist")"
EXT=ipa
[ "$TROLLSTORE" = true ] && EXT=tipa
OUT="${MACRUNNER_IPA_OUT:-$IOS/build/MacRunner-v${VERSION}-build${BUILD}.${EXT}}"
OUT="${OUT:a}"

[ -d "$IOS/deps/StikJIT.xcframework" ] || "$IOS/scripts/fetch_deps.sh"
cd "$IOS"
xcodegen generate >/dev/null
DD="$IOS/build/DerivedData"
mkdir -p "$IOS/build"
xcodebuild -project MacRunner.xcodeproj -scheme MacRunner -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
    -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build > "$DD.buildlog" 2>&1 || {
    grep -E "error:" "$DD.buildlog" | head -n 60 || true
    tail -n 60 "$DD.buildlog"
    echo "==> the build failed; nothing packaged" >&2
    exit 1
}
grep -E "BUILD" "$DD.buildlog" || true

APP="$DD/Build/Products/Release-iphoneos/MacRunner.app"
for f in "$APP/MacRunner" "$APP/henge-jit.js" "$APP/PlugIns/HengeJITHelper.appex/HengeJITHelper" \
         "$APP/Frameworks/StikJIT.framework/StikJIT" "$APP/Frameworks/StikJIT.framework/Info.plist"; do
    if [ -f "$f" ]; then printf "  ok       %s\n" "${f#$APP/}"; else echo "  MISSING  ${f#$APP/}" >&2; exit 1; fi
done

mkdir -p "${OUT:h}"
STAGE="$(mktemp -d "${OUT:h}/.macrunner-stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
xattr -cr "$STAGE" 2>/dev/null || true

ENT="$STAGE/entitlements.plist"
cp "$IOS/${MACRUNNER_ENTITLEMENTS:-MacRunner/MacRunner.entitlements}" "$ENT"
BANNED_KEYS=("com.apple.private.cs.debugger" "dynamic-codesigning" "com.apple.private.skip-library-validation")
if [ "$TROLLSTORE" = true ]; then
    for k in "${BANNED_KEYS[@]}"; do plutil -remove "$k" "$ENT" 2>/dev/null || true; done
fi

SAPP="$STAGE/Payload/MacRunner.app"
plutil -insert HengeBuildCommit -string "$(git -C "$IOS/.." rev-parse --short=12 HEAD 2>/dev/null || echo unknown)" "$SAPP/Info.plist"
plutil -insert HengeBuildDate -string "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SAPP/Info.plist"

sign() { xattr -cr "${@[-1]}" 2>/dev/null || true; codesign --force --sign - --timestamp=none "$@"; }
for fw in "$SAPP"/Frameworks/*.framework; do [ -d "$fw" ] && sign "$fw"; done
for ex in "$SAPP"/PlugIns/*.appex; do [ -d "$ex" ] && sign "$ex"; done
sign --entitlements "$ENT" "$SAPP"

( cd "$STAGE" && zip -qry "$STAGE/package.tmp" Payload )
mv -f "$STAGE/package.tmp" "$OUT"
echo "Packaged: $OUT"

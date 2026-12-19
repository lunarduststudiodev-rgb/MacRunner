#!/bin/sh
# Stages StikJIT.xcframework and libhusk_rppairing.a from a Husk checkout into ios/deps/.
set -e
IOS="$(cd "$(dirname "$0")/.." && pwd)"
HUSK="${HUSK:-$IOS/../../Husk}"
DEPS="$IOS/deps"

mkdir -p "$DEPS/lib"

STIKJIT_SRC="$HUSK/src/app/Frameworks/StikJIT.xcframework"
if [ ! -d "$STIKJIT_SRC" ]; then
  echo "error: StikJIT.xcframework not found at $STIKJIT_SRC (set HUSK=/path/to/Husk)" >&2
  exit 1
fi
rm -rf "$DEPS/StikJIT.xcframework"
ditto "$STIKJIT_SRC" "$DEPS/StikJIT.xcframework"

RPPAIRING_LIB="$HUSK/build/ios-arm64/lib/libhusk_rppairing.a"
if [ ! -f "$RPPAIRING_LIB" ]; then
  echo "error: libhusk_rppairing.a not found at $RPPAIRING_LIB (run Husk/scripts/build_rppairing_ios.sh)" >&2
  exit 1
fi
cp "$RPPAIRING_LIB" "$DEPS/lib/libhusk_rppairing.a"
echo "Staged StikJIT.xcframework and libhusk_rppairing.a into $DEPS"

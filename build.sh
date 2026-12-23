#!/bin/sh
# Builds .build/rehearse with swiftc. Needs Apple's Command Line Tools, not Xcode.
# Usage: ./build.sh                          (this Mac's processor)
#        ARCHS="arm64 x86_64" ./build.sh     (Apple silicon and Intel in one file)
set -e
cd "$(dirname "$0")"
mkdir -p .build
PARTS=""
for ARCH in ${ARCHS:-$(uname -m)}; do
  xcrun swiftc -O -wmo -swift-version 5 -target "$ARCH-apple-macosx13.0" -module-name rehearse \
    Sources/Core/*.swift Sources/CLI/*.swift -o ".build/rehearse-$ARCH"
  PARTS="$PARTS .build/rehearse-$ARCH"
done
xcrun lipo -create $PARTS -output .build/rehearse
codesign --force --sign - .build/rehearse 2>/dev/null
echo "Built .build/rehearse"

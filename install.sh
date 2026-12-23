#!/bin/sh
# Builds Rehearse and puts it in ~/.local/bin. To choose another folder: BIN=/some/folder ./install.sh
set -e
cd "$(dirname "$0")"
BIN="${BIN:-$HOME/.local/bin}"
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Rehearse needs Apple's Command Line Tools. A window opens now: press Install,"
  echo "then run ./install.sh again when it has finished."
  xcode-select --install 2>/dev/null || true
  exit 1
fi
./build.sh
mkdir -p "$BIN"
install -m 755 .build/rehearse "$BIN/rehearse"
echo "Installed $BIN/rehearse"
case ":$PATH:" in
  *":$BIN:"*) echo "Try it in any project: rehearse touch hello.txt" ;;
  *) echo "Your terminal doesn't look in that folder yet. Run this, then open a new window:"
     echo "  echo 'export PATH=\"$BIN:\$PATH\"' >> ~/.zshrc" ;;
esac

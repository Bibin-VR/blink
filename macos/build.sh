#!/bin/bash
# Blink for macOS.
#   ./build.sh           build, test, sign and install everything
#   ./build.sh check     build and run the self-tests; installs nothing
#   ./build.sh display   build and install only the lock screen display; its look can change without a password
#   ./build.sh remove    stop and remove everything, with the saved face and password
#
# After a new build of the app, click Allow in its window and type the login password once: macOS lets only the exact
# build that saved the face and password read them. Without SIGN=<hash of a code signing certificate>, macOS also asks
# for the camera and Accessibility permissions again.
set -euo pipefail
cd "$(dirname "$0")"
app="$HOME/Applications/Blink.app" support="$HOME/Library/Application Support/Blink" agents="$HOME/Library/LaunchAgents"
mkdir -p build

build_display() {
  swiftc -O display/main.swift -o build/blink-display
  build/blink-display --check build/panels.png
}

build_app() {
  swiftc -O app/Face.swift app/Lock.swift app/main.swift -o build/blink
  build/blink --check
}

stop() { launchctl bootout "gui/$UID/$1" 2>/dev/null || true; }

# start LABEL PROGRAM [ARGUMENT]: runs a program now, at every login, and again after a crash
start() {
  mkdir -p "$agents"
  cat > "$agents/$1.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$1</string>
  <key>ProgramArguments</key><array><string>$2</string>${3:+<string>$3</string>}</array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/$1.log</string>
</dict></plist>
PLIST
  plutil -lint -s "$agents/$1.plist"
  for try in 1 2 3 4 5; do launchctl bootstrap "gui/$UID" "$agents/$1.plist" 2>/dev/null && return; sleep 1; done
  echo "macOS did not start $1" >&2
  return 1
}

install_display() {
  stop cc.tovex.blink.display
  mkdir -p "$support"
  install -m 755 build/blink-display "$support/blink-display"
  start cc.tovex.blink.display "$support/blink-display"
}

install_app() {
  stop cc.tovex.blink
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  install -m 755 build/blink "$app/Contents/MacOS/blink"
  install -m 644 app/Info.plist "$app/Contents/Info.plist"
  install -m 644 app/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
  # The hardened runtime stops other programs from loading code into this one and reading the password that way.
  codesign --force --sign "${SIGN:--}" --options runtime --entitlements app/camera.entitlements "$app"
  codesign --verify --strict "$app"
  start cc.tovex.blink "$app/Contents/MacOS/blink" --background
}

build_both() {
  build_display & local display=$!
  build_app
  wait "$display"
}

case "${1:-install}" in
  check) build_both ;;
  display) build_display; install_display ;;
  install)
    build_both; install_display; install_app
    # Until macOS lists the app as running, `open` would start a second copy instead of showing its window.
    for try in {1..50}; do [ -n "$(lsappinfo find bundleid=cc.tovex.blink)" ] && break; sleep 0.2; done
    open "$app" ;;
  remove)
    for label in cc.tovex.blink cc.tovex.blink.display; do stop "$label"; rm -f "$agents/$label.plist"; done
    security delete-generic-password -s cc.tovex.blink >/dev/null 2>&1 || true
    rm -rf "$app" "$support"
    echo "Blink is removed. Its logs are still in ~/Library/Logs." ;;
  *) sed -n '2,6s/^# //p' "$0"; exit 1 ;;
esac

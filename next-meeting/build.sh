#!/bin/zsh
# Builds Next Meeting, installs it in ~/Applications and starts it at login.
# Run again after any change to main.swift.
set -euo pipefail
cd "$(dirname "$0")"

NAME="Next Meeting"
ID="local.next-meeting"
APP="$HOME/Applications/$NAME.app"
AGENT="$HOME/Library/LaunchAgents/$ID.plist"
LOG="$HOME/Library/Logs/next-meeting.log"

mkdir -p build
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 main.swift -o build/NextMeeting

rm -rf "build/$NAME.app"
mkdir -p "build/$NAME.app/Contents/MacOS"
cp build/NextMeeting "build/$NAME.app/Contents/MacOS/NextMeeting"
cat > "build/$NAME.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundleIdentifier</key><string>$ID</string>
  <key>CFBundleExecutable</key><string>NextMeeting</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Next Meeting shows your next meeting and your unanswered invitations in the menu bar.</string>
  <key>NSCalendarsUsageDescription</key><string>Next Meeting shows your next meeting and your unanswered invitations in the menu bar.</string>
</dict></plist>
PLIST
codesign --force --sign - "build/$NAME.app"

launchctl bootout "gui/$(id -u)/$ID" 2>/dev/null || true
pkill -x NextMeeting 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$APP"
cp -R "build/$NAME.app" "$APP"

# Start at login; restart it if it crashes, but not after you choose Quit.
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$ID</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/NextMeeting</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOG</string>
</dict></plist>
PLIST
launchctl bootstrap "gui/$(id -u)" "$AGENT"
echo "Installed $APP and started it. Log: $LOG"

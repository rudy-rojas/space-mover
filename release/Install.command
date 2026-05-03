#!/bin/bash
# SpaceMover installer.
#
# Copies SpaceMover.app to /Applications, registers it as a per-user
# LaunchAgent, and prints the next-step instructions for granting
# Accessibility permission. launchd then spawns the binary directly
# (bypassing Finder / LaunchServices / Gatekeeper UI), which is the
# reliable way to start an ad-hoc-signed background agent on Sequoia.
#
# Usage: double-click this file from Finder. Terminal opens, runs the
# script, and leaves the output visible until you close the window.

set -u

cd "$(dirname "$0")"

SOURCE_APP="$PWD/SpaceMover.app"
DEST_APP="/Applications/SpaceMover.app"
LABEL="com.user.spacemover"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
EXE="$DEST_APP/Contents/MacOS/SpaceMover"

echo "==================================================="
echo "  SpaceMover installer"
echo "==================================================="
echo

if [ ! -d "$SOURCE_APP" ]; then
    echo "Error: SpaceMover.app was not found next to Install.command."
    echo "Place both items in the same folder and try again."
    echo
    read -n 1 -s -r -p "Press any key to close this window."
    exit 1
fi

# ----- Stop any running instance so we can safely replace the bundle.
echo "→ Stopping any existing SpaceMover agent ..."
launchctl unload "$PLIST" 2>/dev/null || true
echo "  done."
echo

# ----- Install the bundle into /Applications.
if [ "$SOURCE_APP" = "$DEST_APP" ]; then
    echo "→ SpaceMover.app is already at $DEST_APP — skipping copy."
else
    echo "→ Installing $DEST_APP ..."
    if [ -d "$DEST_APP" ]; then
        echo "  Removing existing copy ..."
        rm -rf "$DEST_APP" 2>/dev/null || \
        sudo rm -rf "$DEST_APP" || {
            echo "  ERROR: could not remove $DEST_APP."; exit 1; }
    fi
    cp -R "$SOURCE_APP" /Applications/ 2>/dev/null || \
    sudo cp -R "$SOURCE_APP" /Applications/ || {
        echo "  ERROR: could not copy to /Applications."; exit 1; }
    echo "  done."
fi
echo

echo "→ Clearing macOS quarantine flag from $DEST_APP ..."
xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || \
sudo xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true
echo "  done."
echo

# ----- Write the LaunchAgent plist (pointing at the /Applications path).
echo "→ Writing LaunchAgent: $PLIST"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$EXE</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>10</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardOutPath</key>
    <string>/tmp/spacemover.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/spacemover.log</string>
</dict>
</plist>
EOF
echo "  done."
echo

# ----- Bootstrap into launchd.
echo "→ Loading the LaunchAgent into launchd ..."
launchctl load -w "$PLIST"
sleep 2
echo "  done."
echo

# ----- Status + log preview.
echo "→ Status:"
if launchctl list | grep -q "$LABEL"; then
    echo "  $LABEL is registered with launchd."
else
    echo "  WARNING: $LABEL not visible in launchctl list."
fi
echo

echo "→ Initial log:"
if [ -f /tmp/spacemover.log ]; then
    tail -5 /tmp/spacemover.log | sed 's/^/    /'
else
    echo "    (no log file yet — the agent may not have started)"
fi
echo

cat <<HELP
==================================================================
SpaceMover is installed at:
    $DEST_APP

NEXT STEP — grant Accessibility permission:

  1. Open System Settings → Privacy & Security → Accessibility.
  2. If 'SpaceMover' is already listed, just toggle it ON.
     If not, click '+', navigate to:
         /Applications/SpaceMover.app
     and add it. Then toggle ON. (Touch ID or password required.)
  3. Within ~3 seconds the hotkey becomes active:
        Ctrl + Shift + Option + Cmd + ←   move window to previous Space
        Ctrl + Shift + Option + Cmd + →   move window to next Space
  4. SpaceMover starts automatically on every login from now on.

To monitor: tail -f /tmp/spacemover.log

You can close this Terminal window now.
HELP

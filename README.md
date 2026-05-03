# SpaceMover

Faceless macOS background agent that moves the focused window to the
previous or next Space (desktop) using a global keyboard shortcut, no
mouse required.

| Shortcut | Action |
|---|---|
| `Ctrl + Shift + Option + Cmd + ←` | Move active window to previous Space |
| `Ctrl + Shift + Option + Cmd + →` | Move active window to next Space |

When there is no adjacent Space in the chosen direction, the window stays
put (matches the native `Ctrl + ←/→` behavior).

---

## How it works

macOS exposes no public API to move a window between Spaces. SpaceMover
reproduces the gesture a user would do by hand:

1. Capture the global hotkey via `CGEventTap` and consume the keystroke.
2. Locate the focused window through the Accessibility API (`NSWorkspace`
   frontmost app → `AXFocusedWindow`).
3. Synthesize a mouse-down on the title bar, a 1px drag to engage the
   drag gesture, then post the system shortcut `Ctrl + ←/→` (Mission
   Control's "Move left/right a space"). The grabbed window follows.
4. Wait for the Space transition animation, release the mouse, snap the
   window back to its original origin via `AXUIElementSetAttributeValue`
   so failed switches leave no drift.

No third-party dependencies. Pure Swift + AppKit + ApplicationServices +
CoreGraphics.

---

## Requirements

- macOS 11.5 or newer (tested on Sequoia 15.x)
- Xcode 16+ or `swiftc` from the command-line tools
- The Mission Control system shortcut "Move left/right a space"
  (`Ctrl + ←/→`) must remain enabled in System Settings → Keyboard →
  Keyboard Shortcuts → Mission Control. Default is enabled.
- Two or more Spaces (Mission Control → `+`).

---

## Install on another Mac (release flow)

Use this if you just want to run SpaceMover on a Sequoia machine — no
Xcode required.

1. Copy `release/SpaceMover-1.0.zip` to the target Mac and unzip it.
   You should now have a folder containing `SpaceMover.app` and
   `Install.command`.
2. (Optional but recommended) Drag `SpaceMover.app` into `/Applications`.
   Keep `Install.command` next to it in the same folder for the next
   step.
3. Double-click **`Install.command`**. Terminal opens, the script
   strips the macOS quarantine flag (needed because the app is
   ad-hoc-signed without a Developer ID), launches SpaceMover, and
   prints the next-step instructions.
4. macOS shows the Accessibility prompt. Click **Open System
   Settings**. The Accessibility panel appears. If `SpaceMover` is
   already in the list, toggle it ON. If not, click `+`, navigate to
   `SpaceMover.app`, click **Open**, then toggle ON.
5. Within ~3 seconds the hotkey becomes active. SpaceMover registers
   itself as a LaunchAgent automatically and starts on every login
   from now on.

Verify:

```bash
tail -f /tmp/spacemover.log
launchctl list | grep spacemover
```

You should see `Hotkey listener active.` in the log.

If you prefer the manual route over `Install.command`:

```bash
xattr -dr com.apple.quarantine /Applications/SpaceMover.app
open /Applications/SpaceMover.app
```

Or right-click `SpaceMover.app` → **Open** → confirm.

To uninstall later, see [Uninstall](#uninstall) below.

---

## Build

### With Xcode

```bash
cd /path/to/SpaceMover
xcodebuild -project SpaceMover.xcodeproj \
           -scheme SpaceMover \
           -configuration Release \
           SYMROOT=$(pwd)/build
```

Output: `build/Release/SpaceMover`.

### With swiftc (no Xcode)

```bash
swiftc -O -o SpaceMover SpaceMover/main.swift \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics
```

---

## Install

SpaceMover is installed as an `.app` bundle (not a bare CLI binary).
Reason: TCC (the macOS permission database) tracks app bundles by
`CFBundleIdentifier`, while it tracks loose binaries by `cdhash` — every
rebuild changes the cdhash and revokes the Accessibility grant. The
bundle path tolerates rebuilds far more gracefully.

Run from the project root after a successful build:

```bash
APP=/Applications/SpaceMover.app

# 1. Build the .app bundle
sudo rm -rf "$APP"
sudo mkdir -p "$APP/Contents/MacOS"
sudo cp build/Release/SpaceMover "$APP/Contents/MacOS/SpaceMover"
sudo chmod 755 "$APP/Contents/MacOS/SpaceMover"

sudo tee "$APP/Contents/Info.plist" > /dev/null <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.user.spacemover</string>
    <key>CFBundleName</key>
    <string>SpaceMover</string>
    <key>CFBundleDisplayName</key>
    <string>SpaceMover</string>
    <key>CFBundleExecutable</key>
    <string>SpaceMover</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>11.5</string>
</dict>
</plist>
PLIST

# 2. Codesign the bundle (ad-hoc is fine for personal use)
sudo codesign --force --sign - --deep "$APP"

# 3. Install the LaunchAgent plist
cp com.user.spacemover.plist ~/Library/LaunchAgents/
launchctl load -w ~/Library/LaunchAgents/com.user.spacemover.plist
```

Verify:

```bash
launchctl list | grep spacemover
tail -f /tmp/spacemover.log
```

The agent will log `Accessibility permission missing` until you grant
the permission in the next step.

---

## Grant Accessibility permission

The first launch logs the binary path and waits for the toggle. Add the
bundle manually (the auto-prompt is unreliable for launchd-managed
agents):

```bash
open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
```

In the panel:

1. Click `+`.
2. Press `Cmd + Shift + G`, type `/Applications`, Enter.
3. Select `SpaceMover.app`, click **Open**.
4. Toggle the switch ON. Touch ID or password will be required.

Within a few seconds the agent logs `Accessibility granted — exiting so
launchd respawns a clean process.` and immediately a fresh process logs
`Hotkey listener active.`. The hotkey is now live.

---

## Test

```bash
tail -F /tmp/spacemover.log
```

Then, with a real window focused (TextEdit, Finder, Terminal — not a
system panel), press `Ctrl + Shift + Option + Cmd + →`. The log should
emit:

```
Moving focused window → — grab at (x, y)
```

The window travels to the next Space, keeping its position. If you press
the shortcut on the rightmost Space, nothing happens (matches native
behavior).

---

## Updating after a rebuild

The bundle ID is stable, but ad-hoc signatures still embed a fresh
`cdhash` after every rebuild, which TCC may treat as a different binary.
Workflow that survives:

```bash
# rebuild
xcodebuild -project SpaceMover.xcodeproj -scheme SpaceMover \
           -configuration Release SYMROOT=$(pwd)/build

# replace the binary inside the bundle
sudo cp -f build/Release/SpaceMover \
        /Applications/SpaceMover.app/Contents/MacOS/SpaceMover
sudo codesign --force --sign - --deep /Applications/SpaceMover.app

# kick TCC and the agent
sudo killall tccd
launchctl kickstart -k gui/$(id -u)/com.user.spacemover
```

If after this the log still says `Still waiting for Accessibility
permission`, the cdhash diverged enough that TCC needs a fresh approval:

1. Open the Accessibility panel.
2. Remove the existing `SpaceMover` entry (`−`).
3. Re-add `/Applications/SpaceMover.app` (`+`).
4. Toggle ON.

---

## Uninstall

```bash
launchctl unload -w ~/Library/LaunchAgents/com.user.spacemover.plist
rm ~/Library/LaunchAgents/com.user.spacemover.plist
sudo rm -rf /Applications/SpaceMover.app
rm -f /tmp/spacemover.log
```

Then in System Settings → Privacy & Security → Accessibility, select the
`SpaceMover` entry and click `−` to revoke the permission.

---

## Troubleshooting

### Log says `Still waiting for Accessibility permission` even though the toggle is ON

TCC stores the bundle's `cdhash` at grant time. After a rebuild that
hash changes and TCC silently rejects the running binary while still
showing the toggle as ON. Fix:

```bash
sudo killall tccd
launchctl kickstart -k gui/$(id -u)/com.user.spacemover
```

If still stuck, remove and re-add the bundle in System Settings.

### `AXIsProcessTrusted()` cached the initial false

The agent calls `exit(0)` on transition to trusted; launchd's
`KeepAlive` then respawns a fresh process that gets the up-to-date
state. If for some reason the process is stuck in the polling loop
forever, force a respawn:

```bash
launchctl kickstart -k gui/$(id -u)/com.user.spacemover
```

### Hotkey fires (`Moving focused window → …` in log) but the window does not switch Spaces

- Verify Mission Control's `Ctrl + ←/→` shortcut is enabled.
- Make sure you have at least 2 Spaces.
- Try a non-fullscreen window (fullscreen windows are their own Space).
- Try a standard app like TextEdit or Finder; some apps with custom
  title bars do not honor synthesized drags.

### Log shows `AXFocusedWindow on <App> failed: AXError <code>`

The frontmost app does not expose its focused window over AX. Common
codes:

| Code | Meaning |
|---|---|
| -25204 | `kAXErrorNoValue` — no window currently focused |
| -25212 | `kAXErrorAttributeUnsupported` — app doesn't expose AX windows |
| -25201 | `kAXErrorCannotComplete` — transient; retry |

Switch to another app and retry.

---

## Files

- [SpaceMover/main.swift](SpaceMover/main.swift) — full agent
  implementation.
- [com.user.spacemover.plist](com.user.spacemover.plist) — reference
  LaunchAgent descriptor (the .app self-installs an equivalent file
  at `~/Library/LaunchAgents/com.user.spacemover.plist` on first run).
- [SpaceMover.xcodeproj](SpaceMover.xcodeproj/) — Xcode project
  (Command Line Tool target, deployment macOS 11.5).
- [release/SpaceMover.app](release/SpaceMover.app) — ready-to-run
  ad-hoc-signed universal bundle (arm64 + x86_64).
- [release/Install.command](release/Install.command) — one-click
  installer script: strips Gatekeeper quarantine and launches the app.
- [release/SpaceMover-1.0.zip](release/SpaceMover-1.0.zip) — bundle +
  installer compressed for distribution.

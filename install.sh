#!/bin/sh
# Builds Notch Pet and installs it for the current user:
#
#   the app            /Applications/Notch Pet.app, started now and at login
#   the relay scripts  ~/.claude/notch-pet/
#   the usage feed     ~/.claude/skills/notch-pet-feed/
#
# It does not touch your Claude settings. Answering questions and approving
# permissions from the notch are switched on separately: see the end.
#
# For trying the installer without touching the real places:
#   APPS_DIR=/some/folder  where the app goes instead of /Applications
#   NO_START=1             do not register or start the app
set -e
cd "$(dirname "$0")"

APP="Notch Pet.app"
APPS_DIR="${APPS_DIR:-/Applications}"
LABEL="local.notch-pet"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT="$HOME/.claude/notch-pet"
FEED="$HOME/.claude/skills/notch-pet-feed"

if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "arm64" ]; then
  echo "Notch Pet needs a Mac with Apple Silicon." >&2
  exit 1
fi
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple's developer tools are missing. Install them with:" >&2
  echo "  xcode-select --install" >&2
  echo "then run this script again." >&2
  exit 1
fi
if [ ! -d "$HOME/.claude" ]; then
  echo "No ~/.claude folder: install and run Claude Code once first." >&2
  exit 1
fi

echo "Building..."
sh app/build.sh >/dev/null

# Stop a copy that is already running before replacing it.
if [ -z "$NO_START" ]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  pkill -f "$APP/Contents/MacOS/NotchPet" 2>/dev/null || true
fi

echo "Installing the app..."
mkdir -p "$APPS_DIR"
rm -rf "$APPS_DIR/$APP"
ditto "app/$APP" "$APPS_DIR/$APP"

echo "Installing the relay scripts and the usage feed..."
mkdir -p "$SUPPORT" && chmod 700 "$SUPPORT"
cp relay/approve-hook.py relay/ask-hook.py relay/switch.py "$SUPPORT/"
mkdir -p "$FEED"
ditto feed "$FEED"

mkdir -p "$(dirname "$AGENT")"
cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$APPS_DIR/$APP/Contents/MacOS/NotchPet</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><false/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST

if [ -z "$NO_START" ]; then
  launchctl bootstrap "gui/$(id -u)" "$AGENT"
  echo "Notch Pet is running, and will start when you log in."
else
  echo "Installed, not started (NO_START)."
fi

cat <<NEXT

Two features are off until you switch them on. Each adds one entry to
~/.claude/settings.json, keeps a copy of the file as it was, and applies to
Claude sessions started afterwards:

  python3 ~/.claude/notch-pet/switch.py questions on   # answer Claude's questions from the notch
  python3 ~/.claude/notch-pet/switch.py approvals on   # Allow / Deny permission requests from the notch

To remove everything: sh uninstall.sh
NEXT

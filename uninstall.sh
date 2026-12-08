#!/bin/sh
# Removes Notch Pet: its two settings entries, the app, the login start, the
# relay scripts and the usage feed. The copies of your Claude settings that
# switch.py kept (settings.before-*.json) are left in ~/.claude/notch-pet.
#
# APPS_DIR and NO_START mean what they mean in install.sh.
cd "$(dirname "$0")"

APP="Notch Pet.app"
APPS_DIR="${APPS_DIR:-/Applications}"
LABEL="local.notch-pet"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT="$HOME/.claude/notch-pet"
FEED="$HOME/.claude/skills/notch-pet-feed"

# The settings entries first, while the script that removes them is still here.
if [ -f "$SUPPORT/switch.py" ] && [ -f "$HOME/.claude/settings.json" ]; then
  python3 "$SUPPORT/switch.py" questions off
  python3 "$SUPPORT/switch.py" approvals off
fi

if [ -z "$NO_START" ]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
  pkill -f "$APP/Contents/MacOS/NotchPet" 2>/dev/null
  defaults delete "$LABEL" 2>/dev/null
fi

rm -f "$AGENT"
rm -rf "$APPS_DIR/$APP" "$FEED"
rm -f "$SUPPORT/approve-hook.py" "$SUPPORT/ask-hook.py" "$SUPPORT/switch.py" \
  "$SUPPORT/approve.sock" "$SUPPORT/usage.json" "$SUPPORT/hook.log"
rmdir "$SUPPORT" 2>/dev/null

echo "Notch Pet is removed."
if [ -d "$SUPPORT" ]; then
  echo "Kept: the copies of your Claude settings in $SUPPORT"
fi

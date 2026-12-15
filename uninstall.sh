#!/bin/sh
# Removes Notch Pet: its two Claude settings entries, its two ChatGPT (Codex)
# hook entries, the app, the login start, the relay scripts, the usage feed,
# and the notch and leftoff commands with the page leftoff wrote. The copies
# of your settings that the switch scripts kept (settings.before-*.json and
# codex-hooks.before-*.json) are left in ~/.claude/notch-pet.
#
# If you added the notch-auto.zsh line to ~/.zshrc, take it out yourself: this
# script does not edit your shell's startup files.
#
# APPS_DIR, NO_START and BIN_DIR mean what they mean in install.sh.
cd "$(dirname "$0")"

APP="Notch Pet.app"
APPS_DIR="${APPS_DIR:-/Applications}"
LABEL="local.notch-pet"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT="$HOME/.claude/notch-pet"
FEED="$HOME/.claude/skills/notch-pet-feed"
LEFTOFF="$HOME/.claude/leftoff"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"

# The settings entries first, while the script that removes them is still here.
if [ -f "$SUPPORT/switch.py" ] && [ -f "$HOME/.claude/settings.json" ]; then
  python3 "$SUPPORT/switch.py" questions off
  python3 "$SUPPORT/switch.py" approvals off
fi
if [ -f "$SUPPORT/chatgpt.py" ]; then
  python3 "$SUPPORT/chatgpt.py" off
fi

if [ -z "$NO_START" ]; then
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
  pkill -f "$APP/Contents/MacOS/NotchPet" 2>/dev/null
  defaults delete "$LABEL" 2>/dev/null
fi

rm -f "$AGENT"
rm -rf "$APPS_DIR/$APP" "$FEED"
rm -f "$SUPPORT/approve-hook.py" "$SUPPORT/ask-hook.py" "$SUPPORT/switch.py" \
  "$SUPPORT/chatgpt-approve-hook.py" "$SUPPORT/chatgpt-ask-hook.py" "$SUPPORT/chatgpt.py" \
  "$SUPPORT/approve.sock" "$SUPPORT/chatgpt.sock" "$SUPPORT/usage.json" "$SUPPORT/hook.log"

# The two commands: only links that point at our own copies are removed.
unlink_command() {
  if [ -L "$BIN_DIR/$2" ] && [ "$(readlink "$BIN_DIR/$2")" = "$1" ]; then
    rm -f "$BIN_DIR/$2"
  fi
}
unlink_command "$SUPPORT/notch" notch
unlink_command "$LEFTOFF/leftoff" leftoff
rm -f "$SUPPORT/notch" "$SUPPORT/notch-auto.zsh"
rm -f "$SUPPORT/jobs"/*.json "$SUPPORT/jobs"/*.tmp 2>/dev/null
rmdir "$SUPPORT/jobs" 2>/dev/null
rm -f "$LEFTOFF/leftoff" "$LEFTOFF/index.html"
rmdir "$LEFTOFF" 2>/dev/null
rmdir "$SUPPORT" 2>/dev/null

echo "Notch Pet is removed."
if grep -q "notch-auto.zsh" "$HOME/.zshrc" 2>/dev/null; then
  echo "Your ~/.zshrc still has the notch-auto.zsh line: take it out yourself."
fi
if [ -d "$SUPPORT" ]; then
  echo "Kept: the copies of your settings in $SUPPORT"
fi

#!/bin/sh
# Builds Notch Pet and installs it for the current user:
#
#   the app            /Applications/Notch Pet.app, started now and at login
#   the relay scripts  ~/.claude/notch-pet/
#   the usage feed     ~/.claude/skills/notch-pet-feed/
#   two commands       notch and leftoff, linked into ~/.local/bin
#
# It does not touch your Claude settings, your ChatGPT (Codex) settings or your
# shell's startup files. Answering questions and approving permissions from
# the notch are switched on separately: see the end.
#
# For trying the installer without touching the real places:
#   APPS_DIR=/some/folder  where the app goes instead of /Applications
#   NO_START=1             do not register or start the app
#   BIN_DIR=/some/folder   where the two commands are linked instead of ~/.local/bin
set -e
cd "$(dirname "$0")"

APP="Notch Pet.app"
APPS_DIR="${APPS_DIR:-/Applications}"
LABEL="local.notch-pet"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
SUPPORT="$HOME/.claude/notch-pet"
FEED="$HOME/.claude/skills/notch-pet-feed"
LEFTOFF="$HOME/.claude/leftoff"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"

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
cp relay/approve-hook.py relay/ask-hook.py relay/switch.py \
  relay/chatgpt-approve-hook.py relay/chatgpt-ask-hook.py relay/chatgpt.py "$SUPPORT/"
mkdir -p "$FEED"
ditto feed "$FEED"

echo "Installing the notch and leftoff commands..."
cp tools/notch tools/notch-auto.zsh "$SUPPORT/"
chmod 755 "$SUPPORT/notch"
mkdir -p "$LEFTOFF" && chmod 700 "$LEFTOFF"
cp tools/leftoff "$LEFTOFF/leftoff"
chmod 755 "$LEFTOFF/leftoff"

# Link each command into BIN_DIR, unless something else already has the name.
mkdir -p "$BIN_DIR"
link_command() {
  if [ -e "$BIN_DIR/$2" ] && [ ! -L "$BIN_DIR/$2" ]; then
    echo "  $BIN_DIR/$2 is already there and is not a link: left alone. Run $1 instead."
  else
    ln -sf "$1" "$BIN_DIR/$2"
  fi
}
link_command "$SUPPORT/notch" notch
link_command "$LEFTOFF/leftoff" leftoff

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

If you use the ChatGPT desktop app (Codex), its chats and weekly usage show
on the card with nothing to set up. To answer its questions and Allow / Deny
its permission requests from the notch as well:

  python3 ~/.claude/notch-pet/chatgpt.py on            # adds two entries to ~/.codex/hooks.json

then open ChatGPT, go to Settings > Hooks, and trust the two new hooks.

Two commands are ready in a terminal:

  notch npm run build   # run any command; a banner drops from the notch when it ends
  leftoff               # one page of where each of your Claude Code projects stands

To have every command that runs for 30 seconds or more reported without typing
notch first, add this line to ~/.zshrc yourself and open a new terminal:

  source ~/.claude/notch-pet/notch-auto.zsh

To remove everything: sh uninstall.sh
NEXT

case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) echo
     echo "Note: $BIN_DIR is not on your PATH, so the two commands will not be found by name."
     echo "Add it with:  echo 'export PATH=\"$BIN_DIR:\$PATH\"' >> ~/.zshrc" ;;
esac

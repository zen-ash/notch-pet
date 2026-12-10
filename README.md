# Notch Pet

A pixel cat that sits beside your MacBook's notch and tells you what Claude Code is doing, so you can stop checking the window.

It is an independent hobby project. It is not made by, affiliated with, or endorsed by Anthropic.

## What it does

- **Shows what Claude is doing.** The cat watches while Claude works, shows a clock once a turn passes a minute, and changes when Claude finishes or needs you.
- **Tells you when to come back.** A banner drops from the notch, with a sound, when a turn finishes or Claude is waiting for you.
- **Lists your sessions.** Hover the notch for a card of every running Claude Code session. Click one to jump to it.
- **Tracks your weekly usage.** The card shows a usage bar. A banner warns you at 75% and 90%, and tells you when the limit resets.
- **Forecasts your week.** Under the usage bar, a line says where your current pace ends: "On pace for about 80% by reset", or "On pace to run out Thu 10 PM". If you are heading for the limit early, a banner says so once.
- **Watches your other commands.** Put `notch` in front of a build, a test run or a download, and a banner drops when it ends, with how long it took and whether it failed.
- **Answers Claude's questions** (optional). When Claude asks a multiple-choice question, the choices appear in the notch and a click answers it.
- **Approves permission requests** (optional). When Claude asks to run a command or edit a file, the notch shows the request with Allow and Deny.

It works with Claude Code in the terminal and in the Claude desktop app.

## Requirements

- A MacBook with a notch and Apple Silicon (M1 or later)
- macOS 14 or later
- Claude Code, run at least once
- Apple's developer tools, to build the app: `xcode-select --install`

## Install

```sh
git clone https://github.com/zen-ash/notch-pet.git
cd notch-pet
sh install.sh
```

The script builds the app from source, puts it in `/Applications`, starts it, and sets it to start when you log in. It also copies a few small scripts to `~/.claude/notch-pet/` and `~/.claude/leftoff/`, a usage add-on to `~/.claude/skills/notch-pet-feed/`, and links the `notch` and `leftoff` commands into `~/.local/bin`. It does not change your Claude settings or your shell's startup files.

If `~/.local/bin` is not on your `PATH`, the script says so and shows the line that adds it.

## Optional: answer and approve from the notch

Both are off after installing. Each command adds one entry to `~/.claude/settings.json`, keeps a copy of the file as it was, and applies to Claude sessions you start afterwards.

```sh
python3 ~/.claude/notch-pet/switch.py questions on
python3 ~/.claude/notch-pet/switch.py approvals on
```

Use `off` in place of `on` to remove the entry again.

How they behave:

- While you are looking at Claude, its own prompt handles the request. The notch panel appears when you switch to another app.
- **Allow is only offered when the whole request fits on screen.** A longer request shows Open and Deny only, so you never approve something you cannot read.
- Questions are answered by clicking. To type an answer of your own, click Open and type it in the session.
- If anything goes wrong (the app is not running, no answer within 110 seconds, any error), Claude shows its own prompt exactly as it would without Notch Pet.
- There is no "always allow". Every request needs its own click.

Before you turn approvals on, read `relay/approve-hook.py`. It is short, and it is the code that will pass your Allow clicks to Claude.

## The `notch` command

```sh
notch npm run build         # run the command; a banner drops when it ends
notch -m "Render is ready"  # show a banner now
```

The command runs exactly as it would without `notch`: it gets your keyboard and screen, and `notch` exits with its exit code. While it runs, it is listed on the pet's card with a clock. When it ends, the banner says Finished or Failed, with the duration and the exit code. Stopping it with Ctrl-C shows nothing, since you already know.

To have every command that runs for 30 seconds or more reported, without typing `notch` first, add this line to `~/.zshrc` yourself and open a new terminal:

```sh
source ~/.claude/notch-pet/notch-auto.zsh
```

It leaves out programs you sit inside (editors, `ssh`, `less`, a bare `python` prompt and so on). Set `NOTCH_AUTO_SECONDS` to change the 30 seconds, and `NOTCH_AUTO_SKIP` to leave out more command names. It is for zsh only.

## The `leftoff` command

```sh
leftoff
```

It builds one page of where each of your Claude Code projects stands and opens it in your browser. For each project it shows what the last session left, the last thing you asked, what Git has not committed, any open items in a `PENDING.md` or `TODO.md`, and the command that resumes the session. `leftoff --days 60` changes how far back counts as recent (30 by default); `leftoff --no-open` builds the page without opening it.

It only reads: Claude Code's own session records in `~/.claude/projects/`, and your project folders. The page is written to `~/.claude/leftoff/index.html`, readable only by you. It contains text from your sessions, so treat it like the sessions themselves.

## How it works

- **Session activity** comes from the status files Claude Code keeps in `~/.claude/sessions/`. The app only reads them.
- **Usage** comes from the add-on in `feed/`, which writes Claude Code's own weekly figure to `~/.claude/notch-pet/usage.json` after each turn.
- **The forecast** is your average pace since the week began, blended with your pace over the last day when the app has a reading from then. It appears once the week is 12 hours old and you have used 3%. It is arithmetic on your own readings, which the app keeps in its preferences.
- **Other commands** are reported by `notch` as small files in `~/.claude/notch-pet/jobs/`. The app reads that folder once a second and removes each file once it has shown it.
- **Questions and approvals** use Claude Code's `PermissionRequest` hook. The hook runs a script in `relay/`, which passes the request to the app over a local socket that only your user can open, and passes your click back. The script checks that the program at the other end is the installed app before sending anything.

Nothing leaves your Mac. The app makes no network connections.

## Uninstall

```sh
sh uninstall.sh
```

This removes the two settings entries, the app, the login start, the scripts, the add-on, the two commands and the page `leftoff` wrote. The copies of your Claude settings that `switch.py` made are left in `~/.claude/notch-pet/`. If you added the `notch-auto.zsh` line to `~/.zshrc`, take it out yourself.

## Limits worth knowing

- **It depends on undocumented parts of Claude Code.** The session status files and session records are not published formats, so a Claude Code update can break the pet or `leftoff` without warning.
- **The forecast is a straight-line guess.** It assumes the rest of your week looks like the part so far. It has been checked against worked examples, not yet against a full real week.
- **`leftoff` is at its best with the Claude desktop app.** There, each session ends with a short recap, and the page shows it. For sessions without one it shows the last thing Claude said instead, which can be less useful.
- **It has only been used on one MacBook.** It has not been tried on a Mac without a notch or with an external display. The install script has been checked only against a scratch folder, never on a second Mac.
- **The usage bar needs a recent Claude Code.** The add-on uses Claude Code's newer plugin hooks. On a version without them the bar shows no reading; everything else still works.
- **Only the all-models weekly limit is shown.** Claude Code does not give add-ons the per-model limits.
- **The app is not signed by a registered developer.** Building it yourself, as the install script does, avoids the macOS warning that a downloaded app would get.

## Layout

| Folder | What is in it |
|---|---|
| `app/` | The app's source (one Swift file), its build script, and the script that draws its icon |
| `relay/` | The two hook scripts and `switch.py`, which turns the optional features on and off |
| `feed/` | The usage add-on and its tests |
| `tools/` | The `notch` and `leftoff` commands, and `notch-auto.zsh` |

## Licence

MIT. See [LICENSE](LICENSE).

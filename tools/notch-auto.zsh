# Tells the notch pet when any command that ran for a while has ended, with
# no need to type `notch` in front of it.
#
# To turn it on, add this line to ~/.zshrc and open a new terminal:
#     source ~/.claude/notch-pet/notch-auto.zsh
#
# NOTCH_AUTO_SECONDS  how long a command must run to be reported (default 30)
# NOTCH_AUTO_SKIP     more command names to leave out, separated by spaces

zmodload zsh/datetime 2>/dev/null
autoload -Uz add-zsh-hook

# Programs you sit inside: their ending is not news.
_notch_always_skip="vim nvim vi nano emacs less more man ssh mosh top htop btop tmux screen claude notch fg watch tail"
# Skipped only when run bare, as a prompt of their own: `python train.py` is reported.
_notch_bare_skip="python python3 node irb psql sqlite3 zsh bash sh"

_notch_auto_preexec() {
  _notch_command=$1
  _notch_started=$EPOCHREALTIME
}

_notch_auto_precmd() {
  local code=$?
  [[ -n $_notch_started ]] || return 0

  local command=$_notch_command
  local -F seconds=$(( EPOCHREALTIME - _notch_started ))
  _notch_started=
  _notch_command=

  (( seconds >= ${NOTCH_AUTO_SECONDS:-30} )) || return 0
  # Stopped by hand with Ctrl-C: you know already.
  (( code == 130 )) && return 0

  local -a words=(${(z)command})
  local first=${words[1]:t}
  [[ " $_notch_always_skip $NOTCH_AUTO_SKIP " == *" $first "* ]] && return 0
  (( ${#words} == 1 )) && [[ " $_notch_bare_skip " == *" $first "* ]] && return 0

  [[ -x ~/.claude/notch-pet/notch ]] || return 0
  ~/.claude/notch-pet/notch --report "$command" "$seconds" "$code" &!
}

add-zsh-hook preexec _notch_auto_preexec
add-zsh-hook precmd _notch_auto_precmd

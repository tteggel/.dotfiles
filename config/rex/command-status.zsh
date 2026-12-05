# Each command typed at this prompt reports itself to Rex with OSC 7501, the
# program status protocol, under the record ID "command". A collapsed tool's
# strip (config/rex/summary.py) names a running command after it and times
# it; after the command, it shows a failure, or a long run that finished.
# Only a command's leading words are reported: up to the first flag or shell
# operator, leaving out assignments, URLs and addresses, which can hold secrets.
[[ -n $REX_BLOCK ]] || return 0
zmodload zsh/datetime

typeset -g _rex_command_body= _rex_command_started=0

_rex_command_report() {
  print -rn -- $'\e]7501;'"$1"$'\e\\'
}

_rex_command_base64() {
  REPLY=$(print -rn -- "$1" | base64 -w0)
}

# Sets REPLY to the command line's leading words, at most three.
_rex_command_words() {
  emulate -L zsh
  local word
  local -a words
  for word in ${(z)1}; do
    word=${(Q)word}
    case $word in
      ('|'|'||'|'&&'|';'|'&'|'|&'|'&|'|'&!'|'('|')'|'{'|'}') (( $#words )) && break; continue ;;
      (-*) (( $#words )) && break; continue ;;
      (*=*|*://*|*@*) continue ;;
    esac
    words+=($word)
    (( $#words == 3 )) && break
  done
  (( $#words )) && words[1]=${words[1]:t}
  REPLY=${(j: :)words}
}

_rex_command_preexec() {
  _rex_command_words "$1"
  local app=${REPLY%% *}
  if [[ -z $REPLY ]]; then
    _rex_command_body=
    return
  fi
  _rex_command_base64 "$REPLY"
  # The app field takes only these characters.
  _rex_command_body="app=${app//[^A-Za-z0-9_.+-]/-}:id=command:title=$REPLY"
  _rex_command_started=$EPOCHSECONDS
  _rex_command_report "state=working:$_rex_command_body"
}

_rex_command_precmd() {
  local code=$?
  [[ -n $_rex_command_body ]] || return 0
  # An interrupt is the person at the prompt stopping it, not a failure.
  if (( code && code != 130 )); then
    _rex_command_base64 "exit $code"
    _rex_command_report "state=error:$_rex_command_body:msg=$REPLY"
  elif (( ! code && EPOCHSECONDS - _rex_command_started >= 10 )); then
    _rex_command_report "state=done:$_rex_command_body"
  else
    _rex_command_report "state=clear:id=command"
  fi
  _rex_command_body=
}

autoload -Uz add-zsh-hook
add-zsh-hook preexec _rex_command_preexec
add-zsh-hook precmd _rex_command_precmd

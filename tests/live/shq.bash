# shellcheck shell=bash
# Quoting for the command lines the live scripts type into a pane's shell or hand to sh -c. Sourced, not run.

# shq <var> <word>...: sets <var> to the words as one line that any POSIX sh reads back as exactly those words. Each
# word goes in single quotes, a ' inside written '\''. A NAME=value word quotes only its value, so a shell still reads
# it as an assignment where one is allowed. Parameter expansion only, no command substitution, so a trailing newline
# stays. <var> must not start with _shq.
shq() {
  local _shq_var=$1 _shq_word _shq_name _shq_out='' _shq_sq="'" _shq_esc="'\\''"
  shift
  for _shq_word in "$@"; do
    _shq_name=''
    if [[ $_shq_word =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
      _shq_name=${_shq_word%%=*}=
      _shq_word=${_shq_word#*=}
    fi
    _shq_out+="${_shq_out:+ }$_shq_name'${_shq_word//$_shq_sq/$_shq_esc}'"
  done
  printf -v "$_shq_var" '%s' "$_shq_out"
}

# shq_same <sh> <text> <word>...: whether <sh> reads <text> back as exactly <word>..., word by word and byte for byte.
shq_same() {
  local sh=$1 text=$2 got want
  shift 2
  got=$("$sh" -c "printf '%s\\0' $text" | od -An -tx1) || return 1
  want=$(printf '%s\0' "$@" | od -An -tx1)
  [ "$got" = "$want" ]
}

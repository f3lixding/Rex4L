# Source at the end of .zshrc, after plugins and keymap selection.
[[ -o interactive && -n ${REX_BLOCK:-} ]] || return 0

case ${REX4L_SHELL_MODE:-} in
  vi)    bindkey -v ;;
  emacs) bindkey -e ;;
esac

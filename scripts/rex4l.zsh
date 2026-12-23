# Source at the end of .zshrc, after plugins and keymap selection.
[[ -o interactive && -n ${REX_BLOCK:-} ]] || return 0

# Zsh's stock vi insert map treats Ctrl+P as a literal control character.
# Bind in ZLE, not the terminal: foreground programs still get the real key.
bindkey -M viins '^P' up-history

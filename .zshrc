# Path to Oh My Zsh
export ZSH="$HOME/.oh-my-zsh"

# Theme
ZSH_THEME="amuse"

# Plugins
plugins=(
  git
  zsh-autosuggestions
  vi-mode
)

source $ZSH/oh-my-zsh.sh

# fzf (Ctrl+R: history search, Ctrl+T: file search, Alt+C: cd)
# Sourced before keybindings so custom bindings take priority
command -v fzf &>/dev/null && source <(fzf --zsh)

# --- Keybindings ---

# Tab: accept autosuggestion if one exists, otherwise do normal completion
_tab_autosuggest_or_complete() {
  if [[ -n "$POSTDISPLAY" ]]; then
    zle autosuggest-accept
  else
    zle expand-or-complete
  fi
}
zle -N _tab_autosuggest_or_complete
bindkey '\t' _tab_autosuggest_or_complete
bindkey '\e[1;3D' backward-word          # Option+Left: back one word
bindkey '\e[1;3C' forward-word           # Option+Right: forward one word
bindkey '\e\x7f'  backward-kill-word     # Option+Backspace: delete previous word
bindkey '\e[3;3~' kill-word              # Option+Delete: delete next word
bindkey '\e[H'    beginning-of-line      # Home
bindkey '\e[F'    end-of-line            # End
bindkey '^U'      kill-whole-line        # Ctrl+U: delete entire line
bindkey '^K'      kill-line              # Ctrl+K: delete to end of line

# vi-mode
VI_MODE_SET_CURSOR=false

# --- Homebrew ---

if [[ "$(uname -s)" == "Darwin" ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null || /usr/local/bin/brew shellenv 2>/dev/null || true)"
  # GNU make (Homebrew puts it outside PATH by default)
  [[ -d /opt/homebrew/opt/make/libexec/gnubin ]] && export PATH="/opt/homebrew/opt/make/libexec/gnubin:$PATH"
else
  eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv 2>/dev/null || true)"
fi

# --- Tool initialization (guarded) ---

# direnv
command -v direnv &>/dev/null && eval "$(direnv hook zsh)"

# nvm
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
[ -s "$NVM_DIR/bash_completion" ] && \. "$NVM_DIR/bash_completion"

# rust
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"

# go
export PATH="$HOME/go/bin:$PATH"

# pipx / local bins
export PATH="$PATH:$HOME/.local/bin"

# bun
export BUN_INSTALL="$HOME/.bun"
[ -s "$BUN_INSTALL/_bun" ] && source "$BUN_INSTALL/_bun"
export PATH="$BUN_INSTALL/bin:$PATH"

# --- Local overrides (machine-specific config goes here) ---

[ -f ~/.env.local ] && source ~/.env.local

export PATH="$HOME/tizen-studio/tools/ide/bin:$HOME/tizen-studio/tools:$PATH"

# opencode
export PATH="$HOME/.opencode/bin:$PATH"

# bun completions
[ -s "/home/christopherklint/.bun/_bun" ] && source "/home/christopherklint/.bun/_bun"

# mise: activate last so project tool versions (mise.toml, .nvmrc, .ruby-version) win over brew installs.
# On macOS mise replaces nvm, rbenv and sdkman; the guarded nvm/bun lines above still serve Linux hosts.
command -v mise &>/dev/null && eval "$(mise activate zsh)"
# mise completions
eval "$(mise completion zsh)"

# kilo
export PATH=/home/christopherklint/.kilo/bin:$PATH
export PATH="$HOME/coding/bin:$PATH"
export PATH="$HOME/coding/bin:$PATH"
alias tailscale=/Applications/Tailscale.app/Contents/MacOS/Tailscale

# Keep PATH entries unique: zshrc sources this file a second time.
typeset -U path PATH

export PATH=/usr/local/bin:/usr/local/sbin:/opt/homebrew/bin:$PATH
export PATH=/opt/homebrew/opt/gnu-sed/libexec/gnubin:$PATH
export PATH=$HOME/.cmdline/bin:$PATH
export PATH=$HOME/.cargo/bin:$PATH
export PATH=$HOME/.local/bin:$PATH

export CLAUDE_CODE_ALWAYS_ENABLE_EFFORT="1"
export CLAUDE_CODE_DISABLE_ADAPTIVE_THINKING="1"
export CLAUDE_CODE_EFFORT_LEVEL="max"

source $HOME/.zshenv.secrets


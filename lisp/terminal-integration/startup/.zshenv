# Restore the user's startup directory before Zsh reads its remaining files.
if (( ${+TECHNE_OLD_ZDOTDIR} )); then
    export ZDOTDIR=$TECHNE_OLD_ZDOTDIR
    unset TECHNE_OLD_ZDOTDIR
else
    unset ZDOTDIR
fi
if [[ -r ${ZDOTDIR-$HOME}/.zshenv ]]; then source "${ZDOTDIR-$HOME}/.zshenv"; fi
autoload -Uz add-zsh-hook
__techne_first_prompt() {
    add-zsh-hook -d precmd __techne_first_prompt
    if (( ! ${+functions[__techne_dispatch]} )); then
        source "$TECHNE_INTEGRATION/zsh"
        __techne_precmd
    fi
}
add-zsh-hook precmd __techne_first_prompt

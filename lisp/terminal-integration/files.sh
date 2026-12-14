# Shared by interactive Bash and Zsh. Leave existing functions intact.
function __techne_dispatch { command sh "$__techne_dir/t.sh" "$@"; }
if ! type t &>/dev/null; then
    function t { __techne_dispatch "$@"; }
fi
if ! typeset -f cd >/dev/null; then
    function cd {
        if [[ ${1-} == -- && ${2-} == /ssh:* ]]; then shift; fi
        if [[ ${1-} == /ssh:* ]]; then
            __techne_dispatch shell "$@"
        else
            builtin cd "$@"
        fi
    }
fi
function __techne_file {
    local arg
    for arg in "$@"; do
        if [[ $arg == /ssh:* ]]; then
            __techne_dispatch run "$@"
            return
        fi
    done
    command "$@"
}
# Only the fixed command name is interpolated, never user arguments.
for __techne_name in ls cat head tail less more stat file du wc grep rg find fd tree eza bat sort uniq cut diff cmp cp mv mkdir rmdir rm touch chmod tee sha256sum b3sum awk sed jq tar gzip xz zstd; do
    if command -v "$__techne_name" >/dev/null && ! typeset -f "$__techne_name" >/dev/null; then
        eval "function $__techne_name { __techne_file $__techne_name \"\$@\"; }"
    fi
done
unset __techne_name

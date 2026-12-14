# Called by the interactive shell's t function. Only fixed per-session
# destinations; never send editor instructions through the terminal.
set -eu
: "${TECHNE_LAST:?start a local M-x shell with XDG_RUNTIME_DIR set}"
# Older sessions have no CLI hint. Resolve relative to the sourced
# integration, never the project the user has since changed into.
case "${1-}" in
    run|shell|at|tty|edit)
        if [ "${TECHNE_SHELL_CLI:-techne}" = techne ]; then
            for cli in "${0%/*}"/../../target/debug/techne "${0%/*}"/../../target/release/techne techne; do
                if command -v "$cli" >/dev/null 2>&1; then
                    TECHNE_SHELL_CLI=$cli
                    break
                fi
            done
        fi
        if ! command -v "${TECHNE_SHELL_CLI:-techne}" >/dev/null 2>&1; then
            echo 't: set TECHNE_SHELL_CLI to the full path of the techne executable' >&2
            exit 127
        fi
        export TECHNE_SHELL_CLI
        if [ "$1" != edit ]; then exec bash "${0%/*}/route.bash" "$@"; fi
        ;;
esac
case "$*" in
    last) exec cat -- "$TECHNE_LAST" ;;
    buffer)
        tmp=$(mktemp "$TECHNE_LAST.in.XXXXXXXX")
        trap 'rm -f -- "$tmp"' EXIT
        head -c 1048577 >"$tmp"
        if [ "$(wc -c <"$tmp")" -gt 1048576 ]; then
            echo 't buffer: input exceeds 1 MiB' >&2
            exit 1
        fi
        mv -fT -- "$tmp" "$TECHNE_LAST.in"
        echo 'C-c C-v to open piped text in Techne' >&2
        ;;
    *)
        if [ "$#" = 2 ] && [ "$1" = edit ]; then
            case "$2" in
                /*) exec "${TECHNE_SHELL_CLI:-techne}" --open "$2" ;;
                *) exec "${TECHNE_SHELL_CLI:-techne}" --open "$PWD/$2" ;;
            esac
        fi
        echo 'usage: t last | t buffer | t edit FILE | t run PROGRAM [ARG ...] | t shell LOCATION | t at|tty LOCATION PROGRAM [ARG ...]' >&2
        exit 2
        ;;
esac

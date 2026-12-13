# Called by the interactive shell's t function. Only fixed per-session
# destinations; never send editor instructions through the terminal.
set -eu
: "${TECHNE_LAST:?start a local M-x shell with XDG_RUNTIME_DIR set}"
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
                /*) exec techne --open "$2" ;;
                *) exec techne --open "$PWD/$2" ;;
            esac
        fi
        echo 'usage: t last | t buffer | t edit FILE' >&2
        exit 2
        ;;
esac

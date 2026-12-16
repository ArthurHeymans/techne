# Keep the requested program in the shell's foreground process group. The
# Scheme planner returns NUL-delimited argv fields, never code to evaluate.
set -eu
# The planner's stdout is a pipe even when the listing is interactive.
if [[ -t 1 && $1 == run && ${2-} == ls ]]; then
    export TECHNE_LISTING_STYLE=${TECHNE_LISTING_STYLE:-color}
else
    unset TECHNE_LISTING_STYLE
fi
exec {plan}< <("${TECHNE_SHELL_CLI:-techne}" run "${BASH_SOURCE[0]%/*}/plan.scm" "$@")
planner=$!
mapfile -d '' -t fields <&"$plan"
exec {plan}<&-
wait "$planner"
case ${fields[0]} in
    ssh) exec "${fields[@]}" ;;
    local) fields=("${fields[@]:1}") ;;
    *) exit 2 ;;
esac

# A program sees one private mount per (login, port, root or home). Never
# remove anything recursively, even on a failed mount or an interrupt.
declare -A mounted=()
dirs=()
cleanup() {
    local dir failure
    for dir in "${dirs[@]}"; do
        # On Ctrl-C, SSHFS can unmount between the probe and fusermount3.
        # Only skip removal if the mount is still there.
        if mountpoint -q -- "$dir" && ! failure=$(fusermount3 -uz -- "$dir" 2>&1) && mountpoint -q -- "$dir"; then
            printf '%s\n' "$failure" >&2
            continue
        fi
        rmdir -- "$dir" || :
    done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
program=${fields[0]}
args=()
set -- "${fields[@]:1}"
while (( $# )); do
    case $1 in
        local) args+=("$2"); shift 2 ;;
        mount)
            key=$2#$3
            if [[ ! ${mounted[$key]+yes} ]]; then
                for tool in fusermount3 mountpoint sshfs; do
                    if ! command -v "$tool" >/dev/null; then
                        echo "Missing $tool for remote files. Try t at LOCATION PROGRAM ... instead." >&2
                        exit 1
                    fi
                done
                dir=$(mktemp -d "${TECHNE_LAST}.mnt.XXXXXXXX")
                dirs+=("$dir")
                port=()
                if [[ $3 ]]; then port=(-p "$3"); fi
                sshfs -o BatchMode=yes,contain_symlinks,nosuid,nodev,noexec "${port[@]}" "$2" "$dir" </dev/null
                mountpoint -q -- "$dir" || exit 1
                mounted[$key]=$dir
            fi
            args+=("${mounted[$key]}/$4")
            shift 4 ;;
        *) exit 2 ;;
    esac
done
command -- "$program" "${args[@]}"

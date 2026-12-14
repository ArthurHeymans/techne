# Local M-x shell only. Run startup files as usual, then install hooks.
TECHNE_INTEGRATION=${0%/*}
export TECHNE_INTEGRATION
case ${1##*/} in
    fish) exec "$1" -i -C 'source "$TECHNE_INTEGRATION/fish"' ;;
    bash)
        # A system bashrc can exec Fish before our rcfile runs (NixOS).
        # Give that Fish a one-shot vendor hook, too.
        export XDG_DATA_DIRS="$TECHNE_INTEGRATION/startup:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
        exec "$1" --rcfile "$TECHNE_INTEGRATION/bashrc" -i ;;
    zsh)
        if [ "${ZDOTDIR+x}" ]; then export TECHNE_OLD_ZDOTDIR=$ZDOTDIR; fi
        export ZDOTDIR="$TECHNE_INTEGRATION/startup"
        exec "$1" -i ;;
esac

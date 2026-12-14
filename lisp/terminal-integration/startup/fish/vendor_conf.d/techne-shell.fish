# Vendor snippets run before config.fish. Wait for the first prompt so
# local functions (notably zoxide's cd) are already defined.
if status is-interactive; and set -q TECHNE_INTEGRATION
    set -gx XDG_DATA_DIRS (string replace -- "$TECHNE_INTEGRATION/startup:" '' "$XDG_DATA_DIRS")
    function __techne_first_prompt --on-event fish_prompt
        functions -e __techne_first_prompt
        if not functions -q __techne_dispatch
            source "$TECHNE_INTEGRATION/fish"
            __techne_precmd
        end
    end
end

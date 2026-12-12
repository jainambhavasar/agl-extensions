#!/bin/bash
# Embedded in the plugin. All user data arrives as separate argv entries.
set -eu
exec 2>&1
action=$1 sid=$2 name=${3:-} cwd=${4:-} command=${5:-} input=${6:-} submit=${7:-true} lines=${8:-200}
fail() { printf '%s\n' "$1"; exit 1; }
for bin in "${TMUX_BIN:-}" /opt/homebrew/bin/tmux /usr/local/bin/tmux tmux; do
    if [[ -n $bin ]] && "$bin" -V >/dev/null 2>&1; then break; fi
    bin=''
done
[[ -n $bin ]] || fail 'Install tmux with brew install tmux or apt install tmux.'
tm() { "$bin" "$@"; }
case $action in
    cleanup|orphans|list)
        while IFS=$'\t' read -r id label owner; do
            [[ $label =~ ^agl-[a-zA-Z0-9_-]+$ ]] || continue
            if [[ $action == list ]]; then printf '%s\n' "$label"; continue; fi
            [[ $owner =~ ^[1-9][0-9]*:.+ ]] || continue
            if [[ $action == cleanup ]]; then
                [[ -n $sid && $owner == "$PPID:$sid" ]] || continue
            else
                kill -0 "${owner%%:*}" 2>/dev/null && continue
            fi
            tm kill-session -t "$id" 2>/dev/null || :
        done < <(tm list-sessions -F $'#{session_id}\t#{session_name}\t#{@agl_owner}' 2>/dev/null)
        exit 0;;
    start|read|send|kill|open) ;;
    *) fail 'Unknown terminal action';;
esac
[[ -n $name ]] || fail 'name is required'
[[ $name =~ ^[a-zA-Z0-9_-]+$ ]] || fail 'Invalid terminal name. Use letters, digits, - and _ only.'
target=agl-${name#agl-}
[[ $target != agl- ]] || fail 'name is required'
capture() {
    local text
    text=$(tm capture-pane -p -t "$id" -S "-$1") || fail "$text"
    if [[ -n ${text//[[:space:]]/} ]]; then printf '%s\n' "$text"; else printf '(%s is empty)\n' "$target"; fi
}
type_keys() {
    if [[ -n $1 ]]; then tm send-keys -t "$id" -l -- "$1"; fi
    if [[ $2 != false ]]; then tm send-keys -t "$id" Enter; fi
}
# Exact lookup and stable IDs avoid tmux's prefix matching and name reuse.
id=''
if tm has-session -t "=$target" 2>/dev/null; then
    id=$(tm display-message -p -t "=$target:" '#{session_id}')
fi
if [[ -z $id ]]; then
    [[ $action == start || $action == open ]] || fail "No session $target"
    [[ -n $sid ]] || fail 'No active agent session'
    if [[ -n $cwd ]]; then cd -- "$cwd"; fi
    id=$(tm new-session -dP -F '#{session_id}' -s "$target" -c "$PWD") || fail "$id"
    tm set-option -t "$id" @agl_owner "$PPID:$sid" || { tm kill-session -t "$id"; exit 1; }
    if [[ $action == start ]]; then
        printf 'started %s\n' "$target"
        if [[ -n ${command//[[:space:]]/} ]]; then type_keys "$command" true; printf '$ %s\n' "$command"; fi
        exit 0
    fi
fi
case $action in
    start) printf 'exists %s\n' "$target"; capture 80;;
    read) capture "$lines";;
    send) type_keys "$input" "$submit"; printf 'sent to %s\n\n' "$target"; capture 40;;
    kill) tm kill-session -t "$id"; printf 'killed %s\n' "$target";;
    open)
        if [[ $OSTYPE != darwin* ]]; then printf 'run in another terminal: tmux attach -t =%s\n' "$target"; exit 0; fi
        umask 077
        dir=${AGENT_HOME:-$HOME/.agent}/term
        mkdir -p "$dir"
        script=$(mktemp "$dir/attach.XXXXXXXX")
        printf '#!/bin/bash\nrm -f -- "$0"\nexec %q attach -t %q\n' "$bin" "=$target" > "$script"
        chmod 700 "$script"
        if open -na Ghostty.app --args -e "$script" 2>/dev/null; then
            printf 'opened Ghostty on %s\n' "$target"
        elif osascript -e 'on run argv' -e 'tell application "Terminal" to do script (quoted form of (item 1 of argv))' -e 'end run' "$script" >/dev/null; then
            printf 'opened Terminal on %s\n' "$target"
        else rm -f -- "$script"; fail "Run tmux attach -t =$target"; fi;;
esac

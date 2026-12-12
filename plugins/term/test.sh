#!/bin/bash
# Run against a private server; never use the user's default tmux socket.
set -euo pipefail
cd "$(dirname "$0")"
d=$(mktemp -d /tmp/agl-term-test.XXXXXXXX)
export TMUX_BIN=$d/tmux
printf '#!/bin/bash\nexec %q -f /dev/null -S %q "$@"\n' "$(command -v tmux)" "$d/socket" > "$TMUX_BIN"
chmod +x "$TMUX_BIN"
trap '"$TMUX_BIN" kill-server 2>/dev/null || :; rm -rf "$d"' EXIT
term() { bash term.sh "$@"; }
term start first web "$d" 'echo ready > started'
term start first web "$d" 'touch duplicate' | grep '^exists agl-web'
term start second we "$d"
term send first web '' '' 'touch sent' false >/dev/null
for ((i=0;i<100;i++)); do [[ ! -f $d/started ]] || break; sleep .05; done
[[ -f $d/started && ! -e $d/sent && ! -e $d/duplicate ]]
term send first web >/dev/null
for ((i=0;i<100;i++)); do [[ ! -f $d/sent ]] || break; sleep .05; done
[[ -f $d/sent ]]
term read first web | grep 'touch sent'
if term kill first w; then exit 1; fi
if term start first 'bad name'; then exit 1; fi
"$TMUX_BIN" new-session -d -s agl-manual
term cleanup first
[[ $(term list second) == $'agl-manual\nagl-we' ]]
term orphans ''
term kill second we
[[ $(term list second) == agl-manual ]]
printf 'term tests passed\n'

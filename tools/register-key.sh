#!/usr/bin/env bash
# Run on samiam by Brandon. Adds ONE scoot-term per-machine public key (made by
# "scoot-term.cmd -Mode Trusted" on a Windows machine) to:
#   - this user's ~/.ssh/authorized_keys on samiam, and
#   - his authorized_keys on dreamlab, through this host's "bigmo" SSH alias.
# Usage: register-key.sh '<ssh-ed25519 AAAA... scoot-term:PC:date>'   or   register-key.sh file.pub
# Only scoot-term ed25519 lines are accepted. Asks before writing. Agent and X11 forwarding are
# refused for the key; port forwarding stays on (the dreamlab jump and the panel tunnels need it).
set -euo pipefail
arg="${1:?usage: register-key.sh '<public key line>' | file.pub}"
if [[ -f "$arg" ]]; then line="$(head -n1 "$arg" | tr -d '\r')"; else line="$arg"; fi
re='^ssh-ed25519 [A-Za-z0-9+/]+=* scoot-term:[A-Za-z0-9._-]+:[0-9]{8}$'
[[ "$line" =~ $re ]] || { echo "Not a scoot-term ed25519 public key line (ssh-ed25519 AAAA... scoot-term:PC:yyyymmdd)." >&2; exit 1; }
key="$(cut -d' ' -f2 <<<"$line")"
entry="no-agent-forwarding,no-X11-forwarding $line"
ssh-keygen -lf <(echo "$line")
read -r -p "Add this key on samiam and on dreamlab? [y/N] " ok
[[ "$ok" == [yY]* ]] || { echo "Nothing changed."; exit 0; }

ak="$HOME/.ssh/authorized_keys"
if grep -qF "$key" "$ak" 2>/dev/null; then echo "samiam:   already there"; else printf '%s\n' "$entry" >> "$ak"; echo "samiam:   added"; fi

# The line was checked against the pattern above, so it is safe inside single quotes.
if ssh -o BatchMode=yes -o ConnectTimeout=10 bigmo \
     "grep -qF '$key' ~/.ssh/authorized_keys && echo 'dreamlab: already there' || { printf '%s\n' '$entry' >> ~/.ssh/authorized_keys && echo 'dreamlab: added'; }"; then
  :
else
  echo "dreamlab: could not log in from here. On dreamlab, add this line to ~/.ssh/authorized_keys:"
  echo "  $entry"
fi

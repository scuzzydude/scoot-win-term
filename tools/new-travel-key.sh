#!/usr/bin/env bash
# Make a new scoot-term travel key on samiam (spec §4, provider "carried").
# It is a dedicated key, never one of Brandon's everyday keys, so it can be revoked on
# its own. It has no passphrase of its own: it only ever leaves samiam inside site.enc,
# under the kit password. Prints the public half; registering it on a host is a separate,
# approved step (nothing here touches authorized_keys).
set -euo pipefail
dir="${HOME}/.config/scoot-term/keys"
stamp="$(date +%Y%m%d)"
file="${dir}/travel_${stamp}_ed25519"
mkdir -p "$dir"; chmod 700 "$dir" "$(dirname "$dir")"
if [[ -e "$file" ]]; then echo "Exists already: $file" >&2; exit 1; fi
ssh-keygen -q -t ed25519 -N "" -C "scoot-term:travel:${stamp}" -f "$file"
chmod 600 "$file"
echo "Made $file"
echo "Public half (safe to share; add to the hosts' authorized_keys once approved):"
cat "${file}.pub"

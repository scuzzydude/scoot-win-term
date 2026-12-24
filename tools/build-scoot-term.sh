#!/usr/bin/env bash
# Build the scoot-term kit on samiam: reads the private site file, writes site.enc and
# ~/RIM/outbox/scoot-term/v<N>/scoot-term_v<N>.zip (outside the repo), prints the SHA-256.
# The password is asked for twice and never echoed.  Options: see --help.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$here/scoot_term_build.py" "$@"

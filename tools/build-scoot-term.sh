#!/usr/bin/env bash
# Build the scoot-term kit on samiam: reads the private site file, writes site.enc and
# scoot-term_v<N>.zip into ~/scoot-term-dist (outside the repo), prints the SHA-256.
# The password is asked for twice and never echoed.  Options: see --help.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$here/scoot_term_build.py" "$@"

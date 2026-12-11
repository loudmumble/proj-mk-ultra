#!/usr/bin/env bash
# load-config.sh - compatibility wrapper (v1 entry point)
# Config now lives in /etc/mkultra/mkultra.conf: mkultra config show
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
if [ "${BASH_SOURCE[0]}" != "$0" ]; then . "${here}/../lib/common.sh"; mk_load_config; return 0; fi
exec bash "${here}/../bin/mkultra" config show

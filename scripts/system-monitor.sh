#!/usr/bin/env bash
# system-monitor.sh - compatibility wrapper (v1 entry point)
# One-shot overview: mkultra status.  Live view: useful-scripts/system-monitor.sh
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec bash "${here}/../bin/mkultra" status

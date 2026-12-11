#!/usr/bin/env bash
# sd-card-setup.sh - compatibility wrapper (v1 entry point)
# Now: pre-install/partition-disk.sh --disk /dev/disk/by-id/... (correct for sdX, nvme, mmcblk)
# The v1 implementation guessed at the multikernel interface; this now
# delegates to the kerf-based backend. See README.md.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
exec bash "${here}/../pre-install/partition-disk.sh" "$@"

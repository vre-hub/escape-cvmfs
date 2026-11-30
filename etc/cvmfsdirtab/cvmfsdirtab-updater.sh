#!/usr/bin/env bash

# Usage:
#   ./cvmfsdirtab-updater.sh
#
# Run it on the CVMFS publisher node, in this directory.
# Set CVMFS_REPO to use another repository.

set -euo pipefail

REPO="${CVMFS_REPO:-sw.escape.eu}"
MOUNTPOINT="/cvmfs/$REPO"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE="$SCRIPT_DIR/cvmfsdirtab"

[[ -f "$SOURCE" ]] || { echo "ERROR: missing $SOURCE" >&2; exit 1; }

# Show the change before the transaction starts.
if [[ -f "$MOUNTPOINT/.cvmfsdirtab" ]]; then
  if diff -u "$MOUNTPOINT/.cvmfsdirtab" "$SOURCE"; then
    echo "The .cvmfsdirtab file is already up to date."
    exit 0
  fi
fi

TRANSACTION=false
cleanup() {
  status=$?
  if [[ "$status" -ne 0 && "$TRANSACTION" == true ]]; then
    cvmfs_server abort -f "$REPO" || true
  fi
  exit "$status"
}
trap cleanup EXIT

echo "Starting CVMFS transaction..."
cvmfs_server transaction "$REPO"
TRANSACTION=true

cp "$SOURCE" "$MOUNTPOINT/.cvmfsdirtab"
chmod a+r "$MOUNTPOINT/.cvmfsdirtab"

echo "Publishing CVMFS..."
cvmfs_server publish "$REPO"
TRANSACTION=false

echo "Nested catalogs:"
cvmfs_server list-catalogs "$REPO"
echo "Done."

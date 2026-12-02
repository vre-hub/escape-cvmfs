#!/usr/bin/env bash

# Reconcile CVMFS with the release pins in git.
#
# Usage:
#   ./sync/cvmfs-sync.sh [--dry-run] [--no-pull] [package ...]
#
# Run it on the CVMFS publisher node, as the repository owner.
# A systemd timer runs it every 15 minutes (see sync/README.md).
#
# The file sync/packages.conf lists the packages. For each package the script
# does two things:
#   1. If <repo_dir>/release.env pins a release that is not on CVMFS, it
#      downloads the matching GitHub Release, verifies the checksum and the
#      build attestation, and publishes it under its own label.
#   2. If <repo_dir>/latest.env names a release, it points the "latest"
#      symlink to that release.
#
# A package with no release.env file is skipped.
# The script is idempotent. A second run with no change does nothing.
#
# Environment:
#   CVMFS_REPO            repository name (default: sw.escape.eu)
#   GH_REPO               GitHub repository of the releases
#                         (default: vre-hub/escape-cvmfs)
#   CVMFS_SYNC_ISSUES     "true" opens a GitHub issue when a package fails
#   CVMFS_SYNC_LOCK       lock file (default: /tmp/cvmfs-sync-<repo>.lock)
#   CVMFS_MOUNTPOINT      for tests only

set -euo pipefail

REPO="${CVMFS_REPO:-sw.escape.eu}"
MOUNTPOINT="${CVMFS_MOUNTPOINT:-/cvmfs/$REPO}"
GH_REPO="${GH_REPO:-vre-hub/escape-cvmfs}"
LOCK="${CVMFS_SYNC_LOCK:-/tmp/cvmfs-sync-${REPO}.lock}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Every release is signed by this one workflow.
SIGNER_WORKFLOW="$GH_REPO/.github/workflows/_release.yaml"

DRY_RUN=false
PULL=true
PACKAGES=()
while (( $# )); do
  case "$1" in
    --dry-run) DRY_RUN=true ;;
    --no-pull) PULL=false ;;
    -*) echo "Usage: $0 [--dry-run] [--no-pull] [package ...]" >&2; exit 2 ;;
    *) PACKAGES+=("$1") ;;
  esac
  shift
done

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*"; }

# One run at a time. A manual run and the timer cannot overlap.
exec 9>"$LOCK"
flock -n 9 || { log "Another sync is running. Exiting."; exit 0; }

declare -A ERR=()
declare -A REPO_DIR=() CVMFS_DIR=() PREFIX=() PINKEY=()
REGISTRY=()

# Read sync/packages.conf. The file is data. Each field must match a strict
# pattern, so that no value can contain a path component or a glob.
load_registry() {
  local file="$ROOT/sync/packages.conf" name rdir cdir prefix key extra
  while read -r name rdir cdir prefix key extra; do
    [[ -z "$name" || "$name" == \#* ]] && continue
    if [[ -z "$key" || -n "$extra" \
          || ! "$name" =~ ^[a-z0-9][a-z0-9-]*$ \
          || ! "$rdir" =~ ^[a-z0-9][a-z0-9/-]*$ \
          || ! "$cdir" =~ ^[a-z0-9][a-z0-9/-]*$ \
          || ! "$prefix" =~ ^[a-z0-9][a-z0-9-]*-$ \
          || ! "$key" =~ ^(VERSION|SOURCE_REF)$ ]]; then
      log "ERROR: bad line in sync/packages.conf for '$name'."
      exit 1
    fi
    REPO_DIR[$name]="$rdir"; CVMFS_DIR[$name]="$cdir"
    PREFIX[$name]="$prefix"; PINKEY[$name]="$key"
    REGISTRY+=("$name")
  done < "$file"
}

# Read one KEY=value line. The file is data. The script never sources it.
read_key() { sed -n "s/^$2=\\(.*\\)\$/\\1/p" "$1" 2>/dev/null | head -1; }

# valid_pin KIND VALUE: a 40-character SHA, or a version string.
valid_pin() {
  case "$1" in
    SOURCE_REF) [[ "$2" =~ ^[0-9a-fA-F]{40}$ ]] ;;
    VERSION) [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ && "$2" != latest ]] ;;
  esac
}

# pin_id KIND VALUE: the short identity of a pin. It names the release tag.
pin_id() {
  if [[ "$1" == SOURCE_REF ]]; then
    local sha="${2,,}"; printf '%s' "${sha:0:12}"
  else
    printf '%s' "$2"
  fi
}

# Print the release directory on CVMFS for a pin, if it exists.
installed() { # package id
  local pkg="$1" id="$2" base match
  base="$MOUNTPOINT/${CVMFS_DIR[$pkg]}"
  if [[ "${PINKEY[$pkg]}" == VERSION ]]; then
    [[ -d "$base/$id" ]] || return 1
    printf '%s' "$base/$id"
  else
    match="$(compgen -G "$base/*-$id" | head -1 || true)"
    [[ -n "$match" ]] || return 1
    printf '%s' "$match"
  fi
}

abort_transaction() { cvmfs_server abort -f "$REPO" >/dev/null 2>&1 || true; }

publish_release() { # package id
  local pkg="$1" id="$2" prefix="${PREFIX[$1]}" tag tmp tarball checksum digest name label target
  tag="$pkg-$id"
  tmp="$(mktemp -d)"

  if ! gh release download "$tag" -R "$GH_REPO" -D "$tmp" \
        -p "${prefix}*.tar.gz" -p "${prefix}*.tar.gz.sha256" >/dev/null 2>&1; then
    log "$pkg: release $tag not found. The build is pending or it failed."
    rm -rf "$tmp"
    return 0
  fi

  local archives=("$tmp"/"$prefix"*.tar.gz)
  if [[ ${#archives[@]} -ne 1 || ! -f "${archives[0]}" ]]; then
    ERR[$pkg]="release $tag does not hold exactly one tarball"
    rm -rf "$tmp"; return 1
  fi
  tarball="${archives[0]}"
  checksum="$tarball.sha256"
  [[ -f "$checksum" ]] || { ERR[$pkg]="release $tag has no .sha256 file"; rm -rf "$tmp"; return 1; }

  read -r digest name < "$checksum" || true
  if [[ ! "$digest" =~ ^[[:xdigit:]]{64}$ || "$name" != "$(basename "$tarball")" ]]; then
    ERR[$pkg]="the checksum file does not name the tarball"
    rm -rf "$tmp"; return 1
  fi
  if ! printf '%s  %s\n' "$digest" "$tarball" | sha256sum --check --strict >/dev/null; then
    ERR[$pkg]="the checksum of $tag does not match"
    rm -rf "$tmp"; return 1
  fi

  # Only a tarball that our release workflow built on main, on a
  # GitHub-hosted runner, passes. A build from a branch with a changed
  # workflow does not.
  if ! gh attestation verify "$tarball" --repo "$GH_REPO" \
        --signer-workflow "$SIGNER_WORKFLOW" \
        --source-ref refs/heads/main --deny-self-hosted-runners >/dev/null 2>&1; then
    ERR[$pkg]="the build attestation of $tag is missing or invalid"
    rm -rf "$tmp"; return 1
  fi

  label="$(basename "$tarball")"; label="${label#"$prefix"}"; label="${label%.tar.gz}"
  if [[ ! "$label" =~ ^[A-Za-z0-9._+-]+$ || "$label" == . || "$label" == .. || "$label" == latest ]]; then
    ERR[$pkg]="the label '$label' is not valid"
    rm -rf "$tmp"; return 1
  fi
  if [[ "${PINKEY[$pkg]}" == VERSION ]]; then
    [[ "$label" == "$id" ]] || { ERR[$pkg]="the label '$label' does not match the pinned version $id"; rm -rf "$tmp"; return 1; }
  else
    [[ "$label" == *-"$id" ]] || { ERR[$pkg]="the label '$label' does not match the pin $id"; rm -rf "$tmp"; return 1; }
  fi

  target="$MOUNTPOINT/${CVMFS_DIR[$pkg]}/$label"
  log "$pkg: publishing $label"
  cvmfs_server transaction "$REPO" || { ERR[$pkg]="cannot start a transaction"; rm -rf "$tmp"; return 1; }
  if ! { mkdir -p "$target" \
         && tar --no-same-owner -xzf "$tarball" -C "$target" \
         && chmod -R a+rX "$target"; }; then
    abort_transaction
    ERR[$pkg]="the extraction of $label failed. The transaction was aborted."
    rm -rf "$tmp"; return 1
  fi
  if ! cvmfs_server publish "$REPO"; then
    abort_transaction
    ERR[$pkg]="the publish of $label failed. The transaction was aborted."
    rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
  log "$pkg: published $label"
}

promote_latest() { # package
  local pkg="$1" file="$ROOT/${REPO_DIR[$1]}/latest.env" value id dir label current
  [[ -f "$file" ]] || return 0
  value="$(read_key "$file" LATEST)"
  [[ -n "$value" ]] || return 0
  if ! valid_pin "${PINKEY[$pkg]}" "$value"; then
    ERR[$pkg]="LATEST in ${REPO_DIR[$pkg]}/latest.env is not a valid ${PINKEY[$pkg]}"
    return 1
  fi
  id="$(pin_id "${PINKEY[$pkg]}" "$value")"
  dir="$(installed "$pkg" "$id")" || {
    ERR[$pkg]="LATEST $id is not on CVMFS. Publish it first."
    return 1
  }
  label="$(basename "$dir")"
  current="$(readlink "$MOUNTPOINT/${CVMFS_DIR[$pkg]}/latest" 2>/dev/null || true)"
  [[ "$(basename "${current:-}")" != "$label" ]] || return 0

  log "$pkg: moving latest to $label"
  if $DRY_RUN; then return 0; fi
  cvmfs_server transaction "$REPO" || { ERR[$pkg]="cannot start a transaction"; return 1; }
  if ! ln -sfnT "$label" "$MOUNTPOINT/${CVMFS_DIR[$pkg]}/latest"; then
    abort_transaction
    ERR[$pkg]="cannot move latest. The transaction was aborted."
    return 1
  fi
  cvmfs_server publish "$REPO" || {
    abort_transaction
    ERR[$pkg]="the publish of latest failed. The transaction was aborted."
    return 1
  }
}

sync_package() { # package
  local pkg="$1" file value id
  file="$ROOT/${REPO_DIR[$pkg]}/release.env"
  if [[ ! -f "$file" ]]; then
    log "$pkg: no release.env. Not managed yet."
    return 0
  fi
  value="$(read_key "$file" "${PINKEY[$pkg]}")"
  if ! valid_pin "${PINKEY[$pkg]}" "$value"; then
    ERR[$pkg]="${REPO_DIR[$pkg]}/release.env has no valid ${PINKEY[$pkg]}"
    return 1
  fi
  id="$(pin_id "${PINKEY[$pkg]}" "$value")"
  if installed "$pkg" "$id" >/dev/null; then
    log "$pkg: $id is on CVMFS."
  elif $DRY_RUN; then
    log "$pkg: would publish $id."
  else
    publish_release "$pkg" "$id" || return 1
  fi
  promote_latest "$pkg"
}

report_failure() { # package
  local pkg="$1" title body
  [[ "${CVMFS_SYNC_ISSUES:-false}" == true ]] || return 0
  title="CVMFS sync failed: $pkg"
  # One open issue for each package. The next failure does not add another.
  if [[ "$(gh issue list -R "$GH_REPO" --state open --search "\"$title\" in:title" \
        --json number --jq length 2>/dev/null || echo 0)" != 0 ]]; then
    return 0
  fi
  body="The sync job on $(hostname -s) failed for \`$pkg\` at $(date -u +%FT%TZ).

${ERR[$pkg]}

Close this issue when the problem is fixed."
  gh issue create -R "$GH_REPO" --title "$title" --body "$body" >/dev/null 2>&1 \
    || log "$pkg: cannot open an issue."
}

load_registry
(( ${#PACKAGES[@]} )) || PACKAGES=("${REGISTRY[@]}")
for pkg in "${PACKAGES[@]}"; do
  [[ -n "${REPO_DIR[$pkg]:-}" ]] || { log "ERROR: '$pkg' is not in sync/packages.conf."; exit 2; }
done

if $PULL; then
  branch="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
  [[ "$branch" == main ]] || { log "ERROR: $ROOT is on '$branch', not main."; exit 1; }
  git -C "$ROOT" pull --ff-only -q
fi

failed=0
for pkg in "${PACKAGES[@]}"; do
  if ! sync_package "$pkg"; then
    log "ERROR: $pkg: ${ERR[$pkg]:-failed}"
    report_failure "$pkg"
    failed=1
  fi
done
exit "$failed"

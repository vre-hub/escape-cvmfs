#!/usr/bin/env bash

# Test cvmfs-sync.sh with stub "gh" and "cvmfs_server" commands.
# It needs bash 4 or newer, flock, git and tar. It changes nothing outside
# a temporary directory.
#
# Usage:
#   ./sync/test-cvmfs-sync.sh

set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

REF_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
REF_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
export STUB_LOG="$WORK/calls.log"
export STUB_FIXTURES="$WORK/fixtures"
export CVMFS_MOUNTPOINT="$WORK/cvmfs"
export CVMFS_SYNC_LOCK="$WORK/lock"
export GH_REPO="vre-hub/escape-cvmfs"

# A copy of the repository, on branch main, with stub commands first in PATH.
ROOT="$WORK/repo"
mkdir -p "$ROOT/sync" "$ROOT/celebi" "$WORK/bin" "$STUB_FIXTURES" "$CVMFS_MOUNTPOINT/celebi"
cp "$SRC/sync/cvmfs-sync.sh" "$ROOT/sync/"
cat > "$ROOT/sync/packages.conf" <<'CONF'
celebi      celebi      celebi      celebi-         SOURCE_REF
reana       reana       reana       reana-client-   VERSION
rucio       rucio       rucio       rucio-clients-  VERSION
rucio-rbac  rucio-rbac  rucio       rucio-clients-  SOURCE_REF
root-mcp    mcp/root-mcp mcp/root-mcp root-mcp-     VERSION
CONF
mkdir -p "$ROOT/reana" "$ROOT/rucio" "$ROOT/rucio-rbac" "$ROOT/mcp/root-mcp"
git -C "$ROOT" init -q -b main

cat > "$WORK/bin/cvmfs_server" <<'EOF'
#!/usr/bin/env bash
echo "cvmfs_server $*" >> "$STUB_LOG"
[[ "${STUB_PUBLISH_FAIL:-}" == 1 && "$1" == publish ]] && exit 1
exit 0
EOF
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$STUB_LOG"
case "$1 $2" in
  "release download")
    tag="$3"; dest=""
    while (( $# )); do [[ "$1" == -D ]] && dest="$2"; shift; done
    [[ -d "$STUB_FIXTURES/$tag" ]] || exit 1
    cp "$STUB_FIXTURES/$tag"/* "$dest"/ ;;
  "attestation verify") [[ "${STUB_ATTEST_FAIL:-}" == 1 ]] && exit 1; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

# Build a release fixture: the tarball name carries the label.
make_release() { # package key label [asset_prefix]; key = 40-character SHA or version
  local key="$2" prefix="${4:-$1-}" dir tarball name
  [[ ${#key} -eq 40 ]] && key="${key:0:12}"
  dir="$STUB_FIXTURES/$1-$key"
  mkdir -p "$dir" "$WORK/payload"
  echo "echo hello" > "$WORK/payload/setup.sh"
  tarball="$dir/$prefix$3.tar.gz"
  tar -czf "$tarball" -C "$WORK/payload" .
  name="$(basename "$tarball")"
  (cd "$dir" && sha256sum "$name" > "$name.sha256")
}

set_pin() { printf 'SOURCE_REF=%s\n' "$1" > "$ROOT/celebi/release.env"; }
set_latest() { printf 'LATEST=%s\n' "$1" > "$ROOT/celebi/latest.env"; }
run() { : > "$STUB_LOG"; "$ROOT/sync/cvmfs-sync.sh" --no-pull "$@" > "$WORK/out.log" 2>&1; }
calls() { grep -c "^cvmfs_server $1" "$STUB_LOG" || true; }

pass=0; fail=0
check() { # description, command...
  local desc="$1"; shift
  if "$@"; then echo "ok   $desc"; pass=$((pass+1)); else echo "FAIL $desc"; fail=$((fail+1)); sed 's/^/     | /' "$WORK/out.log"; fi
}

make_release celebi "$REF_A" "1.0-${REF_A:0:12}"
set_pin "$REF_A"; set_latest ""

run celebi
check "publishes a pinned release that is not on CVMFS" \
  test -f "$CVMFS_MOUNTPOINT/celebi/1.0-${REF_A:0:12}/setup.sh"
check "uses one transaction and one publish" \
  test "$(calls transaction)" = 1 -a "$(calls publish)" = 1
check "does not create latest when latest.env is empty" \
  test ! -e "$CVMFS_MOUNTPOINT/celebi/latest"

run celebi
check "a second run changes nothing" test "$(calls transaction)" = 0

set_latest "$REF_A"
run celebi
check "moves latest to the named release" \
  test "$(readlink "$CVMFS_MOUNTPOINT/celebi/latest")" = "1.0-${REF_A:0:12}"
run celebi
check "latest is idempotent" test "$(calls transaction)" = 0

set_latest "$REF_B"
run celebi; rc=$?
check "refuses a LATEST_REF that is not published" test "$rc" = 1
check "keeps latest where it was" \
  test "$(readlink "$CVMFS_MOUNTPOINT/celebi/latest")" = "1.0-${REF_A:0:12}"
set_latest ""

set_pin "$REF_B"
run celebi; rc=$?
check "a pin with no release yet is not an error" test "$rc" = 0
check "and it publishes nothing" test "$(calls transaction)" = 0

make_release celebi "$REF_B" "1.0-${REF_A:0:12}"
run celebi; rc=$?
check "refuses a label that does not match the pin" test "$rc" = 1
check "and starts no transaction" test "$(calls transaction)" = 0
rm -rf "$STUB_FIXTURES/celebi-${REF_B:0:12}"

make_release celebi "$REF_B" "1.1-${REF_B:0:12}"
STUB_ATTEST_FAIL=1 run celebi; rc=$?
check "refuses a tarball without a valid attestation" test "$rc" = 1
check "and does not extract it" test ! -e "$CVMFS_MOUNTPOINT/celebi/1.1-${REF_B:0:12}"

echo corrupt >> "$STUB_FIXTURES/celebi-${REF_B:0:12}/celebi-1.1-${REF_B:0:12}.tar.gz"
run celebi; rc=$?
check "refuses a tarball that fails the checksum" test "$rc" = 1
make_release celebi "$REF_B" "1.1-${REF_B:0:12}"

STUB_PUBLISH_FAIL=1 run celebi; rc=$?
check "aborts the transaction when the publish fails" \
  test "$rc" = 1 -a "$(calls abort)" -ge 1

printf 'SOURCE_REF=not-a-sha\n' > "$ROOT/celebi/release.env"
run celebi; rc=$?
check "rejects a pin that is not a 40-character SHA" test "$rc" = 1
# shellcheck disable=SC2016  # the command text must stay literal
printf 'SOURCE_REF=%s\n$(touch %s/pwned)\n' "$REF_B" "$WORK" > "$ROOT/celebi/release.env"
run celebi
check "never runs code from the pin file" test ! -e "$WORK/pwned"

set_pin "$REF_B"
rm -rf "$CVMFS_MOUNTPOINT/celebi/1.1-${REF_B:0:12}"
run --dry-run celebi
check "dry run publishes nothing" \
  test ! -e "$CVMFS_MOUNTPOINT/celebi/1.1-${REF_B:0:12}" -a "$(calls transaction)" = 0

run celebi
check "publishes the new pin and keeps the old release" \
  test -f "$CVMFS_MOUNTPOINT/celebi/1.1-${REF_B:0:12}/setup.sh" \
  -a -d "$CVMFS_MOUNTPOINT/celebi/1.0-${REF_A:0:12}"

# ---- version-pinned packages, shared and nested directories -----------------
printf 'SOURCE_REF=%s\n' "$REF_B" > "$ROOT/celebi/release.env"   # keep celebi quiet

make_release reana 0.9.3 0.9.3 reana-client-
printf 'VERSION=0.9.3\n' > "$ROOT/reana/release.env"
run reana
check "publishes a version pin under its version label" \
  test -f "$CVMFS_MOUNTPOINT/reana/0.9.3/setup.sh"
run reana
check "a version pin is idempotent" test "$(calls transaction)" = 0

make_release reana 0.9.4 0.9.3 reana-client-
printf 'VERSION=0.9.4\n' > "$ROOT/reana/release.env"
run reana; rc=$?
check "refuses a tarball whose version differs from the pin" test "$rc" = 1 -a ! -e "$CVMFS_MOUNTPOINT/reana/0.9.4"

printf 'VERSION=../../etc\n' > "$ROOT/reana/release.env"
run reana; rc=$?
check "rejects a version with path components" test "$rc" = 1

printf 'VERSION=0.9.3\n' > "$ROOT/reana/release.env"
printf 'LATEST=0.9.3\n' > "$ROOT/reana/latest.env"
run reana
check "moves latest for a version pin" \
  test "$(readlink "$CVMFS_MOUNTPOINT/reana/latest")" = "0.9.3"

make_release rucio 38.3.0 38.3.0 rucio-clients-
make_release rucio-rbac "$REF_A" "41.1.1-rbac-${REF_A:0:12}" rucio-clients-
printf 'VERSION=38.3.0\n' > "$ROOT/rucio/release.env"
printf 'SOURCE_REF=%s\n' "$REF_A" > "$ROOT/rucio-rbac/release.env"
run rucio rucio-rbac
check "two packages can share one CVMFS directory" \
  test -d "$CVMFS_MOUNTPOINT/rucio/38.3.0" -a -d "$CVMFS_MOUNTPOINT/rucio/41.1.1-rbac-${REF_A:0:12}"
run rucio rucio-rbac
check "and a second run does nothing" test "$(calls transaction)" = 0

make_release root-mcp 0.3.2 0.3.2 root-mcp-
printf 'VERSION=0.3.2\n' > "$ROOT/mcp/root-mcp/release.env"
run root-mcp
check "publishes into a nested CVMFS directory" \
  test -f "$CVMFS_MOUNTPOINT/mcp/root-mcp/0.3.2/setup.sh"

run root-mcp reana rucio rucio-rbac
check "a package with no release.env is skipped, not an error" \
  bash -c "rm -f '$ROOT/mcp/root-mcp/release.env'; '$ROOT/sync/cvmfs-sync.sh' --no-pull root-mcp >/dev/null 2>&1"

run nosuchpackage; rc=$?
check "rejects a package that is not in packages.conf" test "$rc" = 2

printf 'x y z\n' >> "$ROOT/sync/packages.conf"
run celebi; rc=$?
check "rejects a malformed line in packages.conf" test "$rc" = 1

echo
echo "$pass passed, $fail failed"
exit $(( fail > 0 ))

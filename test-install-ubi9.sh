#!/usr/bin/env bash
# test-install-ubi9.sh: test install-bundle.sh in a fresh linux/amd64 UBI 9
# container with NO network (--network none), using the .oci.tar from dist/.
#
# Usage: ./test-install-ubi9.sh [DIST_DIR]
# Env:   CONTAINER_CLI (default docker), BASE_IMAGE, ORAS_VERSION (default 1.3.3)

set -euo pipefail

DIST="$(cd "${1:-$(dirname "$0")/dist}" && pwd -P)"
CONTAINER_CLI="${CONTAINER_CLI:-docker}"
BASE_IMAGE="${BASE_IMAGE:-registry.access.redhat.com/ubi9/ubi:latest}"
ORAS_VERSION="${ORAS_VERSION:-1.3.3}"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

shopt -s nullglob
tars=("$DIST"/mise-bundle-*.oci.tar)
[[ ${#tars[@]} -eq 1 ]] || die "expected exactly one mise-bundle-*.oci.tar in $DIST, found ${#tars[@]}"
LAYOUT_TAR="$(basename "${tars[0]}")"
TAG="${LAYOUT_TAR#mise-bundle-}"; TAG="${TAG%.oci.tar}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/mise-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# oras for linux/amd64: the target needs it to read the OCI layout. Verify it
# against the release checksums before it goes into the container.
log "downloading oras $ORAS_VERSION linux_amd64"
O="oras_${ORAS_VERSION}_linux_amd64.tar.gz"
REL="https://github.com/oras-project/oras/releases/download/v${ORAS_VERSION}"
curl -fsSL --retry 3 -o "$WORK/$O" "$REL/$O"
curl -fsSL --retry 3 -o "$WORK/checksums.txt" "$REL/oras_${ORAS_VERSION}_checksums.txt"
(cd "$WORK" && grep " $O\$" checksums.txt | shasum -a 256 -c -) || die "oras checksum mismatch"
tar -C "$WORK" -xzf "$WORK/$O" oras

cat >"$WORK/test.sh" <<'TEST'
#!/usr/bin/env bash
set -euo pipefail
step() { printf '\n### %s\n' "$*"; }
fail() { printf '\n### FAIL: %s\n' "$*"; exit 1; }

step "network is really off"
if curl -fsS -m 5 https://github.com >/dev/null 2>&1; then fail "network reachable"; fi
echo "no network: ok"

install -m 0755 /in/oras /usr/local/bin/oras
mkdir -p /media/transfer && cp /dist/"$LAYOUT_TAR" /dist/"$LAYOUT_TAR".sha256 /dist/install-bundle.sh /media/transfer/
cd /media/transfer

step "verify carried-over tarball"
sha256sum -c "$LAYOUT_TAR".sha256

step "install-bundle.sh --layout"
useradd -m tester
./install-bundle.sh --layout "$LAYOUT_TAR:$TAG" --project /srv/proj --owner tester:tester
oras pull --oci-layout "$LAYOUT_TAR:$TAG" -o /tmp/pulled >/dev/null 2>&1 && cp /tmp/pulled/bundle.env /tmp/bundle.env

step "tools in a login shell (profile.d sets MISE_* + shims)"
su - tester -c 'bash -lc "cd /srv/proj && mise trust -q && env | grep ^MISE_ | sort &&
  node --version && python3 --version && go version && terraform version | head -1 &&
  jq --version && kubectl version --client 2>/dev/null | head -1 &&
  python3 -c \"import ssl, sqlite3; print(\\\"python ssl+sqlite ok\\\")\""'

step "non-login shell (ssh host cmd, cron): explicit env + mise exec"
su - tester -c 'cd /srv/proj && MISE_DATA_DIR=/opt/mise MISE_CACHE_DIR=/opt/mise-cache MISE_OFFLINE=1 mise exec -- node --version'

if grep -qx 'INCLUDE_CACHE=0' /tmp/bundle.env; then
  step "offline reinstall: skipped, bundle has no download cache (-n)"
  [[ ! -e /opt/mise-cache/downloads-cas ]] || fail "downloads-cas present in a -n bundle"
  echo "no downloads-cas: ok"
else
  step "offline reinstall of one tool from downloads-cas"
  su - tester -c 'bash -lc "cd /srv/proj && rm -rf \$MISE_DATA_DIR/installs/jq && mise install --locked && jq --version"'
fi

step "mise doctor (login shell)"
su - tester -c 'bash -lc "cd /srv/proj && mise doctor >/tmp/doctor.txt 2>&1; tail -5 /tmp/doctor.txt"'

step "re-run without --force must refuse"
if ./install-bundle.sh --layout "$LAYOUT_TAR:$TAG" >/tmp/rerun.log 2>&1; then
  fail "second install without --force succeeded"
fi
grep -q 'exists; rerun with --force' /tmp/rerun.log && echo "refused: ok"

step "re-run with --force"
./install-bundle.sh --layout "$LAYOUT_TAR:$TAG" --project /srv/proj --owner tester:tester --force >/dev/null 2>&1
su - tester -c 'bash -lc "cd /srv/proj && node --version"'

step "--user install as a second, non-root user (no sudo, no network)"
useradd -m tester2
su - tester2 -c "cd /media/transfer && ./install-bundle.sh --user --layout '$LAYOUT_TAR:$TAG' --project ~/proj"

step "--user: tools resolve from the user's own dirs in a login shell"
su - tester2 -c 'bash -lc "cd ~/proj && mise trust -q &&
  echo MISE_DATA_DIR=\$MISE_DATA_DIR && command -v node mise &&
  node --version && jq --version && python3 --version"' | tee /tmp/user.txt
grep -qx "$(getent passwd tester2 | cut -d: -f6)/.local/share/mise/shims/node" /tmp/user.txt \
  || fail "node does not come from tester2's shims"
[[ -z "$(find /home/tester2 ! -user tester2 2>/dev/null)" ]] || fail "root-owned files in tester2's home"
echo "user shims + ownership: ok"

step "--user: re-run without --force must refuse; with --force moves aside"
if su - tester2 -c "cd /media/transfer && ./install-bundle.sh --user --layout '$LAYOUT_TAR:$TAG'" >/tmp/urerun.log 2>&1; then
  fail "second --user install without --force succeeded"
fi
grep -q 'exists; rerun with --force' /tmp/urerun.log && echo "refused: ok"
su - tester2 -c "cd /media/transfer && ./install-bundle.sh --user --force --layout '$LAYOUT_TAR:$TAG' --project ~/proj" >/dev/null 2>&1
su - tester2 -c 'ls -d ~/.local/share/mise.bak.* ~/.local/bin/mise.bak.* >/dev/null && echo "old install moved aside: ok"'
n="$(su - tester2 -c 'grep -c "^# >>> mise air-gap bundle >>>" ~/.bashrc')"
[[ "$n" == 1 ]] || fail "expected 1 mise block in ~/.bashrc, found $n"
echo "single ~/.bashrc block: ok"
su - tester2 -c 'bash -lc "cd ~/proj && node --version"'

step "sizes"
du -sh /opt/mise /opt/mise-cache /opt/mise/installs/* 2>/dev/null

printf '\n### ALL TESTS PASSED\n'
TEST
chmod +x "$WORK/test.sh"

PLATFORM_ARGS=(--platform linux/amd64)
[[ "$(basename "$CONTAINER_CLI")" == container ]] && PLATFORM_ARGS=(--arch amd64)

log "running install test in $BASE_IMAGE (linux/amd64, --network none)"
"$CONTAINER_CLI" run --rm "${PLATFORM_ARGS[@]}" --network none \
  -e LAYOUT_TAR="$LAYOUT_TAR" -e TAG="$TAG" \
  -v "$DIST:/dist:ro" -v "$WORK:/in:ro" \
  "$BASE_IMAGE" /in/test.sh

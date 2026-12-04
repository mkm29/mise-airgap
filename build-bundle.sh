#!/usr/bin/env bash
# build-bundle.sh: build an air-gap mise bundle for linux/amd64 (RHEL 9) on a
# connected macOS (arm64) host, and package it as an OCI artifact with oras.
#
# What it does
#   1. mise lock: pins versions, URLs and checksums (must cover linux-x64)
#   2. downloads the linux-x64 mise binary and verifies it (minisign + sha256)
#   3. runs `mise install --locked` in a linux/amd64 UBI 9 container, using the
#      SAME absolute paths the target will use, then checks it works offline
#   4. stages the bundle tarball + mise.toml + mise.lock + target config +
#      install-bundle.sh + SHA256SUMS
#   5. `oras push` to an OCI image layout, saves a .tar of it to carry across
#      the air gap, and optionally pushes it to a remote OCI registry
#
# Requirements (connected host): bash, curl, tar, shasum, mise, oras, minisign,
# and a container CLI that can run linux/amd64 images (docker, podman, or
# Apple `container`).
#
# Usage
#   ./build-bundle.sh [-p PROJECT_DIR] [-v MISE_VERSION] [-o OUT_DIR]
#                     [-t TAG] [-c TARGET_CONFIG] [-n] [-N]
#                     [-r REGISTRY_REPO [-T EXTRA_TAGS]]
#   ./build-bundle.sh -P BUNDLE.oci.tar [-r REGISTRY_REPO] [-t TAG] [-T EXTRA_TAGS]
#
#   In a terminal the script asks whether to push to an OCI registry, then
#   prompts for anything not given by flag or environment: registry host,
#   repository path (default tools/mise-bundle), username and password
#   (hidden). Without a terminal (CI, pipes) it never prompts.
#
#   -r   push the artifact to REGISTRY_REPO:<tag> (host/path, no tag, e.g.
#        registry.example.com/tools/mise-bundle) and check the registry's
#        manifest digest matches the local one. Skips the host/path prompts.
#   -N   never prompt, even in a terminal (push only with -r / REGISTRY_HOST)
#   -T   extra tags for the pushed artifact, comma-separated (e.g. latest)
#   -P   push-only: push an existing mise-bundle-<tag>.oci.tar (no build).
#        The tag comes from the file name unless -t is given. Needs -r or
#        REGISTRY_HOST, or a terminal to prompt in.
#   -n   leave out the download cache (downloads-cas). Roughly halves the
#        bundle, but the target cannot reinstall a tool without the network
#        (e.g. after a tool dir is deleted or corrupted). The build still
#        proves an offline reinstall works before dropping the cache.
#
# Environment overrides
#   CONTAINER_CLI     docker | podman | container | <any docker-compatible CLI>
#   BASE_IMAGE        default registry.access.redhat.com/ubi9/ubi:latest
#   TARGET_DATA_DIR   default /opt/mise         (MISE_DATA_DIR on the target)
#   TARGET_CACHE_DIR  default /opt/mise-cache   (MISE_CACHE_DIR on the target)
#   TARGET_MISE_BIN   default /usr/local/bin/mise
#   MINISIGN_PUBKEY   mise release key (default: the key in jdx/mise minisign.pub)
#   ALLOW_NO_MINISIGN=1  skip the signature check (sha256 only; NOT recommended)
#
# Registry (each one skips its prompt)
#   REGISTRY_HOST         registry host[:port]; setting it turns pushing on
#   REGISTRY_PATH         repository path (default tools/mise-bundle)
#   REGISTRY_USERNAME     log in with this user (otherwise existing oras/docker
#                         credentials are used); the password comes from
#   REGISTRY_PASSWORD     ... this variable, or
#   REGISTRY_PASSWORD_FILE  ... this file, or a hidden prompt. Credentials go
#                         to a temporary auth file deleted on exit.
#   REGISTRY_PLAIN_HTTP=1 use http:// (e.g. a local test registry)
#   REGISTRY_INSECURE=1   skip TLS certificate verification
#   REGISTRY_CA_FILE      CA bundle for a registry with a private CA

set -euo pipefail

# ===========================================================================
# Configuration (globals; set by parse_args / resolve_paths / preflight)
# ===========================================================================
PROJECT_DIR="."
MISE_VERSION="2026.12.3"
OUT_DIR=""
TAG=""
REGISTRY_REPO=""
EXTRA_TAGS=""
PUSH_ONLY=""        # path of an existing .oci.tar to push (-P)
NO_PROMPT=0         # -N
DEFAULT_REGISTRY_PATH="tools/mise-bundle"
PASSWORD_PROMPTED=0 # 1 when the password came from the hidden prompt (allows retry)
LOGIN_ATTEMPTS=3
TARGET_CONFIG=""
INCLUDE_CACHE=1

BASE_IMAGE="${BASE_IMAGE:-registry.access.redhat.com/ubi9/ubi:latest}"
TARGET_DATA_DIR="${TARGET_DATA_DIR:-/opt/mise}"
TARGET_CACHE_DIR="${TARGET_CACHE_DIR:-/opt/mise-cache}"
TARGET_MISE_BIN="${TARGET_MISE_BIN:-/usr/local/bin/mise}"
# From https://github.com/jdx/mise/blob/main/minisign.pub
MINISIGN_PUBKEY="${MINISIGN_PUBKEY:-RWTC3g8W3z4RZK3V3qv7fa1QY4JEWyBtqIHW+85QlJpZc5yG+uNYNBSZ}"

ARTIFACT_TYPE="application/vnd.mise.airgap-bundle.v1"
MT_BUNDLE="application/vnd.mise.airgap-bundle.layer.v1.tar+gzip"
MT_TOML="application/toml"
MT_SH="application/x-sh"
MT_TEXT="text/plain"

# Derived in resolve_paths / preflight / setup_workdir
SCRIPT_DIR=""
INSTALLER=""
CONTAINER_CLI="${CONTAINER_CLI:-}"
PLATFORM_ARGS=()
WORK=""
LAYOUT=""
LAYOUT_TAR=""
REMOTE_FLAGS=()     # oras flags for the remote registry (login, fetch, tag)
CP_TO_FLAGS=()      # the same, in `oras cp --to-*` form
PUSHED_REF=""       # registry ref@digest after a successful push

# ===========================================================================
# Helpers
# ===========================================================================
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0"; exit "${1:-0}"; }

have() { command -v "$1" >/dev/null 2>&1; }

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

cache_label() { [[ $INCLUDE_CACHE == 1 ]] && echo "$1" || echo "$2"; }

# ===========================================================================
# Setup
# ===========================================================================
parse_args() {
  local opt
  while getopts ":p:v:o:t:r:c:T:P:nNh" opt; do
    case "$opt" in
      p) PROJECT_DIR="$OPTARG" ;;
      v) MISE_VERSION="${OPTARG#v}" ;;
      o) OUT_DIR="$OPTARG" ;;
      t) TAG="$OPTARG" ;;
      r) REGISTRY_REPO="$OPTARG" ;;
      T) EXTRA_TAGS="$OPTARG" ;;
      P) PUSH_ONLY="$OPTARG" ;;
      c) TARGET_CONFIG="$OPTARG" ;;
      n) INCLUDE_CACHE=0 ;;
      N) NO_PROMPT=1 ;;
      h) usage 0 ;;
      :) die "-$OPTARG needs a value" ;;
      *) usage 2 ;;
    esac
  done
}

resolve_paths() {
  PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd -P)"
  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
  OUT_DIR="${OUT_DIR:-$PROJECT_DIR/dist}"
  TARGET_CONFIG="${TARGET_CONFIG:-$PROJECT_DIR/target-config.toml}"
  [[ -n "$PUSH_ONLY" ]] || TAG="${TAG:-${MISE_VERSION}-linux-x64$(cache_label "" -nocache)-$(date -u +%Y%m%d%H%M)}"
  INSTALLER="$SCRIPT_DIR/install-bundle.sh"

  # The project config must be trusted for mise (and any mise shims, such as
  # oras installed through mise) to load it.
  export MISE_TRUSTED_CONFIG_PATHS="$PROJECT_DIR${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"
}

check_requirements() {
  local cmd p
  for cmd in curl tar shasum mise oras; do
    have "$cmd" || die "missing required command: $cmd"
  done
  [[ -f "$PROJECT_DIR/mise.toml" ]] || die "no mise.toml in $PROJECT_DIR"
  [[ -f "$TARGET_CONFIG" ]]         || die "target config not found: $TARGET_CONFIG"
  [[ -f "$INSTALLER" ]]             || die "install-bundle.sh not found next to this script"

  for p in "$TARGET_DATA_DIR" "$TARGET_CACHE_DIR" "$TARGET_MISE_BIN"; do
    [[ "$p" == /* && "$p" != / && "$p" != *..* ]] || die "target path must be absolute and plain: $p"
  done
}

detect_container_cli() {
  local c
  if [[ -z "$CONTAINER_CLI" ]]; then
    # Shell aliases (e.g. docker=kiri) are not visible to scripts; probe real binaries.
    for c in docker podman container; do
      if have "$c"; then CONTAINER_CLI="$c"; break; fi
    done
  fi
  [[ -n "$CONTAINER_CLI" ]] || die "no container CLI found; set CONTAINER_CLI"
  have "$CONTAINER_CLI" || die "CONTAINER_CLI not found: $CONTAINER_CLI"

  if [[ "$(basename "$CONTAINER_CLI")" == "container" ]]; then
    PLATFORM_ARGS=(--arch amd64)          # Apple container CLI
  else
    PLATFORM_ARGS=(--platform linux/amd64)
  fi
}

check_minisign() {
  have minisign && return 0
  [[ "${ALLOW_NO_MINISIGN:-0}" == 1 ]] \
    || die "minisign not found (brew install minisign / mise use -g minisign), or set ALLOW_NO_MINISIGN=1"
  warn "minisign missing: SHASUMS256.txt will NOT be signature-checked"
}

preflight() {
  check_requirements
  detect_container_cli
  check_minisign
}

setup_workdir() {
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/mise-bundle.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
  mkdir -p "$WORK/build/project" "$WORK/stage"

  # The staging dir holds a copy of mise.toml. Tell mise to ignore it, so shims
  # (oras may be one) don't try to load it as an untrusted project config.
  export MISE_IGNORED_CONFIG_PATHS="$WORK${MISE_IGNORED_CONFIG_PATHS:+:$MISE_IGNORED_CONFIG_PATHS}"
}

prepare_output() {
  mkdir -p "$OUT_DIR"
  OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"   # oras runs from the staging dir; keep paths absolute
  # Per-run layout in the temp dir: a shared $OUT_DIR/oci-layout would collect
  # every build's artifact, and the exported .oci.tar would carry all of them.
  LAYOUT="$WORK/oci-layout"
  LAYOUT_TAR="$OUT_DIR/mise-bundle-$TAG.oci.tar"
}

print_summary() {
  log "project:   $PROJECT_DIR"
  log "mise:      v$MISE_VERSION (linux-x64)"
  log "image:     $BASE_IMAGE via $CONTAINER_CLI ${PLATFORM_ARGS[*]}"
  log "paths:     data=$TARGET_DATA_DIR cache=$TARGET_CACHE_DIR bin=$TARGET_MISE_BIN"
  log "tag:       $TAG"
  log "cache:     $(cache_label "included (offline reinstall possible)" "SKIPPED (-n)")"
  log "registry:  ${REGISTRY_REPO:-none}${EXTRA_TAGS:+ (+ tags: $EXTRA_TAGS)}"
}

# ===========================================================================
# 1. Lock
# ===========================================================================
lock_tools() {
  log "locking tool versions (mise lock)"
  (
    cd "$PROJECT_DIR"
    mise lock
    mise lock --check
  )
  [[ -f "$PROJECT_DIR/mise.lock" ]] || die "mise lock produced no mise.lock"
  grep -q 'linux-x64' "$PROJECT_DIR/mise.lock" \
    || die "mise.lock has no linux-x64 entries; add \"linux-x64\" to settings.lockfile_platforms"

  cp "$PROJECT_DIR/mise.toml" "$PROJECT_DIR/mise.lock" "$WORK/build/project/"
}

# ===========================================================================
# 2. mise binary for linux-x64
# ===========================================================================
download_mise() {
  local asset="$1"
  local rel="https://github.com/jdx/mise/releases/download/v${MISE_VERSION}"
  log "downloading $asset"
  (
    cd "$WORK/build"
    curl -fsSL --retry 3 -o "$asset"                 "$rel/$asset"
    curl -fsSL --retry 3 -o SHASUMS256.txt           "$rel/SHASUMS256.txt"
    curl -fsSL --retry 3 -o SHASUMS256.txt.minisig   "$rel/SHASUMS256.txt.minisig"
  )
}

verify_shasums_signature() {
  have minisign || return 0   # check_minisign already allowed this
  log "verifying SHASUMS256.txt signature (minisign)"
  minisign -Vm "$WORK/build/SHASUMS256.txt" -x "$WORK/build/SHASUMS256.txt.minisig" \
    -P "$MINISIGN_PUBKEY" >/dev/null || die "minisign verification failed"
}

verify_mise_sha256() {
  local asset="$1" expected actual
  log "verifying $asset sha256"
  expected="$(awk -v a="$asset" '{f=$2; sub(/^\.\//,"",f); sub(/^\*/,"",f)} f==a {print $1; exit}' \
    "$WORK/build/SHASUMS256.txt")"
  [[ -n "$expected" ]] || die "$asset not listed in SHASUMS256.txt"
  actual="$(shasum -a 256 "$WORK/build/$asset" | awk '{print $1}')"
  [[ "$expected" == "$actual" ]] || die "sha256 mismatch for $asset: expected $expected, got $actual"
}

fetch_mise_binary() {
  local asset="mise-v${MISE_VERSION}-linux-x64"
  download_mise "$asset"
  verify_shasums_signature
  verify_mise_sha256 "$asset"
  mv "$WORK/build/$asset" "$WORK/build/mise-linux-x64"
}

# ===========================================================================
# 3. Install inside a linux/amd64 RHEL 9 container
# ===========================================================================
# The script that runs inside the container. Its inputs come from -e flags
# (TARGET_*, INCLUDE_CACHE) and the /build and /work mounts.
write_container_script() {
  cat >"$WORK/build/inside.sh" <<'INSIDE'
#!/usr/bin/env bash
set -euo pipefail

check_arch() {
  [[ "$(uname -m)" == x86_64 ]] || { echo "expected x86_64, got $(uname -m)" >&2; exit 1; }
}

setup_mise() {
  install -D -m 0755 /build/mise-linux-x64 "$TARGET_MISE_BIN"
  export MISE_DATA_DIR="$TARGET_DATA_DIR"
  export MISE_CACHE_DIR="$TARGET_CACHE_DIR"
  export MISE_DOWNLOAD_CACHE_MAX_SIZE=0      # keep every pinned download in downloads-cas
  export MISE_TRUSTED_CONFIG_PATHS=/work
  export MISE_YES=1
  PATH="$(dirname "$TARGET_MISE_BIN"):$PATH"
  export PATH
}

install_tools() {
  cd /work
  mise --version
  mise install --locked
}

# Keep only what the target needs:
#   - $MISE_DATA_DIR/downloads: archives kept after install; duplicates of the
#     pinned copies in downloads-cas
#   - cache entries other than downloads-cas (version lists etc.) are rebuilt
prune() {
  rm -rf "$MISE_DATA_DIR/downloads"
  find "$MISE_CACHE_DIR" -mindepth 1 -maxdepth 1 ! -name 'downloads-cas' -exec rm -rf {} +
}

# Prove the bundle can reinstall every tool with no network: move the
# installs aside and reinstall offline from downloads-cas alone.
verify_offline_reinstall() {
  echo "--- offline reinstall from downloads-cas" >&2
  mv "$MISE_DATA_DIR/installs" "$MISE_DATA_DIR/installs.online"
  MISE_OFFLINE=1 mise install --locked
  rm -rf "$MISE_DATA_DIR/installs.online"
  MISE_OFFLINE=1 mise reshim
  MISE_OFFLINE=1 mise ls --current | tee /build/tools.txt
}

record_build_env() {
  {
    echo "glibc: $(ldd --version | head -1)"
    # shellcheck disable=SC1091
    echo "os:    $(. /etc/os-release && echo "$PRETTY_NAME")"
  } >/build/build-env.txt
}

pack_bundle() {
  local paths=("${TARGET_DATA_DIR#/}" "${TARGET_MISE_BIN#/}")
  if [[ "$INCLUDE_CACHE" == 1 ]]; then
    paths+=("${TARGET_CACHE_DIR#/}")
  else
    echo "--- download cache skipped (-n): $(du -sh "$MISE_CACHE_DIR" | cut -f1) left out" >&2
  fi
  tar -C / --numeric-owner -czf /build/mise-bundle.tar.gz "${paths[@]}"
}

main() {
  check_arch
  setup_mise
  install_tools
  prune
  verify_offline_reinstall
  prune
  record_build_env
  pack_bundle
}

main "$@"
INSIDE
  chmod +x "$WORK/build/inside.sh"
}

pull_base_image() {
  log "pulling $BASE_IMAGE (linux/amd64)"
  "$CONTAINER_CLI" pull "${PLATFORM_ARGS[@]}" "$BASE_IMAGE" >/dev/null 2>&1 \
    || warn "pull failed or unsupported by $CONTAINER_CLI; run will try anyway"
}

run_container_build() {
  log "installing tools in container (this is emulated amd64; can be slow)"
  "$CONTAINER_CLI" run --rm "${PLATFORM_ARGS[@]}" \
    -e TARGET_DATA_DIR="$TARGET_DATA_DIR" \
    -e TARGET_CACHE_DIR="$TARGET_CACHE_DIR" \
    -e TARGET_MISE_BIN="$TARGET_MISE_BIN" \
    -e INCLUDE_CACHE="$INCLUDE_CACHE" \
    -v "$WORK/build:/build" \
    -v "$WORK/build/project:/work" \
    "$BASE_IMAGE" /build/inside.sh

  [[ -s "$WORK/build/mise-bundle.tar.gz" ]] || die "container produced no bundle"
}

build_in_container() {
  write_container_script
  pull_base_image
  run_container_build
}

# ===========================================================================
# 4. Stage
# ===========================================================================
copy_bundle_files() {
  local s="$1"
  cp "$WORK/build/mise-bundle.tar.gz" "$s/"
  cp "$PROJECT_DIR/mise.toml" "$PROJECT_DIR/mise.lock" "$s/"
  cp "$TARGET_CONFIG" "$s/target-config.toml"
  cp "$INSTALLER" "$s/install-bundle.sh"
  chmod 0755 "$s/install-bundle.sh"
}

write_bundle_env() {
  local s="$1"
  {
    echo "MISE_VERSION=$MISE_VERSION"
    echo "TARGET_DATA_DIR=$TARGET_DATA_DIR"
    echo "TARGET_CACHE_DIR=$TARGET_CACHE_DIR"
    echo "TARGET_MISE_BIN=$TARGET_MISE_BIN"
    echo "INCLUDE_CACHE=$INCLUDE_CACHE"
    echo "BASE_IMAGE=$BASE_IMAGE"
    echo "BUILT_AT=$(utc_now)"
    echo "TAG=$TAG"
  } >"$s/bundle.env"
}

write_bundle_info() {
  local s="$1"
  {
    echo "mise air-gap bundle $TAG"
    echo
    cache_label "download cache: included (tools can be reinstalled offline)" \
                "download cache: NOT included (reinstalling a tool needs the network)"
    cat "$WORK/build/build-env.txt"
    echo
    echo "tools:"
    sed 's/^/  /' "$WORK/build/tools.txt"
  } >"$s/BUNDLE-INFO.txt"
}

write_checksums() {
  local s="$1"
  (
    cd "$s"
    shasum -a 256 mise-bundle.tar.gz mise.toml mise.lock target-config.toml \
      install-bundle.sh bundle.env BUNDLE-INFO.txt >SHA256SUMS
  )
}

stage_files() {
  local s="$WORK/stage"
  log "staging files"
  copy_bundle_files "$s"
  write_bundle_env "$s"
  write_bundle_info "$s"
  write_checksums "$s"
}

# ===========================================================================
# 5. OCI artifact
# ===========================================================================
push_artifact() {
  log "oras push -> $LAYOUT:$TAG"
  (
    cd "$WORK/stage"   # oras stores file names relative to the working directory
    oras push --oci-layout "$LAYOUT:$TAG" \
      --artifact-type "$ARTIFACT_TYPE" \
      --annotation "org.opencontainers.image.title=mise air-gap bundle" \
      --annotation "org.opencontainers.image.version=$MISE_VERSION" \
      --annotation "org.opencontainers.image.created=$(utc_now)" \
      --annotation "dev.mise.bundle.platform=linux/amd64" \
      --annotation "dev.mise.bundle.data-dir=$TARGET_DATA_DIR" \
      --annotation "dev.mise.bundle.download-cache=$(cache_label true false)" \
      --export-manifest "$OUT_DIR/manifest-$TAG.json" \
      "mise-bundle.tar.gz:$MT_BUNDLE" \
      "mise.toml:$MT_TOML" \
      "mise.lock:$MT_TOML" \
      "target-config.toml:$MT_TOML" \
      "install-bundle.sh:$MT_SH" \
      "bundle.env:$MT_TEXT" \
      "BUNDLE-INFO.txt:$MT_TEXT" \
      "SHA256SUMS:$MT_TEXT"
  )
}

export_layout_tar() {
  log "writing transferable layout tarball"
  tar -C "$LAYOUT" -cf "$LAYOUT_TAR" .
  shasum -a 256 "$LAYOUT_TAR" | sed "s|$OUT_DIR/||" >"$LAYOUT_TAR.sha256"
  # A second copy of the installer to bootstrap the target before oras pull
  cp "$INSTALLER" "$OUT_DIR/install-bundle.sh"
}

# ===========================================================================
# 6. Remote OCI registry (-r)
# ===========================================================================
# --- Interactive prompts ----------------------------------------------------
# Prompts read from the terminal and write to stderr, so stdout stays clean.
is_interactive() { [[ $NO_PROMPT == 0 && -t 0 && -t 2 ]]; }

# ask VAR "Question" [default]: re-asks until the answer is non-empty
ask() {
  local __var="$1" __msg="$2" __def="${3:-}" __ans=""
  while [[ -z "$__ans" ]]; do
    read -r -p "$__msg${__def:+ [$__def]}: " __ans || die "no answer (end of input)"
    __ans="${__ans:-$__def}"
  done
  printf -v "$__var" '%s' "$__ans"
}

# ask_optional VAR "Question": an empty answer is allowed
ask_optional() {
  local __var="$1" __msg="$2" __ans=""
  read -r -p "$__msg: " __ans || die "no answer (end of input)"
  printf -v "$__var" '%s' "$__ans"
}

# ask_secret VAR "Question": hidden input, never echoed or logged
ask_secret() {
  local __var="$1" __msg="$2" __ans=""
  while [[ -z "$__ans" ]]; do
    read -r -s -p "$__msg: " __ans || { echo >&2; die "no answer (end of input)"; }
    echo >&2
  done
  printf -v "$__var" '%s' "$__ans"
}

confirm() {   # confirm "Question" -> 0 for yes; default no
  local ans=""
  read -r -p "$1 [y/N]: " ans || return 1
  [[ "$ans" == [yY] || "$ans" == [yY][eE][sS] ]]
}

clean_host() { local h="${1#http://}"; h="${h#https://}"; printf '%s' "${h%%/*}"; }
clean_path() { local p="${1#/}"; printf '%s' "${p%/}"; }

REPO_HOST_RE='^[A-Za-z0-9.-]+(:[0-9]+)?$'
REPO_PATH_RE='^[a-z0-9]+([._/-]+[a-z0-9]+)*$'

# Decide whether to push and fill in what's missing, before any slow work.
# Precedence for each value: flag, then environment, then prompt.
configure_registry() {
  local host path

  if [[ -z "$REGISTRY_REPO" ]]; then
    if [[ -n "${REGISTRY_HOST:-}" || -n "$PUSH_ONLY" ]]; then
      :   # pushing already requested
    elif is_interactive; then
      confirm "Push the bundle to an OCI registry?" || return 0
    else
      return 0   # no terminal, no -r, no REGISTRY_HOST: no push
    fi

    host="${REGISTRY_HOST:-}"
    path="${REGISTRY_PATH:-}"
    if [[ -z "$host" ]]; then
      is_interactive || die "-P needs -r REGISTRY_REPO or REGISTRY_HOST when there is no terminal to prompt in"
      while :; do   # in a terminal, re-ask instead of failing later
        ask host "Registry host (e.g. harbor.example.com or localhost:5000)"
        host="$(clean_host "$host")"
        [[ "$host" =~ $REPO_HOST_RE ]] && break
        warn "not a registry host: '$host' (expected host or host:port, no path)"
      done
    fi
    if [[ -z "$path" ]]; then
      if is_interactive; then
        while :; do
          ask path "Repository path" "$DEFAULT_REGISTRY_PATH"
          path="$(clean_path "$path")"
          [[ "$path" =~ $REPO_PATH_RE ]] && break
          warn "not a valid repository path: '$path' (lowercase letters, digits, and . _ - / separators)"
        done
      else
        path="$DEFAULT_REGISTRY_PATH"
      fi
    fi
    REGISTRY_REPO="$(clean_host "$host")/$(clean_path "$path")"
  fi

  is_interactive || return 0
  if [[ -z "${REGISTRY_USERNAME:-}" ]]; then
    ask_optional REGISTRY_USERNAME "Username for $(registry_host) (empty: use existing oras/docker login)"
  fi
  if [[ -n "$REGISTRY_USERNAME" && -z "${REGISTRY_PASSWORD:-}" && -z "${REGISTRY_PASSWORD_FILE:-}" ]]; then
    ask_secret REGISTRY_PASSWORD "Password for $REGISTRY_USERNAME@$(registry_host)"
    PASSWORD_PROMPTED=1
  fi
}

# Validate registry options before any slow work, so mistakes fail fast.
check_registry_args() {
  local t
  if [[ -z "$REGISTRY_REPO" ]]; then
    [[ -z "$EXTRA_TAGS" ]] || die "-T needs a registry to push to (-r, REGISTRY_HOST, or answer yes to the prompt)"
    [[ -z "$PUSH_ONLY" ]] || die "-P needs a registry to push to (-r or REGISTRY_HOST)"
    return 0
  fi
  # A repository, not a reference: host[:port]/path, lowercase path (OCI
  # distribution grammar), no tag or digest, no whitespace.
  [[ "$REGISTRY_REPO" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?/[a-z0-9]+([._/-]+[a-z0-9]+)*$ ]] \
    || die "registry repository must be host[:port]/path with a lowercase path and no tag or digest, e.g. registry.example.com/tools/mise-bundle (got '$REGISTRY_REPO')"
  for t in ${EXTRA_TAGS//,/ }; do
    [[ "$t" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]] || die "invalid tag in -T: $t"
  done
  if [[ -n "${REGISTRY_CA_FILE:-}" ]]; then
    [[ -r "$REGISTRY_CA_FILE" ]] || die "REGISTRY_CA_FILE not readable: $REGISTRY_CA_FILE"
  fi
  if [[ -n "${REGISTRY_USERNAME:-}" ]]; then
    [[ -n "${REGISTRY_PASSWORD:-}" || -r "${REGISTRY_PASSWORD_FILE:-/nonexistent}" ]] \
      || die "REGISTRY_USERNAME is set: also set REGISTRY_PASSWORD or REGISTRY_PASSWORD_FILE"
  fi
}

registry_host() { printf '%s' "${REGISTRY_REPO%%/*}"; }

registry_password() {   # to stdout, for `oras login --password-stdin`
  if [[ -n "${REGISTRY_PASSWORD:-}" ]]; then
    printf '%s' "$REGISTRY_PASSWORD"
  else
    cat "$REGISTRY_PASSWORD_FILE"
  fi
}

# Build the flag lists shared by every remote oras call.
registry_flags() {
  REMOTE_FLAGS=(); CP_TO_FLAGS=()
  if [[ "${REGISTRY_PLAIN_HTTP:-0}" == 1 ]]; then
    REMOTE_FLAGS+=(--plain-http); CP_TO_FLAGS+=(--to-plain-http)
  fi
  if [[ "${REGISTRY_INSECURE:-0}" == 1 ]]; then
    REMOTE_FLAGS+=(--insecure); CP_TO_FLAGS+=(--to-insecure)
  fi
  if [[ -n "${REGISTRY_CA_FILE:-}" ]]; then
    REMOTE_FLAGS+=(--ca-file "$REGISTRY_CA_FILE"); CP_TO_FLAGS+=(--to-ca-file "$REGISTRY_CA_FILE")
  fi
}

# With REGISTRY_USERNAME: log in to a private auth file inside $WORK (removed
# on exit), reading the password from stdin so it never appears in `ps`.
# Without it: use whatever `oras login` / docker credentials already exist.
registry_login() {
  [[ -n "$REGISTRY_REPO" ]] || return 0
  registry_flags
  [[ -n "${REGISTRY_USERNAME:-}" ]] || return 0
  local auth="$WORK/registry-auth.json" host
  host="$(registry_host)"
  local attempt=1
  (umask 077 && printf '{}' >"$auth")   # private, valid empty config
  while :; do
    log "logging in to $host as $REGISTRY_USERNAME"
    if registry_password | oras login ${REMOTE_FLAGS[@]+"${REMOTE_FLAGS[@]}"} --registry-config "$auth" \
         -u "$REGISTRY_USERNAME" --password-stdin "$host" >/dev/null; then
      break
    fi
    # A typed password may just be a typo: ask again. Others fail at once.
    if [[ $PASSWORD_PROMPTED == 1 && $attempt -lt $LOGIN_ATTEMPTS ]] && is_interactive; then
      attempt=$((attempt + 1))
      warn "login failed; try again ($attempt/$LOGIN_ATTEMPTS)"
      REGISTRY_PASSWORD=""
      ask_secret REGISTRY_PASSWORD "Password for $REGISTRY_USERNAME@$host"
    else
      die "login to $host failed"
    fi
  done
  unset REGISTRY_PASSWORD   # no longer needed once the auth file exists
  REMOTE_FLAGS+=(--registry-config "$auth")
  CP_TO_FLAGS+=(--to-registry-config "$auth")
}

manifest_digest() {   # extract "digest" from an oras descriptor (JSON)
  grep -o '"digest": *"sha256:[0-9a-f]\{64\}"' | head -1 | cut -d'"' -f4
}

push_to_registry() {
  [[ -n "$REGISTRY_REPO" ]] || return 0
  local src="$1" dest="$REGISTRY_REPO:$TAG" local_digest remote_digest t
  local tags=()

  log "oras cp -> $dest"
  oras cp ${CP_TO_FLAGS[@]+"${CP_TO_FLAGS[@]}"} --from-oci-layout "$src:$TAG" "$dest"

  log "verifying pushed manifest digest"
  local_digest="$(oras manifest fetch --oci-layout --descriptor "$src:$TAG" | manifest_digest)"
  remote_digest="$(oras manifest fetch ${REMOTE_FLAGS[@]+"${REMOTE_FLAGS[@]}"} --descriptor "$dest" | manifest_digest)"
  [[ -n "$local_digest" ]] || die "could not read the local manifest digest"
  [[ "$local_digest" == "$remote_digest" ]] \
    || die "digest mismatch after push: local $local_digest, registry ${remote_digest:-<none>}"
  PUSHED_REF="$REGISTRY_REPO@$remote_digest"
  log "pushed $PUSHED_REF"

  for t in ${EXTRA_TAGS//,/ }; do tags+=("$t"); done
  if [[ ${#tags[@]} -gt 0 ]]; then
    log "tagging $dest as: ${tags[*]}"
    oras tag ${REMOTE_FLAGS[@]+"${REMOTE_FLAGS[@]}"} "$dest" "${tags[@]}" >/dev/null
  fi
}

# -P: push an existing bundle without building. oras reads the .tar directly.
push_existing_bundle() {
  local f="$PUSH_ONLY" base
  [[ -f "$f" ]] || die "-P: no such file: $f"
  base="$(basename "$f")"
  if [[ -z "$TAG" ]]; then
    [[ "$base" == mise-bundle-*.oci.tar ]] || die "-P: cannot infer tag from $base; pass -t TAG"
    TAG="${base#mise-bundle-}"; TAG="${TAG%.oci.tar}"
  fi
  f="$(cd "$(dirname "$f")" && pwd -P)/$base"
  [[ "$(oras manifest fetch --oci-layout --descriptor "$f:$TAG" 2>/dev/null | grep -o '"artifactType": *"[^"]*"' | cut -d'"' -f4)" == "$ARTIFACT_TYPE" ]] \
    || die "-P: $base has no $ARTIFACT_TYPE artifact tagged $TAG"
  log "push-only: $base (tag $TAG)"
  push_to_registry "$f"
  log "done: ${PUSHED_REF}${EXTRA_TAGS:+ (also tagged $EXTRA_TAGS)}"
}

print_next_steps() {
  local tar_name
  tar_name="$(basename "$LAYOUT_TAR")"
  cat >&2 <<EOF

Done.
  tag:         $TAG
  carry over:  $LAYOUT_TAR (+ .sha256)
  manifest:    $OUT_DIR/manifest-$TAG.json

${PUSHED_REF:+  registry:    $PUSHED_REF${EXTRA_TAGS:+ (also tagged $EXTRA_TAGS)}
}
Install on the target (RHEL 9, as root; add --user for a rootless install).
Copy install-bundle.sh along with the bundle, or pull it from the registry.
<PROJECT_DIR>: a directory on the target whose work should use these tools,
  e.g. a repo checkout (/srv/repos/myapp). It gets the bundle's mise.toml and
  mise.lock, and the install is checked there offline. Optional: leave out
  --project and users bring a matching mise.toml + mise.lock themselves.

A) From the tarball (fully offline):
  sha256sum -c $tar_name.sha256
  ./install-bundle.sh --layout $tar_name:$TAG --project <PROJECT_DIR>
EOF
  print_registry_steps
}

# Install-from-registry instructions: the real reference when this run
# pushed, otherwise a template.
print_registry_steps() {
  local label="${1-B) }" env="" of host ref pull_ref tar_name
  of="$(oras_flag_hint)"   # the same settings as oras flags
  [[ "${REGISTRY_PLAIN_HTTP:-0}" == 1 ]] && env+="REGISTRY_PLAIN_HTTP=1 "
  [[ "${REGISTRY_INSECURE:-0}" == 1 ]] && env+="REGISTRY_INSECURE=1 "
  [[ -n "${REGISTRY_CA_FILE:-}" ]] && env+="REGISTRY_CA_FILE=/path/to/ca.pem "

  if [[ -n "$PUSHED_REF" ]]; then
    host="$(registry_host)"
    ref="$PUSHED_REF"   # repo@sha256:...: immune to the tag being moved
    pull_ref="$REGISTRY_REPO:$TAG"
    cat >&2 <<EOF

${label}From the registry it was pushed to (the target must reach $host):
  oras login ${of}$host            # if it needs credentials; same user as below
  ${env}./install-bundle.sh --ref $ref --project <PROJECT_DIR>
  (same artifact by tag: $pull_ref)
  No install-bundle.sh on the target yet? It is inside the artifact:
  oras pull ${of}$ref -o mise-bundle && cd mise-bundle
  bash install-bundle.sh --dir . --project <PROJECT_DIR>   # oras pull drops the exec bit
EOF
  else
    tar_name="$(basename "$LAYOUT_TAR")"
    cat >&2 <<EOF

${label}From a registry (internal mirror, or a remote one the target can reach):
  ./build-bundle.sh -P $tar_name -r registry.example.com/team/mise-bundle
  then on the target:
  oras login registry.example.com   # if it needs credentials
  ./install-bundle.sh --ref registry.example.com/team/mise-bundle:$TAG --project <PROJECT_DIR>
  (or pin the digest printed by the push: --ref registry.example.com/team/mise-bundle@sha256:...)
EOF
  fi
}

# oras pull flags matching REGISTRY_* (for the printed bootstrap command)
oras_flag_hint() {
  local f=""
  [[ "${REGISTRY_PLAIN_HTTP:-0}" == 1 ]] && f+="--plain-http "
  [[ "${REGISTRY_INSECURE:-0}" == 1 ]] && f+="--insecure "
  [[ -n "${REGISTRY_CA_FILE:-}" ]] && f+="--ca-file /path/to/ca.pem "
  printf '%s' "$f"
}

# ===========================================================================
# Main
# ===========================================================================
main() {
  parse_args "$@"
  configure_registry    # prompts (terminal only) before any slow work
  check_registry_args

  if [[ -n "$PUSH_ONLY" ]]; then   # -P: no build, just push
    have oras || die "missing required command: oras"
    setup_workdir
    registry_login
    push_existing_bundle
    printf '\nInstall on the target (RHEL 9, as root; add --user for a rootless install).\n' >&2
    printf '<PROJECT_DIR>: directory on the target that should use these tools (e.g. a repo\n  checkout); gets mise.toml + mise.lock. Optional.\n' >&2
    print_registry_steps ""
    return 0
  fi

  resolve_paths
  preflight
  setup_workdir
  registry_login        # before any output or slow work, so bad credentials fail fast
  prepare_output
  print_summary

  lock_tools            # 1
  fetch_mise_binary     # 2
  build_in_container    # 3
  stage_files           # 4
  push_artifact         # 5
  export_layout_tar
  push_to_registry "$LAYOUT"  # 6
  print_next_steps
}

main "$@"

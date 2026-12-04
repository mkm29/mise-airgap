#!/usr/bin/env bash
# install-bundle.sh: install a mise air-gap bundle on an offline RHEL 9
# (linux/amd64) machine.
#
# Two modes:
#   system (default, root)  /opt/mise, /opt/mise-cache, /usr/local/bin/mise,
#                           /etc/mise/config.toml, /etc/profile.d/mise.sh
#   --user (no root)        ~/.local/share/mise, ~/.cache/mise, ~/.local/bin/mise,
#                           ~/.config/mise/config.toml, a block in ~/.bashrc
#                           (XDG_DATA_HOME / XDG_CACHE_HOME / XDG_CONFIG_HOME honoured)
#
# Source of the bundle (pick one):
#   --layout PATH:TAG   OCI image layout dir or .tar made by build-bundle.sh
#   --ref    REF        OCI artifact in a registry: host/repo:TAG or
#                       host/repo@sha256:DIGEST (pin the digest build-bundle.sh
#                       printed). Credentials come from `oras login HOST`,
#                       run as the same user that runs this script.
#   --dir    DIR        files already pulled (e.g. `oras pull ... -o DIR`)
#
# Options
#   --project DIR       copy mise.toml + mise.lock into DIR and check it there
#   --user              install for the current user only, no root needed
#   --owner USER:GROUP  system mode: chown the data/cache dirs (default root:root)
#   --no-profile        don't write /etc/profile.d/mise.sh (or the ~/.bashrc block)
#   --force             replace an existing install and config. System mode
#                       deletes the old /opt dirs; --user moves existing dirs
#                       and files aside to <name>.bak.<time> (never deletes).
#   -h, --help
#
# Registry settings for --ref (environment)
#   REGISTRY_PLAIN_HTTP=1  use http:// (e.g. a local test registry)
#   REGISTRY_INSECURE=1    skip TLS certificate verification
#   REGISTRY_CA_FILE       CA bundle for a registry with a private CA
#
# Requires: bash, tar, gzip, sha256sum; oras for --layout/--ref.

set -euo pipefail

# ===========================================================================
# Configuration (globals)
# ===========================================================================
# From the command line (parse_args)
SRC_KIND=""; SRC=""
PROJECT=""; OWNER=""; WRITE_PROFILE=1; FORCE=0; USER_MODE=0

ARTIFACT_TYPE="application/vnd.mise.airgap-bundle.v1"
RC_BEGIN="# >>> mise air-gap bundle >>>"
RC_END="# <<< mise air-gap bundle <<<"
TS="$(date +%Y%m%d%H%M%S)"   # one suffix for every backup this run makes
REQUIRED_FILES=(SHA256SUMS bundle.env mise-bundle.tar.gz mise.toml mise.lock target-config.toml)

# From bundle.env (load_bundle_env): where the bundle was BUILT for
MISE_VERSION=""; DATA_DIR=""; CACHE_DIR=""; MISE_BIN=""; TAG=""; INCLUDE_CACHE=1

# Where THIS run installs to (set_destinations)
DEST_DATA=""; DEST_CACHE=""; DEST_BIN=""; CONFIG_FILE=""; PROFILE=""

WORK=""   # temp dir holding the pulled bundle (setup_workdir)

# ===========================================================================
# Helpers
# ===========================================================================
log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p;}' "$0"; exit "${1:-0}"; }

have() { command -v "$1" >/dev/null 2>&1; }

user_mode() { [[ $USER_MODE == 1 ]]; }

# Bundle-relative path of an absolute bundle path (/opt/mise -> opt/mise)
rel() { printf '%s' "${1#/}"; }

# Replace or keep a file/dir that is in the way.
#   system mode: delete (the /opt dirs belong to the bundle)
#   --user:      move aside, since it may be the user's own mise setup
make_room() {
  local p="$1"
  [[ -e "$p" || -L "$p" ]] || return 0
  [[ $FORCE == 1 ]] || die "$p exists; rerun with --force to replace it"
  if user_mode; then
    log "moving existing $p -> $p.bak.$TS"
    mv "$p" "$p.bak.$TS"
  else
    log "removing old $p"
    rm -rf --one-file-system "$p"
  fi
}

# Before overwriting $dst with $src: refuse (no --force) or back up a
# different existing file. A missing or identical $dst needs nothing.
backup_if_different() {
  local src="$1" dst="$2"
  [[ -e "$dst" ]] && ! cmp -s "$src" "$dst" || return 0
  [[ $FORCE == 1 ]] || die "$dst exists and differs; rerun with --force"
  cp -a "$dst" "$dst.bak.$TS"
  log "kept old $dst as $dst.bak.$TS"
}

# Install a config-like file, backing up a different existing one first.
install_file() {
  local src="$1" dst="$2" mode="$3"
  install -d -m 0755 "$(dirname "$dst")"
  backup_if_different "$src" "$dst"
  install -m "$mode" "$src" "$dst"
}

# ===========================================================================
# Setup
# ===========================================================================
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --layout|--ref|--dir)
        [[ -z "$SRC_KIND" ]] || die "give only one of --layout, --ref, --dir"
        SRC_KIND="${1#--}"; SRC="${2:?$1 needs a value}"; shift 2 ;;
      --project)    PROJECT="${2:?--project needs a value}"; shift 2 ;;
      --owner)      OWNER="${2:?--owner needs a value}"; shift 2 ;;
      --no-profile) WRITE_PROFILE=0; shift ;;
      --force)      FORCE=1; shift ;;
      --user)       USER_MODE=1; shift ;;
      -h|--help)    usage 0 ;;
      *)            die "unknown argument: $1 (see --help)" ;;
    esac
  done
  [[ -n "$SRC_KIND" ]] || usage 2
  ! user_mode || [[ -z "$OWNER" ]] || die "--owner is for system mode; --user installs as yourself"
}

check_privileges() {
  if user_mode; then
    [[ $EUID -ne 0 ]] || warn "--user as root installs into ${HOME}; use system mode for a shared install"
    [[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME is not set or does not exist"
  else
    [[ $EUID -eq 0 ]] || die "run as root (writes to /opt, /usr/local/bin, /etc), or use --user"
  fi
}

check_platform() {
  local cmd
  [[ "$(uname -s)/$(uname -m)" == Linux/x86_64 ]] \
    || die "bundle is for Linux x86_64, this is $(uname -s)/$(uname -m)"
  for cmd in tar gzip sha256sum; do have "$cmd" || die "missing: $cmd"; done
  if [[ -r /etc/os-release ]]; then
    # Subshell: keep os-release variables out of this script's namespace
    (
      # shellcheck disable=SC1091
      . /etc/os-release
      [[ "${VERSION_ID%%.*}" == 9 ]] || warn "built on a RHEL 9 userland; this is ${PRETTY_NAME:-unknown}"
    )
  fi
}

preflight() {
  check_privileges
  check_platform
}

setup_workdir() {
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/mise-bundle.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
}

# ===========================================================================
# Fetch and verify the bundle
# ===========================================================================
fetch_from_layout() {
  have oras || die "oras is required for --layout"
  log "oras pull --oci-layout $SRC"
  oras pull --oci-layout "$SRC" -o "$WORK"
}

fetch_from_ref() {
  local got manifest host="${SRC%%/*}"
  local -a flags=()
  have oras || die "oras is required for --ref"
  [[ "${REGISTRY_PLAIN_HTTP:-0}" == 1 ]] && flags+=(--plain-http)
  [[ "${REGISTRY_INSECURE:-0}" == 1 ]] && flags+=(--insecure)
  if [[ -n "${REGISTRY_CA_FILE:-}" ]]; then
    [[ -r "$REGISTRY_CA_FILE" ]] || die "REGISTRY_CA_FILE not readable: $REGISTRY_CA_FILE"
    flags+=(--ca-file "$REGISTRY_CA_FILE")
  fi
  log "checking artifact type of $SRC"
  manifest="$(oras manifest fetch ${flags[@]+"${flags[@]}"} "$SRC")" \
    || die "cannot fetch $SRC. Check the reference and network access; if the registry needs credentials, run 'oras login $host' as $(id -un) first"
  got="$(printf '%s' "$manifest" | grep -o '"artifactType": *"[^"]*"' | head -1 | cut -d'"' -f4 || true)"
  [[ "$got" == "$ARTIFACT_TYPE" ]] || die "unexpected artifact type '$got' (want $ARTIFACT_TYPE)"
  log "oras pull $SRC"
  oras pull ${flags[@]+"${flags[@]}"} "$SRC" -o "$WORK"
}

fetch_from_dir() {
  [[ -d "$SRC" ]] || die "not a directory: $SRC"
  cp -a "$SRC"/. "$WORK"/
}

fetch_bundle() {
  case "$SRC_KIND" in
    layout) fetch_from_layout ;;
    ref)    fetch_from_ref ;;
    dir)    fetch_from_dir ;;
  esac
}

verify_checksums() {
  local f
  for f in "${REQUIRED_FILES[@]}"; do
    [[ -f "$WORK/$f" ]] || die "bundle is missing $f"
  done
  log "verifying checksums"
  (cd "$WORK" && sha256sum --strict -c SHA256SUMS)
}

# ===========================================================================
# Bundle metadata
# ===========================================================================
# Read bundle.env as data, not code
getvar() { sed -n "s/^$1=//p" "$WORK/bundle.env" | head -1; }

load_bundle_env() {
  local v
  MISE_VERSION="$(getvar MISE_VERSION)"
  DATA_DIR="$(getvar TARGET_DATA_DIR)"
  CACHE_DIR="$(getvar TARGET_CACHE_DIR)"
  MISE_BIN="$(getvar TARGET_MISE_BIN)"
  TAG="$(getvar TAG)"
  INCLUDE_CACHE="$(getvar INCLUDE_CACHE)"; INCLUDE_CACHE="${INCLUDE_CACHE:-1}"
  for v in MISE_VERSION DATA_DIR CACHE_DIR MISE_BIN; do
    [[ -n "${!v}" ]] || die "bundle.env lacks $v"
  done
}

validate_bundle_paths() {
  local p
  for p in "$DATA_DIR" "$CACHE_DIR" "$MISE_BIN"; do
    [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ && "$p" != *..* && "$p" != / ]] || die "unsafe path in bundle.env: $p"
  done
  log "bundle $TAG: mise $MISE_VERSION (built for data=$DATA_DIR cache=$CACHE_DIR bin=$MISE_BIN)"
}

# Where this run installs to. System mode uses the bundle's own paths;
# --user relocates into the user's XDG dirs (the tools tested relocatable;
# shims are rebuilt later to point at the new mise binary).
set_destinations() {
  if user_mode; then
    DEST_DATA="${XDG_DATA_HOME:-$HOME/.local/share}/mise"
    DEST_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/mise"
    DEST_BIN="$HOME/.local/bin/mise"
    CONFIG_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/mise/config.toml"
    PROFILE="$HOME/.bashrc"
  else
    DEST_DATA="$DATA_DIR"; DEST_CACHE="$CACHE_DIR"; DEST_BIN="$MISE_BIN"
    CONFIG_FILE=/etc/mise/config.toml
    PROFILE=/etc/profile.d/mise.sh
  fi
  log "installing to data=$DEST_DATA cache=$DEST_CACHE bin=$DEST_BIN"
}

# Every tar member must sit under one of the three expected paths
check_tarball_paths() {
  local bad
  log "checking tarball contents"
  bad="$(tar -tzf "$WORK/mise-bundle.tar.gz" | \
    awk -v d="$(rel "$DATA_DIR")" -v c="$(rel "$CACHE_DIR")" -v b="$(rel "$MISE_BIN")" '
      { p=$0; sub(/^\.\//,"",p) }
      p ~ /(^|\/)\.\.(\/|$)/ || p ~ /^\// { print; next }
      !(p==b || p==d || p==d"/" || index(p,d"/")==1 || p==c || p==c"/" || index(p,c"/")==1) { print }')"
  [[ -z "$bad" ]] || die "unexpected paths in tarball:
$bad"
}

# ===========================================================================
# Install
# ===========================================================================
extract_system() {
  log "extracting to /"
  tar -C / --numeric-owner -xzf "$WORK/mise-bundle.tar.gz"
}

extract_user() {
  local root="$WORK/root"
  make_room "$DEST_BIN"
  log "extracting to $root and moving into place"
  mkdir -p "$root"
  tar -C "$root" --no-same-owner -xzf "$WORK/mise-bundle.tar.gz"
  mkdir -p "$(dirname "$DEST_DATA")" "$(dirname "$DEST_CACHE")" "$(dirname "$DEST_BIN")"
  mv "$root/$(rel "$DATA_DIR")" "$DEST_DATA"
  if [[ -d "$root/$(rel "$CACHE_DIR")" ]]; then mv "$root/$(rel "$CACHE_DIR")" "$DEST_CACHE"; fi
  install -m 0755 "$root/$(rel "$MISE_BIN")" "$DEST_BIN"
}

ensure_cache_dir() {
  [[ $INCLUDE_CACHE != 1 ]] || return 0
  install -d -m 0755 "$DEST_CACHE"   # runtime caches still go here
  warn "bundle has no download cache: reinstalling a tool here needs the network"
}

relabel_selinux() {
  ! user_mode && have restorecon || return 0
  restorecon -R "$DEST_DATA" "$DEST_CACHE" "$DEST_BIN" || warn "restorecon failed"
}

install_tools() {
  make_room "$DEST_DATA"
  make_room "$DEST_CACHE"
  if user_mode; then extract_user; else extract_system; fi
  ensure_cache_dir
  relabel_selinux
}

install_config() {
  log "installing $CONFIG_FILE"
  install_file "$WORK/target-config.toml" "$CONFIG_FILE" 0644
}

# ===========================================================================
# Shell setup
# ===========================================================================
shell_snippet() {
  cat <<EOF
# mise air-gap bundle ($TAG); written by install-bundle.sh
export MISE_DATA_DIR=$DEST_DATA
export MISE_CACHE_DIR=$DEST_CACHE
export MISE_OFFLINE=1
case ":\$PATH:" in *:$(dirname "$DEST_BIN"):*) ;; *) PATH=$(dirname "$DEST_BIN"):\$PATH ;; esac
# Interactive shells: full activation (prompt hook). Everything else (su -c,
# cron, CI): shims, since the prompt hook never runs there.
case "\$-" in
  *i*)
    if [ -n "\${BASH_VERSION:-}" ]; then eval "\$($DEST_BIN activate bash)"
    elif [ -n "\${ZSH_VERSION:-}" ]; then eval "\$($DEST_BIN activate zsh)"
    else eval "\$($DEST_BIN activate --shims)"
    fi ;;
  *) eval "\$($DEST_BIN activate --shims)" ;;
esac
EOF
}

# Replace any earlier block in ~/.bashrc, then append the new one. On RHEL,
# ~/.bash_profile sources ~/.bashrc, so login shells get it too.
write_user_profile() {
  local orig="$WORK/bashrc.orig" new="$WORK/bashrc.new"
  log "updating mise block in $PROFILE"
  touch "$PROFILE"
  cp -a "$PROFILE" "$orig"
  awk -v b="$RC_BEGIN" -v e="$RC_END" '$0==b{skip=1} !skip{print} $0==e{skip=0}' "$orig" >"$new"
  { printf '%s\n' "$RC_BEGIN"; shell_snippet; printf '%s\n' "$RC_END"; } >>"$new"
  cmp -s "$orig" "$new" || cp "$orig" "$PROFILE.bak.$TS"
  cat "$new" >"$PROFILE"   # keep the file's inode, owner and mode
}

write_system_profile() {
  log "writing $PROFILE"
  shell_snippet >"$PROFILE"
  chmod 0644 "$PROFILE"
}

write_profile() {
  [[ $WRITE_PROFILE == 1 ]] || return 0
  if user_mode; then write_user_profile; else write_system_profile; fi
}

# ===========================================================================
# Project + verification (offline)
# ===========================================================================
use_installed_mise() {
  local got
  export MISE_DATA_DIR="$DEST_DATA" MISE_CACHE_DIR="$DEST_CACHE" MISE_OFFLINE=1 MISE_YES=1
  MISE_BIN="$DEST_BIN"   # the installed copy; reshim points shims at it
  got="$("$MISE_BIN" --version | awk '{print $1}')"
  [[ "$got" == "$MISE_VERSION" ]] || die "mise --version is $got, want $MISE_VERSION"
}

install_project_files() {
  local f
  install -d "$PROJECT"
  PROJECT="$(cd "$PROJECT" && pwd -P)"
  for f in mise.toml mise.lock; do
    backup_if_different "$WORK/$f" "$PROJECT/$f"
    install -m 0644 "$WORK/$f" "$PROJECT/$f"
  done
  [[ -z "$OWNER" ]] || chown "$OWNER" "$PROJECT/mise.toml" "$PROJECT/mise.lock"
}

verify_project() {
  log "verifying offline in $PROJECT"
  (
    cd "$PROJECT"
    export MISE_TRUSTED_CONFIG_PATHS="$PROJECT"
    "$MISE_BIN" lock --check
    "$MISE_BIN" install --locked     # no-op, or installs from pinned downloads
    "$MISE_BIN" reshim
    "$MISE_BIN" ls --current
  )
  log "users must run \`mise trust\` in $PROJECT once"
}

setup_project() {
  if [[ -n "$PROJECT" ]]; then
    install_project_files
    verify_project
  else
    "$MISE_BIN" reshim
  fi
}

run_doctor() {
  PATH="$DEST_DATA/shims:$PATH" "$MISE_BIN" doctor >/dev/null 2>&1 \
    || warn "\`mise doctor\` reported problems; run it as a user to see them"
}

# Last, after every mise command run as root, so nothing it created
# (caches, pins, shims) stays root-owned.
apply_owner() {
  [[ -n "$OWNER" ]] || return 0
  log "chown -R $OWNER $DEST_DATA $DEST_CACHE"
  chown -R "$OWNER" "$DEST_DATA" "$DEST_CACHE"
}

print_next_steps() {
  log "done: open a new shell (or source $PROFILE) to use mise"
  log "non-interactive, non-login shells (ssh host cmd, cron, systemd) may not read $PROFILE:"
  log "  use \`bash -lc\`, or set MISE_DATA_DIR=$DEST_DATA MISE_CACHE_DIR=$DEST_CACHE MISE_OFFLINE=1"
  log "  and run \`$DEST_BIN exec -- <cmd>\`"
}

# ===========================================================================
# Main
# ===========================================================================
main() {
  parse_args "$@"
  preflight
  setup_workdir

  fetch_bundle
  verify_checksums
  load_bundle_env
  validate_bundle_paths
  set_destinations
  check_tarball_paths

  install_tools
  install_config
  write_profile

  use_installed_mise
  setup_project
  run_doctor
  apply_owner
  print_next_steps
}

main "$@"

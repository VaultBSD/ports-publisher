#!/bin/sh
# Shared helpers for the VaultBSD poudriere build scripts (POSIX sh, FreeBSD).
#
# Required environment:
#   PORTS_DIR   checkout of VaultBSD/ports (the ports overlay + poudriere/ config)
# Optional environment:
#   POUDRIERE_DATA   poudriere data dir (default /usr/local/poudriere/data)

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
export ROOT

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "==> $*"; }

require_ports_dir() {
  [ -n "${PORTS_DIR:-}" ] || die "PORTS_DIR is not set"
  [ -f "$PORTS_DIR/poudriere/targets.conf" ] || die "$PORTS_DIR is not a VaultBSD ports checkout"
  PORTS_DIR=$(CDPATH='' cd -- "$PORTS_DIR" && pwd)
  export PORTS_DIR
}

POUDRIERE_DATA=${POUDRIERE_DATA:-/usr/local/poudriere/data}
export POUDRIERE_DATA

OVERLAY_NAME=vaultbsd_overlay

# list_targets -> one target name per line
list_targets() {
  awk '/^[[:space:]]*(#|$)/ { next } { print $1 }' "$PORTS_DIR/poudriere/targets.conf"
}

# target_field <target> <field-number 2..4>
target_field() {
  awk -v t="$1" -v n="$2" '/^[[:space:]]*(#|$)/ { next } $1 == t { print $n; found = 1 } END { exit !found }' \
    "$PORTS_DIR/poudriere/targets.conf" || die "unknown target '$1'"
}

target_jail()         { target_field "$1" 2; }
target_src_branch()   { target_field "$1" 3; }
target_ports_branch() { target_field "$1" 4; }

# Name of the poudriere base ports tree for a ports branch (2026Q4 -> base_2026Q4).
ports_tree_name() { echo "base_$(echo "$1" | tr '/-' '__')"; }

# Prebuilt-package branch used by poudriere for dependencies.
pkg_fetch_branch() {
  case "$1" in
    releng-*) echo quarterly ;;
    *)        echo latest ;;
  esac
}

# print_pkglist [target]: origins (with optional @flavor) for a target.
print_pkglist() {
  awk -v want="${1:-}" '
    /^[[:space:]]*(#|$)/ { next }
    {
      skip = 0
      if (NF >= 2 && $2 ~ /^!/) {
        n = split(substr($2, 2), ex, ",")
        for (i = 1; i <= n; i++) if (want != "" && ex[i] == want) skip = 1
      }
      if (!skip) print $1
    }
  ' "$PORTS_DIR/poudriere/pkglist"
}

validate_poudriere_conf() {
  if [ -f /usr/local/etc/poudriere.conf ]; then
    sh -e -c '. /usr/local/etc/poudriere.conf' || die "invalid /usr/local/etc/poudriere.conf"
  fi
  if [ -f /usr/local/etc/poudriere.d/poudriere.conf ]; then
    sh -e -c '. /usr/local/etc/poudriere.d/poudriere.conf' || die "invalid /usr/local/etc/poudriere.d/poudriere.conf"
  fi
}

sync_poudriere_config() {
  jail=${1:?Usage: sync_poudriere_config <jail>}
  install -d -m 0755 /usr/local/etc/poudriere.d /var/cache/distfiles /var/cache/ccache /usr/local/poudriere/data/cache/tmp
  if [ ! -f /var/cache/ccache/ccache.conf ]; then
    cat > /var/cache/ccache/ccache.conf <<'CC'
# 100G: the four target jails (15.1/15.2/stable-15/current-16) share this
# cache; 20G filled up and evicted objects between builds.
max_size = 100G
compression = true
sloppiness = time_macros
CC
  fi
  if [ -f "$PORTS_DIR/poudriere/poudriere.conf" ]; then
    install -m 0644 "$PORTS_DIR/poudriere/poudriere.conf" /usr/local/etc/poudriere.d/poudriere.conf
  fi
  if [ -f "$PORTS_DIR/poudriere/make.conf" ]; then
    install -m 0644 "$PORTS_DIR/poudriere/make.conf" "/usr/local/etc/poudriere.d/${jail}-make.conf"
  fi
  validate_poudriere_conf
}

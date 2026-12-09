#!/bin/sh
# One-time (idempotent) setup of the FreeBSD builder host for poudriere.
# Creates, for every target in poudriere/targets.conf:
#   * a poudriere jail built from the matching FreeBSD src branch
#     (so USES=kmod ports find a matching /usr/src inside the jail)
#   * a base ports tree (quarterly branch for releng-*, main otherwise)
# and installs poudriere/make.conf for each jail.
#
# Usage (as root): PORTS_DIR=/path/to/VaultBSD/ports scripts/setup-builder.sh
#
# Prerequisites on the builder (see README.md): FreeBSD amd64 (kernel >= newest
# target jail, e.g. 16.0-CURRENT for current-16), pkg >= 2.9, poudriere (or
# poudriere-devel), git, aws-cli, and /usr/local/etc/poudriere.conf.
set -eu
. "$(dirname -- "$0")/lib.sh"
require_ports_dir

[ "$(uname -s)" = FreeBSD ] || die "must run on FreeBSD"
[ "$(id -u)" -eq 0 ] || die "must run as root"
command -v poudriere >/dev/null 2>&1 || die "poudriere is not installed"

have_jail() { poudriere jail -l -q </dev/null 2>/dev/null | awk '{print $1}' | grep -qx "$1"; }
have_tree() { poudriere ports -l -q </dev/null 2>/dev/null | awk '{print $1}' | grep -qx "$1"; }

pkg info -e ccache-static >/dev/null 2>&1 || pkg install -y ccache-static
validate_poudriere_conf
sysrc linux_enable=YES >/dev/null || true
service linux start >/dev/null 2>&1 || true

for target in $(list_targets); do
  jail=$(target_jail "$target")
  src=$(target_src_branch "$target")
  pb=$(target_ports_branch "$target")
  tree=$(ports_tree_name "$pb")

  sync_poudriere_config "$jail"

  if have_tree "$tree"; then
    log "ports tree $tree already exists"
  else
    log "creating ports tree $tree (git ports branch $pb)"
    poudriere ports -c -p "$tree" -m git+https -B "$pb" </dev/null
  fi

  if have_jail "$jail"; then
    log "jail $jail already exists"
  else
    log "creating jail $jail from src branch $src (this builds world, takes a while)"
    poudriere jail -c -j "$jail" -v "$src" -a amd64 -m git+https </dev/null
  fi
done

log "builder ready"

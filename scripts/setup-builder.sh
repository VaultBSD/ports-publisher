#!/bin/sh
# Idempotent setup of the FreeBSD builder host for poudriere.
# Creates, for every selected target (all in poudriere/targets.conf by default):
#   * a poudriere jail (binary release sets + src.txz for releng/*; src build otherwise)
#   * a base ports tree (quarterly branch for releng-*, main otherwise)
# and installs poudriere/make.conf for each jail.
#
# Usage (as root): PORTS_DIR=/path/to/VaultBSD/ports scripts/setup-builder.sh [target]
set -eu
. "$(dirname -- "$0")/lib.sh"
require_ports_dir

[ "$(uname -s)" = FreeBSD ] || die "must run on FreeBSD"
[ "$(id -u)" -eq 0 ] || die "must run as root"
command -v poudriere >/dev/null 2>&1 || die "poudriere is not installed"

pkg info -e ccache-static >/dev/null 2>&1 || pkg install -y ccache-static
ensure_poudriere_host_conf
sysrc linux_enable=YES >/dev/null || true
service linux start >/dev/null 2>&1 || true

if [ "$#" -gt 0 ]; then
  targets="$*"
else
  targets=$(list_targets)
fi

for target in $targets; do
  jail=$(target_jail "$target")
  src=$(target_src_branch "$target")
  pb=$(target_ports_branch "$target")
  tree=$(ports_tree_name "$pb")

  sync_poudriere_config "$jail"
  ensure_ports_tree "$tree" "$pb"
  ensure_target_jail "$jail" "$src"
done

log "builder ready"

#!/bin/sh
# Refresh distinfo for a single VaultBSD/ports origin on FreeBSD.
# Useful for ports with FreeBSD-generated prefetch distfiles (e.g. editors/vscode
# node-modules.tar.gz via USES=npm:pnpm) so distinfo stays 100% reproducible.
#
# Usage: PORTS_DIR=... scripts/makesum-port.sh <origin> [target]
set -eu
. "$(dirname -- "$0")/lib.sh"
require_ports_dir
cd "$ROOT"

origin=${1:?Usage: makesum-port.sh <origin> [target]}
target=${2:-releng-15.2}
[ "$(uname -s)" = FreeBSD ] || die "must run on FreeBSD"

jail=$(target_jail "$target")
src=$(target_src_branch "$target")
pb=$(target_ports_branch "$target")
tree=$(ports_tree_name "$pb")
fetch_branch=$(pkg_fetch_branch "$target")
align_base_tree=${ALIGN_BASE_TREE:-${ALIGN_PORTS_TO_PKG_REPO:-1}}

ensure_poudriere_host_conf
ensure_ports_tree "$tree" "$pb"
align_base_tree_to_pkg_repo "$jail" "$tree" "$fetch_branch" "$src"
base_ports_dir=$(resolve_base_ports_dir "$tree")
distfiles_cache=$(resolve_distfiles_cache)

# Ensure host fetch/archive helpers needed by USES=npm:pnpm and similar ports exist.
for pkg_need in jq sqlite3; do
  command -v "$pkg_need" >/dev/null 2>&1 || pkg install -y "$pkg_need"
done

prefetch_vaultbsd_distfiles_for_port "$origin" "$base_ports_dir" "$distfiles_cache" 1

wrkprefix=$(mktemp -d "${TMPDIR:-/tmp}/makesum-wrk.XXXXXX")
trap 'rm -rf -- "$wrkprefix"' EXIT INT TERM HUP

portdir="$PORTS_DIR/$origin"
[ -d "$portdir" ] || die "port directory not found: $portdir"

log "running make makesum for $origin (target=$target, tree=$tree, distdir=$distfiles_cache)"
make -C "$portdir" \
  PORTSDIR="$base_ports_dir" \
  DISTDIR="$distfiles_cache" \
  WRKDIRPREFIX="$wrkprefix" \
  NO_DEPENDS=yes \
  makesum

[ -f "$portdir/distinfo" ] || die "makesum did not produce $portdir/distinfo"
log "generated $portdir/distinfo ($(wc -l < "$portdir/distinfo" | tr -d ' ') lines)"

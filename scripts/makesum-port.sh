#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

origin="${1:-${PORT_ORIGIN:-}}"
target="${2:-ports-latest}"
[ -n "$origin" ] || die "Usage: $0 <category/port> [target]"
[ -n "${PORTS_DIR:-}" ] || die "PORTS_DIR must be set"
[ "$(uname -s)" = "FreeBSD" ] || die "must run on FreeBSD"

ports_branch="$(target_ports_branch "$target" "$PORTS_DIR")"
ptname="$(ports_tree_name "$ports_branch")"

ensure_ci_cache_healthy
ensure_poudriere_host_conf
ensure_ports_tree "$ports_branch" "$ptname"
align_base_tree_to_pkg_repo "$target" "$PORTS_DIR"
base_ports_dir="$(resolve_base_ports_dir "$ptname")"
sync_distfiles_from_host
distfiles_cache="$(resolve_distfiles_cache)"

for pkg_need in jq sqlite3; do
  command -v "$pkg_need" >/dev/null 2>&1 || pkg install -y "$pkg_need"
done

prefetch_vaultbsd_distfiles_for_port "$origin" "$base_ports_dir" "$distfiles_cache" 1

wrkprefix="$(mktemp -d "${TMPDIR:-/tmp}/makesum-wrk.XXXXXX")"
trap 'rm -rf -- "$wrkprefix"' EXIT INT TERM HUP

portdir="${PORTS_DIR}/${origin}"
[ -d "$portdir" ] || die "port directory not found: $portdir"

log "Running make makesum for ${origin} (target=${target}, tree=${ptname}, distdir=${distfiles_cache})"
make -C "$portdir" \
  PORTSDIR="$base_ports_dir" \
  DISTDIR="$distfiles_cache" \
  WRKDIRPREFIX="$wrkprefix" \
  NO_DEPENDS=yes \
  makesum

[ -f "${portdir}/distinfo" ] || die "makesum did not produce ${portdir}/distinfo"
sync_distfiles_to_host || true
log "Updated ${portdir}/distinfo ($(wc -l < "${portdir}/distinfo" | tr -d ' ') lines)"

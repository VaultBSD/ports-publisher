#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

ORIGIN="${1:-${PORT_ORIGIN:-}}"
[ -n "$ORIGIN" ] || die "Usage: $0 <category/port>"
[ -n "${PORTS_DIR:-}" ] || die "PORTS_DIR must be set"

port_dir="${PORTS_DIR}/${ORIGIN}"
[ -d "$port_dir" ] || die "Port directory not found: $port_dir"

ports_branch="${PORTS_BRANCH:-main}"
ptname="$(ports_tree_name "$ports_branch")"
ensure_ports_tree "$ports_branch" "$ptname"
base_ports_dir="$(resolve_base_ports_dir "$ptname")"

log "Running makesum for ${ORIGIN} (PORTSDIR=${base_ports_dir})"
make -C "$port_dir" PORTSDIR="$base_ports_dir" BATCH=yes DISABLE_VULNERABILITIES=yes makesum
[ -f "${port_dir}/distinfo" ] || die "distinfo was not generated for ${ORIGIN}"
log "Updated ${port_dir}/distinfo"

#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

TARGET="${1:-all}"
UPDATE_EXISTING="${UPDATE_EXISTING:-0}"
if [ "${2:-}" = "--update" ] || [ "${1:-}" = "--update" ]; then
  UPDATE_EXISTING=1
  [ "${1:-}" = "--update" ] && TARGET="all"
fi

[ -n "${PORTS_DIR:-}" ] || PORTS_DIR="$(CDPATH='' cd -- "${SCRIPT_DIR}/../../ports" && pwd)"
export PORTS_DIR

[ "$(uname -s)" = "FreeBSD" ] || die "must run on FreeBSD"
[ "$(id -u)" -eq 0 ] || die "must run as root"
command -v poudriere >/dev/null 2>&1 || die "poudriere is not installed"

pkg info -e ccache-static >/dev/null 2>&1 || pkg install -y ccache-static
ensure_ci_cache_healthy
ensure_poudriere_host_conf
sysrc linux_enable=YES >/dev/null || true
service linux start >/dev/null 2>&1 || true

if [ "$TARGET" = "all" ]; then
  targets="$(list_targets "$PORTS_DIR")"
else
  read_target_row "$TARGET" "$PORTS_DIR" >/dev/null
  targets="$TARGET"
fi

seen_trees=""
for t in $targets; do
  jail="$(target_jail "$t" "$PORTS_DIR")"
  base_branch="$(target_base_branch "$t" "$PORTS_DIR")"
  ports_branch="$(target_ports_branch "$t" "$PORTS_DIR")"
  ptname="$(ports_tree_name "$ports_branch")"

  log "=== Setting up target: ${t} (jail=${jail}, base=${base_branch}, tree=${ptname}) ==="
  sync_poudriere_config "$t" "$PORTS_DIR"
  ensure_ports_tree "$ports_branch" "$ptname"
  ensure_target_jail "$jail" "$base_branch"

  if [ "$UPDATE_EXISTING" = "1" ]; then
    case " $seen_trees " in
      *" $ptname "*) ;;
      *)
        log "Updating ports tree '${ptname}'"
        poudriere ports -u -p "$ptname" </dev/null
        seen_trees="${seen_trees} ${ptname}"
        ;;
    esac
  fi

  align_base_tree_to_pkg_repo "$t" "$PORTS_DIR"
done

log "Builder setup complete for target(s): ${TARGET}"

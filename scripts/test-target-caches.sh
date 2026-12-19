#!/bin/sh
# shellcheck shell=dash
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

export CI_CACHE_ROOT="${TMP_ROOT}/ci"
export POUDRIERE_D="${TMP_ROOT}/poudriere.d"
export POUDRIERE_CONF="${TMP_ROOT}/poudriere.conf"
export POUDRIERE_DATA="${TMP_ROOT}/poudriere-data"
export LOCAL_CCACHE_ROOT="${TMP_ROOT}/local-ccache"
export LOCAL_DISTFILES_DIR="${TMP_ROOT}/local-distfiles"
printf 'ZPOOL=zroot\n' > "$POUDRIERE_CONF"

if [ -z "${PORTS_DIR:-}" ]; then
  PORTS_DIR="$(CDPATH='' cd -- "${SCRIPT_DIR}/../../ports" && pwd)"
fi
export PORTS_DIR

# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

targets="$(list_targets "$PORTS_DIR")"
count="$(printf '%s\n' "$targets" | wc -l | tr -d ' ')"
[ "$count" -eq 4 ] || die "Expected 4 targets in targets.conf, got $count"

seen_sets=""
seen_masters=""
seen_ccache=""
seen_pkgs=""
seen_r2=""

assert_unique() {
  local val="$1"
  local list="$2"
  local label="$3"
  case " $list " in
    *" $val "*) die "Duplicate ${label}: ${val}" ;;
  esac
}

for t in $targets; do
  read_target_row "$t" "$PORTS_DIR" >/dev/null
  setname="$(target_set_name "$t")"
  master="$(target_mastername "$t" "$PORTS_DIR")"
  ccache="$(target_ccache_dir "$t")"
  local_ccache="$(target_local_ccache_dir "$t")"
  pkgs="$(target_packages_dir "$t")"
  r2="$(target_r2_prefix "$t" "$PORTS_DIR")"
  kind="$(target_kind "$t" "$PORTS_DIR")"

  assert_unique "$setname" "$seen_sets" "setname"
  assert_unique "$master" "$seen_masters" "mastername"
  assert_unique "$ccache" "$seen_ccache" "ccache_dir"
  assert_unique "$pkgs" "$seen_pkgs" "packages_dir"
  assert_unique "$r2" "$seen_r2" "r2_prefix"

  case "$r2" in
    ports/FreeBSD:15:amd64/"${kind}"/*) ;;
    *) die "Unexpected R2 prefix for ${t} (${kind}): ${r2}" ;;
  esac

  seen_sets="${seen_sets} ${setname}"
  seen_masters="${seen_masters} ${master}"
  seen_ccache="${seen_ccache} ${ccache}"
  seen_pkgs="${seen_pkgs} ${pkgs}"
  seen_r2="${seen_r2} ${r2}"

  sync_poudriere_config "$t" "$PORTS_DIR"
  [ -d "$ccache" ] || die "Missing ccache dir: $ccache"
  [ -f "${ccache}/ccache.conf" ] || die "Missing ccache.conf: ${ccache}/ccache.conf"
  [ -d "$local_ccache" ] || die "Missing local ccache dir: $local_ccache"
  [ -f "${local_ccache}/ccache.conf" ] || die "Missing local ccache.conf: ${local_ccache}/ccache.conf"
  [ -d "${pkgs}/All" ] || die "Missing packages/All dir: ${pkgs}/All"
  [ -d "$(target_packagesite_dir "$t")" ] || die "Missing packagesite dir for $t"

  conf_file="${POUDRIERE_D}/${setname}-poudriere.conf"
  [ -f "$conf_file" ] || die "Missing ${conf_file}"
  grep -qx "CCACHE_DIR=${local_ccache}" "$conf_file" || die "Missing CCACHE_DIR in ${conf_file}"
  grep -qx "DISTFILES_CACHE=${LOCAL_DISTFILES_DIR}" "$conf_file" || die "Missing DISTFILES_CACHE in ${conf_file}"

  plist_count="$(print_pkglist "$t" "$PORTS_DIR" | wc -l | tr -d ' ')"
  if [ "$kind" = "kmods" ]; then
    [ "$plist_count" -eq 9 ] || die "Expected 9 kmod ports for ${t}, got ${plist_count}"
  else
    [ "$plist_count" -eq 36 ] || die "Expected 36 ports for ${t}, got ${plist_count}"
  fi
done

spec_rel="$(resolve_freebsd_sets_spec "releng/15.2")"
[ "${spec_rel%% *}" = "15.2-RELEASE" ] || die "Unexpected releng/15.2 version: $spec_rel"

spec_st="$(resolve_freebsd_sets_spec "stable/15")"
case "${spec_st%% *}" in
  15*-STABLE) ;;
  *) die "Unexpected stable/15 version: $spec_st" ;;
esac

log "All target cache isolation tests passed (${count} targets)"

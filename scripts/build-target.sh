#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

TARGET="${1:-${TARGET:-}}"
[ -n "$TARGET" ] || die "Usage: $0 <target>"
[ -n "${PORTS_DIR:-}" ] || die "PORTS_DIR must be set"

read_target_row "$TARGET" "$PORTS_DIR" >/dev/null
kind="$(target_kind "$TARGET" "$PORTS_DIR")"
jail="$(target_jail "$TARGET" "$PORTS_DIR")"
base_branch="$(target_base_branch "$TARGET" "$PORTS_DIR")"
ports_branch="$(target_ports_branch "$TARGET" "$PORTS_DIR")"
ptname="$(ports_tree_name "$ports_branch")"
setname="$(target_set_name "$TARGET")"
mastername="$(target_mastername "$TARGET" "$PORTS_DIR")"

ensure_poudriere_host_conf
sync_poudriere_config "$TARGET" "$PORTS_DIR"
ensure_target_jail "$jail" "$base_branch"
ensure_ports_tree "$ports_branch" "$ptname"
ensure_overlay_tree "$PORTS_DIR"
align_base_tree_to_pkg_repo "$TARGET" "$PORTS_DIR"

pkglist_file="${PKG_LIST:-${PORTS_DIR}/poudriere/pkglist.${kind}}"
if [ ! -f "$pkglist_file" ] && [ -f "${PORTS_DIR}/poudriere/pkglist.txt" ]; then
  pkglist_file="${PORTS_DIR}/poudriere/pkglist.txt"
fi
[ -f "$pkglist_file" ] || die "Package list not found: $pkglist_file"

build_list="$(mktemp)"
trap 'rm -f "$build_list"' EXIT
if [ -n "${PORT_FILTER:-}" ]; then
  printf '%s\n' "$PORT_FILTER" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' > "$build_list"
else
  awk '!/^[[:space:]]*(#|$)/ { print $1 }' "$pkglist_file" > "$build_list"
fi
[ -s "$build_list" ] || die "Resolved build package list is empty"

while IFS= read -r origin; do
  prefetch_vaultbsd_distfiles_for_port "$origin" "$PORTS_DIR"
done < "$build_list"

log "Building target=${TARGET} (jail=${jail}, tree=${ptname}, set=${setname}, overlay=${OVERLAY_NAME}, mastername=${mastername})"
poudriere bulk -j "$jail" -p "$ptname" -z "$setname" -O "$OVERLAY_NAME" -f "$build_list"

pkg_src="${POUDRIERE_DATA}/packages/${mastername}"
[ -d "${pkg_src}/All" ] || die "Expected poudriere packages dir missing: ${pkg_src}/All"

if [ -n "${PKG_SIGNING_KEY_FILE:-}" ] && [ -f "${PKG_SIGNING_KEY_FILE}" ]; then
  log "Signing pkg repository in ${pkg_src}"
  pkg repo "$pkg_src" "$PKG_SIGNING_KEY_FILE"
fi

target_pkg_dir="$(target_packages_dir "$TARGET")"
target_site_dir="$(target_packagesite_dir "$TARGET")"
ensure_target_cache_dirs "$TARGET"

log "Syncing ${pkg_src} -> ${target_pkg_dir}"
rsync -a --delete "${pkg_src}/" "${target_pkg_dir}/"

for f in meta.conf meta.txz packagesite.pkg packagesite.txz data.pkg data.txz; do
  if [ -f "${pkg_src}/${f}" ]; then
    cp -f "${pkg_src}/${f}" "${target_site_dir}/${f}"
  fi
done

pkg_count="$(find "${target_pkg_dir}/All" -maxdepth 1 -name '*.pkg' | wc -l | tr -d ' ')"
log "Target ${TARGET} build complete (${pkg_count} packages cached at ${target_pkg_dir})"

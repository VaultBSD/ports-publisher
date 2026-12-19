#!/bin/sh
# Build one target with poudriere, collect only the VaultBSD packages, sign the
# repository catalogue with ML-DSA-87, and sync to per-target host cache.
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

TARGET="${1:-${TARGET:-}}"
[ -n "$TARGET" ] || die "Usage: $0 <target>"
[ -n "${PORTS_DIR:-}" ] || die "PORTS_DIR must be set"
: "${PKG_SIGNING_KEY_FILE:?PKG_SIGNING_KEY_FILE is not set}"
[ -f "$PKG_SIGNING_KEY_FILE" ] || die "signing key file not found: $PKG_SIGNING_KEY_FILE"
[ "$(uname -s)" = "FreeBSD" ] || die "must run on FreeBSD"

read_target_row "$TARGET" "$PORTS_DIR" >/dev/null
jail="$(target_jail "$TARGET" "$PORTS_DIR")"
base_branch="$(target_base_branch "$TARGET" "$PORTS_DIR")"
ports_branch="$(target_ports_branch "$TARGET" "$PORTS_DIR")"
pkg_repo="$(target_pkg_repo "$TARGET" "$PORTS_DIR")"
ptname="$(ports_tree_name "$ports_branch")"
setname="$(target_set_name "$TARGET")"
mastername="$(target_mastername "$TARGET" "$PORTS_DIR")"
align_base_tree="${ALIGN_BASE_TREE:-${ALIGN_PORTS_TO_PKG_REPO:-1}}"

work="work/${TARGET}"
repo="${work}/repo"
rm -rf -- "$work"
mkdir -p "${repo}/All"

ensure_ci_cache_healthy
ensure_poudriere_host_conf
sync_poudriere_config "$TARGET" "$PORTS_DIR"
ensure_ports_tree "$ports_branch" "$ptname"
ensure_target_jail "$jail" "$base_branch"

if [ "${REFRESH_JAILS:-0}" = "1" ] && [ "$align_base_tree" != "1" ]; then
  log "Updating ports tree ${ptname}"
  poudriere ports -u -p "$ptname" </dev/null
fi

align_base_tree_to_pkg_repo "$TARGET" "$PORTS_DIR"
ensure_overlay_tree "$PORTS_DIR"

list="${work}/pkglist"
print_pkglist "$TARGET" "$PORTS_DIR" > "$list"
[ -s "$list" ] || die "no ports configured for target $TARGET"

pkgdir="${POUDRIERE_DATA}/packages/${mastername}"
target_pkg_dir="$(target_packages_dir "$TARGET")"
ensure_target_cache_dirs "$TARGET"
if [ -L "${pkgdir}/All" ] && [ ! -e "${pkgdir}/All" ]; then
  rm -f -- "${pkgdir}/All"
elif [ -d "${pkgdir}/All" ] && [ ! -L "${pkgdir}/All" ]; then
  rm -rf -- "${pkgdir}/All"
fi

if [ -n "${SEED_DIR:-}" ] && [ -d "$SEED_DIR" ]; then
  seeded=0
  for spkg in "$SEED_DIR"/*.pkg; do
    [ -e "$spkg" ] || continue
    cp -p -- "$spkg" "${target_pkg_dir}/All/"
    seeded=$((seeded + 1))
  done
  log "Seeded $seeded packages from $SEED_DIR into ${target_pkg_dir}/All"
fi

cached_seeded=0
for cpkg in "${target_pkg_dir}/All"/*.pkg; do
  [ -e "$cpkg" ] || continue
  if [ ! -e "${pkgdir}/All" ]; then
    mkdir -p "${pkgdir}/.real_seed/All"
    ln -sfn .real_seed "${pkgdir}/.latest"
    ln -sfn .latest/All "${pkgdir}/All"
  fi
  bname="$(basename -- "$cpkg")"
  if [ ! -e "${pkgdir}/All/${bname}" ]; then
    cp -p -- "$cpkg" "${pkgdir}/All/${bname}"
    cached_seeded=$((cached_seeded + 1))
  fi
done
[ "$cached_seeded" -gt 0 ] && log "Seeded $cached_seeded host-cached packages into ${pkgdir}/All"

sync_distfiles_from_host
if [ -n "${PORTS_REPO_TOKEN:-}" ]; then
  base_ports_dir="$(resolve_base_ports_dir "$ptname")"
  distfiles_cache="$(resolve_distfiles_cache)"
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    prefetch_vaultbsd_distfiles_for_port "$item" "$base_ports_dir" "$distfiles_cache" 0
  done < "$list"
fi

host_ccache_dir="$(target_ccache_dir "$TARGET")"
ccache_dir="$(target_local_ccache_dir "$TARGET")"
mkdir -p "$host_ccache_dir" "$ccache_dir"
if [ -z "$(find "$ccache_dir" -mindepth 2 -maxdepth 3 -type f ! -name 'ccache.conf' 2>/dev/null | head -n 1)" ]; then
  if [ -s "${host_ccache_dir}/ccache.tar" ]; then
    log "Restoring ccache ${host_ccache_dir}/ccache.tar -> ${ccache_dir}/"
    tar -xf "${host_ccache_dir}/ccache.tar" -C "$ccache_dir"
  elif [ -n "$(find "$host_ccache_dir" -mindepth 2 -maxdepth 3 -type f ! -name 'ccache.conf' 2>/dev/null | head -n 1)" ]; then
    log "Restoring ccache ${host_ccache_dir}/ -> ${ccache_dir}/"
    rsync -a "${host_ccache_dir}/" "${ccache_dir}/"
  fi
fi
if command -v ccache >/dev/null 2>&1 && [ -d "$ccache_dir" ]; then
  log "ccache stats before build (${ccache_dir}):"
  CCACHE_DIR="$ccache_dir" ccache -s || true
fi

if jls -n -j "$mastername" >/dev/null 2>&1; then
  log "Killing leftover poudriere jail ${mastername}"
  poudriere jail -k -j "$jail" -p "$ptname" -z "$setname" </dev/null || jail -r "$mastername" || true
fi
rm -rf -- "${pkgdir}/.building"

if sh -e -c '
  [ -f "'"$POUDRIERE_CONF"'" ] && . "'"$POUDRIERE_CONF"'"
  [ -f "'"$POUDRIERE_D"'/poudriere.conf" ] && . "'"$POUDRIERE_D"'/poudriere.conf"
  [ -z "${NOLINUX:-}" ]
'; then
  kldstat -q -m linux64elf >/dev/null 2>&1 || kldload linux64 >/dev/null 2>&1 || true
fi

log "Building $(wc -l < "$list" | tr -d ' ') origins for ${TARGET} (jail=${jail}, tree=${ptname}, set=${setname}, mastername=${mastername}, deps=${pkg_repo})"

HEARTBEAT_SECONDS="${HEARTBEAT_SECONDS:-300}"
build_start="$(date +%s)"
rc=0

hb_emit() {
  now="$(date +%s)"
  elapsed=$((now - build_start))
  h=$((elapsed / 3600))
  m=$(((elapsed % 3600) / 60))
  s=$((elapsed % 60))
  hb_hms="$(printf '%02d:%02d:%02d' "$h" "$m" "$s")"
  hb_procs="$(pgrep -f 'cc|c\+\+|clang|rustc|cargo|ninja|cmake' 2>/dev/null | wc -l | tr -d ' ')"
  hb_top="$(ps -axo pcpu=,etime=,command= 2>/dev/null | sort -rn | head -3 | cut -c1-140 | tr '\n' ';' | sed 's/;$//')"
  hb_load="$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}')"
  hb_cc="n/a"
  if command -v ccache >/dev/null 2>&1 && [ -d "$ccache_dir" ]; then
    hb_cc="$(CCACHE_DIR="$ccache_dir" ccache -s 2>/dev/null | grep -E 'Hits:|Misses:|hit rate' | tr -s ' ' | tr '\n' ';')" || true
  fi
  hb_root="${POUDRIERE_DATA}/logs/bulk/${mastername}"
  hb_recent="$(find "$hb_root" -xdev -type f -mmin "-$(( (HEARTBEAT_SECONDS + 59) / 60 ))" 2>/dev/null | head -20 || true)"
  log "heartbeat ${hb_hms} elapsed | build_procs=${hb_procs:-0} | load:${hb_load:-?} | ccache:{${hb_cc:-n/a}} | top: ${hb_top:-none}"
  if [ -n "$hb_recent" ]; then
    # shellcheck disable=SC2086
    hb_latest="$(ls -t $hb_recent 2>/dev/null | head -1 || true)"
    if [ -n "$hb_latest" ]; then
      echo "--- heartbeat: tail of $hb_latest"
      tail -n 4 "$hb_latest" 2>/dev/null | sed 's/^/    | /' || true
    fi
  fi
}

poudriere bulk -j "$jail" -p "$ptname" -z "$setname" -O "$OVERLAY_NAME" -b "$pkg_repo" -f "$list" </dev/null &
bulk_pid=$!

hb_pid=""
if [ "${HEARTBEAT_SECONDS:-0}" -gt 0 ] 2>/dev/null; then
  hb_emit || true
  (
    while :; do
      sleep "$HEARTBEAT_SECONDS" || break
      kill -0 "$bulk_pid" 2>/dev/null || break
      hb_emit || true
    done
  ) &
  hb_pid=$!
fi

wait "$bulk_pid" || rc=$?
if [ -n "$hb_pid" ]; then
  kill "$hb_pid" 2>/dev/null || true
  wait "$hb_pid" 2>/dev/null || true
fi
build_end="$(date +%s)"
build_elapsed=$((build_end - build_start))
log "poudriere bulk exit code: $rc (${build_elapsed}s)"

log "Persisting ccache ${ccache_dir} -> ${host_ccache_dir}/ccache.tar"
if tar -cf "${host_ccache_dir}/ccache.tar.tmp" -C "$ccache_dir" .; then
  mv -f "${host_ccache_dir}/ccache.tar.tmp" "${host_ccache_dir}/ccache.tar"
else
  rm -f "${host_ccache_dir}/ccache.tar.tmp" || true
fi
CCACHE_DIR="$ccache_dir" ccache -s > "${host_ccache_dir}/ccache.stats.txt" 2>/dev/null || true
log "Persisting distfiles -> $(ci_cache_root)/distfiles/"
sync_distfiles_to_host || true

if [ "$rc" -ne 0 ]; then
  err_dir="${POUDRIERE_DATA}/logs/bulk/${mastername}/latest/logs/errors"
  if [ -d "$err_dir" ]; then
    esc="$(printf '\033')"
    for err_log in "$err_dir"/*.log; do
      [ -f "$err_log" ] || continue
      echo "::warning::Errors from $(basename -- "$err_log")"
      sed "s/${esc}\\[[0-9;]*[A-Za-z]//g" "$err_log" | tail -n 120 || true
    done
  fi
fi

ccache_summary=""
if command -v ccache >/dev/null 2>&1 && [ -d "$ccache_dir" ]; then
  log "ccache stats after build (${ccache_dir}):"
  ccache_summary="$(CCACHE_DIR="$ccache_dir" ccache -s 2>/dev/null || true)"
  printf '%s\n' "$ccache_summary"
fi

[ -d "${pkgdir}/All" ] || die "poudriere package dir not found: ${pkgdir}/All"
sed 's/@.*//' "$list" | sort -u > "${work}/expected.origins"
sort -u "$list" > "${work}/expected.items"
: > "${work}/found.items"
for f in "${pkgdir}"/All/*.pkg; do
  [ -e "$f" ] || continue
  origin="$(pkg query -F "$f" '%o')"
  if grep -qx -- "$origin" "${work}/expected.origins"; then
    cp -pL -- "$f" "${repo}/All/"
    echo "$origin" >> "${work}/found.items"
    flv="$(pkg query -F "$f" '%At:%Av' | awk -F: '$1 == "flavor" { print $2; exit }')"
    if [ -n "$flv" ]; then
      echo "${origin}@${flv}" >> "${work}/found.items"
    fi
  fi
done
sort -u "${work}/found.items" -o "${work}/found.items"

missing="$(comm -23 "${work}/expected.items" "${work}/found.items" || true)"
if [ -n "$missing" ]; then
  echo "::warning::No package built for target ${TARGET}: $(echo "$missing" | tr '\n' ' ')"
fi
if [ "$rc" -ne 0 ] || [ -n "$missing" ]; then
  if [ "${ALLOW_PARTIAL:-0}" != "1" ]; then
    die "target ${TARGET} incomplete (bulk rc=$rc, missing: $(echo "$missing" | tr '\n' ' '))"
  fi
fi

npkgs="$(find "${repo}/All" -maxdepth 1 -type f | wc -l | tr -d ' ')"
[ "$npkgs" -gt 0 ] || die "no VaultBSD packages were built for ${TARGET}"

log "Signing catalogue with ML-DSA-87 (${npkgs} packages)"
pkg repo "$repo" "mldsa:${PKG_SIGNING_KEY_FILE}"
for required in meta.conf data.pkg packagesite.pkg; do
  [ -f "${repo}/${required}" ] || die "missing ${repo}/${required} after pkg repo"
done

if [ -z "${PORT_FILTER:-}" ]; then
  log "Syncing signed repository ${repo}/ -> ${target_pkg_dir}/"
  rsync -a --delete "${repo}/" "${target_pkg_dir}/"
else
  log "PORT_FILTER set: copying filtered packages into ${target_pkg_dir}/All without deleting existing cache"
  cp -p -- "${repo}/All/"*.pkg "${target_pkg_dir}/All/"
fi

{
  echo "### Target \`${TARGET}\` (${npkgs} packages, ${build_elapsed}s)"
  find "${repo}/All" -maxdepth 1 -type f -exec basename {} \; | sort | sed 's/^/- `/; s/$/`/'
  if [ -n "$ccache_summary" ]; then
    echo ""
    echo "<details><summary>ccache stats (${ccache_dir})</summary>"
    echo ""
    echo '```text'
    printf '%s\n' "$ccache_summary"
    echo '```'
    echo "</details>"
  fi
} > "${work}/SUMMARY.md"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -w "$(dirname -- "$GITHUB_STEP_SUMMARY")" ]; then
  cat "${work}/SUMMARY.md" >> "$GITHUB_STEP_SUMMARY"
fi

#!/bin/sh
# Build one target with poudriere, collect only the VaultBSD packages and sign
# the repository catalogue with ML-DSA-87.
#
# Usage: PORTS_DIR=... PKG_SIGNING_KEY_FILE=... scripts/build-target.sh <target>
#
# Environment:
#   PORTS_DIR            checkout of VaultBSD/ports (required)
#   PKG_SIGNING_KEY_FILE ML-DSA-87 private key (PEM) used by `pkg repo` (required)
#   AUTO_SETUP_BUILDER=1 create host conf, base ports tree and target jail if missing
#   SEED_DIR             optional directory of pre-built *.pkg files (e.g. synced from R2)
#   REFRESH_JAILS=1      update the base ports tree and the jail first
#   ALIGN_BASE_TREE=1    align base ports tree git HEAD to pkg.FreeBSD.org packagesite (default 1; also honors ALIGN_PORTS_TO_PKG_REPO)
#   ALLOW_PARTIAL=1      do not fail if some listed ports failed / are missing
#   HEARTBEAT_SECONDS    progress heartbeat interval during bulk (default 300; 0 disables)
#   POUDRIERE_DATA       poudriere data dir (default /usr/local/poudriere/data)
#
# Output: work/<target>/repo/{All/*.pkg,meta.conf,data.pkg,packagesite.pkg}
set -eu
. "$(dirname -- "$0")/lib.sh"
require_ports_dir
cd "$ROOT"

target=${1:?Usage: build-target.sh <target>}
: "${PKG_SIGNING_KEY_FILE:?PKG_SIGNING_KEY_FILE is not set}"
[ -f "$PKG_SIGNING_KEY_FILE" ] || die "signing key file not found"
[ "$(uname -s)" = FreeBSD ] || die "must run on FreeBSD"

jail=$(target_jail "$target")
src=$(target_src_branch "$target")
pb=$(target_ports_branch "$target")
tree=$(ports_tree_name "$pb")
fetch_branch=$(pkg_fetch_branch "$target")

work="work/$target"
repo="$work/repo"
rm -rf -- "$work"
mkdir -p "$repo/All"

align_base_tree=${ALIGN_BASE_TREE:-${ALIGN_PORTS_TO_PKG_REPO:-1}}

if [ "${AUTO_SETUP_BUILDER:-0}" = 1 ]; then
  ensure_poudriere_host_conf
  ensure_ports_tree "$tree" "$pb"
  ensure_target_jail "$jail" "$src"
fi

sync_poudriere_config "$jail"

# --- refresh (optional) -----------------------------------------------------
if [ "${REFRESH_JAILS:-0}" = 1 ]; then
  if [ "$align_base_tree" != 1 ]; then
    log "updating ports tree $tree"
    poudriere ports -u -p "$tree" </dev/null
  fi
  log "updating jail $jail"
  poudriere jail -u -j "$jail" </dev/null
fi

# --- shared path resolvers & binary-repo base-tree alignment ------------------
align_base_tree_to_pkg_repo "$jail" "$tree" "$fetch_branch" "$src"

# --- overlay: this ports checkout layered on top of the base tree -----------
if poudriere ports -l -q </dev/null 2>/dev/null | awk '{print $1}' | grep -qx "$OVERLAY_NAME"; then
  poudriere ports -d -k -y -p "$OVERLAY_NAME" </dev/null
fi
poudriere ports -c -p "$OVERLAY_NAME" -m null -M "$PORTS_DIR" </dev/null

# --- build list ---------------------------------------------------------------
list="$work/pkglist"
print_pkglist "$target" > "$list"
[ -s "$list" ] || die "no ports configured for target $target"

# --- seed existing packages (e.g. from R2) into poudriere incremental cache ---
pkgdir="$POUDRIERE_DATA/packages/${jail}-${tree}"
if [ -n "${SEED_DIR:-}" ] && [ -d "$SEED_DIR" ]; then
  mkdir -p "$pkgdir/All"
  seeded=0
  for spkg in "$SEED_DIR"/*.pkg; do
    [ -e "$spkg" ] || continue
    mv -f -- "$spkg" "$pkgdir/All/"
    seeded=$((seeded + 1))
  done
  log "seeded $seeded existing packages from $SEED_DIR into $pkgdir/All"
fi

# --- pre-fetch VaultBSD GitHub distfiles (private repos need PORTS_REPO_TOKEN)
prefetch_vaultbsd_distfiles() {
  [ -n "${PORTS_REPO_TOKEN:-}" ] || return 0
  base_ports_dir=$(resolve_base_ports_dir "$tree")
  distfiles_cache=$(resolve_distfiles_cache)

  while IFS= read -r item; do
    [ -n "$item" ] || continue
    prefetch_vaultbsd_distfiles_for_port "$item" "$base_ports_dir" "$distfiles_cache" 0
  done < "$list"
}

prefetch_vaultbsd_distfiles

log "building $(wc -l < "$list" | tr -d ' ') origins for $target (jail $jail, tree $tree, deps from pkg '$fetch_branch')"

if command -v ccache >/dev/null 2>&1 && [ -d /var/cache/ccache ]; then
  log "ccache stats before build:"
  CCACHE_DIR=/var/cache/ccache ccache -s || true
fi

# Clean up any stale running jail left behind by a previously crashed/interrupted run.
if jls -n -j "${jail}-${tree}" >/dev/null 2>&1; then
  log "killing leftover poudriere jail ${jail}-${tree}"
  poudriere jail -k -j "$jail" -p "$tree" </dev/null || jail -r "${jail}-${tree}" || true
fi

# Drop any leftover uncommitted .building state from a previously cancelled/crashed
# run so stale packages cannot poison -b dependency checks while keeping committed All/.
rm -rf -- "$pkgdir/.building"

if sh -e -c '
  [ -f /usr/local/etc/poudriere.conf ] && . /usr/local/etc/poudriere.conf
  [ -f /usr/local/etc/poudriere.d/poudriere.conf ] && . /usr/local/etc/poudriere.d/poudriere.conf
  [ -z "${NOLINUX:-}" ]
'; then
  kldstat -q -m linux64elf >/dev/null 2>&1 || service linux onestart >/dev/null 2>&1 || true
fi

build_start=$(date +%s)
rc=0

HEARTBEAT_SECONDS=${HEARTBEAT_SECONDS:-300}

hb_emit() {
  hb_now=$(date +%s)
  hb_elapsed=$((hb_now - build_start))
  hb_hms=$(printf '%02d:%02d:%02d' $((hb_elapsed / 3600)) $((hb_elapsed % 3600 / 60)) $((hb_elapsed % 60)))
  # shellcheck disable=SC2009
  hb_procs=$(ps -axo command= | grep -Ec '([c]c1plus|[c]lang[0-9.]*|[n]inja|[l]d\.bfd|[r]ustc|[c]argo|[n]ode|[p]npm|[y]arn)' || true)
  hb_top=$(ps -axo pcpu=,etime=,command= | sort -rn | head -3 | cut -c1-150 | tr '\n' ';' | sed 's/;$//')
  hb_load=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}')
  hb_cc="n/a"
  if command -v ccache >/dev/null 2>&1 && [ -d /var/cache/ccache ]; then
    hb_cc=$(CCACHE_DIR=/var/cache/ccache ccache -s 2>/dev/null | grep -E 'Hits:|Misses:|hit rate' | tr -s ' ' | tr '\n' ';') || true
  fi
  hb_root="$POUDRIERE_DATA/logs/bulk/${jail}-${tree}"
  hb_recent=$(find "$hb_root" -xdev -type f -mmin "-$(( (HEARTBEAT_SECONDS + 59) / 60 ))" 2>/dev/null | head -20 || true)
  log "heartbeat ${hb_hms} elapsed | build_procs=${hb_procs:-0} | load:${hb_load:-?} | ccache:{${hb_cc:-n/a}} | top: ${hb_top:-none}"
  if [ -n "$hb_recent" ]; then
    hb_latest=$(printf '%s\n' "$hb_recent" | xargs ls -t 2>/dev/null | head -1 || true)
    if [ -n "$hb_latest" ]; then
      echo "--- heartbeat: tail of $hb_latest"
      tail -n 4 "$hb_latest" 2>/dev/null | sed 's/^/    | /' || true
    fi
  fi
}

poudriere bulk -j "$jail" -p "$tree" -O "$OVERLAY_NAME" -b "$fetch_branch" -f "$list" </dev/null &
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
build_end=$(date +%s)
build_elapsed=$((build_end - build_start))
log "poudriere bulk exit code: $rc (${build_elapsed}s)"

if [ "$rc" -ne 0 ]; then
  err_dir="$POUDRIERE_DATA/logs/bulk/${jail}-${tree}/latest/logs/errors"
  if [ -d "$err_dir" ]; then
    esc=$(printf '\033')
    for err_log in "$err_dir"/*.log; do
      [ -f "$err_log" ] || continue
      echo "::warning::Errors from $(basename -- "$err_log")"
      sed "s/${esc}\\[[0-9;]*[A-Za-z]//g" "$err_log" | \
        grep -n -C 4 -E '(^(error(\[E[0-9]+\])?:|ERROR:|FAILED:|Caused by:|fatal error:|ld(\.lld)?: error:|Assertion .* failed|Killed|No space left|Cannot allocate|could not compile|panicked at)|signal: [0-9]+|SIGKILL|Out of memory)' | \
        tail -n 120 || true
      echo "::warning::Tail of $(basename -- "$err_log") (excluding cargo:rerun-if-changed & jemalloc THP)"
      sed "s/${esc}\\[[0-9;]*[A-Za-z]//g" "$err_log" | \
        grep -v -E 'cargo:rerun-if-changed=|<jemalloc>: No THP support' | \
        tail -n 200 || true
    done
  fi
fi

ccache_summary=""
if command -v ccache >/dev/null 2>&1 && [ -d /var/cache/ccache ]; then
  log "ccache stats after build:"
  ccache_summary=$(CCACHE_DIR=/var/cache/ccache ccache -s 2>/dev/null || true)
  printf '%s\n' "$ccache_summary"
fi

# --- collect VaultBSD packages only (everything else comes from FreeBSD) ----
[ -d "$pkgdir/All" ] || die "poudriere package dir not found: $pkgdir/All"

sed 's/@.*//' "$list" | sort -u > "$work/expected.origins"
: > "$work/found.origins"
for f in "$pkgdir"/All/*.pkg; do
  [ -e "$f" ] || continue
  origin=$(pkg query -F "$f" '%o')
  if grep -qx -- "$origin" "$work/expected.origins"; then
    cp -pL -- "$f" "$repo/All/"
    echo "$origin" >> "$work/found.origins"
  fi
done
sort -u "$work/found.origins" -o "$work/found.origins"

missing=$(comm -23 "$work/expected.origins" "$work/found.origins" || true)
if [ -n "$missing" ]; then
  echo "::warning::No package built for target $target: $(echo "$missing" | tr '\n' ' ')"
fi
if [ "$rc" -ne 0 ] || [ -n "$missing" ]; then
  if [ "${ALLOW_PARTIAL:-0}" != 1 ]; then
    die "target $target incomplete (bulk rc=$rc, missing: $(echo "$missing" | tr '\n' ' ')); set allow_partial to publish anyway"
  fi
fi

npkgs=$(find "$repo/All" -maxdepth 1 -type f | wc -l | tr -d ' ')
[ "$npkgs" -gt 0 ] || die "no VaultBSD packages were built for $target"

# --- sign the catalogue --------------------------------------------------------
log "signing catalogue with ML-DSA-87 ($npkgs packages)"
pkg repo "$repo" "mldsa:$PKG_SIGNING_KEY_FILE"
ls -la "$repo"
for required in meta.conf data.pkg packagesite.pkg; do
  [ -f "$repo/$required" ] || die "missing $repo/$required after pkg repo"
done

{
  echo "### Target \`$target/amd64\` ($npkgs packages, ${build_elapsed}s)"
  find "$repo/All" -maxdepth 1 -type f -exec basename {} \; | sort | sed 's/^/- `/; s/$/`/'
  if [ -n "$ccache_summary" ]; then
    echo ""
    echo "<details><summary>ccache stats</summary>"
    echo ""
    echo '```text'
    printf '%s\n' "$ccache_summary"
    echo '```'
    echo "</details>"
  fi
} > "$work/SUMMARY.md"

if [ "${AUTO_SETUP_BUILDER:-0}" != 1 ] && [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -w "$(dirname -- "$GITHUB_STEP_SUMMARY")" ]; then
  cat "$work/SUMMARY.md" >> "$GITHUB_STEP_SUMMARY"
fi

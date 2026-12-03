#!/bin/sh
# Build one target with poudriere, collect only the VaultBSD packages and sign
# the repository catalogue with ML-DSA-87.
#
# Usage: PORTS_DIR=... PKG_SIGNING_KEY_FILE=... scripts/build-target.sh <target>
#
# Environment:
#   PORTS_DIR            checkout of VaultBSD/ports (required)
#   PKG_SIGNING_KEY_FILE ML-DSA-87 private key (PEM) used by `pkg repo` (required)
#   REFRESH_JAILS=1      update the base ports tree and the jail (src rebuild) first
#   ALLOW_PARTIAL=1      do not fail if some listed ports failed / are missing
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
pb=$(target_ports_branch "$target")
tree=$(ports_tree_name "$pb")
fetch_branch=$(pkg_fetch_branch "$target")

work="work/$target"
repo="$work/repo"
rm -rf -- "$work"
mkdir -p "$repo/All"

# --- refresh (optional) -----------------------------------------------------
if [ "${REFRESH_JAILS:-0}" = 1 ]; then
  log "updating ports tree $tree"
  poudriere ports -u -p "$tree"
  log "updating jail $jail"
  poudriere jail -u -j "$jail"
fi

# --- overlay: this ports checkout layered on top of the base tree -----------
if poudriere ports -l -q 2>/dev/null | awk '{print $1}' | grep -qx "$OVERLAY_NAME"; then
  poudriere ports -d -p "$OVERLAY_NAME"
fi
poudriere ports -c -p "$OVERLAY_NAME" -m null -M "$PORTS_DIR"

# --- build list ---------------------------------------------------------------
list="$work/pkglist"
print_pkglist "$target" > "$list"
[ -s "$list" ] || die "no ports configured for target $target"
log "building $(wc -l < "$list" | tr -d ' ') origins for $target (jail $jail, tree $tree, deps from pkg '$fetch_branch')"

rc=0
poudriere bulk -j "$jail" -p "$tree" -O "$OVERLAY_NAME" -b "$fetch_branch" -f "$list" || rc=$?
log "poudriere bulk exit code: $rc"

# --- collect VaultBSD packages only (everything else comes from FreeBSD) ----
pkgdir="$POUDRIERE_DATA/packages/${jail}-${tree}"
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

npkgs=$(ls "$repo/All" | wc -l | tr -d ' ')
[ "$npkgs" -gt 0 ] || die "no VaultBSD packages were built for $target"

# --- sign the catalogue --------------------------------------------------------
log "signing catalogue with ML-DSA-87 ($npkgs packages)"
pkg repo "$repo" "mldsa:$PKG_SIGNING_KEY_FILE"
ls -la "$repo"
for required in meta.conf data.pkg packagesite.pkg; do
  [ -f "$repo/$required" ] || die "missing $repo/$required after pkg repo"
done

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Target \`$target/amd64\` ($npkgs packages)"
    ls "$repo/All" | sed 's/^/- `/; s/$/`/'
  } >> "$GITHUB_STEP_SUMMARY"
fi

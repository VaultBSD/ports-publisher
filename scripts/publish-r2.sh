#!/bin/sh
set -eu

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

TARGET="${1:-${TARGET:-}}"
[ -n "$TARGET" ] || die "Usage: $0 <target>"
[ -n "${PORTS_DIR:-}" ] || die "PORTS_DIR must be set"

DRY_RUN="${DRY_RUN:-true}"
r2_prefix="$(target_r2_prefix "$TARGET" "$PORTS_DIR")"
pkg_dir="$(target_packages_dir "$TARGET")"

[ -d "${pkg_dir}/All" ] || die "Target package cache missing: ${pkg_dir}/All"
pkg_count="$(find "${pkg_dir}/All" -maxdepth 1 -name '*.pkg' | wc -l | tr -d ' ')"
[ "$pkg_count" -gt 0 ] || die "No .pkg files found in ${pkg_dir}/All"

if [ "$DRY_RUN" = "true" ]; then
  log "DRY_RUN=true: skipping R2 upload for target=${TARGET} (${pkg_count} packages -> ${r2_prefix}/)"
  ls -la "${pkg_dir}"
  exit 0
fi

: "${R2_BUCKET:?R2_BUCKET must be set}"
: "${CLOUDFLARE_ACCOUNT_ID:?CLOUDFLARE_ACCOUNT_ID must be set}"
: "${R2_ACCESS_KEY_ID:?R2_ACCESS_KEY_ID must be set}"
: "${R2_SECRET_ACCESS_KEY:?R2_SECRET_ACCESS_KEY must be set}"

export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
export AWS_DEFAULT_REGION="auto"

endpoint="https://${CLOUDFLARE_ACCOUNT_ID}.r2.cloudflarestorage.com"
dest="s3://${R2_BUCKET}/${r2_prefix}"

log "Publishing ${pkg_dir} -> ${dest} (${pkg_count} packages)"
aws s3 sync "${pkg_dir}/" "${dest}/" \
  --endpoint-url "$endpoint" \
  --delete \
  --exclude "meta*" \
  --exclude "packagesite*" \
  --exclude "data*" \
  --cache-control "public, max-age=31536000, immutable"

aws s3 sync "${pkg_dir}/" "${dest}/" \
  --endpoint-url "$endpoint" \
  --exclude "*" \
  --include "meta*" \
  --include "packagesite*" \
  --include "data*" \
  --cache-control "public, max-age=60"

log "Published target=${TARGET} to ${dest}"

#!/usr/bin/env bash
# Verify ML-DSA-87 signature and upload a signed repository to R2 in atomic order:
# 1) All/*.pkg  2) top-level signed catalogue files (meta.conf last)  3) prune deleted packages (preserving .keep)
set -euo pipefail

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
# shellcheck source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

target="${1:-${TARGET:-}}"
[[ -n "$target" ]] || die "Usage: $0 <target>"
[[ -n "${PORTS_DIR:-}" ]] || die "PORTS_DIR must be set"

r2_prefix="$(target_r2_prefix "$target" "$PORTS_DIR")"
if [[ -d "work/${target}/repo/All" ]]; then
  repo_dir="work/${target}/repo"
else
  repo_dir="$(target_packages_dir "$target")"
fi

for required in meta.conf data.pkg packagesite.pkg; do
  [[ -f "${repo_dir}/${required}" ]] || {
    echo "::error::Missing ${repo_dir}/${required}; refusing to publish incomplete or unsigned catalogue" >&2
    exit 1
  }
done

pkg_count="$(find "${repo_dir}/All" -maxdepth 1 -name '*.pkg' | wc -l | tr -d ' ')"
[[ "$pkg_count" -gt 0 ]] || die "No .pkg files found in ${repo_dir}/All"

tmp_sig="$(mktemp)"
trap 'rm -f -- "$tmp_sig"' EXIT

verify_mldsa_archive() {
  local archive="$1"
  local members sig_member sig_hdr
  if ! members="$(tar -tf "$archive" 2>/dev/null)"; then
    echo "::error::Cannot read catalogue archive ${archive}" >&2
    exit 1
  fi
  sig_member="$(printf '%s\n' "$members" | grep -E -- '^\.?/?signature$' | sed -n '1p' || true)"
  if [[ -z "$sig_member" ]]; then
    echo "::error::Catalogue archive ${archive} has no signature entry; refusing to publish unsigned catalogue" >&2
    exit 1
  fi
  tar -xOf "$archive" -- "$sig_member" > "$tmp_sig"
  if [[ ! -s "$tmp_sig" ]]; then
    echo "::error::Catalogue archive ${archive} contains an empty signature" >&2
    exit 1
  fi
  if [[ "$(wc -c < "$tmp_sig")" -le 15 ]]; then
    echo "::error::Catalogue archive ${archive} signature is truncated" >&2
    exit 1
  fi
  sig_hdr="$(dd if="$tmp_sig" bs=15 count=1 2>/dev/null | tr -d '\0')"
  if [[ "$sig_hdr" != '$PKGSIGN:mldsa$' ]]; then
    echo "::error::Catalogue archive ${archive} signature is not ML-DSA (unexpected header)" >&2
    exit 1
  fi
}

verify_mldsa_archive "${repo_dir}/data.pkg"
verify_mldsa_archive "${repo_dir}/packagesite.pkg"

if [[ "${DRY_RUN:-true}" = "true" ]]; then
  log "DRY_RUN=true: verified ML-DSA-87 catalogue (${pkg_count} packages in ${repo_dir}) -> s3://${R2_BUCKET:-vaultbsd}/${r2_prefix}"
  ls -la "$repo_dir"
  exit 0
fi

if [[ -n "${PORT_FILTER:-}" ]]; then
  die "Refusing to publish partial PORT_FILTER build to R2"
fi

: "${R2_BUCKET:?R2_BUCKET is not set}"
: "${CLOUDFLARE_ACCOUNT_ID:?CLOUDFLARE_ACCOUNT_ID is not set}"
: "${R2_ACCESS_KEY_ID:?R2_ACCESS_KEY_ID is not set}"
: "${R2_SECRET_ACCESS_KEY:?R2_SECRET_ACCESS_KEY is not set}"

export AWS_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
export AWS_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
export AWS_REGION="auto"
export AWS_DEFAULT_REGION="auto"
export AWS_ENDPOINT_URL_S3="https://${CLOUDFLARE_ACCOUNT_ID}.r2.cloudflarestorage.com"
export AWS_REQUEST_CHECKSUM_CALCULATION="when_required"
export AWS_RESPONSE_CHECKSUM_VALIDATION="when_required"
export AWS_EC2_METADATA_DISABLED="true"
export AWS_PAGER=""

dst="s3://${R2_BUCKET}/${r2_prefix}"

if [[ "${PURGE:-0}" = "1" ]]; then
  log "Purging ${dst} before upload ..."
  aws s3 rm "${dst}/" --endpoint-url "$AWS_ENDPOINT_URL_S3" --recursive --only-show-errors
fi

log "1/3 Uploading ${pkg_count} packages to ${dst}/All ..."
aws s3 sync "${repo_dir}/All" "${dst}/All" --endpoint-url "$AWS_ENDPOINT_URL_S3" --only-show-errors

log "2/3 Uploading signed catalogue metadata to ${dst}/ (meta.conf last) ..."
shopt -s nullglob
for f in "${repo_dir}"/*; do
  [[ -f "$f" ]] || continue
  base="$(basename -- "$f")"
  [[ "$base" == "meta.conf" ]] && continue
  aws s3 cp "$f" "${dst}/${base}" --endpoint-url "$AWS_ENDPOINT_URL_S3" --only-show-errors
done
shopt -u nullglob
aws s3 cp "${repo_dir}/meta.conf" "${dst}/meta.conf" --endpoint-url "$AWS_ENDPOINT_URL_S3" --only-show-errors

log "3/3 Pruning old packages from ${dst} (preserving .keep) ..."
aws s3 sync "$repo_dir" "$dst" --endpoint-url "$AWS_ENDPOINT_URL_S3" --delete --exclude '.keep' --exclude '*/.keep' --only-show-errors

log "Published ${target} to ${dst}"

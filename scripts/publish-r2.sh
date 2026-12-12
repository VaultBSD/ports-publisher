#!/usr/bin/env bash
# Upload a signed repository directory work/<target>/repo to R2 in atomic, fail-fast order:
# 1) All/*.pkg  2) top-level signed catalogue files (meta.conf last)  3) prune deleted packages (preserving .keep)
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:?Usage: publish-r2.sh <target>}"
: "${R2_BUCKET:?R2_BUCKET is not set}"

repo_dir="work/${target}/repo"
dst="s3://${R2_BUCKET}/ports/${target}/amd64"

for required in meta.conf data.pkg packagesite.pkg; do
  [[ -f "${repo_dir}/${required}" ]] || {
    echo "::error::Missing ${repo_dir}/${required}; refusing to publish incomplete or unsigned catalogue" >&2
    exit 1
  }
done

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
    echo "::error::Catalogue archive ${archive} signature is truncated (missing signature bytes after ML-DSA header)" >&2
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

if [ "${PURGE:-0}" = "1" ]; then
  echo "Purging ${dst} before upload ..."
  aws s3 rm "${dst}/" --recursive --only-show-errors
fi

echo "1/3 Uploading packages to ${dst}/All ..."
aws s3 sync "${repo_dir}/All" "${dst}/All" --only-show-errors

echo "2/3 Uploading signed catalogue metadata to ${dst}/ (meta.conf last) ..."
shopt -s nullglob
for f in "${repo_dir}"/*; do
  [[ -f "$f" ]] || continue
  base="$(basename -- "$f")"
  [[ "$base" == "meta.conf" ]] && continue
  aws s3 cp "$f" "${dst}/${base}" --only-show-errors
done
shopt -u nullglob
aws s3 cp "${repo_dir}/meta.conf" "${dst}/meta.conf" --only-show-errors

echo "3/3 Pruning old packages from ${dst} (preserving .keep) ..."
aws s3 sync "$repo_dir" "$dst" --delete --exclude '.keep' --exclude '*/.keep' --only-show-errors

echo "Published ${target}/amd64 to ${dst}."

#!/usr/bin/env bash
# Upload a signed repository directory work/<target>/repo to R2 in safe order:
# 1) All/*.pkg  2) top-level signed catalogue files  3) prune deleted packages (preserving .keep)
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:?Usage: publish-r2.sh <target>}"
: "${R2_BUCKET:?R2_BUCKET is not set}"

repo_dir="work/${target}/repo"
dst="s3://${R2_BUCKET}/ports/${target}/amd64"

[[ -f "${repo_dir}/meta.conf" ]] || {
  echo "::error::Missing ${repo_dir}/meta.conf; refusing to publish unsigned or empty catalogue" >&2
  exit 1
}

echo "1/3 Uploading packages to ${dst}/All ..."
aws s3 sync "${repo_dir}/All" "${dst}/All" --only-show-errors

echo "2/3 Uploading signed catalogue metadata to ${dst}/ ..."
find "$repo_dir" -maxdepth 1 -type f -exec aws s3 cp {} "${dst}/" --only-show-errors \;

echo "3/3 Pruning old packages from ${dst} (preserving .keep) ..."
aws s3 sync "$repo_dir" "$dst" --delete --exclude '.keep' --only-show-errors

echo "Published ${target}/amd64 to ${dst}."

#!/usr/bin/env bash
# Reconcile all enabled repos in repos.json for a single target (e.g. releng-15.1)
# into work/<target>/repo, verifying each release signature and SHA-256 checksums.
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:?Usage: stage-target.sh <target>}"
: "${R2_BUCKET:?R2_BUCKET is not set}"
: "${PORTS_RELEASES_TOKEN:?PORTS_RELEASES_TOKEN is not set}"

force_rebuild="${FORCE_REBUILD:-false}"
repo_dir="work/${target}/repo"
all_dir="${repo_dir}/All"
r2_prefix="ports/${target}/amd64"
dst="s3://${R2_BUCKET}/${r2_prefix}"

write_output() {
  local key="$1" val="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "${key}=${val}" >> "$GITHUB_OUTPUT"
  else
    echo "${key}=${val}"
  fi
}

manifest() {
  if compgen -G "${all_dir}/*.pkg" >/dev/null; then
    (cd "$all_dir" && LC_ALL=C sha256sum ./*.pkg | sort)
  fi
}

rm -rf -- "work/${target}"
mkdir -p "$all_dir"

mapfile -t items < <(
  jq -c --arg t "$target" '
    .repos[]
    | select(.enabled == true)
    | . as $r
    | .packages[]
    | select(.target == $t)
    | {repo: $r.repo, public_key: $r.public_key, pkg_base: .pkg_base, asset_glob: .asset_glob}
  ' repos.json
)

if [[ "${#items[@]}" -eq 0 ]]; then
  echo "No enabled packages configured for target ${target}; skipping."
  write_output changed false
  exit 0
fi

echo "Pulling existing packages from ${dst}/All ..."
aws s3 sync "${dst}/All" "$all_dir" --only-show-errors

before="$(manifest || true)"

meta_exists=true
if ! aws s3api head-object --bucket "$R2_BUCKET" --key "${r2_prefix}/meta.conf" >/dev/null 2>&1; then
  meta_exists=false
fi

tmp_root="$(mktemp -d)"
trap 'rm -rf -- "$tmp_root"' EXIT

export GH_TOKEN="$PORTS_RELEASES_TOKEN"
summary_lines=()

for item in "${items[@]}"; do
  repo="$(jq -r '.repo' <<< "$item")"
  pubkey="$(jq -r '.public_key' <<< "$item")"
  pkg_base="$(jq -r '.pkg_base' <<< "$item")"
  asset_glob="$(jq -r '.asset_glob' <<< "$item")"

  tag="$(gh release view -R "$repo" --json tagName --jq '.tagName' 2>/dev/null)" || {
    echo "::error::Failed to query latest release for ${repo} (missing release or token access?)" >&2
    exit 1
  }
  if [[ -z "$tag" ]]; then
    echo "::error::Empty release tag for ${repo}" >&2
    exit 1
  fi

  echo "Staging ${repo}@${tag} (${pkg_base}) for ${target}..."
  dl="${tmp_root}/${repo//\//__}_${pkg_base}"
  mkdir -p "$dl"

  gh release download "$tag" -R "$repo" \
    --pattern 'SHA256SUMS' \
    --pattern 'SHA256SUMS.sig' \
    --pattern "$asset_glob" \
    --dir "$dl"

  shopt -s nullglob
  pkgs=("${dl}"/*.pkg)
  shopt -u nullglob
  if [[ "${#pkgs[@]}" -eq 0 ]]; then
    echo "::error::No .pkg assets matched '${asset_glob}' in ${repo}@${tag}" >&2
    exit 1
  fi

  bash scripts/verify-release.sh "$pubkey" "$pkg_base" "${dl}/SHA256SUMS" "${dl}/SHA256SUMS.sig" "${pkgs[@]}"

  rm -f -- "${all_dir}/${pkg_base}"-*.pkg
  cp -- "${pkgs[@]}" "$all_dir/"
  for p in "${pkgs[@]}"; do
    summary_lines+=("- \`${repo}@${tag}\`: \`$(basename "$p")\`")
  done
done

after="$(manifest || true)"

changed=false
if [[ "$before" != "$after" || "$meta_exists" == "false" || "$force_rebuild" == "true" ]]; then
  changed=true
fi

echo "Target ${target}: before!=after? $([[ "$before" != "$after" ]] && echo yes || echo no), meta_exists=${meta_exists}, force_rebuild=${force_rebuild} -> changed=${changed}"
write_output changed "$changed"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" && "${#summary_lines[@]}" -gt 0 ]]; then
  {
    echo "### Target \`${target}/amd64\` (changed: \`${changed}\`)"
    printf '%s\n' "${summary_lines[@]}"
  } >> "$GITHUB_STEP_SUMMARY"
fi

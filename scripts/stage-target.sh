#!/usr/bin/env bash
# Reconcile all enabled repos in repos.json for a single target (e.g. releng-15.1)
# cleanly into work/<target>/repo/All, verifying each release signature, SHA-256
# checksum, and internal .pkg +COMPACT_MANIFEST.
set -euo pipefail
cd "$(dirname "$0")/.."

target="${1:?Usage: stage-target.sh <target>}"
: "${R2_BUCKET:?R2_BUCKET is not set}"
: "${PORTS_RELEASES_TOKEN:?PORTS_RELEASES_TOKEN is not set}"

force_rebuild="${FORCE_REBUILD:-false}"
req_target="${REQ_TARGET:-all}"
dispatch_repo="${DISPATCH_REPO:-}"
dispatch_tag="${DISPATCH_TAG:-}"
prev_all="work/${target}/prev_all"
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

sanitize_md() {
  local s="$1"
  printf '%s' "${s//[^A-Za-z0-9._+\/-]/_}"
}

manifest_dir() {
  local dir="$1"
  if compgen -G "${dir}/*.pkg" >/dev/null; then
    (cd "$dir" && LC_ALL=C sha256sum -- ./*.pkg | LC_ALL=C sort)
  fi
}

matches_pkg_asset() {
  local asset="$1" pkg_base="$2" glob="$3" item_target="$4"
  # Intentionally unquoted on RHS so $glob acts as a filename glob
  [[ "$asset" == $glob ]] || return 1
  [[ "$asset" == "${pkg_base}-"*.pkg ]] || return 1
  local suffix="${asset#"${pkg_base}-"}" version_no_ext=""
  if [[ "$suffix" == *"--${item_target}.pkg" ]]; then
    version_no_ext="${suffix%"--${item_target}.pkg"}"
  elif [[ "$suffix" != *"--"* ]]; then
    version_no_ext="${suffix%.pkg}"
  else
    return 1
  fi
  [[ "$version_no_ext" =~ ^[A-Za-z0-9._,+~]+$ ]]
}

rm -rf -- "work/${target}"
mkdir -p "$prev_all" "$all_dir"

mapfile -t items < <(
  jq -c --arg t "$target" '
    .repos[]
    | select(.enabled == true)
    | . as $r
    | ((if ($r.public_keys // null) != null then $r.public_keys else [] end)
       + (if ($r.public_key // null) != null then [$r.public_key] else [] end)
       | unique) as $pks
    | .packages[]
    | select(.target == $t)
    | {repo: $r.repo, public_keys: $pks, pkg_base: .pkg_base, asset_glob: .asset_glob}
  ' repos.json
)

if [[ "${#items[@]}" -eq 0 ]]; then
  echo "No enabled packages configured for target ${target}; skipping."
  write_output changed false
  exit 0
fi

# Sync existing R2 All/ into a separate directory ONLY to compute the `before` hash manifest.
# work/<target>/repo/All is rebuilt 100% cleanly from freshly verified GitHub Releases so
# disabled, removed, or unsigned repos are never carried over and re-signed.
echo "Pulling existing packages from ${dst}/All for change detection..."
aws s3 sync "${dst}/All" "$prev_all" --only-show-errors

before="$(manifest_dir "$prev_all" || true)"

meta_exists=true
for meta_file in meta.conf data.pkg packagesite.pkg; do
  err_out=""
  if ! err_out="$(aws s3api head-object --bucket "$R2_BUCKET" --key "${r2_prefix}/${meta_file}" 2>&1 >/dev/null)"; then
    if grep -qE -- '\(404\)|Not Found|NoSuchKey' <<< "$err_out"; then
      meta_exists=false
    else
      echo "::error::Failed to inspect R2 object ${r2_prefix}/${meta_file}: ${err_out}" >&2
      exit 1
    fi
  fi
done

tmp_root="$(mktemp -d)"
trap 'rm -rf -- "$tmp_root"' EXIT

export GH_TOKEN="$PORTS_RELEASES_TOKEN"
summary_lines=()

for item in "${items[@]}"; do
  repo="$(jq -r '.repo' <<< "$item")"
  pkg_base="$(jq -r '.pkg_base' <<< "$item")"
  asset_glob="$(jq -r '.asset_glob' <<< "$item")"
  mapfile -t pubkeys < <(jq -r '.public_keys[]' <<< "$item")

  if [[ "${#pubkeys[@]}" -eq 0 ]]; then
    echo "::error::No public keys configured for ${repo}" >&2
    exit 1
  fi

  rel_body="${tmp_root}/rel_body.json"
  rel_err="${tmp_root}/rel_err.txt"
  gh_rc=0
  gh api "repos/${repo}/releases/latest" > "$rel_body" 2> "$rel_err" || gh_rc=$?

  if [[ "$gh_rc" -ne 0 ]]; then
    err_status="$(jq -r '.status // ""' "$rel_body" 2>/dev/null || true)"
    err_msg="$(jq -r '.message // ""' "$rel_body" 2>/dev/null || true)"
    if grep -q -- 'HTTP 404' "$rel_err" && [[ "$err_status" == "404" || "$err_msg" == "Not Found" ]]; then
      if [[ "$dispatch_repo" == "$repo" ]]; then
        echo "::error::Dispatched repo ${repo} has no published release (or token lacks access)" >&2
        exit 1
      fi
      # Confirm token can access the repo itself so auth/permission errors are never masked as "no release yet".
      if ! gh api "repos/${repo}" >/dev/null 2>"${tmp_root}/repo_err.txt"; then
        echo "::error::Failed to access repository ${repo}: $(tr '\n' ' ' < "${tmp_root}/repo_err.txt")" >&2
        exit 1
      fi
      echo "::notice::Skipping ${repo}: no published release yet"
      continue
    fi
    echo "::error::GitHub API error querying ${repo}/releases/latest: $(tr '\n' ' ' < "$rel_err")" >&2
    exit 1
  fi

  tag="$(jq -r '.tag_name // empty' "$rel_body")"
  if [[ -z "$tag" ]]; then
    if [[ "$dispatch_repo" == "$repo" ]]; then
      echo "::error::Empty release tag for dispatched repo ${repo}" >&2
      exit 1
    fi
    echo "::notice::Skipping ${repo}: empty release tag"
    continue
  fi

  safe_tag="$(sanitize_md "$tag")"

  if [[ "$dispatch_repo" == "$repo" && -n "$dispatch_tag" && "$dispatch_tag" != "$tag" ]]; then
    safe_dispatch_tag="$(sanitize_md "$dispatch_tag")"
    echo "::warning::Dispatched tag '${safe_dispatch_tag}' for ${repo} does not match latest release '${safe_tag}'"
  fi

  mapfile -t asset_names < <(jq -r '.assets[].name' "$rel_body")

  matched_assets=()
  has_sums=false
  has_sig=false
  for a in "${asset_names[@]}"; do
    [[ "$a" == "SHA256SUMS" ]] && has_sums=true
    [[ "$a" == "SHA256SUMS.sig" ]] && has_sig=true
    if matches_pkg_asset "$a" "$pkg_base" "$asset_glob" "$target"; then
      matched_assets+=("$a")
    fi
  done

  if [[ "${#matched_assets[@]}" -eq 0 ]]; then
    if [[ "$dispatch_repo" == "$repo" ]]; then
      if [[ "$req_target" == "$target" ]]; then
        echo "::error::Dispatched repo ${repo}@${safe_tag} has no asset matching '${asset_glob}' for explicitly requested target ${target}" >&2
        exit 1
      fi
      mapfile -t repo_all_globs < <(
        jq -r --arg r "$repo" '.repos[] | select(.repo == $r) | .packages[] | "\(.target)\t\(.pkg_base)\t\(.asset_glob)"' repos.json
      )
      matched_any_target=false
      for entry in "${repo_all_globs[@]}"; do
        IFS=$'\t' read -r t pb g <<< "$entry"
        for a in "${asset_names[@]}"; do
          if matches_pkg_asset "$a" "$pb" "$g" "$t"; then
            matched_any_target=true
            break 2
          fi
        done
      done
      if [[ "$matched_any_target" != "true" ]]; then
        echo "::error::Dispatched repo ${repo}@${safe_tag} has no asset matching any configured target glob in repos.json" >&2
        exit 1
      fi
      echo "::notice::Skipping ${repo}@${safe_tag} for ${target}: no asset matching '${asset_glob}' (matched another target)"
      continue
    fi
    echo "::notice::Skipping ${repo}@${safe_tag} for ${target}: no asset matching '${asset_glob}'"
    continue
  fi

  if [[ "${#matched_assets[@]}" -gt 1 ]]; then
    echo "::error::Expected exactly 1 asset matching '${asset_glob}' in ${repo}@${safe_tag} for ${target}, found ${#matched_assets[@]}: ${matched_assets[*]}" >&2
    exit 1
  fi

  if [[ "$has_sums" != "true" || "$has_sig" != "true" ]]; then
    if [[ "$dispatch_repo" == "$repo" ]]; then
      echo "::error::Release ${repo}@${safe_tag} is missing SHA256SUMS or SHA256SUMS.sig" >&2
      exit 1
    fi
    echo "::warning::Skipping unsigned release ${repo}@${safe_tag} (missing SHA256SUMS or SHA256SUMS.sig)"
    continue
  fi

  echo "Staging ${repo}@${safe_tag} (${pkg_base}) for ${target}..."
  dl="${tmp_root}/${repo//\//__}_${pkg_base}"
  mkdir -p "$dl"

  gh release download "$tag" -R "$repo" \
    --pattern 'SHA256SUMS' \
    --pattern 'SHA256SUMS.sig' \
    --pattern "${matched_assets[0]}" \
    --dir "$dl"

  shopt -s nullglob
  pkgs=("${dl}"/*.pkg)
  shopt -u nullglob
  if [[ "${#pkgs[@]}" -ne 1 ]]; then
    echo "::error::Expected exactly 1 downloaded .pkg matching '${asset_glob}' in ${repo}@${safe_tag}, got ${#pkgs[@]}" >&2
    exit 1
  fi

  chosen_pubkey=""
  if [[ "${#pubkeys[@]}" -eq 1 ]]; then
    chosen_pubkey="${pubkeys[0]}"
  else
    for pk in "${pubkeys[@]}"; do
      if [[ -f "$pk" && ! -L "$pk" ]] && ! grep -q -- 'PRIVATE KEY' "$pk" && \
         openssl pkeyutl -verify -pubin -inkey "$pk" -rawin -in "${dl}/SHA256SUMS" -sigfile "${dl}/SHA256SUMS.sig" >/dev/null 2>&1; then
        chosen_pubkey="$pk"
        break
      fi
    done
    if [[ -z "$chosen_pubkey" ]]; then
      echo "::error::Signature verification failed for ${repo}@${safe_tag} against all configured public keys (${pubkeys[*]})" >&2
      exit 1
    fi
  fi

  bash scripts/verify-release.sh "$chosen_pubkey" "$pkg_base" "$target" "${dl}/SHA256SUMS" "${dl}/SHA256SUMS.sig" "${pkgs[@]}"

  dl_base="$(basename -- "${pkgs[0]}")"
  if [[ "$dl_base" == *"--${target}.pkg" ]]; then
    staged_name="${dl_base%"--${target}.pkg"}.pkg"
  else
    staged_name="$dl_base"
  fi
  cp -- "${pkgs[0]}" "${all_dir}/${staged_name}"
  summary_lines+=("- \`${repo}@${safe_tag}\`: \`${staged_name}\`")
done

after="$(manifest_dir "$all_dir" || true)"

has_any_pkgs=false
if compgen -G "${all_dir}/*.pkg" >/dev/null; then
  has_any_pkgs=true
fi

changed=false
if [[ "$has_any_pkgs" == "true" ]]; then
  if [[ "$before" != "$after" || "$meta_exists" == "false" || "$force_rebuild" == "true" ]]; then
    changed=true
  fi
elif [[ "$force_rebuild" == "true" ]]; then
  echo "::notice::Target ${target} has no verified packages; skipping VM signing even with force_rebuild=true"
elif [[ -n "$before" ]]; then
  echo "::notice::Target ${target} now has no verified packages (previous R2 state was non-empty); skipping VM signing"
fi

echo "Target ${target}: has_pkgs=${has_any_pkgs}, before!=after? $([[ "$before" != "$after" ]] && echo yes || echo no), meta_exists=${meta_exists}, force_rebuild=${force_rebuild} -> changed=${changed}"
write_output changed "$changed"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" && "${#summary_lines[@]}" -gt 0 ]]; then
  {
    echo "### Target \`${target}/amd64\` (changed: \`${changed}\`)"
    printf '%s\n' "${summary_lines[@]}"
  } >> "$GITHUB_STEP_SUMMARY"
fi

#!/usr/bin/env bash
# Verify a signed release's SHA256SUMS.sig, pkg_base filename allowlist, SHA-256 digests,
# and internal .pkg +COMPACT_MANIFEST (name, version, ABI).
# Usage: verify-release.sh <public-key-path> <pkg-base> <target> <sums-file> <sig-file> <pkg-file>...
set -euo pipefail

if [[ "$#" -lt 6 ]]; then
  echo "Usage: $0 <public-key-path> <pkg-base> <target> <sums-file> <sig-file> <pkg-file>..." >&2
  exit 2
fi

pubkey="$1"
pkg_base="$2"
target="$3"
sums="$4"
sig="$5"
shift 5

[[ -f "$pubkey" && ! -L "$pubkey" ]] || { echo "ERROR: Public key not found or is a symlink: $pubkey" >&2; exit 1; }
[[ -f "$sums" && ! -L "$sums" ]]     || { echo "ERROR: SHA256SUMS not found or is a symlink: $sums" >&2; exit 1; }
[[ -f "$sig" && ! -L "$sig" ]]       || { echo "ERROR: Signature file not found or is a symlink: $sig" >&2; exit 1; }
[[ "$pkg_base" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || {
  echo "ERROR: Invalid pkg_base: $pkg_base" >&2
  exit 1
}

case "$target" in
  releng-15.1|releng-15.2|stable-15)
    abi_regex='^FreeBSD:15:(amd64|\*)$'
    ;;
  current-16)
    abi_regex='^FreeBSD:16:(amd64|\*)$'
    ;;
  *)
    echo "ERROR: Unsupported target for ABI verification: $target" >&2
    exit 1
    ;;
esac

if grep -q -- 'PRIVATE KEY' "$pubkey"; then
  echo "ERROR: $pubkey contains PRIVATE KEY material" >&2
  exit 1
fi
grep -q -- '-----BEGIN PUBLIC KEY-----' "$pubkey" || {
  echo "ERROR: $pubkey is not a PEM public key" >&2
  exit 1
}

openssl pkeyutl -verify -pubin -inkey "$pubkey" -rawin -in "$sums" -sigfile "$sig" >/dev/null || {
  echo "ERROR: Signature verification failed for $sums using $pubkey" >&2
  exit 1
}

parse_compact_manifest() {
  local manifest_json="$1"
  if command -v jq >/dev/null 2>&1; then
    jq -er '
      def reqstr($k):
        .[$k] | if (type == "string" and length > 0 and (test("[\r\n]") | not))
                then .
                else error("invalid or missing " + $k)
                end;
      reqstr("name"), reqstr("version"), reqstr("abi")
    ' <<< "$manifest_json"
  elif command -v node >/dev/null 2>&1; then
    printf '%s' "$manifest_json" | node -e '
      const fs = require("node:fs");
      const m = JSON.parse(fs.readFileSync(0, "utf8"));
      if (!m || typeof m !== "object" || Array.isArray(m)) {
        process.stderr.write("ERROR: +COMPACT_MANIFEST is not a JSON object\n");
        process.exit(1);
      }
      for (const k of ["name", "version", "abi"]) {
        if (typeof m[k] !== "string" || !m[k] || /[\r\n]/.test(m[k])) {
          process.stderr.write(`ERROR: Invalid or missing +COMPACT_MANIFEST field: ${k}\n`);
          process.exit(1);
        }
        process.stdout.write(m[k] + "\n");
      }
    '
  else
    echo "ERROR: Neither jq nor node is available to parse +COMPACT_MANIFEST" >&2
    return 1
  fi
}

for pkg in "$@"; do
  [[ -f "$pkg" && ! -L "$pkg" ]] || { echo "ERROR: Package file not found or is a symlink: $pkg" >&2; exit 1; }
  name="$(basename -- "$pkg")"
  # Enforce strict <pkg_base>-<version>.pkg or <pkg_base>-<version>--<target>.pkg naming
  # (no hyphens in version_no_ext) so a repo cannot spoof another package or cross-target asset.
  if [[ "$name" != "${pkg_base}-"*.pkg ]]; then
    echo "ERROR: Package '$name' does not match allowed prefix '${pkg_base}-*.pkg'" >&2
    exit 1
  fi
  suffix="${name#"${pkg_base}-"}"
  if [[ "$suffix" == *"--${target}.pkg" ]]; then
    version_no_ext="${suffix%"--${target}.pkg"}"
  elif [[ "$suffix" != *"--"* ]]; then
    version_no_ext="${suffix%.pkg}"
  else
    echo "ERROR: Package '$name' target suffix does not match target '${target}'" >&2
    exit 1
  fi
  if [[ ! "$version_no_ext" =~ ^[A-Za-z0-9._,+~]+$ ]]; then
    echo "ERROR: Package '$name' has invalid version/extension suffix" >&2
    exit 1
  fi
  canonical_name="${pkg_base}-${version_no_ext}.pkg"

  mapfile -t matches < <(
    awk -v target="$name" -- '
      /^[[:space:]]*$/ { next }
      /^[[:space:]]*#/ { next }
      {
        hash = $1
        file = $0
        if (length(hash) == 64 && hash ~ /^[0-9a-fA-F]+$/ && file ~ /^[[:space:]]*[0-9a-fA-F]+[[:space:]]/) {
          sub(/^[[:space:]]*[0-9a-fA-F]+[[:space:]]+\*?/, "", file)
          sub(/\r$/, "", file)
          sub(/^\.\//, "", file)
          if (file == target) {
            print tolower(hash)
          }
        }
      }
    ' < "$sums"
  )

  if [[ "${#matches[@]}" -eq 0 ]]; then
    echo "ERROR: '$name' is missing from signed $sums" >&2
    exit 1
  fi
  if [[ "${#matches[@]}" -gt 1 ]]; then
    echo "ERROR: Duplicate entries for '$name' in $sums" >&2
    exit 1
  fi

  expected="${matches[0]}"
  actual="$(sha256sum -- "$pkg" | awk '{print tolower($1)}')"
  if [[ "$actual" != "$expected" ]]; then
    echo "ERROR: SHA-256 mismatch for '$name' (expected $expected, got $actual)" >&2
    exit 1
  fi

  # Extract and verify +COMPACT_MANIFEST inside the .pkg archive so a compromised port repo
  # cannot publish a package with a spoofed internal name, version, or incompatible ABI.
  if ! archive_members="$(tar -tf "$pkg" 2>/dev/null)"; then
    echo "ERROR: '$name' is not a readable tar/pkg archive" >&2
    exit 1
  fi
  mapfile -t manifest_members < <(
    printf '%s\n' "$archive_members" | grep -E -- '^\.?/?\+COMPACT_MANIFEST$' || true
  )
  if [[ "${#manifest_members[@]}" -ne 1 ]]; then
    echo "ERROR: '$name' must contain exactly one +COMPACT_MANIFEST entry (found ${#manifest_members[@]})" >&2
    exit 1
  fi

  manifest_json="$(tar -xOf "$pkg" -- "${manifest_members[0]}" 2>/dev/null)" || {
    echo "ERROR: Failed to extract +COMPACT_MANIFEST from '$name'" >&2
    exit 1
  }

  if ! parsed_manifest="$(parse_compact_manifest "$manifest_json")"; then
    echo "ERROR: Failed to parse +COMPACT_MANIFEST in '$name'" >&2
    exit 1
  fi
  mapfile -t manifest_fields <<< "$parsed_manifest"
  if [[ "${#manifest_fields[@]}" -ne 3 ]]; then
    echo "ERROR: Incomplete +COMPACT_MANIFEST metadata in '$name'" >&2
    exit 1
  fi

  m_name="${manifest_fields[0]}"
  m_version="${manifest_fields[1]}"
  m_abi="${manifest_fields[2]}"

  if [[ "$m_name" != "$pkg_base" ]]; then
    echo "ERROR: +COMPACT_MANIFEST name '${m_name}' does not match expected pkg_base '${pkg_base}' in '$name'" >&2
    exit 1
  fi
  if [[ "${pkg_base}-${m_version}.pkg" != "$canonical_name" ]]; then
    echo "ERROR: +COMPACT_MANIFEST version '${m_version}' does not match filename '$name' (expected '${canonical_name}')" >&2
    exit 1
  fi
  if [[ ! "$m_abi" =~ $abi_regex ]]; then
    echo "ERROR: +COMPACT_MANIFEST abi '${m_abi}' is incompatible with target '${target}' (expected ${abi_regex}) in '$name'" >&2
    exit 1
  fi

  echo "Verified $name (SHA-256 $actual, abi $m_abi)"
done

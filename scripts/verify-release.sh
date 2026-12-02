#!/usr/bin/env bash
# Verify a signed release's SHA256SUMS.sig, pkg_base filename allowlist, and SHA-256 digests.
# Usage: verify-release.sh <public-key-path> <pkg-base> <sums-file> <sig-file> <pkg-file>...
set -euo pipefail

if [[ "$#" -lt 5 ]]; then
  echo "Usage: $0 <public-key-path> <pkg-base> <sums-file> <sig-file> <pkg-file>..." >&2
  exit 2
fi

pubkey="$1"
pkg_base="$2"
sums="$3"
sig="$4"
shift 4

[[ -f "$pubkey" ]] || { echo "ERROR: Public key not found: $pubkey" >&2; exit 1; }
[[ -f "$sums" ]]   || { echo "ERROR: SHA256SUMS not found: $sums" >&2; exit 1; }
[[ -f "$sig" ]]    || { echo "ERROR: Signature file not found: $sig" >&2; exit 1; }
[[ "$pkg_base" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || {
  echo "ERROR: Invalid pkg_base: $pkg_base" >&2
  exit 1
}

if grep -q 'PRIVATE KEY' "$pubkey"; then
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

for pkg in "$@"; do
  [[ -f "$pkg" ]] || { echo "ERROR: Package file not found: $pkg" >&2; exit 1; }
  name="$(basename "$pkg")"
  # Enforce strict <pkg_base>-<version>.pkg naming so a repo cannot spoof another package.
  if [[ "$name" != "${pkg_base}-"*.pkg ]]; then
    echo "ERROR: Package '$name' does not match allowed prefix '${pkg_base}-*.pkg'" >&2
    exit 1
  fi
  version_part="${name#"${pkg_base}-"}"
  if [[ ! "$version_part" =~ ^[A-Za-z0-9._,+~-]+\.pkg$ ]]; then
    echo "ERROR: Package '$name' has invalid version/extension suffix" >&2
    exit 1
  fi

  mapfile -t matches < <(
    awk -v target="$name" '
      /^[[:space:]]*$/ { next }
      /^[[:space:]]*#/ { next }
      {
        hash = $1
        file = $0
        sub(/^[0-9a-fA-F]{64}[[:space:]]+\*?/, "", file)
        sub(/\r$/, "", file)
        sub(/^\.\//, "", file)
        if (file == target && hash ~ /^[0-9a-fA-F]{64}$/) {
          print tolower(hash)
        }
      }
    ' "$sums"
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
  actual="$(sha256sum "$pkg" | awk '{print tolower($1)}')"
  if [[ "$actual" != "$expected" ]]; then
    echo "ERROR: SHA-256 mismatch for '$name' (expected $expected, got $actual)" >&2
    exit 1
  fi
  echo "Verified $name (SHA-256 $actual)"
done

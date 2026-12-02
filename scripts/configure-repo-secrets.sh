#!/bin/sh
set -eu

name="${1:-}"
if [ -z "$name" ]; then
    echo "error: repo name was not provided" >&2
    echo "Usage: $0 <repo_name>" >&2
    exit 1
fi

case "$name" in
    .|..|-*)
        echo "error: invalid repo name: $name" >&2
        exit 1
        ;;
esac
if ! printf '%s\n' "$name" | grep -Eq '^[A-Za-z0-9._-]+$'; then
    echo "error: repo name must match ^[A-Za-z0-9._-]+$" >&2
    exit 1
fi

key_file="${name}-release.key"
token_file="dispatch.token"

if [ ! -f "$key_file" ] || [ ! -s "$key_file" ]; then
    echo "error: missing or empty release signing key file: $key_file" >&2
    exit 1
fi
if [ ! -f "$token_file" ] || [ ! -s "$token_file" ]; then
    echo "error: missing or empty dispatch token file: $token_file" >&2
    exit 1
fi

if [ -z "$(tr -d '\r\n' < "$token_file")" ]; then
    echo "error: dispatch token file contains only whitespace/newlines: $token_file" >&2
    exit 1
fi

gh secret set RELEASE_SIGNING_KEY      -R "VaultBSD/${name}" < "$key_file"
tr -d '\r\n' < "$token_file" | gh secret set PUBLISHER_DISPATCH_TOKEN -R "VaultBSD/${name}"

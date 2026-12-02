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
pub_file="${name}.pub"

if [ -e "$key_file" ] || [ -e "$pub_file" ]; then
    echo "error: refusing to overwrite existing key file (${key_file} or ${pub_file})" >&2
    exit 1
fi

umask 077
openssl genpkey -algorithm ED25519 -out "$key_file"
chmod 0400 -- "$key_file"
openssl pkey -in "$key_file" -pubout -out "$pub_file"
chmod 0644 -- "$pub_file"

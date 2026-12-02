#!/bin/sh

name="$1"
if [ -z "$name" ]; then
    echo "error: repo name was not provided" 1>&2
    echo "Usage: $0 <repo_name>" 1>&2
    exit 1
fi

openssl genpkey -algorithm ED25519 -out ${name}-release.key
openssl pkey -in ${name}-release.key -pubout -out ${name}.pub
chmod 0400 ${name}-release.key

#!/bin/sh

name="$1"
if [ -z "$name" ]; then
    echo "error: repo name was not provided" 1>&2
    echo "Usage: $0 <repo_name>" 1>&2
    exit 1
fi

gh secret set RELEASE_SIGNING_KEY       -R "VaultBSD/${name}" < "${name}-release.key"
gh secret set PUBLISHER_DISPATCH_TOKEN -R "VaultBSD/${name}" < dispatch.token

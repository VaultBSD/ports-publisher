#!/usr/bin/env bash
# Reclaim ~25-35 GB on GitHub-hosted ubuntu-latest runners before booting a FreeBSD VM.
set -euo pipefail

echo "Disk space before cleanup:"
df -h /

sudo rm -rf \
  /usr/share/dotnet \
  /opt/ghc \
  /usr/local/lib/android \
  /usr/local/.ghcup \
  /opt/hostedtoolcache/CodeQL \
  /usr/local/share/powershell \
  /usr/local/share/chromium \
  /usr/local/share/boost || true

if command -v docker >/dev/null 2>&1; then
  sudo docker system prune -af --volumes >/dev/null 2>&1 || true
fi

echo "Disk space after cleanup:"
df -h /

# VaultBSD/ports-publisher

Poudriere-based package builder and Cloudflare R2 publisher for `VaultBSD/ports`, running on the self-hosted runners from `VaultBSD/github-runner`.

## Runners

- `[self-hosted, linux, podman]`: Syntax checks, ShellCheck, and target cache isolation unit tests.
- `[self-hosted, freebsd, amd64, poudriere]`: Persistent FreeBSD `15.2-STABLE` QEMU/KVM VM with host-shared NVMe cache at `/var/cache/ci` (via `virtio-9p` / `p9fs`).

## Per-Target Cache Isolation

Each target in `VaultBSD/ports/poudriere/targets.conf` has isolated poudriere sets (`-z <setname>`) and separate host-persisted cache directories:

- `/var/cache/ci/targets/<target>/ccache` (configured via `/usr/local/etc/poudriere.d/<setname>-poudriere.conf`)
- `/var/cache/ci/targets/<target>/packages`
- `/var/cache/ci/targets/<target>/packagesite`
- `/var/cache/ci/freebsd-sets/<version>` (shared FreeBSD base/lib32/src `.txz` sets)
- `/var/cache/ci/distfiles` (shared ports distfiles cache)

## Targets

Defined in `VaultBSD/ports/poudriere/targets.conf` (7 columns: `target kind jail base_branch ports_branch pkg_repo r2_prefix`). Column 7 (`<r2-path>`) is published under `s3://vaultbsd/ports/<r2-path>` and served at `https://ports.vaultbsd.org/<r2-path>`:

- `kmods-release-15.2` (`vb152`, `releng/15.2`, `2026Q4`, `FreeBSD:15:amd64/kmods/release-15.2`)
- `kmods-stable-15` (`vbstable15`, `stable/15`, `main`, `FreeBSD:15:amd64/kmods/stable`)
- `ports-quarterly` (`vb152`, `releng/15.2`, `2026Q4`, `FreeBSD:15:amd64/ports/quarterly`)
- `ports-latest` (`vb152`, `releng/15.2`, `main`, `FreeBSD:15:amd64/ports/latest`)

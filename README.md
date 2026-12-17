# VaultBSD Ports Publisher

Builds the VaultBSD ports tree ([`VaultBSD/ports`](https://github.com/VaultBSD/ports))
with **poudriere**, signs the `pkg` catalogue with **ML-DSA-87** and publishes it to
Cloudflare R2, which serves `https://ports.vaultbsd.org/`.

```text
VaultBSD/ports  (port files, poudriere/targets.conf, poudriere/pkglist)
      │  checkout (ports_ref)
      ▼
this repo, workflow_dispatch on GitHub-hosted ubuntu-latest + vmactions/freebsd-vm (15.2-zfs)
  seed/<target>/All <- aws s3 sync existing packages from R2 (unless purge=true)
  scripts/build-target.sh <target>  (inside FreeBSD 15.2 ZFS VM)
    ├─ poudriere bulk -j <jail> -p base_<branch> -O vaultbsd_overlay -b <pkg-branch> -f pkglist
    ├─ keep only VaultBSD origins from All/ (deps come from the official FreeBSD repo)
    └─ pkg repo work/<target>/repo mldsa:<PKG_SIGNING_KEY>
  scripts/publish-r2.sh <target>    (on ubuntu-latest host)
    └─ verify ML-DSA header, sync All/, catalogue (meta.conf last), prune -> s3://vaultbsd/ports/<target>/amd64/
```

The source (module/project) repositories no longer contain port files, build
`.pkg` archives or hold signing keys. They only tag releases; the ports tree pins
those tags (`DISTVERSION`/`distinfo`). Only **this** repository holds
`PKG_SIGNING_KEY` and the R2 write credentials.

> [!IMPORTANT]
> All workflows in this repository are `workflow_dispatch`-only. Keep GitHub
> Actions disabled until you are ready to run a build, then trigger it by hand.

## Targets

Defined in `VaultBSD/ports:poudriere/targets.conf`:

| Target | Jail | src branch | base ports tree | deps fetched from |
| --- | --- | --- | --- | --- |
| `releng-15.1` | `vb151` | `releng/15.1` | `2026Q4` | quarterly |
| `releng-15.2` | `vb152` | `releng/15.2` | `2026Q4` | quarterly |
| `stable-15` | `vbstable15` | `stable/15` | `main` | latest |
| `current-16` | `vbcurrent` | `main` | `main` | latest |

Jails are built from `src.git` so `USES=kmod` ports find a matching `/usr/src`.
Only origins listed in `poudriere/pkglist` are published (overlay packages);
their dependencies come from the official FreeBSD repository.

## GitHub-hosted runner architecture

All workflows run on GitHub-hosted `ubuntu-latest` shared runners; FreeBSD tasks
(`publish.yml`, `makesum.yml`, `setup-builder.yml`, and the FreeBSD leg of
`runner-check.yml`) boot an ephemeral FreeBSD `15.2-zfs` QEMU/KVM VM via
`vmactions/freebsd-vm`.

- Before each FreeBSD VM run, `scripts/build-target.sh` (with `AUTO_SETUP_BUILDER=1`)
  creates the target poudriere jail from official FreeBSD release sets + `src.txz`
  (or `git+https` for non-release branches) and a shallow base ports tree aligned
  to `pkg.FreeBSD.org` (`ALIGN_BASE_TREE=1`).
- `publish.yml` seeds `$POUDRIERE_DATA/packages/<jail>-<tree>/All/` from R2
  before starting `poudriere bulk` (unless `purge=true`), so unchanged ports are
  verified incrementally rather than rebuilt cold within the 6-hour GitHub job
  limit.
- `scripts/free-runner-disk.sh` reclaims ~25–35 GB on `ubuntu-latest` before VM boot.

## Local builder host setup (optional standalone FreeBSD host)

1. FreeBSD `amd64` with host kernel `>=` newest target jail (i.e., `16.0-CURRENT` `GENERIC-NODEBUG` when building `current-16`), `pkg >= 2.9`, `poudriere` (or `poudriere-devel`), `git`,
   `bash`, `py312-awscli` (or any `aws` CLI) and ZFS or UFS configured in
   `/usr/local/etc/poudriere.conf` (`FREEBSD_HOST`, `ZPOOL`/`NO_ZFS`, `PKG_REPO_FROM_HOST=no`, ...).
2. Create jails and base ports trees locally:
   `PORTS_DIR=/path/to/VaultBSD/ports sh scripts/setup-builder.sh`.

### Local build caches

- `ccache-static` at `/var/cache/ccache` (`100G`, compressed, `sloppiness=time_macros`) shared across jails
- Distfiles cache at `/var/cache/distfiles` (pre-fetched with `PORTS_REPO_TOKEN` for private VaultBSD repos), also caching `.packagesite-FreeBSD-<abi>-amd64-<branch>.pkg` so `build-target.sh` aligns each base ports tree to the exact `ports_top_git_hash` of FreeBSD's official binary repository before building (`ALIGN_PORTS_TO_PKG_REPO=1` by default)
- Persistent incremental poudriere package cache under `$POUDRIERE_DATA/packages/<jail>-<tree>` (`-b` fetches official deps); every target keeps its own cache, so a rerun only rebuilds ports whose package version/options changed
- All of the above live on the builder VM's ZFS pool (the `freebsd-vm` Podman volume), not in the job workspace, so cancelled/timed-out runs keep every package already committed. Only removing that volume (`podman compose down -v`, `podman volume rm`) or rebuilding a jail from scratch wipes the caches
- `tmpfs` (`wrkdir data`, `TMPFS_LIMIT=8`) with `TMPFS_BLACKLIST` for large ports (`telegram-desktop*`, `tg_owt*`, `vesktop*`, `electron*`, `chromium*`, `llvm*`, `rust*`)

## Repository secrets and variables

| Kind | Name | Purpose |
| --- | --- | --- |
| Secret | `PKG_SIGNING_KEY` | ML-DSA-87 private key matching `https://ports.vaultbsd.org/public.key` |
| Secret | `R2_ACCESS_KEY_ID` / `R2_SECRET_ACCESS_KEY` | R2 token scoped to bucket `vaultbsd` (Object Read & Write) |
| Secret | `PORTS_REPO_TOKEN` | Fine-grained PAT, **Contents: Read-only** on `VaultBSD/ports` |
| Variable | `CLOUDFLARE_ACCOUNT_ID` | Cloudflare account id |
| Variable | `R2_BUCKET` | `vaultbsd` (default) |

The old per-port secrets (`RELEASE_SIGNING_KEY`, `PUBLISHER_DISPATCH_TOKEN`,
`PORTS_RELEASES_TOKEN`) and `keys/*.pub`/`repos.json` are obsolete and can be
deleted from the source repos once the migration is validated.

## Running a build

**Actions → Build with poudriere, sign, and publish VaultBSD packages → Run workflow**

| Input | Meaning |
| --- | --- |
| `target` | one target or `all` |
| `ports_ref` | `VaultBSD/ports` ref to build (branch/tag/SHA) |
| `refresh_jails` | update base ports trees and rebuild jails from src first (slow) |
| `allow_partial` | publish although some ports failed/are missing (they are pruned from R2) |
| `publish` | uncheck for a build-and-sign dry run (nothing uploaded) |
| `purge` | delete the target prefix in R2 after the build succeeds, then upload everything fresh |

A build fails by default if any listed port fails or is missing for the target,
so a broken port can never silently remove a package from the repository.

## Local/manual run on the builder

```sh
export PORTS_DIR=/path/to/VaultBSD/ports
export PKG_SIGNING_KEY_FILE=/path/to/vaultbsd-repo.key
sh scripts/build-target.sh releng-15.1          # -> work/releng-15.1/repo
# AWS_* credentials in the environment:
R2_BUCKET=vaultbsd bash scripts/publish-r2.sh releng-15.1
# clean republish (delete the target prefix first):
PURGE=1 R2_BUCKET=vaultbsd bash scripts/publish-r2.sh releng-15.1
```

## Client side

Unchanged: see `https://ports.vaultbsd.org/README.md` (mTLS client certificate,
`public.key`, `pkg` repo config). The published layout
`ports/<target>/amd64/{All/,meta.conf,data.pkg,packagesite.pkg}` is identical to
the previous pipeline.

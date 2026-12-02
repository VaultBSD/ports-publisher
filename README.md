# VaultBSD Ports Publisher

Centralized release verification, **ML-DSA-87** catalogue signing, and Cloudflare R2 publisher for `https://ports.vaultbsd.org/`.

Source port repositories never hold `PKG_SIGNING_KEY` or Cloudflare R2 write credentials. Instead:

1. Each port repository builds its `.pkg`, writes `SHA256SUMS`, signs `SHA256SUMS` (`SHA256SUMS.sig`) with its own **Ed25519** release key, attaches them to a GitHub Release, and sends `repository_dispatch` (`publish-package`) to this repository.
2. This repository's [publish workflow](.github/workflows/publish.yml) serializes runs globally, downloads the latest release for every enabled repository in [`repos.json`](repos.json), verifies `SHA256SUMS.sig`, `pkg_base` filename ownership, and SHA-256 digests via [`scripts/verify-release.sh`](scripts/verify-release.sh).
3. If the staged `All/*.pkg` set changed, a FreeBSD 15 VM builds and signs the combined repository catalogue (`pkg repo ./repo "mldsa:/tmp/repo.key"`) and [`scripts/publish-r2.sh`](scripts/publish-r2.sh) syncs packages and metadata to `s3://vaultbsd/ports/<target>/amd64/`.

## Repository Secrets & Variables

Set in **Settings → Secrets and variables → Actions**:

| Kind | Name | Purpose |
| --- | --- | --- |
| Secret | `PKG_SIGNING_KEY` | ML-DSA-87 private key matching `https://ports.vaultbsd.org/public.key` |
| Secret | `R2_ACCESS_KEY_ID` | Scoped R2 token Access Key ID (`Object Read & Write`, bucket `vaultbsd` only) |
| Secret | `R2_SECRET_ACCESS_KEY` | Scoped R2 token Secret Access Key |
| Secret | `PORTS_RELEASES_TOKEN` | Fine-Grained PAT with **Contents: Read-only** on enabled `VaultBSD/*` port repos |
| Variable | `CLOUDFLARE_ACCOUNT_ID` | `f8a637d550981b8cc888d187522cf66b` |
| Variable | `R2_BUCKET` | `vaultbsd` (default) |

## Onboarding a Port Repository

1. Commit the port repository's Ed25519 **public** release key under `keys/<repo>.pub`.
2. Add or enable its entry in [`repos.json`](repos.json) (claiming its unique `pkg_base` per target).
3. Merge via PR (CI validates `repos.json` and rejects any private key or duplicate `pkg_base`).
4. Run **Actions → Verify, Sign, and Publish VaultBSD Packages → Run workflow** (or trigger from the port's release workflow).

See `CI_GUIDELINE.md` in `VaultBSD/vaultbsd-terraform` for full source-repository setup instructions.

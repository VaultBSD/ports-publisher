# VaultBSD Ports Publisher

Centralized release verification, **ML-DSA-87** catalogue signing, and Cloudflare R2 publisher for `https://ports.vaultbsd.org/`.

Source port repositories never hold `PKG_SIGNING_KEY` or Cloudflare R2 write credentials. Instead:

1. Each port repository builds its `.pkg`, writes `SHA256SUMS`, signs `SHA256SUMS` (`SHA256SUMS.sig`) with its own **Ed25519** release key, attaches them to a GitHub Release, and triggers this repository via `workflow_dispatch` (preferred, requiring only `Actions: Write` + `Contents: Read`) or `repository_dispatch` (`publish-package`).
2. This repository's [publish workflow](.github/workflows/publish.yml) serializes runs globally, downloads the latest release for every enabled repository in [`repos.json`](repos.json), and verifies `SHA256SUMS.sig`, `pkg_base` filename ownership, SHA-256 digests, and the internal `.pkg` `+COMPACT_MANIFEST` (`name`, `version`, and target `abi`) via [`scripts/verify-release.sh`](scripts/verify-release.sh).
3. `All/` is rebuilt cleanly from verified releases. If the staged `All/*.pkg` set changed (or catalogue files are missing in R2), a FreeBSD 15 VM builds and signs the combined repository catalogue (`pkg repo ./repo "mldsa:/tmp/repo.key"`) and [`scripts/publish-r2.sh`](scripts/publish-r2.sh) verifies the ML-DSA signature and atomically syncs packages and metadata (`meta.conf` last) to `s3://vaultbsd/ports/<target>/amd64/`.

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

1. Commit the port repository's Ed25519 **public** release key under `keys/<repo>.pub` (use `"public_keys": ["keys/old.pub", "keys/new.pub"]` during zero-downtime key rotation).
2. Add or enable its entry in [`repos.json`](repos.json) (claiming its unique, non-overlapping `pkg_base` per target).
3. Merge via PR (CI validates `repos.json` and rejects any private key, non-Ed25519 key, symlink, duplicate key, or duplicate/prefix-overlapping `pkg_base`).
4. Run **Actions → Verify, Sign, and Publish VaultBSD Packages → Run workflow** (or trigger from the port's release workflow).

See `CI_GUIDELINE.md` in `VaultBSD/vaultbsd-terraform` for full source-repository setup instructions.

// Unit tests for repos.json validation, Ed25519 + +COMPACT_MANIFEST release verification,
// publish-r2.sh atomic fail-fast upload ordering, and helper script hygiene.
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {
  chmodSync,
  copyFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  symlinkSync,
  writeFileSync,
} from 'node:fs';
import {createHash} from 'node:crypto';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const ROOT = resolve(fileURLToPath(new URL('..', import.meta.url)));
const VALIDATOR = join(ROOT, 'scripts', 'validate-config.mjs');
const VERIFIER = join(ROOT, 'scripts', 'verify-release.sh');
const STAGER = join(ROOT, 'scripts', 'stage-target.sh');
const PUBLISHER = join(ROOT, 'scripts', 'publish-r2.sh');
const CREATE_KEY = join(ROOT, 'scripts', 'create-repo-key.sh');

function sha256(buf) {
  return createHash('sha256').update(buf).digest('hex');
}

function makeTempDir(prefix) {
  return mkdtempSync(join(tmpdir(), prefix));
}

function makeEd25519Keypair(dir, prefix = 'release') {
  const priv = join(dir, `${prefix}.key`);
  const pub = join(dir, `${prefix}.pub`);
  execFileSync('openssl', ['genpkey', '-algorithm', 'ED25519', '-out', priv]);
  execFileSync('openssl', ['pkey', '-in', priv, '-pubout', '-out', pub]);
  return {priv, pub};
}

function makeEcP256PublicKey(dir, prefix = 'ec') {
  const priv = join(dir, `${prefix}.key`);
  const pub = join(dir, `${prefix}.pub`);
  execFileSync('openssl', ['genpkey', '-algorithm', 'EC', '-pkeyopt', 'ec_paramgen_curve:P-256', '-out', priv]);
  execFileSync('openssl', ['pkey', '-in', priv, '-pubout', '-out', pub]);
  return {priv, pub};
}

function signFile(priv, infile, sigfile) {
  execFileSync('openssl', ['pkeyutl', '-sign', '-rawin', '-inkey', priv, '-in', infile, '-out', sigfile]);
}

// Build a real tar+zstd (or plain tar) .pkg archive containing +COMPACT_MANIFEST.
function makePkgArchive(destPath, manifestObj, opts = {}) {
  const stage = makeTempDir('pp-pkg-stage-');
  try {
    const members = [];
    if (manifestObj !== null) {
      writeFileSync(join(stage, '+COMPACT_MANIFEST'), JSON.stringify(manifestObj) + '\n');
      members.push(opts.dotPrefix ? './+COMPACT_MANIFEST' : '+COMPACT_MANIFEST');
    }
    writeFileSync(join(stage, 'payload.txt'), opts.payload || 'pkg-payload-v1\n');
    members.push(opts.dotPrefix ? './payload.txt' : 'payload.txt');
    const tarArgs = opts.plain ? ['-cf', destPath, '-C', stage, ...members]
      : ['--zstd', '-cf', destPath, '-C', stage, ...members];
    execFileSync('tar', tarArgs);
  } finally {
    rmSync(stage, {recursive: true, force: true});
  }
  return readFileSync(destPath);
}

// Build a tar+zstd catalogue archive (data.pkg / packagesite.pkg) with optional signature member.
function makeCatalogueArchive(destPath, dataName, sigBytes) {
  const stage = makeTempDir('pp-cat-stage-');
  try {
    const members = [dataName];
    writeFileSync(join(stage, dataName), '{"packages":[]}\n');
    if (sigBytes !== null) {
      writeFileSync(join(stage, 'signature'), sigBytes);
      members.unshift('signature');
    }
    execFileSync('tar', ['--zstd', '-cf', destPath, '-C', stage, ...members]);
  } finally {
    rmSync(stage, {recursive: true, force: true});
  }
}

test('validate-config.mjs accepts repository repos.json', () => {
  const res = spawnSync('node', [VALIDATOR, ROOT], {encoding: 'utf8'});
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stdout, /Validated \d+ repo\(s\)/);
});

test('validate-config.mjs supports public_keys rotation array and enforces strict key/glob/ownership checks', () => {
  const dir = makeTempDir('pp-cfg-');
  try {
    mkdirSync(join(dir, 'keys'));
    const k1 = makeEd25519Keypair(dir, 'k1');
    const k2 = makeEd25519Keypair(dir, 'k2');
    const k3 = makeEd25519Keypair(dir, 'k3');
    const ec = makeEcP256PublicKey(dir, 'ec');

    copyFileSync(k1.pub, join(dir, 'keys', 'a-old.pub'));
    copyFileSync(k2.pub, join(dir, 'keys', 'a-new.pub'));
    copyFileSync(k3.pub, join(dir, 'keys', 'b.pub'));
    copyFileSync(ec.pub, join(dir, 'keys', 'ec.pub'));

    // 0) Valid public_keys rotation array -> passes
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/example',
        enabled: true,
        public_keys: ['keys/a-old.pub', 'keys/a-new.pub'],
        packages: [{target: 'releng-15.1', pkg_base: 'example', asset_glob: 'example-*.pkg'}],
      }],
    }));
    let res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.equal(res.status, 0, res.stderr);

    // 1) Reject PRIVATE KEY in keys/*.pub
    copyFileSync(k1.priv, join(dir, 'keys', 'bad.pub'));
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/example',
        enabled: true,
        public_key: 'keys/bad.pub',
        packages: [{target: 'releng-15.1', pkg_base: 'example', asset_glob: 'example-*.pkg'}],
      }],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /PRIVATE KEY/);

    // 2) Reject non-Ed25519 PEM public key (EC P-256)
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/example',
        enabled: true,
        public_key: 'keys/ec.pub',
        packages: [{target: 'releng-15.1', pkg_base: 'example', asset_glob: 'example-*.pkg'}],
      }],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Ed25519/);

    // 3) Reject duplicate pubkey shared across two repos
    copyFileSync(k1.pub, join(dir, 'keys', 'dup.pub'));
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [
        {
          repo: 'VaultBSD/a',
          enabled: true,
          public_key: 'keys/a-old.pub',
          packages: [{target: 'releng-15.1', pkg_base: 'alpha', asset_glob: 'alpha-*.pkg'}],
        },
        {
          repo: 'VaultBSD/b',
          enabled: true,
          public_key: 'keys/dup.pub',
          packages: [{target: 'releng-15.1', pkg_base: 'beta', asset_glob: 'beta-*.pkg'}],
        },
      ],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /duplicates key/);

    // 4) Reject symlink escape in keys/
    symlinkSync(k3.pub, join(dir, 'keys', 'escape.pub'));
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/a',
        enabled: true,
        public_key: 'keys/escape.pub',
        packages: [{target: 'releng-15.1', pkg_base: 'alpha', asset_glob: 'alpha-*.pkg'}],
      }],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /symlink/);

    // 5) Reject duplicate (target, pkg_base)
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [
        {
          repo: 'VaultBSD/a',
          enabled: true,
          public_key: 'keys/a-old.pub',
          packages: [{target: 'releng-15.1', pkg_base: 'shared-pkg', asset_glob: 'shared-pkg-*.pkg'}],
        },
        {
          repo: 'VaultBSD/b',
          enabled: true,
          public_key: 'keys/b.pub',
          packages: [{target: 'releng-15.1', pkg_base: 'shared-pkg', asset_glob: 'shared-pkg-*.pkg'}],
        },
      ],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Duplicate package claim/);

    // 6) Reject prefix-overlapping pkg_base (foo vs foo-kmod) across different repos on same target
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [
        {
          repo: 'VaultBSD/a',
          enabled: true,
          public_key: 'keys/a-old.pub',
          packages: [{target: 'releng-15.1', pkg_base: 'foo', asset_glob: 'foo-*.pkg'}],
        },
        {
          repo: 'VaultBSD/b',
          enabled: true,
          public_key: 'keys/b.pub',
          packages: [{target: 'releng-15.1', pkg_base: 'foo-kmod', asset_glob: 'foo-kmod-*.pkg'}],
        },
      ],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Prefix-overlapping pkg_base/);

    // 6b) Allow prefix-overlapping flavors (noctalia-shell vs noctalia-shell-devel) within the SAME repo
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [
        {
          repo: 'VaultBSD/noctalia-shell',
          enabled: true,
          public_key: 'keys/a-old.pub',
          packages: [
            {target: 'releng-15.1', pkg_base: 'noctalia-shell', asset_glob: 'noctalia-shell-*.pkg'},
            {target: 'releng-15.1', pkg_base: 'noctalia-shell-devel', asset_glob: 'noctalia-shell-devel-*.pkg'},
          ],
        },
      ],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.equal(res.status, 0, res.stderr);

    // 7) Reject path traversal in public_key and .. in repo slug
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/..evil',
        enabled: false,
        public_key: 'keys/../evil.pub',
        packages: [{target: 'releng-15.1', pkg_base: 'a', asset_glob: 'a-*.pkg'}],
      }],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Invalid repo slug/);

    // 8) Reject invalid asset_glob (wrong prefix or unsafe chars)
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/a',
        enabled: true,
        public_key: 'keys/a-old.pub',
        packages: [{target: 'releng-15.1', pkg_base: 'alpha', asset_glob: 'alpha-[0-9]*.pkg'}],
      }],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /invalid asset_glob/);

    // 9) Reject mismatched target suffix (--<other-target>.pkg)
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1', 'releng-15.2'],
      repos: [{
        repo: 'VaultBSD/a',
        enabled: true,
        public_key: 'keys/a-old.pub',
        packages: [{target: 'releng-15.1', pkg_base: 'alpha', asset_glob: 'alpha-*--releng-15.2.pkg'}],
      }],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /does not match target/);
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

test('verify-release.sh verifies valid .pkg archives (+COMPACT_MANIFEST) and rejects tampering/spoofing/ABI mismatch', () => {
  const dir = makeTempDir('pp-rel-');
  try {
    mkdirSync(join(dir, 'other'));
    const {priv, pub} = makeEd25519Keypair(dir);
    const other = makeEd25519Keypair(join(dir, 'other'));

    const pkgName = 'intel-ax200-kmod-0.1.3.1501000.pkg';
    const pkgPath = join(dir, pkgName);
    const pkgBytes = makePkgArchive(pkgPath, {
      name: 'intel-ax200-kmod',
      version: '0.1.3.1501000',
      abi: 'FreeBSD:15:amd64',
    });

    const sumsPath = join(dir, 'SHA256SUMS');
    const sigPath = join(dir, 'SHA256SUMS.sig');
    writeFileSync(sumsPath, `${sha256(pkgBytes)}  ${pkgName}\n`);
    signFile(priv, sumsPath, sigPath);

    // 1) Valid signature + matching SHA-256 + valid +COMPACT_MANIFEST -> passes
    let res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', sumsPath, sigPath, pkgPath], {
      encoding: 'utf8',
    });
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /Verified intel-ax200-kmod-0\.1\.3\.1501000\.pkg/);

    // 2) Valid NO_ARCH (FreeBSD:15:*) + PORTREVISION/PORTEPOCH + ./+COMPACT_MANIFEST + CRLF/*/./uppercase SHA256SUMS -> passes
    const noarchName = 'tpm2-secure-boot-0.0.1_2,1.pkg';
    const noarchPath = join(dir, noarchName);
    const noarchBytes = makePkgArchive(
      noarchPath,
      {name: 'tpm2-secure-boot', version: '0.0.1_2,1', abi: 'FreeBSD:15:*'},
      {dotPrefix: true},
    );
    const crlfSums = join(dir, 'SHA256SUMS.crlf');
    const crlfSig = join(dir, 'SHA256SUMS.crlf.sig');
    writeFileSync(crlfSums, `${sha256(noarchBytes).toUpperCase()} *./${noarchName}\r\n`);
    signFile(priv, crlfSums, crlfSig);
    res = spawnSync('bash', [VERIFIER, pub, 'tpm2-secure-boot', 'releng-15.1', crlfSums, crlfSig, noarchPath], {
      encoding: 'utf8',
    });
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /abi FreeBSD:15:\*/);

    // 3) Valid FreeBSD:16:amd64 on current-16 -> passes
    const cur16Name = 'intel-ax200-kmod-0.1.3.1600001.pkg';
    const cur16Path = join(dir, cur16Name);
    const cur16Bytes = makePkgArchive(cur16Path, {
      name: 'intel-ax200-kmod',
      version: '0.1.3.1600001',
      abi: 'FreeBSD:16:amd64',
    });
    const cur16Sums = join(dir, 'SHA256SUMS.16');
    const cur16Sig = join(dir, 'SHA256SUMS.16.sig');
    writeFileSync(cur16Sums, `${sha256(cur16Bytes)}  ${cur16Name}\n`);
    signFile(priv, cur16Sums, cur16Sig);
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'current-16', cur16Sums, cur16Sig, cur16Path], {
      encoding: 'utf8',
    });
    assert.equal(res.status, 0, res.stderr);

    // 4) ABI mismatch: FreeBSD:15:amd64 rejected on current-16
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'current-16', sumsPath, sigPath, pkgPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /incompatible with target 'current-16'/);

    // 5) +COMPACT_MANIFEST name spoofing (filename matches pkg_base, internal name claims tpm2-secure-boot) -> fails
    const spoofManifestPath = join(dir, 'intel-ax200-kmod-9.9.9.pkg');
    const spoofManifestBytes = makePkgArchive(spoofManifestPath, {
      name: 'tpm2-secure-boot',
      version: '9.9.9',
      abi: 'FreeBSD:15:amd64',
    });
    const smSums = join(dir, 'SHA256SUMS.sm');
    const smSig = join(dir, 'SHA256SUMS.sm.sig');
    writeFileSync(smSums, `${sha256(spoofManifestBytes)}  intel-ax200-kmod-9.9.9.pkg\n`);
    signFile(priv, smSums, smSig);
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', smSums, smSig, spoofManifestPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /does not match expected pkg_base/);

    // 6) +COMPACT_MANIFEST version mismatch -> fails
    const verMismatchPath = join(dir, 'intel-ax200-kmod-1.0.0.pkg');
    const verMismatchBytes = makePkgArchive(verMismatchPath, {
      name: 'intel-ax200-kmod',
      version: '2.0.0',
      abi: 'FreeBSD:15:amd64',
    });
    const vmSums = join(dir, 'SHA256SUMS.vm');
    const vmSig = join(dir, 'SHA256SUMS.vm.sig');
    writeFileSync(vmSums, `${sha256(verMismatchBytes)}  intel-ax200-kmod-1.0.0.pkg\n`);
    signFile(priv, vmSums, vmSig);
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', vmSums, vmSig, verMismatchPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /does not match filename/);

    // 7) Hyphen in version_part (foo trying to claim foo-kmod-1.0.pkg) -> fails
    const hyphenPath = join(dir, 'foo-kmod-1.0.pkg');
    const hyphenBytes = makePkgArchive(hyphenPath, {
      name: 'foo-kmod',
      version: '1.0',
      abi: 'FreeBSD:15:amd64',
    });
    const hySums = join(dir, 'SHA256SUMS.hy');
    const hySig = join(dir, 'SHA256SUMS.hy.sig');
    writeFileSync(hySums, `${sha256(hyphenBytes)}  foo-kmod-1.0.pkg\n`);
    signFile(priv, hySums, hySig);
    res = spawnSync('bash', [VERIFIER, pub, 'foo', 'releng-15.1', hySums, hySig, hyphenPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /invalid version\/extension suffix/);

    // 8) Missing +COMPACT_MANIFEST -> fails
    const noManPath = join(dir, 'intel-ax200-kmod-0.0.1.pkg');
    const noManBytes = makePkgArchive(noManPath, null);
    const nmSums = join(dir, 'SHA256SUMS.nm');
    const nmSig = join(dir, 'SHA256SUMS.nm.sig');
    writeFileSync(nmSums, `${sha256(noManBytes)}  intel-ax200-kmod-0.0.1.pkg\n`);
    signFile(priv, nmSums, nmSig);
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', nmSums, nmSig, noManPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /must contain exactly one \+COMPACT_MANIFEST/);

    // 9) Duplicate SHA256SUMS entries -> fails
    const dupSums = join(dir, 'SHA256SUMS.dup');
    const dupSig = join(dir, 'SHA256SUMS.dup.sig');
    writeFileSync(dupSums, `${sha256(pkgBytes)}  ${pkgName}\n${sha256(pkgBytes)}  ./${pkgName}\n`);
    signFile(priv, dupSums, dupSig);
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', dupSums, dupSig, pkgPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Duplicate entries/);

    // 10) Symlink .pkg or symlink pubkey -> fails
    const symPkg = join(dir, 'intel-ax200-kmod-0.1.3.1501000.sym.pkg');
    symlinkSync(pkgPath, symPkg);
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', sumsPath, sigPath, symPkg], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /symlink/);

    const symPub = join(dir, 'pub.sym');
    symlinkSync(pub, symPub);
    res = spawnSync('bash', [VERIFIER, symPub, 'intel-ax200-kmod', 'releng-15.1', sumsPath, sigPath, pkgPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /symlink/);

    // 11) Wrong public key -> fails
    res = spawnSync('bash', [VERIFIER, other.pub, 'intel-ax200-kmod', 'releng-15.1', sumsPath, sigPath, pkgPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Signature verification failed/);

    // 12) Private key passed as public key -> fails
    res = spawnSync('bash', [VERIFIER, priv, 'intel-ax200-kmod', 'releng-15.1', sumsPath, sigPath, pkgPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /PRIVATE KEY/);

    // 13) Spoofed pkg_base filename -> fails even if signed in SHA256SUMS
    const spoofPath = join(dir, 'evil-pkg-1.0.pkg');
    const spoofBytes = makePkgArchive(spoofPath, {name: 'evil-pkg', version: '1.0', abi: 'FreeBSD:15:amd64'});
    const spoofSums = join(dir, 'SHA256SUMS.spoof');
    const spoofSig = join(dir, 'SHA256SUMS.spoof.sig');
    writeFileSync(spoofSums, `${sha256(spoofBytes)}  evil-pkg-1.0.pkg\n`);
    signFile(priv, spoofSums, spoofSig);
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', spoofSums, spoofSig, spoofPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /does not match allowed prefix/);

    // 14) Tampered SHA256SUMS -> fails signature check
    const origSums = readFileSync(sumsPath, 'utf8');
    writeFileSync(sumsPath, origSums + '# tampered\n');
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', sumsPath, sigPath, pkgPath], {
      encoding: 'utf8',
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Signature verification failed/);

    // 15) Tampered .pkg bytes (and multi-pkg partial tamper) -> fails hash check
    const pkg2Name = 'intel-ax200-kmod-0.1.4.1501000.pkg';
    const pkg2Path = join(dir, pkg2Name);
    const pkg2Bytes = makePkgArchive(pkg2Path, {
      name: 'intel-ax200-kmod',
      version: '0.1.4.1501000',
      abi: 'FreeBSD:15:amd64',
    });
    writeFileSync(sumsPath, `${sha256(pkgBytes)}  ${pkgName}\n${sha256(pkg2Bytes)}  ${pkg2Name}\n`);
    signFile(priv, sumsPath, sigPath);
    writeFileSync(pkg2Path, Buffer.from('tampered-binary-bytes'));
    res = spawnSync(
      'bash',
      [VERIFIER, pub, 'intel-ax200-kmod', 'releng-15.1', sumsPath, sigPath, pkgPath, pkg2Path],
      {encoding: 'utf8'},
    );
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /SHA-256 mismatch/);
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

test('publish-r2.sh verifies ML-DSA signatures, uploads symlinks with meta.conf last, and fails fast', () => {
  const dir = makeTempDir('pp-pub-');
  try {
    mkdirSync(join(dir, 'scripts'), {recursive: true});
    mkdirSync(join(dir, 'bin'), {recursive: true});
    const repoDir = join(dir, 'work', 'releng-15.1', 'repo');
    mkdirSync(join(repoDir, 'All'), {recursive: true});

    const scriptCopy = join(dir, 'scripts', 'publish-r2.sh');
    copyFileSync(PUBLISHER, scriptCopy);
    chmodSync(scriptCopy, 0o755);

    const logFile = join(dir, 'aws.log');
    const mockAws = join(dir, 'bin', 'aws');
    writeFileSync(
      mockAws,
      `#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "${logFile}"
if [[ -n "\${MOCK_AWS_FAIL_ON:-}" && "$*" == *"\${MOCK_AWS_FAIL_ON}"* ]]; then
  echo "simulated aws error on $*" >&2
  exit 1
fi
`,
    );
    chmodSync(mockAws, 0o755);

    const env = {
      ...process.env,
      PATH: `${join(dir, 'bin')}:${process.env.PATH}`,
      R2_BUCKET: 'vaultbsd-test',
    };

    writeFileSync(join(repoDir, 'All', 'bsdupowerd-0.1.0.pkg'), 'pkg-data');
    writeFileSync(join(repoDir, 'meta.conf'), 'version = 2;\n');

    // 1) Missing data.pkg / packagesite.pkg -> fails
    let res = spawnSync('bash', [scriptCopy, 'releng-15.1'], {encoding: 'utf8', env});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Missing .*data\.pkg/);

    // 2) Unsigned data.pkg (missing signature entry) -> fails
    makeCatalogueArchive(join(repoDir, 'data.pkg'), 'data', null);
    makeCatalogueArchive(join(repoDir, 'packagesite.pkg'), 'packagesite.yaml', Buffer.from('$PKGSIGN:mldsa$sigbytes'));
    res = spawnSync('bash', [scriptCopy, 'releng-15.1'], {encoding: 'utf8', env});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /no signature entry/);

    // 3) Non-ML-DSA signature header -> fails
    makeCatalogueArchive(join(repoDir, 'data.pkg'), 'data', Buffer.from('not-mldsa-signature'));
    res = spawnSync('bash', [scriptCopy, 'releng-15.1'], {encoding: 'utf8', env});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /not ML-DSA/);

    // 3b) Bare 15-byte $PKGSIGN:mldsa$ header with 0 signature bytes -> fails
    makeCatalogueArchive(join(repoDir, 'data.pkg'), 'data', Buffer.from('$PKGSIGN:mldsa$'));
    res = spawnSync('bash', [scriptCopy, 'releng-15.1'], {encoding: 'utf8', env});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /truncated/);

    // 4) Valid ML-DSA archives + symlink (data.tzst -> data.pkg): verify strict upload order
    makeCatalogueArchive(join(repoDir, 'data.pkg'), 'data', Buffer.from('$PKGSIGN:mldsa$validmldsasig'));
    symlinkSync('data.pkg', join(repoDir, 'data.tzst'));

    res = spawnSync('bash', [scriptCopy, 'releng-15.1'], {encoding: 'utf8', env});
    assert.equal(res.status, 0, res.stderr);

    const calls = readFileSync(logFile, 'utf8').trim().split('\n');
    assert.match(calls[0], /^s3 sync work\/releng-15\.1\/repo\/All s3:\/\/vaultbsd-test\/ports\/releng-15\.1\/amd64\/All/);
    // All metadata cp calls (including symlink data.tzst) happen before meta.conf
    const metaIdx = calls.findIndex((c) => c.includes('meta.conf'));
    const dataIdx = calls.findIndex((c) => c.includes('data.pkg'));
    const tzstIdx = calls.findIndex((c) => c.includes('data.tzst'));
    const siteIdx = calls.findIndex((c) => c.includes('packagesite.pkg'));
    const deleteIdx = calls.findIndex((c) => c.includes('--delete'));
    assert.ok(dataIdx > 0 && tzstIdx > 0 && siteIdx > 0, `Expected metadata uploads in: ${calls.join(' | ')}`);
    assert.ok(metaIdx > dataIdx && metaIdx > tzstIdx && metaIdx > siteIdx, `meta.conf must upload last: ${calls.join(' | ')}`);
    assert.equal(deleteIdx, calls.length - 1, 'prune sync --delete must run last');
    assert.match(calls[deleteIdx], /--exclude \.keep --exclude \*\/\.keep/);

    // 5) Fail-fast: error during metadata upload stops immediately and NEVER runs --delete
    writeFileSync(logFile, '');
    res = spawnSync('bash', [scriptCopy, 'releng-15.1'], {
      encoding: 'utf8',
      env: {...env, MOCK_AWS_FAIL_ON: 'packagesite.pkg'},
    });
    assert.notEqual(res.status, 0);
    const failCalls = readFileSync(logFile, 'utf8').trim().split('\n');
    assert.equal(
      failCalls.some((c) => c.includes('--delete') || c.includes('meta.conf')),
      false,
      `Should fail fast before meta.conf or --delete: ${failCalls.join(' | ')}`,
    );
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

test('create-repo-key.sh validates name, sets strict permissions, and refuses clobbering', () => {
  const dir = makeTempDir('pp-key-');
  try {
    // Reject invalid names
    let res = spawnSync('sh', [CREATE_KEY, '../evil'], {cwd: dir, encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    res = spawnSync('sh', [CREATE_KEY, '-flag'], {cwd: dir, encoding: 'utf8'});
    assert.notEqual(res.status, 0);

    // Create valid keypair with 0400 private key
    res = spawnSync('sh', [CREATE_KEY, 'demo-port'], {cwd: dir, encoding: 'utf8'});
    assert.equal(res.status, 0, res.stderr);
    const privMode = statSync(join(dir, 'demo-port-release.key')).mode & 0o777;
    assert.equal(privMode, 0o400);

    // Refuse overwriting existing keypair
    res = spawnSync('sh', [CREATE_KEY, 'demo-port'], {cwd: dir, encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /refusing to overwrite/);
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

test('stage-target.sh handles kmod REQ_TARGET matching, clean All/ rebuild, and API error distinction', () => {
  const dir = makeTempDir('pp-stage-');
  try {
    mkdirSync(join(dir, 'scripts'), {recursive: true});
    mkdirSync(join(dir, 'keys'), {recursive: true});
    mkdirSync(join(dir, 'bin'), {recursive: true});
    mkdirSync(join(dir, 'r2-seed'), {recursive: true});
    mkdirSync(join(dir, 'release-assets'), {recursive: true});

    const stageCopy = join(dir, 'scripts', 'stage-target.sh');
    const verifyCopy = join(dir, 'scripts', 'verify-release.sh');
    copyFileSync(STAGER, stageCopy);
    copyFileSync(VERIFIER, verifyCopy);
    chmodSync(stageCopy, 0o755);
    chmodSync(verifyCopy, 0o755);

    const kmodKeys = makeEd25519Keypair(dir, 'kmod');
    copyFileSync(kmodKeys.pub, join(dir, 'keys', 'kmod.pub'));

    // Build a valid signed 15.1 kmod package + SHA256SUMS + SHA256SUMS.sig
    const pkgName = 'demo-kmod-0.1.0.1501000.pkg';
    const pkgPath = join(dir, 'release-assets', pkgName);
    const pkgBytes = makePkgArchive(pkgPath, {
      name: 'demo-kmod',
      version: '0.1.0.1501000',
      abi: 'FreeBSD:15:amd64',
    });
    const sumsPath = join(dir, 'release-assets', 'SHA256SUMS');
    const sigPath = join(dir, 'release-assets', 'SHA256SUMS.sig');
    writeFileSync(sumsPath, `${sha256(pkgBytes)}  ${pkgName}\n`);
    signFile(kmodKeys.priv, sumsPath, sigPath);

    // Seed mock R2 All/ with a stale package from a disabled/removed repo
    writeFileSync(join(dir, 'r2-seed', 'stale-removed-0.1.0.pkg'), 'stale-unverified-bytes');

    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1', 'releng-15.2'],
      repos: [{
        repo: 'VaultBSD/demo-kmod',
        enabled: true,
        public_key: 'keys/kmod.pub',
        packages: [
          {target: 'releng-15.1', pkg_base: 'demo-kmod', asset_glob: 'demo-kmod-*.1501000*.pkg'},
          {target: 'releng-15.2', pkg_base: 'demo-kmod', asset_glob: 'demo-kmod-*.1502000*.pkg'},
        ],
      }],
    }));

    // Mock aws CLI: copies r2-seed into prev_all on `s3 sync`, returns 404 on head-object
    const mockAws = join(dir, 'bin', 'aws');
    writeFileSync(
      mockAws,
      `#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "s3" && "$2" == "sync" ]]; then
  cp -a "${join(dir, 'r2-seed')}"/. "$4"/
  exit 0
fi
if [[ "$1" == "s3api" && "$2" == "head-object" ]]; then
  echo "An error occurred (404) when calling the HeadObject operation: Not Found" >&2
  exit 254
fi
exit 1
`,
    );
    chmodSync(mockAws, 0o755);

    // Mock gh CLI controlled via MOCK_GH_MODE
    const mockGh = join(dir, 'bin', 'gh');
    writeFileSync(
      mockGh,
      `#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "api" ]]; then
  case "\${MOCK_GH_MODE:-valid_151}" in
    valid_151)
      printf '{"tag_name":"v0.1.0","assets":[{"name":"%s"},{"name":"SHA256SUMS"},{"name":"SHA256SUMS.sig"}]}\n' "${pkgName}"
      exit 0
      ;;
    no_matching_any)
      printf '{"tag_name":"v0.1.0","assets":[{"name":"unrelated-0.1.0.pkg"},{"name":"SHA256SUMS"},{"name":"SHA256SUMS.sig"}]}\n'
      exit 0
      ;;
    http_403)
      printf '{"message":"API rate limit exceeded","status":"403"}\n'
      echo "gh: API rate limit exceeded (HTTP 403)" >&2
      exit 1
      ;;
  esac
fi
if [[ "$1" == "release" && "$2" == "download" ]]; then
  dl_dir=""
  while [[ "$#" -gt 0 ]]; do
    if [[ "$1" == "--dir" ]]; then dl_dir="$2"; shift 2; else shift; fi
  done
  cp -a "${join(dir, 'release-assets')}"/. "$dl_dir"/
  exit 0
fi
exit 1
`,
    );
    chmodSync(mockGh, 0o755);

    // If host lacks jq (e.g. local dev without jq), install a tiny Node jq shim covering stage-target.sh queries.
    // On Ubuntu CI where real jq is installed, real jq is used directly.
    const hasRealJq = spawnSync('sh', ['-c', 'command -v jq'], {encoding: 'utf8'}).status === 0;
    if (!hasRealJq) {
      const shimJq = join(dir, 'bin', 'jq');
      writeFileSync(
        shimJq,
        `#!/usr/bin/env node
const fs = require('node:fs');
const args = process.argv.slice(2);
const vars = {};
let compact = false, raw = false;
const pos = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '-c') compact = true;
  else if (args[i] === '-r' || args[i] === '-er' || args[i] === '-re') raw = true;
  else if (args[i] === '--arg') { vars[args[i + 1]] = args[i + 2]; i += 2; }
  else pos.push(args[i]);
}
const expr = pos[0];
const input = pos[1] ? fs.readFileSync(pos[1], 'utf8') : fs.readFileSync(0, 'utf8');
const data = JSON.parse(input);
if (expr.includes('reqstr("name")')) {
  for (const k of ['name', 'version', 'abi']) {
    if (typeof data[k] !== 'string' || !data[k] || /[\\r\\n]/.test(data[k])) process.exit(1);
    console.log(data[k]);
  }
} else if (expr.includes('reqstr("name")')) {
  for (const k of ['name', 'version', 'abi']) {
    if (typeof data[k] !== 'string' || !data[k] || /[\\r\\n]/.test(data[k])) process.exit(1);
    console.log(data[k]);
  }
} else if (expr.includes('select(.target == $t)')) {
  for (const r of data.repos) {
    if (!r.enabled) continue;
    const pks = Array.from(new Set([...(r.public_keys || []), ...(r.public_key ? [r.public_key] : [])]));
    for (const p of r.packages) {
      if (p.target === vars.t) {
        console.log(JSON.stringify({repo: r.repo, public_keys: pks, pkg_base: p.pkg_base, asset_glob: p.asset_glob}));
      }
    }
  }
} else if (expr.includes('select(.repo == $r) | .packages[]')) {
  for (const r of data.repos) {
    if (r.repo === vars.r) {
      for (const p of r.packages) console.log(p.target + '\\t' + p.pkg_base + '\\t' + p.asset_glob);
    }
  }
} else if (expr === '.repo') console.log(data.repo);
else if (expr === '.pkg_base') console.log(data.pkg_base);
else if (expr === '.asset_glob') console.log(data.asset_glob);
else if (expr === '.public_keys[]') { for (const k of data.public_keys) console.log(k); }
else if (expr === '.tag_name // empty') { if (data.tag_name) console.log(data.tag_name); }
else if (expr === '.assets[].name') { for (const a of (data.assets || [])) console.log(a.name); }
else if (expr === '.status // ""') console.log(data.status || '');
else if (expr === '.message // ""') console.log(data.message || '');
else { console.error('Unsupported jq expr in test shim:', expr); process.exit(2); }
`,
      );
      chmodSync(shimJq, 0o755);
    }

    const baseEnv = {
      ...process.env,
      PATH: `${join(dir, 'bin')}:${process.env.PATH}`,
      R2_BUCKET: 'vaultbsd-test',
      PORTS_RELEASES_TOKEN: 'dummy-token',
      DISPATCH_REPO: 'VaultBSD/demo-kmod',
    };

    // 1) REQ_TARGET=all on releng-15.2 when release has 15.1 asset -> skips cleanly with notice, changed=false
    let res = spawnSync('bash', [stageCopy, 'releng-15.2'], {
      encoding: 'utf8',
      env: {...baseEnv, REQ_TARGET: 'all', MOCK_GH_MODE: 'valid_151'},
    });
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /matched another target/);
    assert.match(res.stdout, /changed=false/);

    // 2) REQ_TARGET=releng-15.2 (explicitly requested) when release only has 15.1 asset -> fails hard
    res = spawnSync('bash', [stageCopy, 'releng-15.2'], {
      encoding: 'utf8',
      env: {...baseEnv, REQ_TARGET: 'releng-15.2', MOCK_GH_MODE: 'valid_151'},
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /explicitly requested target releng-15\.2/);

    // 3) REQ_TARGET=all when release matches ZERO configured targets in repos.json -> fails hard
    res = spawnSync('bash', [stageCopy, 'releng-15.2'], {
      encoding: 'utf8',
      env: {...baseEnv, REQ_TARGET: 'all', MOCK_GH_MODE: 'no_matching_any'},
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /no asset matching any configured target glob/);

    // 4) Non-404 GitHub API error (HTTP 403) -> fails hard
    res = spawnSync('bash', [stageCopy, 'releng-15.1'], {
      encoding: 'utf8',
      env: {...baseEnv, REQ_TARGET: 'all', MOCK_GH_MODE: 'http_403'},
    });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /GitHub API error/);

    // 5) REQ_TARGET=all on releng-15.1 with valid signed 15.1 pkg -> stages cleanly, NEVER carries over stale R2 pkg
    res = spawnSync('bash', [stageCopy, 'releng-15.1'], {
      encoding: 'utf8',
      env: {...baseEnv, REQ_TARGET: 'all', MOCK_GH_MODE: 'valid_151'},
    });
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /changed=true/);
    assert.doesNotThrow(() => statSync(join(dir, 'work', 'releng-15.1', 'repo', 'All', pkgName)));
    assert.throws(() => statSync(join(dir, 'work', 'releng-15.1', 'repo', 'All', 'stale-removed-0.1.0.pkg')));
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

test('stage-target.sh stages multi-flavor packages from one repo without glob collision', () => {
  const dir = makeTempDir('pp-multi-');
  try {
    mkdirSync(join(dir, 'scripts'), {recursive: true});
    mkdirSync(join(dir, 'keys'), {recursive: true});
    mkdirSync(join(dir, 'bin'), {recursive: true});
    mkdirSync(join(dir, 'r2-seed'), {recursive: true});
    mkdirSync(join(dir, 'release-assets'), {recursive: true});

    const stageCopy = join(dir, 'scripts', 'stage-target.sh');
    const verifyCopy = join(dir, 'scripts', 'verify-release.sh');
    copyFileSync(STAGER, stageCopy);
    copyFileSync(VERIFIER, verifyCopy);
    chmodSync(stageCopy, 0o755);
    chmodSync(verifyCopy, 0o755);

    const portKeys = makeEd25519Keypair(dir, 'noctalia-shell');
    copyFileSync(portKeys.pub, join(dir, 'keys', 'noctalia-shell.pub'));

    const relPkg = 'noctalia-shell-5.6.0.5.pkg';
    const develPkg = 'noctalia-shell-devel-5.6.0.20261202.pkg';
    const relBytes = makePkgArchive(join(dir, 'release-assets', relPkg), {
      name: 'noctalia-shell',
      version: '5.6.0.5',
      abi: 'FreeBSD:15:amd64',
    });
    const develBytes = makePkgArchive(join(dir, 'release-assets', develPkg), {
      name: 'noctalia-shell-devel',
      version: '5.6.0.20261202',
      abi: 'FreeBSD:15:amd64',
    });

    const sumsPath = join(dir, 'release-assets', 'SHA256SUMS');
    const sigPath = join(dir, 'release-assets', 'SHA256SUMS.sig');
    writeFileSync(
      sumsPath,
      `${sha256(relBytes)}  ${relPkg}\n${sha256(develBytes)}  ${develPkg}\n`,
    );
    signFile(portKeys.priv, sumsPath, sigPath);

    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/noctalia-shell',
        enabled: true,
        public_key: 'keys/noctalia-shell.pub',
        packages: [
          {target: 'releng-15.1', pkg_base: 'noctalia-shell', asset_glob: 'noctalia-shell-*.pkg'},
          {target: 'releng-15.1', pkg_base: 'noctalia-shell-devel', asset_glob: 'noctalia-shell-devel-*.pkg'},
        ],
      }],
    }));

    const mockAws = join(dir, 'bin', 'aws');
    writeFileSync(
      mockAws,
      `#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "s3" && "$2" == "sync" ]]; then
  exit 0
fi
if [[ "$1" == "s3api" && "$2" == "head-object" ]]; then
  echo "An error occurred (404) when calling the HeadObject operation: Not Found" >&2
  exit 254
fi
exit 1
`,
    );
    chmodSync(mockAws, 0o755);

    const mockGh = join(dir, 'bin', 'gh');
    writeFileSync(
      mockGh,
      `#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "api" ]]; then
  printf '{"tag_name":"devel-5.6.0.20261202","assets":[{"name":"%s"},{"name":"%s"},{"name":"SHA256SUMS"},{"name":"SHA256SUMS.sig"}]}\n' "${relPkg}" "${develPkg}"
  exit 0
fi
if [[ "$1" == "release" && "$2" == "download" ]]; then
  dl_dir=""
  patterns=()
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --dir) dl_dir="$2"; shift 2 ;;
      --pattern) patterns+=("$2"); shift 2 ;;
      *) shift ;;
    esac
  done
  for p in "\${patterns[@]}"; do
    for src in "${join(dir, 'release-assets')}"/$p; do
      [[ -e "$src" ]] && cp -a "$src" "$dl_dir"/
    done
  done
  exit 0
fi
exit 1
`,
    );
    chmodSync(mockGh, 0o755);

    const hasRealJq = spawnSync('sh', ['-c', 'command -v jq'], {encoding: 'utf8'}).status === 0;
    if (!hasRealJq) {
      const shimJq = join(dir, 'bin', 'jq');
      writeFileSync(
        shimJq,
        `#!/usr/bin/env node
const fs = require('node:fs');
const args = process.argv.slice(2);
const vars = {};
const pos = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '-c' || args[i] === '-r' || args[i] === '-er' || args[i] === '-re') continue;
  if (args[i] === '--arg') { vars[args[i + 1]] = args[i + 2]; i += 2; }
  else pos.push(args[i]);
}
const expr = pos[0];
const input = pos[1] ? fs.readFileSync(pos[1], 'utf8') : fs.readFileSync(0, 'utf8');
const data = JSON.parse(input);
if (expr.includes('reqstr("name")')) {
  for (const k of ['name', 'version', 'abi']) {
    if (typeof data[k] !== 'string' || !data[k] || /[\\r\\n]/.test(data[k])) process.exit(1);
    console.log(data[k]);
  }
} else if (expr.includes('select(.target == $t)')) {
  for (const r of data.repos) {
    if (!r.enabled) continue;
    const pks = Array.from(new Set([...(r.public_keys || []), ...(r.public_key ? [r.public_key] : [])]));
    for (const p of r.packages) {
      if (p.target === vars.t) {
        console.log(JSON.stringify({repo: r.repo, public_keys: pks, pkg_base: p.pkg_base, asset_glob: p.asset_glob}));
      }
    }
  }
} else if (expr.includes('select(.repo == $r) | .packages[]')) {
  for (const r of data.repos) {
    if (r.repo === vars.r) for (const p of r.packages) console.log(p.target + '\\t' + p.pkg_base + '\\t' + p.asset_glob);
  }
} else if (expr === '.repo') console.log(data.repo);
else if (expr === '.pkg_base') console.log(data.pkg_base);
else if (expr === '.asset_glob') console.log(data.asset_glob);
else if (expr === '.public_keys[]') { for (const k of data.public_keys) console.log(k); }
else if (expr === '.tag_name // empty') { if (data.tag_name) console.log(data.tag_name); }
else if (expr === '.assets[].name') { for (const a of (data.assets || [])) console.log(a.name); }
else if (expr === '.status // ""') console.log(data.status || '');
else if (expr === '.message // ""') console.log(data.message || '');
else { console.error('Unsupported jq expr in test shim:', expr); process.exit(2); }
`,
      );
      chmodSync(shimJq, 0o755);
    }

    const res = spawnSync('bash', [stageCopy, 'releng-15.1'], {
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${join(dir, 'bin')}:${process.env.PATH}`,
        R2_BUCKET: 'vaultbsd-test',
        PORTS_RELEASES_TOKEN: 'dummy-token',
        DISPATCH_REPO: 'VaultBSD/noctalia-shell',
        REQ_TARGET: 'all',
      },
    });
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /changed=true/);
    assert.doesNotThrow(() => statSync(join(dir, 'work', 'releng-15.1', 'repo', 'All', relPkg)));
    assert.doesNotThrow(() => statSync(join(dir, 'work', 'releng-15.1', 'repo', 'All', develPkg)));
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

test('verify-release.sh and stage-target.sh support target-qualified --<target>.pkg assets across 15.x and current-16', () => {
  const dir = makeTempDir('pp-qual-');
  try {
    mkdirSync(join(dir, 'scripts'), {recursive: true});
    mkdirSync(join(dir, 'keys'), {recursive: true});
    mkdirSync(join(dir, 'bin'), {recursive: true});
    mkdirSync(join(dir, 'release-assets'), {recursive: true});

    const stageCopy = join(dir, 'scripts', 'stage-target.sh');
    const verifyCopy = join(dir, 'scripts', 'verify-release.sh');
    copyFileSync(STAGER, stageCopy);
    copyFileSync(VERIFIER, verifyCopy);
    chmodSync(stageCopy, 0o755);
    chmodSync(verifyCopy, 0o755);

    const k = makeEd25519Keypair(dir, 'bsdupowerd');
    copyFileSync(k.pub, join(dir, 'keys', 'bsdupowerd.pub'));

    const assets = [
      {file: 'bsdupowerd-0.1.1--releng-15.1.pkg', manifest: {name: 'bsdupowerd', version: '0.1.1', abi: 'FreeBSD:15:amd64'}},
      {file: 'bsdupowerd-0.1.1--releng-15.2.pkg', manifest: {name: 'bsdupowerd', version: '0.1.1', abi: 'FreeBSD:15:amd64'}},
      {file: 'bsdupowerd-0.1.1--stable-15.pkg', manifest: {name: 'bsdupowerd', version: '0.1.1', abi: 'FreeBSD:15:amd64'}},
      {file: 'bsdupowerd-0.1.1--current-16.pkg', manifest: {name: 'bsdupowerd', version: '0.1.1', abi: 'FreeBSD:16:amd64'}},
      {file: 'tpm2-secure-boot-0.0.2--current-16.pkg', manifest: {name: 'tpm2-secure-boot', version: '0.0.2', abi: 'FreeBSD:16:*'}},
      {file: 'bad-abi-0.1.1--current-16.pkg', manifest: {name: 'bad-abi', version: '0.1.1', abi: 'FreeBSD:15:amd64'}},
    ];

    const sumLines = [];
    for (const a of assets) {
      const p = join(dir, 'release-assets', a.file);
      const b = makePkgArchive(p, a.manifest);
      sumLines.push(`${sha256(b)}  ${a.file}`);
    }
    const sumsPath = join(dir, 'release-assets', 'SHA256SUMS');
    const sigPath = join(dir, 'release-assets', 'SHA256SUMS.sig');
    writeFileSync(sumsPath, sumLines.join('\n') + '\n');
    signFile(k.priv, sumsPath, sigPath);

    // 1) verify-release.sh accepts qualified current-16 arch & noarch packages
    let res = spawnSync('bash', [verifyCopy, k.pub, 'bsdupowerd', 'current-16', sumsPath, sigPath, join(dir, 'release-assets', 'bsdupowerd-0.1.1--current-16.pkg')], {encoding: 'utf8'});
    assert.equal(res.status, 0, res.stderr);
    res = spawnSync('bash', [verifyCopy, k.pub, 'tpm2-secure-boot', 'current-16', sumsPath, sigPath, join(dir, 'release-assets', 'tpm2-secure-boot-0.0.2--current-16.pkg')], {encoding: 'utf8'});
    assert.equal(res.status, 0, res.stderr);

    // 2) verify-release.sh rejects wrong target suffix on releng-15.1 and FreeBSD 15 ABI disguised as --current-16.pkg
    res = spawnSync('bash', [verifyCopy, k.pub, 'bsdupowerd', 'releng-15.1', sumsPath, sigPath, join(dir, 'release-assets', 'bsdupowerd-0.1.1--releng-15.2.pkg')], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /target suffix does not match/);
    res = spawnSync('bash', [verifyCopy, k.pub, 'bad-abi', 'current-16', sumsPath, sigPath, join(dir, 'release-assets', 'bad-abi-0.1.1--current-16.pkg')], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /incompatible with target 'current-16'/);

    // 3) stage-target.sh stages releng-15.1 and current-16 cleanly as canonical bsdupowerd-0.1.1.pkg in All/
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1', 'releng-15.2', 'stable-15', 'current-16'],
      repos: [{
        repo: 'VaultBSD/bsdupowerd',
        enabled: true,
        public_key: 'keys/bsdupowerd.pub',
        packages: [
          {target: 'releng-15.1', pkg_base: 'bsdupowerd', asset_glob: 'bsdupowerd-*.pkg'},
          {target: 'releng-15.2', pkg_base: 'bsdupowerd', asset_glob: 'bsdupowerd-*--releng-15.2.pkg'},
          {target: 'stable-15', pkg_base: 'bsdupowerd', asset_glob: 'bsdupowerd-*--stable-15.pkg'},
          {target: 'current-16', pkg_base: 'bsdupowerd', asset_glob: 'bsdupowerd-*--current-16.pkg'},
        ],
      }],
    }));

    const mockAws = join(dir, 'bin', 'aws');
    writeFileSync(mockAws, `#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "s3" && "$2" == "sync" ]]; then exit 0; fi
if [[ "$1" == "s3api" && "$2" == "head-object" ]]; then
  echo "An error occurred (404) when calling the HeadObject operation: Not Found" >&2
  exit 254
fi
exit 1
`);
    chmodSync(mockAws, 0o755);

    const mockGh = join(dir, 'bin', 'gh');
    writeFileSync(mockGh, `#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == "api" ]]; then
  printf '{"tag_name":"v0.1.1","assets":[{"name":"bsdupowerd-0.1.1--releng-15.1.pkg"},{"name":"bsdupowerd-0.1.1--releng-15.2.pkg"},{"name":"bsdupowerd-0.1.1--stable-15.pkg"},{"name":"bsdupowerd-0.1.1--current-16.pkg"},{"name":"SHA256SUMS"},{"name":"SHA256SUMS.sig"}]}\n'
  exit 0
fi
if [[ "$1" == "release" && "$2" == "download" ]]; then
  dl_dir=""
  patterns=()
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --dir) dl_dir="$2"; shift 2 ;;
      --pattern) patterns+=("$2"); shift 2 ;;
      *) shift ;;
    esac
  done
  for p in "\${patterns[@]}"; do
    for src in "${join(dir, 'release-assets')}"/$p; do
      [[ -e "$src" ]] && cp -a "$src" "$dl_dir"/
    done
  done
  exit 0
fi
exit 1
`);
    chmodSync(mockGh, 0o755);

    const hasRealJq = spawnSync('sh', ['-c', 'command -v jq'], {encoding: 'utf8'}).status === 0;
    if (!hasRealJq) {
      const shimJq = join(dir, 'bin', 'jq');
      writeFileSync(shimJq, `#!/usr/bin/env node
const fs = require('node:fs');
const args = process.argv.slice(2);
const vars = {};
const pos = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '-c' || args[i] === '-r' || args[i] === '-er' || args[i] === '-re') continue;
  if (args[i] === '--arg') { vars[args[i + 1]] = args[i + 2]; i += 2; }
  else pos.push(args[i]);
}
const expr = pos[0];
const input = pos[1] ? fs.readFileSync(pos[1], 'utf8') : fs.readFileSync(0, 'utf8');
const data = JSON.parse(input);
if (expr.includes('reqstr("name")')) {
  for (const k of ['name', 'version', 'abi']) {
    if (typeof data[k] !== 'string' || !data[k] || /[\\r\\n]/.test(data[k])) process.exit(1);
    console.log(data[k]);
  }
} else if (expr.includes('select(.target == $t)')) {
  for (const r of data.repos) {
    if (!r.enabled) continue;
    const pks = Array.from(new Set([...(r.public_keys || []), ...(r.public_key ? [r.public_key] : [])]));
    for (const p of r.packages) {
      if (p.target === vars.t) {
        console.log(JSON.stringify({repo: r.repo, public_keys: pks, pkg_base: p.pkg_base, asset_glob: p.asset_glob}));
      }
    }
  }
} else if (expr.includes('select(.repo == $r) | .packages[]')) {
  for (const r of data.repos) {
    if (r.repo === vars.r) for (const p of r.packages) console.log(p.target + '\\t' + p.pkg_base + '\\t' + p.asset_glob);
  }
} else if (expr === '.repo') console.log(data.repo);
else if (expr === '.pkg_base') console.log(data.pkg_base);
else if (expr === '.asset_glob') console.log(data.asset_glob);
else if (expr === '.public_keys[]') { for (const k of data.public_keys) console.log(k); }
else if (expr === '.tag_name // empty') { if (data.tag_name) console.log(data.tag_name); }
else if (expr === '.assets[].name') { for (const a of (data.assets || [])) console.log(a.name); }
else if (expr === '.status // ""') console.log(data.status || '');
else if (expr === '.message // ""') console.log(data.message || '');
else { console.error('Unsupported jq expr in test shim:', expr); process.exit(2); }
`);
      chmodSync(shimJq, 0o755);
    }

    for (const t of ['releng-15.1', 'current-16']) {
      res = spawnSync('bash', [stageCopy, t], {
        encoding: 'utf8',
        env: {
          ...process.env,
          PATH: `${join(dir, 'bin')}:${process.env.PATH}`,
          R2_BUCKET: 'vaultbsd-test',
          PORTS_RELEASES_TOKEN: 'dummy-token',
          DISPATCH_REPO: 'VaultBSD/bsdupowerd',
          REQ_TARGET: t,
        },
      });
      assert.equal(res.status, 0, res.stderr);
      assert.match(res.stdout, /changed=true/);
      assert.doesNotThrow(() => statSync(join(dir, 'work', t, 'repo', 'All', 'bsdupowerd-0.1.1.pkg')));
      assert.throws(() => statSync(join(dir, 'work', t, 'repo', 'All', `bsdupowerd-0.1.1--${t}.pkg`)));
    }
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

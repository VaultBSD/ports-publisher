// Unit tests for repos.json validation and Ed25519 release signature verification.
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {execFileSync, spawnSync} from 'node:child_process';
import {copyFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {tmpdir} from 'node:os';
import {join, resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const ROOT = resolve(fileURLToPath(new URL('..', import.meta.url)));
const VALIDATOR = join(ROOT, 'scripts', 'validate-config.mjs');
const VERIFIER = join(ROOT, 'scripts', 'verify-release.sh');

function sha256(buf) {
  return createHash('sha256').update(buf).digest('hex');
}

function makeTempDir(prefix) {
  return mkdtempSync(join(tmpdir(), prefix));
}

function makeEd25519Keypair(dir) {
  const priv = join(dir, 'release.key');
  const pub = join(dir, 'release.pub');
  execFileSync('openssl', ['genpkey', '-algorithm', 'ED25519', '-out', priv]);
  execFileSync('openssl', ['pkey', '-in', priv, '-pubout', '-out', pub]);
  return {priv, pub};
}

function signFile(priv, infile, sigfile) {
  execFileSync('openssl', ['pkeyutl', '-sign', '-rawin', '-inkey', priv, '-in', infile, '-out', sigfile]);
}

test('validate-config.mjs accepts repository repos.json', () => {
  const res = spawnSync('node', [VALIDATOR, ROOT], {encoding: 'utf8'});
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stdout, /Validated \d+ repo\(s\)/);
});

test('validate-config.mjs rejects private key, traversal, and duplicate pkg_base', () => {
  const dir = makeTempDir('pp-cfg-');
  try {
    mkdirSync(join(dir, 'keys'));
    const {priv, pub} = makeEd25519Keypair(dir);

    // 1) Reject PRIVATE KEY in keys/*.pub
    copyFileSync(priv, join(dir, 'keys', 'bad.pub'));
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/example',
        enabled: true,
        public_key: 'keys/bad.pub',
        packages: [{target: 'releng-15.1', pkg_base: 'example', asset_glob: 'example-*.pkg'}],
      }],
    }));
    let res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /PRIVATE KEY/);

    // 2) Reject duplicate (target, pkg_base)
    copyFileSync(pub, join(dir, 'keys', 'a.pub'));
    copyFileSync(pub, join(dir, 'keys', 'b.pub'));
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [
        {
          repo: 'VaultBSD/a',
          enabled: true,
          public_key: 'keys/a.pub',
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

    // 3) Reject path traversal in public_key
    writeFileSync(join(dir, 'repos.json'), JSON.stringify({
      targets: ['releng-15.1'],
      repos: [{
        repo: 'VaultBSD/a',
        enabled: false,
        public_key: 'keys/../evil.pub',
        packages: [{target: 'releng-15.1', pkg_base: 'a', asset_glob: 'a-*.pkg'}],
      }],
    }));
    res = spawnSync('node', [VALIDATOR, dir], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

test('verify-release.sh verifies valid signed release and rejects tampering/spoofing', () => {
  const dir = makeTempDir('pp-rel-');
  try {
    mkdirSync(join(dir, 'other'));
    const {priv, pub} = makeEd25519Keypair(dir);
    const other = makeEd25519Keypair(join(dir, 'other'));

    const pkgPath = join(dir, 'intel-ax200-kmod-0.1.3.1501000.pkg');
    const pkgBytes = Buffer.from('fake-pkg-archive-content-v0.1.3');
    writeFileSync(pkgPath, pkgBytes);

    const sumsPath = join(dir, 'SHA256SUMS');
    const sigPath = join(dir, 'SHA256SUMS.sig');
    writeFileSync(sumsPath, `${sha256(pkgBytes)}  intel-ax200-kmod-0.1.3.1501000.pkg\n`);
    signFile(priv, sumsPath, sigPath);

    // 1) Valid signature + matching SHA-256 + matching pkg_base -> passes
    let res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', sumsPath, sigPath, pkgPath], {encoding: 'utf8'});
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /Verified intel-ax200-kmod-0\.1\.3\.1501000\.pkg/);

    // 2) Wrong public key -> fails
    res = spawnSync('bash', [VERIFIER, other.pub, 'intel-ax200-kmod', sumsPath, sigPath, pkgPath], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Signature verification failed/);

    // 3) Private key passed as public key -> fails
    res = spawnSync('bash', [VERIFIER, priv, 'intel-ax200-kmod', sumsPath, sigPath, pkgPath], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /PRIVATE KEY/);

    // 4) Spoofed pkg_base filename -> fails even if signed in SHA256SUMS
    const spoofPath = join(dir, 'evil-pkg-1.0.pkg');
    writeFileSync(spoofPath, pkgBytes);
    const spoofSums = join(dir, 'SHA256SUMS.spoof');
    const spoofSig = join(dir, 'SHA256SUMS.spoof.sig');
    writeFileSync(spoofSums, `${sha256(pkgBytes)}  evil-pkg-1.0.pkg\n`);
    signFile(priv, spoofSums, spoofSig);
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', spoofSums, spoofSig, spoofPath], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /does not match allowed prefix/);

    // 5) Tampered SHA256SUMS (after signing) -> fails signature check
    const origSums = readFileSync(sumsPath, 'utf8');
    writeFileSync(sumsPath, origSums + '# tampered\n');
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', sumsPath, sigPath, pkgPath], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /Signature verification failed/);

    // 6) Tampered .pkg bytes (with freshly signed original SHA256SUMS) -> fails hash check
    writeFileSync(sumsPath, origSums);
    signFile(priv, sumsPath, sigPath);
    writeFileSync(pkgPath, Buffer.from('tampered-binary-bytes'));
    res = spawnSync('bash', [VERIFIER, pub, 'intel-ax200-kmod', sumsPath, sigPath, pkgPath], {encoding: 'utf8'});
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /SHA-256 mismatch/);
  } finally {
    rmSync(dir, {recursive: true, force: true});
  }
});

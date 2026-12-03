#!/usr/bin/env node
// Validate repos.json allowlist, Ed25519 public keys, glob safety, and package ownership uniqueness.
import {createPublicKey} from 'node:crypto';
import {lstatSync, readFileSync, realpathSync} from 'node:fs';
import {join, resolve, sep} from 'node:path';

const root = resolve(process.argv[2] || process.cwd());
const configPath = join(root, 'repos.json');

let cfg;
try {
  cfg = JSON.parse(readFileSync(configPath, 'utf8'));
} catch (err) {
  console.error(`Failed to parse ${configPath}: ${err.message}`);
  process.exit(1);
}

const errors = [];
const fail = (msg) => errors.push(msg);

if (!cfg || typeof cfg !== 'object' || Array.isArray(cfg)) {
  fail('repos.json must be a JSON object');
}

const targetRe = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const targets = Array.isArray(cfg?.targets) ? cfg.targets : [];
if (!targets.length) {
  fail('"targets" must be a non-empty array');
}
const targetSet = new Set();
for (const t of targets) {
  if (typeof t !== 'string' || !targetRe.test(t)) {
    fail(`Invalid target name: ${JSON.stringify(t)}`);
  } else if (targetSet.has(t)) {
    fail(`Duplicate target: ${t}`);
  } else {
    targetSet.add(t);
  }
}

if (!Array.isArray(cfg?.repos)) {
  fail('"repos" must be an array');
}

const keysDir = resolve(root, 'keys');
let realKeysDir = null;
try {
  const keysStat = lstatSync(keysDir);
  if (keysStat.isSymbolicLink() || !keysStat.isDirectory()) {
    fail('keys/ must be a real directory (not a symlink)');
  } else {
    realKeysDir = realpathSync(keysDir);
  }
} catch {
  // Handled when an enabled repo references keys/*.pub
}

const repoRe = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const pubkeyRe = /^keys\/[A-Za-z0-9][A-Za-z0-9._-]*\.pub$/;
const pkgBaseRe = /^[A-Za-z0-9][A-Za-z0-9._+-]*$/;
const assetGlobCharsRe = /^[A-Za-z0-9._+*?-]+$/;
const seenRepos = new Set();
const seenOwners = new Map();
const claimsByTarget = new Map();
const seenPubkeys = new Map();

function validatePublicKey(repoLabel, enabled, keyPath) {
  if (typeof keyPath !== 'string' || !pubkeyRe.test(keyPath) || keyPath.includes('..')) {
    fail(`${repoLabel}: public key path must match keys/<name>.pub (got ${JSON.stringify(keyPath)})`);
    return;
  }

  const absKey = resolve(root, keyPath);
  if (!absKey.startsWith(keysDir + sep)) {
    fail(`${repoLabel}: public key escapes keys/ directory (${keyPath})`);
    return;
  }

  let st;
  try {
    st = lstatSync(absKey);
  } catch {
    if (enabled === true) {
      fail(`${repoLabel}: enabled repo is missing public key file ${keyPath}`);
    }
    return;
  }

  if (st.isSymbolicLink()) {
    fail(`${repoLabel}: public key ${keyPath} must not be a symlink`);
    return;
  }
  if (!st.isFile()) {
    fail(`${repoLabel}: public key ${keyPath} is not a regular file`);
    return;
  }

  if (realKeysDir) {
    const realKey = realpathSync(absKey);
    if (!realKey.startsWith(realKeysDir + sep)) {
      fail(`${repoLabel}: public key ${keyPath} resolves outside keys/ directory`);
      return;
    }
  }

  const pem = readFileSync(absKey, 'utf8');
  if (pem.includes('PRIVATE KEY')) {
    fail(`${repoLabel}: ${keyPath} contains PRIVATE KEY material!`);
    return;
  }
  if (!pem.includes('-----BEGIN PUBLIC KEY-----')) {
    fail(`${repoLabel}: ${keyPath} does not contain a PEM public key`);
    return;
  }

  let keyObj;
  try {
    keyObj = createPublicKey(pem);
  } catch (err) {
    fail(`${repoLabel}: ${keyPath} failed PEM public key parsing: ${err.message}`);
    return;
  }

  if (keyObj.asymmetricKeyType !== 'ed25519') {
    fail(`${repoLabel}: ${keyPath} must be an Ed25519 public key (got ${keyObj.asymmetricKeyType || 'unknown'})`);
    return;
  }

  const spkiB64 = keyObj.export({type: 'spki', format: 'der'}).toString('base64');
  const prev = seenPubkeys.get(spkiB64);
  if (prev) {
    fail(`${repoLabel}: public key ${keyPath} duplicates key already used by ${prev}`);
  } else {
    seenPubkeys.set(spkiB64, `${repoLabel} (${keyPath})`);
  }
}

for (const entry of cfg?.repos || []) {
  if (!entry || typeof entry !== 'object' || Array.isArray(entry)) {
    fail('Each entry in "repos" must be an object');
    continue;
  }
  const {repo, enabled, public_key: pubkey, public_keys: pubkeys, packages} = entry;
  const repoLabel = typeof repo === 'string' && repo ? repo : '(unknown)';

  if (typeof repo !== 'string' || !repoRe.test(repo) || repo.includes('..')) {
    fail(`Invalid repo slug: ${JSON.stringify(repo)}`);
  } else {
    const [owner, name] = repo.split('/');
    if (owner === '.' || owner === '..' || name === '.' || name === '..') {
      fail(`Invalid repo slug: ${JSON.stringify(repo)}`);
    } else if (seenRepos.has(repo)) {
      fail(`Duplicate repo entry: ${repo}`);
    } else {
      seenRepos.add(repo);
    }
  }

  if (typeof enabled !== 'boolean') {
    fail(`${repoLabel}: "enabled" must be a boolean`);
  }

  const hasSingle = pubkey !== undefined;
  const hasMulti = pubkeys !== undefined;
  if (!hasSingle && !hasMulti) {
    fail(`${repoLabel}: must specify "public_key" or "public_keys"`);
  } else {
    const keyPaths = [];
    if (hasSingle) {
      keyPaths.push(pubkey);
    }
    if (hasMulti) {
      if (!Array.isArray(pubkeys) || pubkeys.length === 0) {
        fail(`${repoLabel}: "public_keys" must be a non-empty array`);
      } else {
        for (const kp of pubkeys) {
          keyPaths.push(kp);
        }
      }
    }
    const seenInRepo = new Set();
    for (const kp of keyPaths) {
      if (typeof kp === 'string' && seenInRepo.has(kp)) {
        fail(`${repoLabel}: duplicate public key path ${JSON.stringify(kp)}`);
        continue;
      }
      if (typeof kp === 'string') {
        seenInRepo.add(kp);
      }
      validatePublicKey(repoLabel, enabled, kp);
    }
  }

  if (!Array.isArray(packages) || !packages.length) {
    fail(`${repoLabel}: "packages" must be a non-empty array`);
    continue;
  }

  for (const pkg of packages) {
    if (!pkg || typeof pkg !== 'object' || Array.isArray(pkg)) {
      fail(`${repoLabel}: package entry must be an object`);
      continue;
    }
    const {target, pkg_base: pkgBase, asset_glob: assetGlob} = pkg;
    if (typeof target !== 'string' || !targetSet.has(target)) {
      fail(`${repoLabel}: unknown target ${JSON.stringify(target)}`);
    }
    if (typeof pkgBase !== 'string' || !pkgBaseRe.test(pkgBase)) {
      fail(`${repoLabel}: invalid pkg_base ${JSON.stringify(pkgBase)}`);
    }
    if (
      typeof assetGlob !== 'string' ||
      !assetGlob ||
      assetGlob.includes('..') ||
      assetGlob.startsWith('-') ||
      !assetGlobCharsRe.test(assetGlob)
    ) {
      fail(`${repoLabel}: invalid asset_glob ${JSON.stringify(assetGlob)}`);
    } else if (typeof pkgBase === 'string' && pkgBaseRe.test(pkgBase)) {
      const qualifiedMatch = assetGlob.match(/--([A-Za-z0-9._-]+)\.pkg$/);
      if (qualifiedMatch && typeof target === 'string' && qualifiedMatch[1] !== target) {
        fail(
          `${repoLabel}: asset_glob ${JSON.stringify(assetGlob)} target suffix --${qualifiedMatch[1]} does not match target ${JSON.stringify(target)}`,
        );
      }
      if (
        !assetGlob.startsWith(`${pkgBase}-`) ||
        !assetGlob.endsWith('.pkg') ||
        assetGlob.length <= pkgBase.length + 5
      ) {
        fail(
          `${repoLabel}: asset_glob ${JSON.stringify(assetGlob)} must match ${pkgBase}-<pattern>.pkg`,
        );
      }
    }

    if (typeof target === 'string' && typeof pkgBase === 'string') {
      const claimKey = `${target}::${pkgBase}`;
      const owner = seenOwners.get(claimKey);
      if (owner) {
        fail(`Duplicate package claim for (${target}, ${pkgBase}): owned by both ${owner} and ${repoLabel}`);
      } else {
        seenOwners.set(claimKey, repoLabel);
        let list = claimsByTarget.get(target);
        if (!list) {
          list = [];
          claimsByTarget.set(target, list);
        }
        for (const existing of list) {
          if (
            existing.repo !== repoLabel &&
            (pkgBase.startsWith(`${existing.pkgBase}-`) || existing.pkgBase.startsWith(`${pkgBase}-`))
          ) {
            fail(
              `Prefix-overlapping pkg_base claim on target ${target}: ` +
                `"${pkgBase}" (${repoLabel}) overlaps "${existing.pkgBase}" (${existing.repo})`,
            );
          }
        }
        list.push({pkgBase, repo: repoLabel});
      }
    }
  }
}

if (errors.length) {
  for (const e of errors) console.error(`ERROR: ${e}`);
  process.exit(1);
}

console.log(`Validated ${cfg.repos.length} repo(s) across ${targets.length} target(s).`);

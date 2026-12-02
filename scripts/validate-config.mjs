#!/usr/bin/env node
// Validate repos.json allowlist, public keys, and package ownership uniqueness.
import {readFileSync, existsSync} from 'node:fs';
import {join, resolve} from 'node:path';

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

const repoRe = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/;
const pubkeyRe = /^keys\/[A-Za-z0-9][A-Za-z0-9._-]*\.pub$/;
const pkgBaseRe = /^[A-Za-z0-9][A-Za-z0-9._+-]*$/;
const seenRepos = new Set();
const seenOwners = new Map();

for (const entry of cfg?.repos || []) {
  if (!entry || typeof entry !== 'object' || Array.isArray(entry)) {
    fail('Each entry in "repos" must be an object');
    continue;
  }
  const {repo, enabled, public_key: pubkey, packages} = entry;

  if (typeof repo !== 'string' || !repoRe.test(repo)) {
    fail(`Invalid repo slug: ${JSON.stringify(repo)}`);
  } else if (seenRepos.has(repo)) {
    fail(`Duplicate repo entry: ${repo}`);
  } else {
    seenRepos.add(repo);
  }

  if (typeof enabled !== 'boolean') {
    fail(`${repo || '(unknown)'}: "enabled" must be a boolean`);
  }

  if (typeof pubkey !== 'string' || !pubkeyRe.test(pubkey) || pubkey.includes('..')) {
    fail(`${repo || '(unknown)'}: "public_key" must match keys/<name>.pub (got ${JSON.stringify(pubkey)})`);
  } else {
    const absKey = resolve(root, pubkey);
    const keysDir = resolve(root, 'keys');
    if (!absKey.startsWith(keysDir + '/')) {
      fail(`${repo}: public_key escapes keys/ directory`);
    } else if (existsSync(absKey) || enabled === true) {
      if (!existsSync(absKey)) {
        fail(`${repo}: enabled repo is missing public key file ${pubkey}`);
      } else {
        const pem = readFileSync(absKey, 'utf8');
        if (pem.includes('PRIVATE KEY')) {
          fail(`${repo}: ${pubkey} contains PRIVATE KEY material!`);
        }
        if (!pem.includes('-----BEGIN PUBLIC KEY-----')) {
          fail(`${repo}: ${pubkey} does not contain a PEM public key`);
        }
      }
    }
  }

  if (!Array.isArray(packages) || !packages.length) {
    fail(`${repo || '(unknown)'}: "packages" must be a non-empty array`);
    continue;
  }

  for (const pkg of packages) {
    if (!pkg || typeof pkg !== 'object' || Array.isArray(pkg)) {
      fail(`${repo}: package entry must be an object`);
      continue;
    }
    const {target, pkg_base: pkgBase, asset_glob: assetGlob} = pkg;
    if (typeof target !== 'string' || !targetSet.has(target)) {
      fail(`${repo}: unknown target ${JSON.stringify(target)}`);
    }
    if (typeof pkgBase !== 'string' || !pkgBaseRe.test(pkgBase)) {
      fail(`${repo}: invalid pkg_base ${JSON.stringify(pkgBase)}`);
    }
    if (typeof assetGlob !== 'string' || !assetGlob || assetGlob.includes('/') || assetGlob.includes('..')) {
      fail(`${repo}: invalid asset_glob ${JSON.stringify(assetGlob)}`);
    }
    if (typeof target === 'string' && typeof pkgBase === 'string') {
      const claimKey = `${target}::${pkgBase}`;
      const owner = seenOwners.get(claimKey);
      if (owner) {
        fail(`Duplicate package claim for (${target}, ${pkgBase}): owned by both ${owner} and ${repo}`);
      } else {
        seenOwners.set(claimKey, repo);
      }
    }
  }
}

if (errors.length) {
  for (const e of errors) console.error(`ERROR: ${e}`);
  process.exit(1);
}

console.log(`Validated ${cfg.repos.length} repo(s) across ${targets.length} target(s).`);

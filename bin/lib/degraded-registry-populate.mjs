#!/usr/bin/env node
// degraded-registry-populate.mjs — fill the degraded mirror's store with every
// @garrettmakesitllc/* version any consumer lockfile pins, and check lockfiles
// against it. Run through bin/degraded-registry.sh (populate | verify | pins).
//
//   pins     [--root DIR]... [--lockfile FILE]...        TSV of every pin found
//   populate [--root DIR]... [--lockfile FILE]... [--baselines] [--rebuild] [--cache DIR]...
//   verify   --lockfile FILE...                          exit 1 on any gap
//
// Where pins come from: every git repo directly under each --root (default
// ~/workspace, plus one level deeper for grouping dirs like Tools/), at three
// refs: the working tree, origin/dev and origin/main. A fresh worktree is cut
// from one of the remote refs, so the mirror has to cover them as well as
// whatever a checkout currently holds.
//
// Baselines: platform's check:api-surface packs the newest published version of
// each package it is about to release, which often no lockfile pins. A populate
// with no --root and no --lockfile (or with --baselines) therefore also wants the
// newest stable published version of every public package in platform. GitHub
// still answers metadata while it refuses tarballs, so the version and its
// integrity come from there (NODE_AUTH_TOKEN), and the bytes from the same
// sources as any pin.
//
// Where tarballs come from, in order:
//   1. already in the store, with a matching integrity: nothing to do;
//   2. an npm cache (cacache content is addressed by the sha512 the lockfile
//      already names, so it is the exact published bytes);
//   3. --rebuild: built and packed from the platform repo at the version's
//      release tag. Kept ONLY if its integrity equals the lockfile's. A rebuild
//      that differs goes to <state>/mismatch/ and is reported, never served:
//      serving it would make a regenerated lockfile pin bytes that GitHub
//      Packages does not hold, and that lockfile would break the day billing
//      comes back.

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import {
  copyFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync,
} from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const SCOPE = '@garrettmakesitllc/';
const HOME = os.homedir();
const STORE = process.env.GMI_REGISTRY_STORE;
const STATE = process.env.GMI_REGISTRY_STATE || path.join(HOME, '.local/state/gmi-registry');
const PORT = process.env.GMI_REGISTRY_PORT || '4873';
const GITHUB = (process.env.GMI_PACKAGES_METADATA_URL || 'https://npm.pkg.github.com').replace(/\/+$/, '');
// The checkout sits directly under ~/workspace on one machine and in Tools/ on the other.
const PLATFORM_CANDIDATES = ['workspace/platform', 'workspace/Tools/platform'].map((d) => path.join(HOME, d));
const PLATFORM =
  process.env.GMI_PLATFORM_DIR ||
  PLATFORM_CANDIDATES.find((d) => existsSync(path.join(d, 'packages'))) ||
  PLATFORM_CANDIDATES[0];

function die(msg) {
  console.error(`degraded-registry: ${msg}`);
  process.exit(1);
}

// --- arguments ---------------------------------------------------------------

const [cmd, ...rest] = process.argv.slice(2);
const opts = { roots: [], lockfiles: [], caches: [], rebuild: false, baselines: false };
for (let i = 0; i < rest.length; i++) {
  const a = rest[i];
  if (a === '--root') opts.roots.push(rest[++i]);
  else if (a === '--lockfile') opts.lockfiles.push(rest[++i]);
  else if (a === '--cache') opts.caches.push(rest[++i]);
  else if (a === '--baselines') opts.baselines = true;
  else if (a === '--rebuild') opts.rebuild = true;
  else die(`unknown argument: ${a}`);
}
if (!['pins', 'populate', 'verify'].includes(cmd)) die('usage: pins|populate|verify [options]');
if (cmd !== 'pins' && !STORE) die('GMI_REGISTRY_STORE is not set');

// --- pin discovery -------------------------------------------------------------

function git(dir, args) {
  return execFileSync('git', ['-C', dir, ...args], {
    encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'], maxBuffer: 256 << 20,
  });
}

function repoDirs(root) {
  const out = [];
  const visit = (dir, depth) => {
    let entries;
    try { entries = readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const e of entries) {
      if (!e.isDirectory() || e.name.startsWith('.') || e.name === 'node_modules') continue;
      if (/-worktrees$/.test(e.name)) continue;
      const d = path.join(dir, e.name);
      if (existsSync(path.join(d, '.git'))) {
        if (existsSync(path.join(d, 'package-lock.json'))) out.push(d);
      } else if (depth > 0) {
        visit(d, depth - 1);
      }
    }
  };
  visit(root, 1);
  return out;
}

function pinsFromLock(text, source) {
  let lock;
  try { lock = JSON.parse(text); } catch { return []; }
  const pins = [];
  for (const [key, v] of Object.entries(lock.packages || {})) {
    const name = v.name || key.replace(/^.*node_modules\//, '');
    if (!name.startsWith(SCOPE) || !v.integrity || !/^https?:/.test(v.resolved || '')) continue;
    pins.push({ name, version: v.version, integrity: v.integrity, resolved: v.resolved, source });
  }
  return pins;
}

function collectPins() {
  const pins = [];
  for (const f of opts.lockfiles) pins.push(...pinsFromLock(readFileSync(f, 'utf8'), f));
  const roots = opts.roots.length || opts.lockfiles.length ? opts.roots : [path.join(HOME, 'workspace')];
  // Two checkouts of one remote (a second clone parked on an old branch) would
  // otherwise drag in every version that clone's stale refs ever pinned. Keep
  // the checkout whose origin/main is newest; name the others so a caller who
  // does need one can pass its lockfile explicitly.
  const byRemote = new Map();
  for (const root of roots) {
    for (const dir of repoDirs(root)) {
      let remote = dir;
      let stamp = 0;
      try { remote = git(dir, ['remote', 'get-url', 'origin']).trim()
        .replace(/\.git$/, '').replace(/^.*github\.com[:/]/, '').toLowerCase(); } catch { /* no origin */ }
      try { stamp = Number(git(dir, ['log', '-1', '--format=%ct', 'origin/main']).trim()) || 0; } catch { /* no origin/main */ }
      const prev = byRemote.get(remote);
      if (!prev || stamp > prev.stamp) {
        if (prev) console.error(`skipping ${prev.dir}: ${dir} is a fresher checkout of ${remote}`);
        byRemote.set(remote, { dir, root, stamp });
      } else {
        console.error(`skipping ${dir}: ${prev.dir} is a fresher checkout of ${remote}`);
      }
    }
  }
  for (const { dir, root } of byRemote.values()) {
    {
      const label = path.relative(root, dir);
      pins.push(...pinsFromLock(readFileSync(path.join(dir, 'package-lock.json'), 'utf8'), `${label}@worktree`));
      for (const ref of ['origin/dev', 'origin/main']) {
        let text = '';
        try { text = git(dir, ['show', `${ref}:package-lock.json`]); } catch { continue; }
        pins.push(...pinsFromLock(text, `${label}@${ref}`));
      }
    }
  }
  return pins;
}

// The public packages platform holds at any ref a release or a replica runs from.
function platformPackages() {
  const names = new Set();
  for (const ref of ['HEAD', 'origin/dev', 'origin/main']) {
    let files = '';
    try { files = git(PLATFORM, ['ls-tree', '-r', '--name-only', ref, 'packages/']); } catch { continue; }
    for (const f of files.split('\n').filter((l) => /^packages\/[^/]+\/package\.json$/.test(l))) {
      const m = JSON.parse(git(PLATFORM, ['show', `${ref}:${f}`]));
      if (!m.private && String(m.name).startsWith(SCOPE)) names.add(m.name);
    }
  }
  return [...names].sort();
}

function newestStable(versions) {
  const parts = (v) => v.split('.').map(Number);
  return versions.filter((v) => /^\d+\.\d+\.\d+$/.test(v))
    .sort((a, b) => { const [x, y] = [parts(a), parts(b)]; return x[0] - y[0] || x[1] - y[1] || x[2] - y[2]; })
    .at(-1);
}

// A baseline that cannot be looked up is returned as a problem, not dropped: the
// caller would otherwise report a full store that still fails the check.
async function collectBaselines() {
  const found = { pins: [], problems: [] };
  const names = platformPackages();
  if (names.length === 0) {
    found.problems.push(`baselines: no public packages found in ${PLATFORM} (GMI_PLATFORM_DIR names the checkout)`);
    return found;
  }
  const token = process.env.NODE_AUTH_TOKEN;
  await Promise.all(names.map(async (name) => {
    try {
      const res = await fetch(`${GITHUB}/${name.replace('/', '%2f')}`, {
        headers: token ? { authorization: `Bearer ${token}` } : {}, signal: AbortSignal.timeout(30_000),
      });
      if (res.status === 404) return; // never published: nothing to diff against
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const { versions = {} } = await res.json();
      const version = newestStable(Object.keys(versions));
      if (!version) return;
      const { integrity, tarball } = versions[version].dist ?? {};
      if (!integrity) throw new Error(`${version} has no integrity in its metadata`);
      found.pins.push({ name, version, integrity, resolved: tarball, source: 'platform baseline' });
    } catch (e) {
      found.problems.push(`${name}: cannot read its published versions from ${GITHUB} (${e.message})`);
    }
  }));
  return found;
}

// One entry per name@version. Two different integrities for one version means
// the same version number was published twice with different bytes — not
// something a mirror can resolve, so it is reported rather than picked.
function unique(pins) {
  const by = new Map();
  for (const p of pins) {
    const k = `${p.name}@${p.version}`;
    if (!by.has(k)) by.set(k, { ...p, sources: new Set(), integrities: new Set() });
    by.get(k).sources.add(p.source);
    by.get(k).integrities.add(p.integrity);
  }
  return [...by.values()].sort((a, b) => (a.name + a.version).localeCompare(b.name + b.version));
}

// --- store and caches ------------------------------------------------------------

const short = (name) => name.slice(SCOPE.length);
const storePath = (p) => path.join(STORE, 'packages', short(p.name), `${short(p.name)}-${p.version}.tgz`);

function integrityOf(file, alg = 'sha512') {
  return `${alg}-${createHash(alg).update(readFileSync(file)).digest('base64')}`;
}

function cacheDirs() {
  const dirs = [...opts.caches];
  try {
    dirs.push(path.join(execFileSync('npm', ['config', 'get', 'cache'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim(), '_cacache'));
  } catch { /* npm absent: the defaults below still apply */ }
  dirs.push(path.join(HOME, '.npm/_cacache'), '/tmp/npm-cache/_cacache');
  for (const extra of (process.env.GMI_REGISTRY_CACHES || '').split(':')) if (extra) dirs.push(extra);
  return [...new Set(dirs.map((d) => (d.endsWith('_cacache') || existsSync(path.join(d, 'content-v2')) ? d : path.join(d, '_cacache'))))]
    .filter((d) => existsSync(path.join(d, 'content-v2')));
}

function fromCache(integrity, caches) {
  const [alg, b64] = integrity.split('-', 2);
  const hex = Buffer.from(b64, 'base64').toString('hex');
  for (const c of caches) {
    const f = path.join(c, 'content-v2', alg, hex.slice(0, 2), hex.slice(2, 4), hex.slice(4));
    if (existsSync(f)) return f;
  }
  return null;
}

// --- rebuild from platform -------------------------------------------------------------

function sh(cwd, cmdline, env = {}) {
  execFileSync('bash', ['-c', cmdline], {
    cwd, stdio: ['ignore', 'inherit', 'inherit'], env: { ...process.env, HUSKY: '0', ...env },
  });
}

// Built trees, one per platform commit: several versions are usually tagged on
// one release commit, and `npm ci` + a full build is minutes each.
const built = new Map();
// The tarball's bytes depend on the npm that packed it, not only on the files.
// Release CI packs with whatever npm its Node 24 bundled that day, so a rebuild
// tries each candidate packer and keeps the first whose bytes match.
const PACKERS = (process.env.GMI_REBUILD_PACKERS || 'npm@11 npm@10.8.2 npm@12').split(/\s+/).filter(Boolean);

function builtTree(tag) {
  const sha = git(PLATFORM, ['rev-parse', `refs/tags/${tag}^{commit}`]).trim();
  if (built.has(sha)) return built.get(sha);
  const work = path.join(STATE, 'rebuild', sha.slice(0, 12));
  rmSync(work, { recursive: true, force: true });
  mkdirSync(path.dirname(work), { recursive: true });
  try { git(PLATFORM, ['worktree', 'prune']); } catch { /* best effort */ }
  execFileSync('git', ['-C', PLATFORM, 'worktree', 'add', '--detach', work, sha], { stdio: 'ignore' });
  const entry = { work, error: null };
  built.set(sha, entry);
  try {
    // The mirror serves platform's own @gmi/* pins, so the switch need not be
    // on for a rebuild; only the server has to be up.
    const reg = `--registry=http://127.0.0.1:${PORT}/ --replace-registry-host=always --allow-remote=all`;
    sh(work, `npm ci --no-audit --no-fund ${reg}`);
    sh(work, 'npm run build');
  } catch (e) {
    entry.error = `build at ${sha.slice(0, 12)} failed: ${e.message.split('\n')[0]}`;
  }
  return entry;
}

function cleanupBuilds() {
  for (const { work } of built.values()) {
    try { execFileSync('git', ['-C', PLATFORM, 'worktree', 'remove', '--force', work], { stdio: 'ignore' }); } catch { /* left for prune */ }
  }
}

function rebuild(p) {
  const tag = `@gmi/${short(p.name)}@${p.version}`;
  try { git(PLATFORM, ['rev-parse', '--verify', `refs/tags/${tag}`]); } catch {
    return { ok: false, why: `no tag ${tag} in ${PLATFORM}` };
  }
  const tree = builtTree(tag);
  if (tree.error) return { ok: false, why: tree.error };
  const alg = p.integrity.split('-')[0];
  let last = null;
  for (const packer of PACKERS) {
    const out = path.join(tree.work, '.degraded-pack', packer.replace(/[^a-z0-9.]/gi, '_'), short(p.name));
    rmSync(out, { recursive: true, force: true });
    mkdirSync(out, { recursive: true });
    try {
      sh(tree.work, `corepack ${packer} pack --loglevel=warn -w ${p.name} --pack-destination ${JSON.stringify(out)} >/dev/null`);
    } catch {
      continue;
    }
    const tgz = readdirSync(out).find((f) => f.endsWith('.tgz'));
    if (!tgz) continue;
    last = path.join(out, tgz);
    if (integrityOf(last, alg) === p.integrity) {
      mkdirSync(path.dirname(storePath(p)), { recursive: true });
      copyFileSync(last, storePath(p));
      return { ok: true, packer };
    }
  }
  if (!last) return { ok: false, why: `no packer in [${PACKERS.join(' ')}] produced a tarball for ${tag}` };
  const keep = path.join(STATE, 'mismatch', `${short(p.name)}-${p.version}.tgz`);
  mkdirSync(path.dirname(keep), { recursive: true });
  copyFileSync(last, keep);
  return {
    ok: false, mismatch: true,
    why: `rebuilt from ${tag} but no packer in [${PACKERS.join(' ')}] reproduced the published bytes (last attempt kept at ${keep}, NOT served)`,
  };
}

// --- commands -------------------------------------------------------------------------

const wantBaselines = opts.baselines
  || (cmd === 'populate' && !opts.roots.length && !opts.lockfiles.length);
const baselines = wantBaselines ? await collectBaselines() : { pins: [], problems: [] };
const pins = unique([...collectPins(), ...baselines.pins]);

if (cmd === 'pins') {
  for (const p of pins) console.log([p.name, p.version, [...p.integrities].join(','), [...p.sources].join(',')].join('\t'));
  process.exit(0);
}

if (cmd === 'verify') {
  let gaps = 0;
  for (const p of pins) {
    const f = storePath(p);
    const have = existsSync(f) ? integrityOf(f, p.integrity.split('-')[0]) : null;
    if (have !== p.integrity) {
      gaps++;
      console.log(`MISSING ${p.name}@${p.version} ${have ? '(store holds different bytes)' : ''} <- ${[...p.sources].join(', ')}`);
    }
  }
  console.log(`${pins.length - gaps}/${pins.length} pinned versions served by the mirror`);
  process.exit(gaps ? 1 : 0);
}

// populate
const caches = cacheDirs();
const report = { present: 0, copied: 0, rebuilt: 0, conflict: [], missing: [...baselines.problems], mismatch: [] };
for (const p of pins) {
  const label = `${p.name}@${p.version}`;
  if (p.integrities.size > 1) {
    report.conflict.push(`${label}: lockfiles disagree on integrity (${[...p.integrities].join(' vs ')})`);
    continue;
  }
  const dest = storePath(p);
  if (existsSync(dest)) {
    if (integrityOf(dest, p.integrity.split('-')[0]) === p.integrity) { report.present++; continue; }
    report.conflict.push(`${label}: the store holds different bytes than ${[...p.sources].join(', ')} pins`);
    continue;
  }
  const cached = fromCache(p.integrity, caches);
  if (cached) {
    mkdirSync(path.dirname(dest), { recursive: true });
    copyFileSync(cached, dest);
    if (integrityOf(dest, p.integrity.split('-')[0]) !== p.integrity) {
      rmSync(dest);
      report.missing.push(`${label}: cache entry ${cached} failed its integrity check`);
      continue;
    }
    report.copied++;
    continue;
  }
  if (opts.rebuild) {
    console.error(`rebuilding ${label} from platform...`);
    const r = rebuild(p);
    if (r.ok) { report.rebuilt++; console.error(`rebuilt ${label}: bytes match (packed by ${r.packer})`); continue; }
    (r.mismatch ? report.mismatch : report.missing).push(`${label}: ${r.why} <- ${[...p.sources].join(', ')}`);
    continue;
  }
  report.missing.push(`${label}: not in any npm cache (${caches.join(', ')}); re-run with --rebuild <- ${[...p.sources].join(', ')}`);
}

cleanupBuilds();

let files = 0;
const pkgRoot = path.join(STORE, 'packages');
if (existsSync(pkgRoot)) {
  for (const d of readdirSync(pkgRoot)) {
    if (statSync(path.join(pkgRoot, d)).isDirectory()) files += readdirSync(path.join(pkgRoot, d)).filter((f) => f.endsWith('.tgz')).length;
  }
}
console.log(`pinned versions: ${pins.length}  already in store: ${report.present}  copied from cache: ${report.copied}  rebuilt: ${report.rebuilt}  store total: ${files} tarballs`);
for (const [k, list] of [['CONFLICT', report.conflict], ['MISMATCH', report.mismatch], ['MISSING', report.missing]]) {
  for (const line of list) console.log(`${k} ${line}`);
}
process.exit(report.conflict.length || report.mismatch.length || report.missing.length ? 2 : 0);

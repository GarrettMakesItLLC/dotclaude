#!/usr/bin/env node
// Packages a worktree resolves at a version its own package-lock.json does not ask for.
//
//   unmet-packages.mjs <worktree> <main-checkout>
//
// A mirrored worktree has no install of its own: Node walks up into the main checkout's
// node_modules, so a branch whose lockfile moved a package runs against the main checkout's
// version of it. Judged from what is installed, not by comparing the two lockfiles, so a main
// checkout that is behind its own lockfile is caught too.
//
// Prints one `<lock key> wants <version>, has <version|nothing>` line per package. Exit 0 when
// every package matches, 3 when some do not, 2 when the lockfile cannot be read.
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const [target, main] = process.argv.slice(2);
if (!target || !main) {
  console.error('usage: unmet-packages.mjs <worktree> <main-checkout>');
  process.exit(2);
}

let packages;
try {
  packages = JSON.parse(readFileSync(join(target, 'package-lock.json'), 'utf8')).packages;
} catch (err) {
  console.error(`unmet-packages: cannot read ${target}/package-lock.json: ${err.message}`);
  process.exit(2);
}

const installed = (key, roots) => {
  for (const root of roots) {
    const file = join(root, key, 'package.json');
    if (!existsSync(file)) continue;
    try {
      return JSON.parse(readFileSync(file, 'utf8')).version;
    } catch {
      return undefined;
    }
  }
  return undefined;
};

const unmet = [];
for (const [key, entry] of Object.entries(packages ?? {})) {
  if (!key.includes('node_modules/') || entry.link || !entry.version) continue;
  // npm leaves these out where they are not needed, so the main checkout's copy says nothing.
  const optional = entry.optional || entry.devOptional || entry.peer;
  const have = installed(key, optional ? [target] : [target, main]);
  if (have === entry.version || (optional && have === undefined)) continue;
  unmet.push(`${key} wants ${entry.version}, has ${have ?? 'nothing'}`);
}

for (const line of unmet) console.log(line);
process.exit(unmet.length > 0 ? 3 : 0);

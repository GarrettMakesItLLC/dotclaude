# Degraded registry: installing `@gmi/*` while GitHub Packages refuses downloads

When GitHub Packages hits the org's billing limit, it still answers metadata reads (200) but refuses
every tarball download and every publish with `403 Account has reached its billing limit`.
`npm ci` then fails for any `@garrettmakesitllc/*` version that is not already in the local npm cache.
`--offline` installs and substituted versions do not fix this. The fix is a local mirror, and one
line switches npm onto it.

```bash
bin/degraded-registry.sh on      # start the mirror, route npm to it
bin/degraded-registry.sh off     # back to GitHub Packages, mirror stopped
bin/degraded-registry.sh status  # which mode npm is in
```

While it is on, the SessionStart banner says so in every session, in normal and degraded fleet
mode alike (`hooks/fleet-mode-report.sh`). Asking for the banner also restarts a mirror that a reboot
killed.

## How the switch works

Every consumer repo commits `@garrettmakesitllc:registry=https://npm.pkg.github.com` in its own
`.npmrc`. A project `.npmrc` outranks `~/.npmrc`, so the scope cannot be re-pointed from the user
level, and a `npm_config_@…` environment variable cannot be exported from a shell profile. The
switch does not touch the scope. `npm ci` fetches each tarball from the lockfile's `resolved` URL,
and npm's `replace-registry-host=always` rewrites its host to the **default** registry, which no repo
sets. So `on` writes this managed block to `~/.npmrc`, and `off` removes exactly that block:

```ini
registry=http://127.0.0.1:4873/
replace-registry-host=always
allow-remote=all                              # npm 12 only; npm 10 ignores it
//127.0.0.1:4873/:_authToken=degraded-local   # placeholder; `npm publish` wants a credential
```

The mirror (`bin/lib/gmi-registry-server.mjs`, Node, no dependencies, bound to 127.0.0.1) does
three things:

- It answers GitHub's own download path, `/download/@garrettmakesitllc/<name>/<version>/<sha1>`, but
  only when the stored tarball's sha1 matches the URL. That trailing hash is GitHub's sha1 of the
  tarball, so a lockfile URL identifies exact bytes.
- It answers packuments for the scope, with `dist.tarball` in GitHub's URL form. A lockfile written
  in degraded mode is therefore byte-identical to one written in normal mode.
- It sends everything else, tarballs pinned at npmjs included, to `registry.npmjs.org` with a 307.

No repo has a committed change, and nothing in CI, Vercel or Railway is affected, because only this
box's `~/.npmrc` changes. With the switch on, `npm ci` needs no `NODE_AUTH_TOKEN`, and
`hooks/npm-install-guard.sh` stops demanding one for `npm ci`. Lockfile writers still read the
scope's packuments from GitHub, so for them the guard still checks the token.

### A repo that vendors its packages

`always` rewrites a lockfile's `file:vendor/….tgz` entries as well, and the install fails: a 404 from
the mirror on npm 10, `ENOENT` on npm 12. `bin/setup-worktree.sh` turns the setting off for a lockfile
that has `file:` tarballs and nothing on GitHub Packages. For an install by hand:

```bash
npm ci --replace-registry-host=never
```

Committing `replace-registry-host=never` to that repo's own `.npmrc`, which outranks `~/.npmrc`, covers
every install there.

### A replica run without the switch

`on` changes installs for every session on the box. To route one replica run instead, start the mirror
alone and pass the two npm settings; `ci-replica.sh` hands them to its jobs:

```bash
bin/degraded-registry.sh sync && bin/degraded-registry.sh start
env npm_config_registry=http://127.0.0.1:4873/ npm_config_replace_registry_host=always \
  ~/.claude/bin/ci-replica.sh
```

Without either, platform's `check` job fails at `node scripts/check-api-surface.mjs` with `npm pack`
`E403`. Do not point the **scope** at the mirror (`npm_config_@garrettmakesitllc:registry`) to fix it:
the version list would then come from the mirror, which lags GitHub's, and the check would diff against
an older baseline and report breaks that are not there.

## The store, and how it gets populated

The store is a git checkout at `~/.local/share/gmi-registry` holding
`packages/<name>/<name>-<version>.tgz` and nothing else. Packuments are derived from the tarballs on
each request, so adding a file is the whole publish, and a `git pull` is live without a restart.

```bash
bin/degraded-registry.sh pins                 # every @gmi/* pin across ~/workspace
bin/degraded-registry.sh populate             # fill the store from npm caches
bin/degraded-registry.sh populate --rebuild   # ...then rebuild what is still missing from platform tags
bin/degraded-registry.sh verify [LOCKFILE]    # exit 1 unless the mirror serves every pin
```

Pins are read from every git repo under `~/workspace`, one level of grouping dirs deep (`Tools/`), at
three refs: the working tree, `origin/dev` and `origin/main`. Fresh worktrees are cut from the remote
refs, so the mirror has to cover them too. When two checkouts share a remote, only the one with the
newest `origin/main` counts. A second clone parked on an old branch would otherwise drag in every
version its stale refs ever pinned. Pass its lockfile with `--lockfile` if it really is needed.

`populate` with no `--root` or `--lockfile` also wants the **newest stable published version of every
public platform package**, pinned or not (`--baselines` adds them to any other `populate`). Platform's
`check:api-surface` packs that version to diff the next release against, and crashes on the first one
the mirror lacks. The version and its integrity come from GitHub's metadata, which it still serves while
it refuses tarballs; reading it needs `NODE_AUTH_TOKEN`. Run `populate --rebuild` before a platform
replica: a version no cache holds can only come from a rebuild.

Sources, in order:

1. **An npm cache.** cacache stores content under the sha512 that the lockfile already names, so a
   hit is the exact published bytes. `~/.npm/_cacache`, `/tmp/npm-cache/_cacache` (the `cache=`
   RedThreadEvents set), `npm config get cache`, plus `--cache DIR` and
   `GMI_REGISTRY_CACHES`. Read-only: populate never writes to or cleans a cache.
2. **A rebuild from platform** (`--rebuild`), at the release tag `@gmi/<name>@<version>`. It runs
   in a throwaway platform worktree with `npm ci` (through the mirror), `npm run build`, and
   `npm pack`. **The result is kept only if its integrity equals the lockfile's.** A rebuild that
   differs is left in `~/.local/state/gmi-registry/mismatch/` and reported. It is never served:
   serving it would let a regenerated lockfile pin bytes that GitHub Packages does not hold, and
   that lockfile would break the day billing comes back.

A version that nothing on the box has and that cannot be rebuilt byte-for-byte is reported as
`MISSING`/`MISMATCH` together with the lockfiles that pin it. The fix belongs in those repos: move
the pin to a version the mirror holds, through a normal PR. Do not regenerate the lockfile against
rebuilt bytes.

## Publishing a new version in degraded mode

Two outages stop platform's release workflow, and each has its own path. `fleet-mode.sh report` names
the CI state; whether Packages itself refuses shows in an install (`403 … billing limit`).

**Actions refused, Packages writable.** Do not use the mirror: a version that exists only there has no
`@gmi/<name>@<version>` release or tag, and no other consumer can install it. Follow platform's
`.claude/rules/releasing.md`, "Publishing when Actions is refused": an agent promotes `dev` to `main`,
then publishes from a clean checkout at `origin/main` with `node scripts/release-local.mjs --publish`
(`npm run release:local` is its preflight), and `npm run check:release-tags` must exit 0. Never a bare
`npm publish`, which leaves no release or tag.

**Packages refused.** No `npm publish` can succeed, from Actions or locally, so the version goes to
the mirror. Take `@garrettmakesitllc/analytics@2.4.0` from platform PR #1233 as the example:

```bash
# in a platform worktree at the merged commit
npm ci && npm run build
~/.claude/bin/degraded-registry.sh publish packages/analytics   # npm pack + add to the store
~/.claude/bin/degraded-registry.sh sync                         # share it with the other machine
```

`publish` refuses to overwrite a version with different bytes, because a published version is
immutable. A consumer then installs it as usual. The one difference is that the scope's packument
has to come from the mirror, because GitHub's metadata does not list the version yet:

```bash
corepack npm@10.8.2 install '@gmi/analytics@npm:@garrettmakesitllc/analytics@2.4.0' \
  --@garrettmakesitllc:registry=http://127.0.0.1:4873/
```

The lockfile records GitHub's URL form, `.../analytics/2.4.0/<sha1>`, exactly as normal mode
would, so it keeps working only if GitHub later holds those same bytes.

### Moving a store version to GitHub Packages

Once Packages accepts writes, a version the store holds is published through platform's
`release-local.mjs`, never with a bare `npm publish` of the stored file, which leaves no release or
tag. `release-local.mjs` publishes what the checkout builds, so first compare those bytes with every
`store/*` branch of the store repo; the local store can lag the other machine's:

```bash
# in a clean platform checkout at origin/main
npm ci && npm run build
out="$(mktemp -d)" && npm pack ./packages/analytics --pack-destination "$out"
sha1sum "$out"/*.tgz

store=~/.local/share/gmi-registry
git -C "$store" fetch --prune origin
for b in $(git -C "$store" for-each-ref --format='%(refname)' refs/remotes/origin/store refs/remotes/origin/main); do
  git -C "$store" cat-file -e "$b:packages/analytics/analytics-2.4.0.tgz" 2>/dev/null || continue
  echo "$(git -C "$store" show "$b:packages/analytics/analytics-2.4.0.tgz" | sha1sum) $b"
done
```

- **Every sha1 matches, or no branch holds the version**: publish with
  `node scripts/release-local.mjs --publish`.
- **Any sha1 differs**: bump the version in platform and publish the bump. Never publish different
  bytes under a version the store already holds: each lockfile written from the mirror pins the
  stored sha1 and would fail to install.

`release-local.mjs` does not make this comparison itself (GarrettMakesItLLC/platform#1785), and it
publishes every pending package, so compare each one that `--check` lists.

## The other machine

The store is shared through a private git repo, `GarrettMakesItLLC/gmi-registry-store`
(`GMI_REGISTRY_REMOTE` overrides it). Plain git is unaffected by the Packages billing stop, needs no
credential beyond the `gh` login both machines already have, and versions every publish.
Tarballs are shared rather than rebuilt per machine because rebuilds rarely reproduce the original
bytes.

```bash
~/.claude/bin/degraded-registry.sh sync   # first run clones the store; later runs commit, merge every store/* branch, push store/<host>-<date>
~/.claude/bin/degraded-registry.sh on
```

The org ruleset on the store repo requires a PR and `CI Success` for `main`, and the store has no
CI, so `sync` never pushes `main`. It pushes the machine's own branch `store/<hostname>-<date>`,
then fetches and merges `main` and every `store/*` branch into the local store. Tarballs are
distinct files, so those merges do not conflict; one that does means a version was published with
different bytes, and `sync` aborts the merge and says so. With the remote unreachable, `sync` leaves
the commit in the local store and exits non-zero; the next run shares it.

`on` clones the store by itself on a machine that has none. Run `sync` after every `publish` and
`populate`, on whichever machine did it.

## Leaving degraded mode

When GitHub Packages serves downloads again:

1. Publish the store versions GitHub lacks, as in "Moving a store version to GitHub Packages".
2. Move every lockfile that pins a store version GitHub will not get (its bytes differ, or platform's
   `main` is past it) to a published version, through a normal PR. With the mirror off, that pin
   cannot install.
3. `bin/degraded-registry.sh off` on each machine.

## Files

| Path | What |
|---|---|
| `bin/degraded-registry.sh` | The CLI: switch, lifecycle, populate/verify, publish, sync, banner |
| `bin/lib/gmi-registry-server.mjs` | The mirror |
| `bin/lib/degraded-registry-populate.mjs` | Pin discovery, cache lookup, platform rebuilds |
| `~/.local/share/gmi-registry/` | The store (`GMI_REGISTRY_HOME`) |
| `~/.local/state/gmi-registry/` | `server.pid`, `server.log`, `mismatch/` (`GMI_REGISTRY_STATE`) |
| `GMI_REGISTRY_PORT` | Default 4873 |

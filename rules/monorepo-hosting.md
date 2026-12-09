---
description: Monorepo layout & hosting defaults — workspaces, package boundaries, Vercel/Railway, releases
paths:
  - "package.json"
  - "**/turbo.json"
  - "**/vercel.json"
  - "**/railway.json"
  - "**/railway.toml"
---

# Monorepo layout & hosting

## Monorepos

- npm workspaces.
- Common layout: `apps/web/`, optionally `apps/server/`, `packages/{engine,types,ui,database}/`.
- `packages/engine` (where present) is **pure deterministic logic** — no I/O, no DB, no Node built-ins. Fully unit-testable, and carries coverage thresholds.
- The web app never imports from the server package; comms via REST only.

## Hosting

- **Vercel** for frontends (Next.js and Vite both).
- **Railway** for separate backend services (Fastify) not deployable on Vercel.
- Postgres + Redis via Vercel Marketplace (Neon + Upstash) or Supabase.

## Releases

- Squash-merge `main` is a conventional-commit log (PR-title lint: `rules/ci.md`) that **`semantic-release`** parses for the version bump and changelog; curated release notes are prepended to the generated ones.

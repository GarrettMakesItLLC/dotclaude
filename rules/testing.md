---
description: Test conventions
paths:
  - "**/*.test.ts"
  - "**/*.test.tsx"
  - "**/*.spec.ts"
  - "**/tests/**"
  - "**/e2e/**"
---

- **Integration tests hit a real database** — never mock Prisma.

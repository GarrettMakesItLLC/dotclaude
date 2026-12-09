---
description: Bring this machine fully up to date with dotclaude + dotfiles and everything they install
allowed-tools: Bash(bash ~/dotclaude/bin/dot-sync.sh:*)
---

Run `bash ~/dotclaude/bin/dot-sync.sh --fix --build-mcp --kb` and report its output. The shell runs the same thing in the background every six hours (`bin/dot-sync-auto.sh`); this is for an immediate run. Anything marked ✗ needs a human.

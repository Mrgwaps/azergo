---
description: Show azergo status - AWS SSO session, proxy, mode, and whether this session runs on Ergo
---

Report the azergo state:

1. Run `claude-ergo status` (Windows fallback: `powershell -NoProfile -ExecutionPolicy Bypass -File "${CLAUDE_PLUGIN_ROOT}/scripts/claude-ergo.ps1" status`;
   macOS/Linux fallback: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/claude-ergo" status`).
2. Check whether *this* session was started by the launcher: the env var `AZERGO_ACTIVE` is set
   (to `ergo` or `hybrid`) and `ANTHROPIC_BASE_URL` points to `127.0.0.1`. Print both values,
   but never print `ANTHROPIC_AUTH_TOKEN`.
3. Summarise in a few lines: signed in or not, proxy running or stopped, mode, and which model
   handles the main loop and which handles subagents.

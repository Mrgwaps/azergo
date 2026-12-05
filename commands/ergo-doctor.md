---
description: End-to-end check of the Ergo setup (AWS sign-in, proxy, a test request to Ergo, and the hybrid planner's route and sign-in)
---

Run `claude-ergo doctor`. If it is not on PATH, use the Windows fallback
`powershell -NoProfile -ExecutionPolicy Bypass -File "${CLAUDE_PLUGIN_ROOT}/scripts/claude-ergo.ps1" doctor`
or the macOS/Linux fallback `bash "${CLAUDE_PLUGIN_ROOT}/scripts/claude-ergo" doctor`.

If a test request fails, read `claude-ergo logs`. Match the error against the troubleshooting
table in the `amazon-ergo` skill and give the user the specific fix. Never print the proxy key or
AWS credentials.

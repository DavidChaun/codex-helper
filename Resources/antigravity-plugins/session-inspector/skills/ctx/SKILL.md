---
name: ctx
description: >-
  Open or refresh the Session Inspector side pane for the current conversation
  and report a brief context usage summary.
---

# `/ctx` — Open Session Inspector

Immediately call the MCP tool `open_inspector` on server `session-inspector_inspector` with `{}` (do not read extra files or run shell commands first).

After the tool finishes, reply with a concise one-line summary of the returned context usage (percentage, token count, cache hit rate, turns).

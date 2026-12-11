-- Rex server configuration for the developer's pod: which programs come back in their pane after the
-- pod is stopped and started again. The server reads this file through REX_CONFIG; the image build
-- runs `rex config check` on it and fails on any warning.

-- Programs that report their own resume command: keep Rex's built-in rules, limited to the workspace.
rex.set("resume.trust.claude.dir", "/workspace")   -- reports through Rex's hook
rex.set("resume.trust.pi.dir", "/workspace")       -- reports for itself

-- Programs that do not report yet: a detect rule restarts them in their "continue" mode, which opens
-- the most recent conversation in that directory. Each rule also matches the command it runs, so a
-- program that came back once comes back again after the next stop and start.
rex.set("resume.trust.codex-continue", {
  command = { "codex" },
  run     = { "codex", "resume", "--last" },
  dir     = "/workspace",
  detect  = true,
})
rex.set("resume.trust.codex-resumed", {
  command = { "codex", "resume" },
  flags   = { ["--last"] = "drop" },
  run     = { "codex", "resume", "--last" },
  dir     = "/workspace",
  detect  = true,
})
rex.set("resume.trust.opencode-continue", {
  command = { "opencode" },
  flags   = { ["--continue"] = "drop" },
  run     = { "opencode", "--continue" },
  dir     = "/workspace",
  detect  = true,
})
rex.set("resume.trust.kiro-continue", {
  command = { "kiro-cli", "chat" },
  flags   = { ["--resume"] = "drop" },
  run     = { "kiro-cli", "chat", "--resume" },
  dir     = "/workspace",
  detect  = true,
})

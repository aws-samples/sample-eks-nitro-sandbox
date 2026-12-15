-- Rex server configuration for the developer's pod: which programs come back in their pane after the
-- pod is stopped and started again. The server reads this file through REX_CONFIG; the image build
-- runs `rex config check` on it and fails on any warning.

-- Programs that report their own resume command: keep Rex's built-in rules, limited to the workspace.
rex.set("resume.trust.claude.dir", "/workspace")   -- reports through Rex's hook
rex.set("resume.trust.pi.dir", "/workspace")       -- reports for itself

-- Oh My Pi reports for itself too, as `<path of omp> --restore <session file>`. The path is the link
-- the image puts first on PATH, /opt/rex/shims/omp, which stays the same when omp's version changes; a
-- rule that names omp by its name does not trust that report. Its sessions are in the developer's
-- settings on S3 Files (PI_CONFIG_DIR, set in the image), on a path with no symbolic link in it, so
-- Rex's second check of the path, after it follows links, finds the same folder. The rule trusts that
-- command only, for a session file there and a pane under /workspace; it matches the command it runs,
-- so a pane that came back once comes back again.
rex.set("resume.trust.omp", {
  command = { "/opt/rex/shims/omp", "--restore", rex.match.under("/workspace/.home/omp/agent/sessions") },
  dir     = "/workspace",
})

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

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
-- OpenCode's rule runs a wrapper that waits until the background service lists the folder's session,
-- then runs `opencode --continue` (see opencode-resume.sh).
rex.set("resume.trust.opencode-continue", {
  command = { "opencode" },
  flags   = { ["--continue"] = "drop" },
  run     = { "/opt/rex/opencode-resume" },
  dir     = "/workspace",
  detect  = true,
})
-- Kiro CLI on V3 reports its own session, as `kiro-cli chat --agent-engine=v3 --resume-id sess_<uuid>`
-- (rex-kiro-engine.sh sets the engine), as soon as it starts. The rule names that command word for word,
-- the engine included: a report that does not start with a rule's command words gets no_rule. There is
-- deliberately no rule for plain `kiro-cli chat`: Rex trusted the report under that one instead and
-- restarted a new conversation. The conversations are kept in the Rex state (entrypoint.sh).
rex.set("resume.trust.kiro", {
  command = { "kiro-cli", "chat", "--agent-engine=v3", "--resume-id", rex.match.uuid { prefix = "sess_" } },
  dir     = "/workspace",
})

// Regression check for issue #315: a browser frame over maxPayload (1 MiB) must close only
// that browser socket, not kill the app. Offline: no cluster, no AWS. From this folder:
//   npm install --omit=dev && node --test test/oversize-frame.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { fileURLToPath } from "node:url";
import { WebSocket } from "ws";

const SERVER = fileURLToPath(new URL("../server/index.js", import.meta.url));
const PORT = 18080 + (process.pid % 1000);
const BOUND = (ms, p, what) =>
  Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error(`timed out: ${what}`)), ms))]);

test("a frame over maxPayload closes that socket and the process keeps running", async (t) => {
  const child = spawn(process.execPath, [SERVER], { env: {
    ...process.env, PORT: String(PORT), AGENT_CLIS: "x",
    // Placeholders so the modules load; nothing here reaches AWS or a cluster.
    AWS_REGION: "us-west-2", NAMESPACE: "test", S3_FILES_FS_ID: "fs-0", S3_BUCKET_NAME: "b", S3_PREFIX: "p",
    MOUNT_ROLE_ARN: "arn:aws:iam::000000000000:role/test", KUBECONFIG: "/nonexistent",
  }, stdio: ["ignore", "pipe", "pipe"] });
  t.after(() => child.kill());
  let log = "";
  child.stdout.on("data", (d) => (log += d));
  child.stderr.on("data", (d) => (log += d));
  let exited = null;
  child.on("exit", (code, sig) => { exited = { code, sig }; });

  // Wait (bounded) for the listener; startup tries to adopt sessions and logs a failure with no cluster.
  const deadline = Date.now() + 20000;
  while (!log.includes("app on :") && !exited && Date.now() < deadline) await new Promise((r) => setTimeout(r, 100));
  assert.ok(log.includes("app on :"), `server did not start:\n${log}`);

  let failure = "";
  try {
    for (let i = 0; i < 5; i++) {
      const ws = new WebSocket(`ws://127.0.0.1:${PORT}/ws?session=nope`);
      ws.on("error", () => {});
      await BOUND(5000, once(ws, "open"), "open");
      // The app refuses an unknown session with 1008 and closes; the oversize frame lands while it does.
      ws.send(Buffer.alloc((1 << 20) + 1), { binary: true });
      await BOUND(5000, once(ws, "close"), "close");
    }
  } catch (e) {
    failure = String(e);
  }
  await new Promise((r) => setTimeout(r, 300));
  assert.equal(exited, null, `the app process died (${failure}): ${JSON.stringify(exited)}\n${log}`);
  assert.equal(failure, "");

  // Still serving.
  const res = await BOUND(5000, fetch(`http://127.0.0.1:${PORT}/api/clis`), "fetch");
  assert.equal(res.status, 200);
});

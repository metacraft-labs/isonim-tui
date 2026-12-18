// netns_probe.mjs — test_netns.mjs's fixture: enter the browser suite's
// namespace exactly as the suite does, then print one JSON line saying where
// it ended up. Not a test on its own.

import { createServer, connect } from "node:net";
import { enterLoopbackNetns } from "./netns.mjs";

const where = await enterLoopbackNetns("netns_probe");
// test_netns.mjs: mark that the exit handlers ran inside, and optionally stay
// alive long enough to be signalled.
if (process.env.NETNS_PROBE_MARK) {
  const { writeFileSync } = await import("node:fs");
  process.on("exit", (code) => writeFileSync(process.env.NETNS_PROBE_MARK, String(code)));
}
if (process.env.NETNS_PROBE_SLEEP_MS) await new Promise((r) => setTimeout(r, Number(process.env.NETNS_PROBE_SLEEP_MS)));

const server = createServer((s) => s.end("hi"));
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const loopback = await new Promise((resolveP) => {
  const c = connect(server.address().port, "127.0.0.1");
  let got = "";
  c.setTimeout(5000, () => { c.destroy(); resolveP("timed out"); });
  c.on("data", (d) => { got += d; });
  c.on("end", () => resolveP(got === "hi" ? "answered" : "wrong reply: " + got));
  c.on("error", (e) => resolveP("error: " + e.code));
});
server.close();
console.log(JSON.stringify({ ...where, loopback }));
// test_netns.mjs: a failure inside must be the outer process's status.
if (process.env.NETNS_PROBE_EXIT) process.exitCode = Number(process.env.NETNS_PROBE_EXIT);

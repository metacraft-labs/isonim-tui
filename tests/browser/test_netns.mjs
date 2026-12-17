// test_netns.mjs — the browser suite's loopback-only network namespace
// (isonim-pm spec/FastHTML-Ask.md §11, "Running the browser suite").
//
//   node tests/browser/test_netns.mjs
//
// Runs tests/browser/netns_probe.mjs, which enters the namespace exactly as
// test_fasthtml_ask_browser.mjs does (netns.mjs) and then reports, as one
// JSON line, the namespace it ended up in, its interfaces and whether a TCP
// connection over 127.0.0.1 works there. Nothing is a stand-in except where a
// case needs a host property this host does not have: `unshare` refusing to
// make a namespace (macOS, user namespaces off) and a missing `ip` are made
// with FASTHTML_ASK_UNSHARE / FASTHTML_ASK_IP pointing at a script that fails
// the way the real tool does, because this host has both.
//
// falsifying_mutation: in netns.mjs drop `ip link set lo up` — loopback in
//   the namespace is down and "127.0.0.1 answers inside" fails.
// falsifying_mutation: in netns.mjs drop the check that the namespace differs
//   from the starting one — "a run that is not in its own namespace fails"
//   fails (the interface check still exits 1, but not with that reason).
// falsifying_mutation: in netns.mjs forward the signal itself instead of
//   SIGKILL — unshare blocks it, the suite inside runs on, and "a cancelled
//   run stops the suite inside" fails.
// falsifying_mutation: in netns.mjs exit 0 when the suite inside exits —
//   "the suite's own exit status comes out of the namespace" fails.
// falsifying_mutation: in netns.mjs exit 0 instead of 77 on a refused
//   namespace — the SKIP case fails.
// vacuity_guard: the namespace the probe reports is compared with this
//   process's own, read here from /proc/self/ns/net, and must differ.
// negative_control: the same probe with the inside marker set to this
//   process's own namespace (as if re-exec had silently not happened) fails.
//
// Exits 77 with a SKIP line when this host cannot make the namespace at all,
// like the suite it tests.

import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, writeFileSync, chmodSync, rmSync, readlinkSync, readFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
import { SKIP_STATUS, INSIDE_ENV, namespaceUnavailable } from "./netns.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const probe = join(here, "netns_probe.mjs");
const scratch = mkdtempSync(join(tmpdir(), "fasthtml-ask-netns-"));
let passed = 0;
const ok = (what) => { passed++; console.log("  ok " + what); };

function run(env = {}) {
  const r = spawnSync(process.execPath, [probe], {
    env: { ...process.env, ...env }, encoding: "utf8", timeout: 60000 });
  return { status: r.status, signal: r.signal, out: r.stdout, err: r.stderr };
}
function fake(name, body) {
  const p = join(scratch, name);
  writeFileSync(p, "#!/bin/sh\n" + body + "\n");
  chmodSync(p, 0o755);
  return p;
}

try {
  const why = namespaceUnavailable();
  if (why) {
    console.log(`SKIP: test_netns: ${why}`);
    process.exitCode = SKIP_STATUS;
  } else {
    const own = readlinkSync("/proc/self/ns/net");

    const r = run();
    assert.equal(r.status, 0, `probe failed: ${r.status} ${r.err}`);
    const report = JSON.parse(r.out.trim().split("\n").pop());
    assert.notEqual(report.netns, own, "the probe ran in this process's own namespace");
    assert.match(report.netns, /^net:\[\d+\]$/);
    ok("the suite runs in a network namespace other than the one it started in");
    assert.deepEqual(report.interfaces, ["lo"]);
    ok("lo is its only interface");
    assert.equal(report.loopback, "answered", `loopback: ${report.loopback}`);
    ok("127.0.0.1 answers inside");

    // A failure inside is the starting process's exit status, so a failed
    // suite can never read as a pass.
    const f = run({ NETNS_PROBE_EXIT: "3" });
    assert.equal(f.status, 3, `expected 3, got ${f.status}`);
    assert.match(f.out, /"netns"/);
    ok("the suite's own exit status comes out of the namespace");

    // Cancelling the suite (SIGTERM to the process that was started, as
    // `timeout` does) stops the suite inside, runs its exit handlers, and is
    // not a pass. unshare blocks SIGTERM, so a forwarded SIGTERM would not
    // reach it.
    const mark = join(scratch, "exit-mark");
    const c = spawn(process.execPath, [probe], { env: { ...process.env, NETNS_PROBE_MARK: mark,
      NETNS_PROBE_SLEEP_MS: "20000" }, stdio: ["ignore", "pipe", "pipe"] });
    let started = "";
    c.stdout.on("data", (d) => { started += d; });
    await new Promise((r) => setTimeout(r, 1500));
    const t0 = Date.now();
    c.kill("SIGTERM");
    const [code, signal] = await new Promise((r) => c.on("exit", (cd, sg) => r([cd, sg])));
    assert.ok(Date.now() - t0 < 5000, `took ${Date.now() - t0} ms to stop`);
    assert.ok(code !== 0 || signal, `cancelled run exited ${code}`);
    for (let i = 0; i < 40 && !existsSync(mark); i++) await new Promise((r) => setTimeout(r, 50));
    assert.equal(existsSync(mark) && readFileSync(mark, "utf8"), "143", "the suite inside did not run its exit handlers");
    ok("a cancelled run stops the suite inside, which runs its exit handlers, and does not pass");

    // A host that cannot make the namespace: unshare fails as it does with
    // user namespaces off ("unshare failed: Operation not permitted").
    const refusing = fake("unshare", 'echo "unshare: unshare failed: Operation not permitted" >&2; exit 1');
    const s = run({ FASTHTML_ASK_UNSHARE: refusing });
    assert.equal(s.status, SKIP_STATUS, `expected ${SKIP_STATUS}, got ${s.status}: ${s.out}${s.err}`);
    assert.match(s.out, /^SKIP: netns_probe: .*Operation not permitted/m);
    assert.doesNotMatch(s.out, /"netns"/, "a skipped run must not run the suite");
    ok(`a refused namespace is a SKIP with its reason and status ${SKIP_STATUS}, and nothing runs`);

    // A missing `ip`: a failure that names it, not a skip.
    const m = run({ FASTHTML_ASK_IP: join(scratch, "no-such-ip") });
    assert.notEqual(m.status, 0);
    assert.notEqual(m.status, SKIP_STATUS);
    assert.match(m.err, /no-such-ip/);
    ok("a missing ip command fails and names it");

    // Negative control: told it is inside, but in the starting namespace.
    const n = run({ [INSIDE_ENV]: own });
    assert.equal(n.status, 1, `expected 1, got ${n.status}: ${n.out}`);
    assert.match(n.err, /not in a network namespace of its own/);
    ok("a run that is not in its own namespace fails");

    console.log(`${passed} passed`);
  }
} catch (e) {
  console.error("  [FAILED] " + (e && e.stack || e));
  process.exitCode = 1;
} finally {
  rmSync(scratch, { recursive: true, force: true });
}

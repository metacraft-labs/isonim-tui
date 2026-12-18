// netns.mjs — run the browser suite inside a network namespace of its own
// that has only a loopback interface (isonim-pm spec/FastHTML-Ask.md §11,
// "Running the browser suite").
//
// Why: on one CI host (bare-002) headless Chromium in the host's namespace
// never finished loading even http://127.0.0.1, for a reason not yet known
// (isonim-pm issues/2026-12-18-headless-chromium-never-finishes-a-load-in-
// bare-002s-host-network-namespace.md), while in a loopback-only namespace it
// loads at once. Whatever the host's network does, the suite should not
// depend on it, and it only ever talks to 127.0.0.1, so it loses nothing.
//
// How (Linux): the suite re-executes itself under
// `unshare --user --map-root-user --net` (unshare(1), util-linux:
// https://man7.org/linux/man-pages/man1/unshare.1.html), which needs no
// privilege where unprivileged user namespaces are on, and brings `lo` up
// with `ip link set lo up` (iproute2) before the suite starts. Every process
// the suite starts (the app, Chromium) inherits the namespace. The re-executed
// suite then checks that it really is in another namespace with only `lo`,
// and fails otherwise, so it can never pass in the host's namespace by
// accident.
//
// Where no such namespace can be made (macOS; Linux with user namespaces
// off) the suite runs nothing, prints `SKIP: <name>: <reason>` and exits 77,
// the conventional "skipped" status (GNU Automake's test driver,
// https://www.gnu.org/software/automake/manual/html_node/Scripts_002dbased-Testsuites.html).
// A missing `unshare` or `ip` is a broken environment, not a host property,
// and fails.
//
// Environment: FASTHTML_ASK_UNSHARE, FASTHTML_ASK_IP override the two
// commands (default `unshare` and `ip` on PATH); test_netns.mjs uses them to
// stand in for a host that refuses the namespace.

import { spawn, spawnSync } from "node:child_process";
import { readFileSync, readlinkSync } from "node:fs";

/** The exit status of a suite that could not run here (see above). */
export const SKIP_STATUS = 77;
/** Set in the re-executed suite to the namespace it was started from. */
export const INSIDE_ENV = "FASTHTML_ASK_NETNS_FROM";

const unshareCmd = () => process.env.FASTHTML_ASK_UNSHARE || "unshare";
const ipCmd = () => process.env.FASTHTML_ASK_IP || "ip";

function die(message) {
  console.error(message);
  process.exit(1);
}

/** The calling process's network namespace, as `net:[<inode>]`. */
export function currentNetns() {
  return readlinkSync("/proc/self/ns/net");
}

/** The interfaces of the calling process's network namespace. */
export function interfaces() {
  // /proc/net/dev: two header lines, then `<name>: <counters>` per interface.
  return readFileSync("/proc/net/dev", "utf8").split("\n").slice(2)
    .map((line) => line.split(":")[0].trim()).filter(Boolean).sort();
}

/**
 * Why this host cannot make an unprivileged user and network namespace, or
 * null when it can. Throws when `unshare` itself cannot be run.
 */
export function namespaceUnavailable() {
  if (process.platform !== "linux") return `${process.platform} has no network namespaces`;
  const r = spawnSync(unshareCmd(), ["--user", "--map-root-user", "--net", "true"], { encoding: "utf8" });
  if (r.error) throw new Error(`cannot run ${unshareCmd()} (util-linux): ${r.error.message}`);
  if (r.status !== 0) {
    const said = (r.stderr || "").trim();
    return "cannot make a user and network namespace: " + (said || `${unshareCmd()} exited ${r.status}`);
  }
  return null;
}

/**
 * Put the calling script in a loopback-only network namespace. In the
 * starting process this re-executes the script there and never resolves: the
 * process exits with the re-executed one's status (or SKIP_STATUS, see
 * above). In the re-executed process it checks where it is and resolves to
 * `{ netns, interfaces }`.
 */
export async function enterLoopbackNetns(name) {
  const from = process.env[INSIDE_ENV];
  if (from !== undefined) {
    const here = currentNetns();
    if (here === from) die(`${name}: not in a network namespace of its own (still in ${here})`);
    const ifs = interfaces();
    if (ifs.length !== 1 || ifs[0] !== "lo") die(`${name}: the namespace has interfaces ${ifs.join(", ")}, not lo alone`);
    // unshare's --kill-child sends SIGTERM here when the outer process is
    // signalled (below); exiting runs the suite's exit handlers, which stop
    // the app and Chromium.
    process.on("SIGTERM", () => process.exit(143));
    return { netns: here, interfaces: ifs };
  }

  let why;
  try { why = namespaceUnavailable(); } catch (e) { die(`${name}: ${e.message}`); }
  if (why) {
    console.log(`SKIP: ${name}: ${why}`);
    process.exit(SKIP_STATUS);
  }
  const ip = ipCmd();
  const probe = spawnSync(ip, ["-V"], { stdio: "ignore" });
  if (probe.error) die(`${name}: cannot run ${ip} (iproute2), which brings lo up in the namespace: ${probe.error.message}`);

  // --kill-child: when unshare dies, the suite inside gets SIGTERM.
  const child = spawn(unshareCmd(),
    ["--user", "--map-root-user", "--net", "--kill-child=SIGTERM", "sh", "-c", '"$0" link set lo up && exec "$@"',
     ip, process.execPath, ...process.execArgv, ...process.argv.slice(1)],
    { stdio: "inherit", env: { ...process.env, [INSIDE_ENV]: currentNetns() } });
  // util-linux's unshare blocks SIGINT and SIGTERM while it waits for its
  // child, so forwarding those would do nothing: a signal to this process
  // kills unshare outright instead, which --kill-child turns into a SIGTERM
  // for the suite, and this process then exits non-zero (the "killed by"
  // branch below).
  for (const sig of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(sig, () => child.kill("SIGKILL"));
  child.on("error", (e) => die(`${name}: cannot run ${unshareCmd()}: ${e.message}`));
  child.on("exit", (code, signal) => {
    if (signal) die(`${name}: the suite in the namespace was killed by ${signal}`);
    process.exit(code);
  });
  return new Promise(() => {});
}

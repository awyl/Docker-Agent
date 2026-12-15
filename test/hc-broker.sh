#!/usr/bin/env bash
# hc-broker allowlist test against a fake hc, plus one shim round trip.
set -euo pipefail
cd "$(dirname "$0")/.."
BROKER=; T="$(mktemp -d)"; trap 'kill ${BROKER:-} 2>/dev/null || true; rm -rf "$T"' EXIT

# Fake hc: sandbox list for `ls --label sandbox=1`, else echo the argv as JSON.
cat >"$T/hc" <<'EOF'
#!/usr/bin/env node
const a = process.argv.slice(2)
if (a[0] === 'ls') console.log(JSON.stringify({ terminals: [
  { address: 't1', name: 'main', cwd: '/home/u/repo' },
  { address: 't2', name: 'helper', cwd: '/home/u/repo' }] }))
else console.log(JSON.stringify(a))
EOF
chmod +x "$T/hc"

HC_BIN="$T/hc" node -e '
const assert = require("assert"), { handle } = require("./bin/hc-broker")
const ok = async (argv, want, caller = "t1") => {
  const r = await handle({ argv, caller })
  assert.strictEqual(r.code, 0, argv.join(" ") + ": " + r.stderr)
  if (want) assert.deepStrictEqual(JSON.parse(r.stdout), want)
}
const no = async (argv, caller = "t1") => {
  const r = await handle({ argv, caller })
  assert.strictEqual(r.code, 2, String(argv) + " should be denied")
}
;(async () => {
  await ok(["send", "helper", "hi there", "--wait"], ["send", "helper", "hi there", "--wait"])
  await ok(["read", "t2", "--lines", "50"], ["read", "t2", "--lines", "50"])
  await ok(["wait", "--children", "any"], ["wait", "t1", "--children", "any"])
  const run = n => require("path").resolve("run-" + n + ".sh")
  const R = ["run", "--bg", "--json", "--label", "sandbox=1", "--parent", "t1", "--cwd", "/home/u/repo"]
  await ok(["run", "--name", "rev", "review x.rs"], [...R, "--name", "rev", "--", run("claude"), "--", "review x.rs"])
  await ok(["run", "--agent", "pi", "fix y"], [...R, "--", run("pi"), "--", "fix y"])
  await ok(["run", "--agent", "goose", "fix y"], [...R, "--", run("goose"), "--", "run", "-s", "-t", "fix y"])
  await ok(["run", "--agent", "goose"], [...R, "--", run("goose")])
  await ok(["run", "--agent", "yuck"], [...R, "--", run("yuck")])
  await no(["run", "--agent", "yuck", "task"])            // yuck gets its task by send
  await no(["run", "--agent", "bash"])
  await ok(["ls"])
  await no(["send", "host-claude", "rm -rf ~"])          // not sandbox=1
  await no(["send", "box/t1", "x"])                       // other machine
  await no(["send", "helper", "x", "--force"])            // past a permission dialog
  await no(["exec", "id"]); await no(["file", "read", "/etc/passwd"]); await no(["keys", "t2", "enter"])
  await no(["kill", "t2"]); await no(["machine", "ls"]); await no(["attach", "t2"])
  await no(["run", "sh", "-c", "id"])                     // command is fixed
  await no(["run", "task"], "t9")                         // caller not sandboxed
  await no(["run", "--name", "../x", "task"])
  await no(["wait", "--children", "any"], null)        // no caller to wait for
  await no(42)
  console.log("hc-broker: ok")
})().catch(e => { console.error(e.message); process.exit(1) })'

# Shim -> broker socket round trip.
HC_BIN="$T/hc" HC_BROKER_SOCK="$T/sock" node bin/hc-broker 2>/dev/null & BROKER=$!
for _ in $(seq 50); do [ -S "$T/sock" ] && break; sleep 0.1; done
[ "$(stat -c %a "$T/sock")" = 600 ]
out="$(HC_BROKER_SOCK="$T/sock" HC_TERMINAL_ID=t1 node bin/hc-shim get main)"
[ "$out" = '["get","main"]' ] || { echo "shim got: $out"; exit 1; }
set +e; HC_BROKER_SOCK="$T/sock" node bin/hc-shim exec id 2>/dev/null; rc=$?; set -e
[ "$rc" = 2 ] || { echo "shim deny rc=$rc"; exit 1; }
echo "hc-shim: ok"

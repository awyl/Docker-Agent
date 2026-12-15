#!/usr/bin/env bash
# Tests for the engine shim in lib/engine.sh: every runner has to build the same
# command shape for docker and for Apple `container`, and must not regress the
# docker path while gaining the container one.
#
# Both engines are stubbed by a script on PATH that echoes its argv, so nothing
# is ever built or run. HOME is sandboxed to a temp dir.
#
#   ./test/engine.sh
set -uo pipefail

REPO="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/docker-agent-engine.XXXXXX")"
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ck(){ if [[ "$3" == *"$2"* ]]; then echo "    PASS  $1"; pass=$((pass+1))
      else echo "    FAIL  $1"; echo "          want ~ $2"; echo "          got    $3"; fail=$((fail+1)); fi; }
nk(){ if [[ "$3" != *"$2"* ]]; then echo "    PASS  $1"; pass=$((pass+1))
      else echo "    FAIL  $1"; echo "          must NOT contain $2"; echo "          got    $3"; fail=$((fail+1)); fi; }

mkdir -p "$T/home" "$T/stub"
for e in docker container; do
  cat > "$T/stub/$e" <<EOF
#!/usr/bin/env bash
echo "CALL: $e \$*" >&2
case "\$1" in list|ps) exit 0 ;; info) echo "rootless: false" ;; esac
EOF
  chmod +x "$T/stub/$e"
done

P="$T/proj"; mkdir -p "$P"; git -C "$P" init -q; git -C "$P" commit -q --allow-empty -m "init proj"
run(){ local eng="$1" prog="$2"; shift 2
       env HOME="$T/home" PATH="$T/stub:$PATH" ENGINE="$eng" bash "$REPO/$prog" "$@" 2>&1; }

for prog in run-pi.sh run-claude.sh run-goose.sh; do
  echo "== $prog =="
  out=$(run container "$prog" -w "$P")
  ck "container: run --rm -it" "container run --rm -it" "$out"
  ck "container: runs as root" "--user 0:0"             "$out"
  ck "container: --init"       "--init"                 "$out"
  ck "container: VM sizing"    "-c 4 -m 8g"             "$out"

  out=$(run docker "$prog" -w "$P")
  ck "docker: run --rm -it"    "docker run --rm -it"    "$out"
  nk "docker: no root flag"    "--user 0:0"             "$out"
  ck "docker: --init"          "--init"                 "$out"
  nk "docker: no VM sizing"    "-c 4 -m 8g"             "$out"

  out=$(run container "$prog" -w "$P" -n box)
  ck "container: name probe"   "container list -a -q"   "$out"
  ck "container: creates"      "container run -d --name box" "$out"
  ck "container: execs in"     "container exec -it"     "$out"

  out=$(run docker "$prog" -w "$P" -n box)
  ck "docker: name probe"      "docker ps -aq -f name=^box$" "$out"
  ck "docker: creates"         "docker run -d --name box"    "$out"
  ck "docker: execs in"        "docker exec -it"             "$out"

  # hc bridge: only the broker dir is mounted, only when it exists.
  mkdir -p "$T/xdg"
  out=$(XDG_RUNTIME_DIR="$T/xdg" HC_TERMINAL_ID= run docker "$prog" -w "$P")
  nk "hc: no broker, no mount" "/run/hc-broker"         "$out"
  mkdir -p "$T/xdg/hc-broker"
  out=$(XDG_RUNTIME_DIR="$T/xdg" HC_TERMINAL_ID=t7 run docker "$prog" -w "$P")
  ck "hc: mounts broker dir"   "-v $T/xdg/hc-broker:/run/hc-broker" "$out"
  ck "hc: passes terminal id"  "-e HC_TERMINAL_ID=t7"   "$out"
  out=$(XDG_RUNTIME_DIR="$T/xdg" HC_TERMINAL_ID=t7 run docker "$prog" -w "$P" -n box)
  ck "hc: named mounts"        "-v $T/xdg/hc-broker:/run/hc-broker" "$out"
  ck "hc: exec passes id"      "exec -it -e HC_TERMINAL_ID=t7" "$out"
  rm -rf "$T/xdg"
done

echo "== build.sh =="
out=$(env PATH="$T/stub:$PATH" ENGINE=container bash "$REPO/build.sh" pi 2>&1)
ck "container: builds base"   "container build -t agentic-dev-base:latest" "$out"
ck "container: builds agent"  "container build --no-cache -f Dockerfile.pi" "$out"
out=$(env PATH="$T/stub:$PATH" ENGINE=docker bash "$REPO/build.sh" pi 2>&1)
ck "docker: builds base"      "docker build -t agentic-dev-base:latest"    "$out"

echo; echo "passed $pass, failed $fail"; exit $((fail>0))

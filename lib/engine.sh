# Container engine selection, shared by every runner and by build.sh.
#
# Supports docker and Apple's `container` CLI (macOS, one lightweight VM per
# container). `container` is a near drop-in for the subcommands used here; the
# three places it differs are handled below, once, so the runners cannot drift
# apart on them.

# Choose the engine: $ENGINE when set, else docker if it is on PATH, else
# Apple `container`. Sets $ENGINE. Returns 1 if neither is installed.
#   $1 calling script name (for the message)
engine_select() {
  [ -n "${ENGINE:-}" ] && return 0
  if command -v docker >/dev/null 2>&1; then
    ENGINE=docker
  elif command -v container >/dev/null 2>&1; then
    ENGINE=container
  else
    echo "$1: no container engine found (need docker, or Apple 'container')" >&2
    return 1
  fi
}

# Decide whether the container runs as root. Rootless Docker maps the host user
# to container root, so bind-mounted files appear owned by uid 0 and the
# non-root `dev` user cannot write them. Apple `container` shares host dirs over
# virtiofs, which exposes every bind mount as root:root whatever the host owner,
# so it needs the same treatment. Rootful Docker keeps the UID-matched `dev`
# user. Sets $USER_FLAG; respects an existing USER_FLAG=... override.
engine_user_flag() {
  [ -n "${USER_FLAG+x}" ] && return 0
  if [ "$ENGINE" = "container" ]; then
    USER_FLAG="--user 0:0"
  elif docker info 2>/dev/null | grep -q 'rootless: true'; then
    USER_FLAG="--user 0:0"
  else
    USER_FLAG=""
  fi
  return 0
}

# Extra `run` options for the chosen engine. --init (every engine) makes a
# reaper PID 1: named containers otherwise run `sleep` as PID 1, which never
# reaps, so orphans of each exec'd agent (LSPs, npm, MCP servers) pile up as
# zombies until the PID limit blocks new processes. Each Apple container is
# also its own VM whose stock cpu/memory sits below what a Rust build wants.
# Sets $ENGINE_RUN_OPTS.
engine_run_opts() {
  ENGINE_RUN_OPTS=(--init)
  if [ "$ENGINE" = "container" ]; then
    ENGINE_RUN_OPTS+=(-c "${AGENT_CPUS:-4}" -m "${AGENT_MEMORY:-8g}")
  fi
  return 0
}

# Container lookups. `container list` has no --filter, so the name is matched
# against its id list instead (--name sets the container id, so they are equal).
ctr_exists() {
  if [ "$ENGINE" = "container" ]; then
    container list -a -q | grep -qx "$1"
  else
    docker ps -aq -f "name=^$1$" | grep -q .
  fi
}

ctr_running() {
  if [ "$ENGINE" = "container" ]; then
    container list -q | grep -qx "$1"
  else
    docker ps -q -f "name=^$1$" | grep -q .
  fi
}

# How the chosen engine removes a running container, for printed instructions.
# docker spells it `rm -f`; Apple `container` spells it `delete --force`.
engine_rm() {
  if [ "$ENGINE" = "container" ]; then
    echo "container delete --force"
  else
    echo "docker rm -f"
  fi
}

# herdr-core bridge: when bin/hc-broker runs on the host, mount only its socket
# dir (the image's `hc` is bin/hc-shim, never the real hc socket) and pass the
# hc terminal id so the broker knows which sandbox=1 terminal is calling.
# Sets $HC_MOUNTS (run only) and $HC_ENV (run and exec).
hc_bridge_opts() {
  local dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/hc-broker"
  HC_MOUNTS=(); HC_ENV=()
  [ -d "$dir" ] && HC_MOUNTS=(-v "$dir":/run/hc-broker)
  [ -n "${HC_TERMINAL_ID:-}" ] && HC_ENV=(-e HC_TERMINAL_ID="$HC_TERMINAL_ID")
  return 0
}

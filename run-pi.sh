#!/usr/bin/env bash
# Run the Pi coding agent in a container.
#
# Usage:
#   run-pi.sh [-i | -H | -c CONFIG_DIR] [-w WORK_DIR] [-n NAME] [--edit]
#             [--del [STORE]] [--reseed] [--no-git-init] [-- <pi args>]
#
#   (default)       Isolated per-project, per-agent config in
#                   ~/.docker-agent/<repo-name>-<root12>/pi, keyed to the repo's
#                   root commit so renaming or moving the checkout still finds it.
#                   A work dir that is not a git repo (or has no commits) gets
#                   `git init` + an empty root commit automatically.
#                   Fresh config (no host extensions); auth.json is seeded from
#                   ~/.pi so pi stays logged in, and the bundled default config
#                   (pi-default-config/) is seeded if the dir has none.
#   -i              Force the isolated config (this is the default; explicit form).
#   -H              Use the host config dir (~/.pi) directly.
#   -c CONFIG_DIR   Use a custom config dir.
#                   -i, -H and -c are mutually exclusive.
#   --edit          Open the resolved config dir in $VISUAL/$EDITOR/nvim/vi and exit (no container).
#   --del [STORE]   Delete this agent's isolated config, then exit. Asks you to
#                   type the name back to confirm. Only valid for the isolated
#                   config (not -H/-c). With no STORE the work dir's repo names
#                   the store; pass a STORE directory name (see the list printed
#                   on a miss) to delete one whose checkout is already gone.
#   --reseed        Reset this config's bundled files to pi-default-config/,
#                   then exit (no container). Each overwritten file is kept as
#                   <file>.bak; auth, packages and sessions stay. Not valid with -H.
#   --no-git-init   Don't auto `git init`/commit the work dir; fail instead.
#   -w WORK_DIR     Codebase dir to mount as /work (default: current dir)
#   -n NAME         Reuse a persistent named container (see run-claude.sh).
#   anything after the options is passed through to `pi`.
#
# Examples:
#   run-pi.sh                          # isolated config for current dir (default)
#   run-pi.sh -H                       # host ~/.pi config
#   run-pi.sh -w ~/code/myproj         # isolated config for myproj
#   run-pi.sh -c ~/.pi-sandbox         # custom config dir
#   run-pi.sh -n myproj                # create/reuse "myproj"
#   run-pi.sh --reseed                 # reset settings to defaults
#   run-pi.sh -- --version             # pass args to pi
#
# Env:
#   ENGINE          Container engine: `docker`, or `container` for Apple's CLI
#                   on macOS. Auto-detected from PATH when unset (docker wins).
#   AGENT_CPUS      vCPUs for the container VM under ENGINE=container (default 4).
#   AGENT_MEMORY    RAM for the container VM under ENGINE=container (default 8g).
#   USER_FLAG       Override the auto-chosen --user flag.
#
# Build once (on macOS, `container build` in place of `docker build`):
#   docker build -t agentic-dev-base:latest .
#   docker build -f Dockerfile.pi \
#     --build-arg UID="$(id -u)" --build-arg GID="$(id -g)" \
#     -t agentic-pi:latest .
set -euo pipefail

# Resolve this script's own dir (following symlinks, since install.sh symlinks
# it onto PATH) so we can find the bundled default config next to it.
SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SOURCE" ]; do
  DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
  SOURCE="$(readlink "$SOURCE")"
  [ "${SOURCE#/}" = "$SOURCE" ] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"

# Shared store resolver: repo identity, legacy migration, --del by name.
. "$SCRIPT_DIR/lib/store.sh"
. "$SCRIPT_DIR/lib/engine.sh"

IMAGE="${IMAGE:-agentic-pi:latest}"
AGENT_CMD="pi"
CONFIG_SRC="$HOME/.pi"
CONFIG_DST="/home/dev/.pi"
# Plugins that store state in $XDG_DATA_HOME (default ~/.local/share) or read
# config from $XDG_CONFIG_HOME (default ~/.config) — both ephemeral here — are
# redirected under the mounted config dir so they persist. Matches the ENV baked
# into the image; set explicitly so it holds even on an older image.
XDG_DATA_DST="$CONFIG_DST/share"
XDG_CONFIG_DST="$CONFIG_DST/config"
WORK_DIR="$PWD"
NAME=""
ISOLATE=0
HOST=0
CONFIG_EXPLICIT=0

# Persistent sccache compile cache, shared with the host. Pin to the host default
# (~/.cache/sccache) unless SCCACHE_DIR is already exported. Created before the
# mount so Docker doesn't materialize a root-owned dir.
SCCACHE_CACHE="${SCCACHE_DIR:-$HOME/.cache/sccache}"
mkdir -p "$SCCACHE_CACHE"

# Cargo registry + git caches, shared with the host so agents inside the container
# can read crate source code (registry/src, git checkouts). Pin to the host default
# (~/.cargo) unless CARGO_HOME is exported. Created before the mount so Docker
# doesn't materialize root-owned dirs.
CARGO_HOST="${CARGO_HOME:-$HOME/.cargo}"
mkdir -p "$CARGO_HOST/git" "$CARGO_HOST/registry"

# Seed the host's global git identity as the container's GLOBAL config, so a repo's
# own user.name/email (in the mounted /work/.git/config) takes precedence and the
# host identity is only the fallback. Regenerated each launch; skipped entirely if
# the host has no global identity (container then behaves as today).
GIT_ID_FILE="$HOME/.docker-agent/gitconfig"
_gn="$(git config --global user.name  2>/dev/null || true)"
_ge="$(git config --global user.email 2>/dev/null || true)"
GIT_ENV=()
if [ -n "$_gn" ] || [ -n "$_ge" ]; then
  mkdir -p "$(dirname "$GIT_ID_FILE")"
  { echo "[user]"
    [ -n "$_gn" ] && printf '\tname = %s\n'  "$_gn"
    [ -n "$_ge" ] && printf '\temail = %s\n' "$_ge"
  } > "$GIT_ID_FILE"
  GIT_ENV=(-v "$GIT_ID_FILE":/home/dev/.gitconfig:ro -e GIT_CONFIG_GLOBAL=/home/dev/.gitconfig)
fi

engine_select run-pi.sh || exit 1
engine_user_flag
engine_run_opts

# Extract the long flags --edit/--del/--reseed/--no-git-init before getopts (which only handles short opts).
# Stop at `--` so agent passthrough args keep their own --edit, if any.
EDIT=0
DEL=0
RESEED=0
NO_GIT_INIT=0
DEL_NAME=""
_args=(); _stop=0; _want_name=0
for _a in "$@"; do
  [ "$_stop" -eq 0 ] && [ "$_a" = "--" ] && _stop=1
  # `--del [STORE]`: a bare word right after --del names the store directly.
  if [ "$_want_name" -eq 1 ]; then
    _want_name=0
    case "$_a" in -*) ;; *) DEL_NAME="$_a"; continue ;; esac
  fi
  if [ "$_stop" -eq 0 ] && [ "$_a" = "--edit" ]; then EDIT=1; continue; fi
  if [ "$_stop" -eq 0 ] && [ "$_a" = "--del" ]; then DEL=1; _want_name=1; continue; fi
  if [ "$_stop" -eq 0 ] && [ "$_a" = "--reseed" ]; then RESEED=1; continue; fi
  if [ "$_stop" -eq 0 ] && [ "$_a" = "--no-git-init" ]; then NO_GIT_INIT=1; continue; fi
  _args+=("$_a")
done
set -- ${_args[@]+"${_args[@]}"}

if [ $((DEL + EDIT + RESEED)) -gt 1 ]; then
  echo "run-pi.sh: choose only one of --del, --edit, --reseed" >&2
  exit 2
fi

while getopts "c:iHw:n:h" opt; do
  case "$opt" in
    c) CONFIG_SRC="$OPTARG"; CONFIG_EXPLICIT=1 ;;
    i) ISOLATE=1 ;;
    H) HOST=1 ;;
    w) WORK_DIR="$OPTARG" ;;
    n) NAME="$OPTARG" ;;
    h) sed -n '2,54p' "$0"; exit 0 ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))

# Isolated config is the default; -H (host) and -c (custom) opt out of it.
if [ $((ISOLATE + HOST + CONFIG_EXPLICIT)) -gt 1 ]; then
  echo "run-pi.sh: choose only one of -i, -H, -c" >&2
  exit 2
fi
if [ "$HOST" -eq 0 ] && [ "$CONFIG_EXPLICIT" -eq 0 ]; then
  ISOLATE=1
fi
if [ "$RESEED" -eq 1 ] && [ "$HOST" -eq 1 ]; then
  echo "run-pi.sh: --reseed would overwrite the host ~/.pi settings; not valid with -H" >&2
  exit 2
fi

# Resolve the work dir up front; -i derives the config dir name from it.
WORK_DIR="$(cd "$WORK_DIR" && pwd)"

# --del: remove this agent's isolated config for the work dir, then exit. Only
# touches the isolated ~/.docker-agent path — never -H host config or -c custom.
if [ "$DEL" -eq 1 ]; then
  if [ "$ISOLATE" -ne 1 ]; then
    echo "run-pi.sh: --del only removes the isolated config; not valid with -H or -c" >&2
    exit 2
  fi
  if [ -n "$DEL_NAME" ]; then
    # Named form: needs no repo, for a checkout that is already gone.
    STORE="$(store_by_name "$DEL_NAME" run-pi.sh)" || exit 1
    PROJ="$DEL_NAME"
  else
    _id="$(store_repo_id "$WORK_DIR" run-pi.sh)" || exit 1
    PROJ="$(store_label "$WORK_DIR")"
    STORE="$(store_dir_for "$_id" "$PROJ")"
  fi
  DEL_DIR="$STORE/pi"
  if [ ! -e "$DEL_DIR" ]; then
    echo "--del: nothing to delete at $DEL_DIR"; exit 0
  fi
  printf 'About to delete %s\nType the project name (%s) to confirm: ' "$DEL_DIR" "$PROJ"
  read -r _ans
  [ "$_ans" = "$PROJ" ] || { echo "aborted"; exit 1; }
  rm -rf "$DEL_DIR"
  [ -e "$DEL_DIR.json" ] && rm -f "$DEL_DIR.json"        # sibling .json (no-op for pi)
  store_prune "$STORE"                                   # prune parent if now empty
  echo "deleted $DEL_DIR"
  exit 0
fi

if [ "$ISOLATE" -eq 1 ]; then
  # Per-project AND per-agent, keyed to the repo's root commit rather than the
  # folder name: ~/.docker-agent/<repo-name>-<root12>/pi
  [ "$NO_GIT_INIT" -eq 1 ] || store_git_init "$WORK_DIR" run-pi.sh || exit 1
  _id="$(store_repo_id "$WORK_DIR" run-pi.sh)" || exit 1
  CONFIG_SRC="$(store_dir_for "$_id" "$(store_label "$WORK_DIR")")/pi"
  # Seed auth so the fresh isolated config is already logged in.
  if [ ! -e "$CONFIG_SRC/agent/auth.json" ] && [ -e "$HOME/.pi/agent/auth.json" ]; then
    mkdir -p "$CONFIG_SRC/agent"
    cp "$HOME/.pi/agent/auth.json" "$CONFIG_SRC/agent/auth.json"
  fi
fi

mkdir -p "$CONFIG_SRC"; CONFIG_SRC="$(cd "$CONFIG_SRC" && pwd)"
# Global skills (`npx skills add -g`) land in ~/.agents/skills, outside the
# mounted ~/.pi. Keep them under the config dir as <config>/agents so they
# persist and stay per-config, like share/ and config/.
mkdir -p "$CONFIG_SRC/agents"

# Seed the bundled default config into a config dir that has none yet
# (no agent/settings.json). cp -rn never clobbers, so an auth.json seeded
# above and any existing config survive. Applies to -i, default ~/.pi, and -c.
DEFAULT_CONFIG="$SCRIPT_DIR/pi-default-config"
if [ ! -e "$CONFIG_SRC/agent/settings.json" ] && [ -d "$DEFAULT_CONFIG/agent" ]; then
  mkdir -p "$CONFIG_SRC/agent"
  cp -rn "$DEFAULT_CONFIG/agent/." "$CONFIG_SRC/agent/" || true
fi

# Magic Context (cortexkit) reads config from $XDG_CONFIG_HOME/cortexkit, which
# the image points at ~/.pi/config. Seed our default magic-context.jsonc there if
# absent. cp -rn never clobbers an existing user config. `|| true`: macOS cp -n
# exits 1 when it skips an existing file, which under set -e silently killed
# every launch after the first.
if [ -d "$DEFAULT_CONFIG/config" ]; then
  mkdir -p "$CONFIG_SRC/config"
  cp -rn "$DEFAULT_CONFIG/config/." "$CONFIG_SRC/config/" || true
fi

# --reseed: overwrite every bundled file with the repo default, then exit. Each
# file about to be replaced is kept as <file>.bak first; anything not in the
# bundle (auth.json, packages, sessions) is left alone. -H is refused above.
if [ "$RESEED" -eq 1 ]; then
  (cd "$DEFAULT_CONFIG" && find agent config -type f) | while IFS= read -r _f; do
    if [ -e "$CONFIG_SRC/$_f" ]; then cp "$CONFIG_SRC/$_f" "$CONFIG_SRC/$_f.bak"; fi
  done
  cp -r "$DEFAULT_CONFIG/agent/." "$CONFIG_SRC/agent/"
  cp -r "$DEFAULT_CONFIG/config/." "$CONFIG_SRC/config/"
  echo "reseeded $CONFIG_SRC from defaults (old files kept as *.bak)"
  exit 0
fi

# --edit: open the resolved (now-seeded) host config dir in an editor, then exit.
if [ "$EDIT" -eq 1 ]; then
  ED="${VISUAL:-${EDITOR:-}}"
  [ -z "$ED" ] && { command -v nvim >/dev/null 2>&1 && ED=nvim || ED=vi; }
  cd "$CONFIG_SRC" && exec $ED .
fi

# Superpowers >=7.0.2 re-injects its bootstrap on every request with
# `timestamp: Date.now()`; magic-context re-tags it each time, so the prompt
# prefix changes and the provider cache misses. Pin the timestamp. Re-applied
# every launch since `pi update` restores the file; a fresh store gets it on
# its second launch (pi installs the package inside the container).
# perl, not sed -i: GNU and BSD sed disagree on -i.
# ponytail: drop once upstream superpowers uses a stable timestamp.
_sp="$CONFIG_SRC/agent/git/github.com/obra/superpowers/.pi/extensions/superpowers.ts"
[ -f "$_sp" ] && perl -pi -e 's/timestamp: Date\.now\(\),/timestamp: 0,/' "$_sp"

hc_bridge_opts

# --- Named container: a persistent sandbox we exec the agent into ---
if [ -n "$NAME" ]; then
  if ctr_exists "$NAME"; then
    ctr_running "$NAME" || "$ENGINE" start "$NAME" >/dev/null
  else
    "$ENGINE" run -d --name "$NAME" $USER_FLAG \
      ${ENGINE_RUN_OPTS[@]+"${ENGINE_RUN_OPTS[@]}"} \
      -e "XDG_DATA_HOME=$XDG_DATA_DST" \
      -e "XDG_CONFIG_HOME=$XDG_CONFIG_DST" \
      -v "$CONFIG_SRC":"$CONFIG_DST" \
      -v "$CONFIG_SRC/agents":/home/dev/.agents \
      -v "$WORK_DIR":/work \
      -v "$SCCACHE_CACHE":/home/dev/.cache/sccache \
      -v "$CARGO_HOST/git":/home/dev/.cargo/git \
      -v "$CARGO_HOST/registry":/home/dev/.cargo/registry \
      ${GIT_ENV[@]+"${GIT_ENV[@]}"} \
      ${HC_MOUNTS[@]+"${HC_MOUNTS[@]}"} \
      -w /work --entrypoint agent-entry \
      "$IMAGE" sleep infinity >/dev/null
  fi
  exec "$ENGINE" exec -it $USER_FLAG ${HC_ENV[@]+"${HC_ENV[@]}"} -e "XDG_DATA_HOME=$XDG_DATA_DST" -e "XDG_CONFIG_HOME=$XDG_CONFIG_DST" -w /work "$NAME" "$AGENT_CMD" "$@"
fi

# --- Unnamed: throwaway container, removed on exit ---
exec "$ENGINE" run --rm -it $USER_FLAG \
  ${ENGINE_RUN_OPTS[@]+"${ENGINE_RUN_OPTS[@]}"} \
  -e "XDG_DATA_HOME=$XDG_DATA_DST" \
  -e "XDG_CONFIG_HOME=$XDG_CONFIG_DST" \
  -v "$CONFIG_SRC":"$CONFIG_DST" \
  -v "$CONFIG_SRC/agents":/home/dev/.agents \
  -v "$WORK_DIR":/work \
  -v "$SCCACHE_CACHE":/home/dev/.cache/sccache \
  -v "$CARGO_HOST/git":/home/dev/.cargo/git \
  -v "$CARGO_HOST/registry":/home/dev/.cargo/registry \
  ${GIT_ENV[@]+"${GIT_ENV[@]}"} \
  ${HC_MOUNTS[@]+"${HC_MOUNTS[@]}"} ${HC_ENV[@]+"${HC_ENV[@]}"} \
  -w /work \
  "$IMAGE" "$@"

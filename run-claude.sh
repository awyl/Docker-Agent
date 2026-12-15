#!/usr/bin/env bash
# Run Claude Code in a container.
#
# Usage:
#   run-claude.sh [-i | -H | -c CONFIG_DIR] [-w WORK_DIR] [-n NAME] [--edit]
#                 [--reseed] [--no-git-init] [--mem-from | --mem-to] [-- <claude args>]
#
#   (default)       Isolated per-project, per-agent config in
#                   ~/.docker-agent/<repo-name>-<root12>/claude, keyed to the repo's
#                   root commit so renaming or moving the checkout still finds it.
#                   A work dir that is not a git repo (or has no commits) gets
#                   `git init` + an empty root commit automatically. Fresh config;
#                   .credentials.json is seeded from ~/.claude so Claude stays
#                   logged in.
#   -i              Force the isolated config (this is the default; explicit form).
#   -H              Use the host config dir (~/.claude) directly.
#   -c CONFIG_DIR   Use a custom config dir.
#                   -i, -H and -c are mutually exclusive.
#   --edit          Open the resolved config dir in $VISUAL/$EDITOR/nvim/vi and exit (no container).
#   --del [STORE]   Delete this agent's isolated config, then exit. Asks you to
#                   type the name back to confirm. Only valid for the isolated
#                   config (not -H/-c). With no STORE the work dir's repo names
#                   the store; pass a STORE directory name (see the list printed
#                   on a miss) to delete one whose checkout is already gone.
#   --reseed        Reset this config's settings to the bundled defaults, then
#                   exit. Overwrites the claude-default-config/claude files
#                   (settings.json, ...) and the default claude.json keys
#                   (mcpServers); credentials, memory, sessions, history and
#                   plugin caches stay. Old files are kept as settings.json.bak
#                   and claude.json.bak in the config dir. Not valid with -H.
#   --mem-from      Copy the work-dir memory FROM host into the config dir, then exit.
#   --mem-to        Copy the work-dir memory TO host from the config dir, then exit.
#                   --mem-from and --mem-to are mutually exclusive. Memory dir only;
#                   point-in-time copy (last writer wins). Honour -i/-H/-c and -w.
#   --no-git-init   Don't auto `git init`/commit the work dir; fail instead.
#   -w WORK_DIR     Codebase dir to mount as /work (default: current dir)
#   -n NAME         Reuse a persistent named container. First call creates it;
#                   later calls with the same NAME re-enter the same container
#                   instead of making a new one. Without -n the container is
#                   throwaway (removed on exit).
#   anything after the options is passed through to `claude`.
#
# Examples:
#   run-claude.sh                                  # isolated config for cwd (default)
#   run-claude.sh -H                               # host ~/.claude config
#   run-claude.sh -w ~/code/myproj                 # isolated config, different repo
#   run-claude.sh -c ~/.claude-sandbox -w /tmp/x   # custom config + repo
#   run-claude.sh -n myproj                        # create/reuse "myproj"
#   run-claude.sh --reseed                         # reset settings to defaults
#   run-claude.sh --mem-from                       # seed container memory from host
#   run-claude.sh --mem-to                         # save container memory back to host
#   run-claude.sh -- --version                     # pass args to claude
#
# Build once (on macOS, `container build` in place of `docker build`):
#   docker build -t agentic-dev-base:latest .
#   docker build -f Dockerfile.claude \
#     --build-arg UID="$(id -u)" --build-arg GID="$(id -g)" \
#     -t agentic-claude:latest .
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

IMAGE="${IMAGE:-agentic-claude:latest}"
# run-yuck.sh reuses this runner with AGENT_CMD=yuck. yuck keeps one agent dir
# (isolated: <store>/yuck) holding claude/ + claude.json for its Claude Code
# subagent (seeded/reseeded exactly like agent-claude's) and home/ for yuck
# itself (sessions, AFT state, yuck.toml from yuck-default-config/).
AGENT_CMD="${AGENT_CMD:-claude}"
SUB=claude; [ "$AGENT_CMD" = yuck ] && SUB=yuck
CONFIG_DIR="$HOME/.claude"
WORK_DIR="$PWD"
NAME=""
ISOLATE=0
HOST=0
CONFIG_EXPLICIT=0
MEM_FROM=0
MEM_TO=0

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

engine_select run-claude.sh || exit 1
engine_user_flag
engine_run_opts

# Extract long flags (--edit, --del, --reseed, --no-git-init, --mem-from, --mem-to) before getopts
# (which only handles short opts). Stop at `--` so agent passthrough args keep their own.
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
  if [ "$_stop" -eq 0 ]; then
    case "$_a" in
      --edit)     EDIT=1; continue ;;
      --del)      DEL=1; _want_name=1; continue ;;
      --reseed)   RESEED=1; continue ;;
      --no-git-init) NO_GIT_INIT=1; continue ;;
      --mem-from) MEM_FROM=1; continue ;;
      --mem-to)   MEM_TO=1; continue ;;
    esac
  fi
  _args+=("$_a")
done
set -- ${_args[@]+"${_args[@]}"}

if [ $((MEM_FROM + MEM_TO)) -gt 1 ]; then
  echo "run-claude.sh: choose only one of --mem-from, --mem-to" >&2
  exit 2
fi
if [ $((DEL + EDIT + RESEED + MEM_FROM + MEM_TO)) -gt 1 ]; then
  echo "run-claude.sh: choose only one of --del, --edit, --reseed, --mem-from, --mem-to" >&2
  exit 2
fi

while getopts "c:iHw:n:h" opt; do
  case "$opt" in
    c) CONFIG_DIR="$OPTARG"; CONFIG_EXPLICIT=1 ;;
    i) ISOLATE=1 ;;
    H) HOST=1 ;;
    w) WORK_DIR="$OPTARG" ;;
    n) NAME="$OPTARG" ;;
    h) sed -n '2,58p' "$0"; exit 0 ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))

# Isolated config is the default; -H (host) and -c (custom) opt out of it.
if [ $((ISOLATE + HOST + CONFIG_EXPLICIT)) -gt 1 ]; then
  echo "run-claude.sh: choose only one of -i, -H, -c" >&2
  exit 2
fi
if [ "$HOST" -eq 0 ] && [ "$CONFIG_EXPLICIT" -eq 0 ]; then
  ISOLATE=1
fi
if [ "$RESEED" -eq 1 ] && [ "$HOST" -eq 1 ]; then
  echo "run-claude.sh: --reseed would overwrite the host ~/.claude settings; not valid with -H" >&2
  exit 2
fi

# Resolve the work dir up front; -i derives the config dir name from it.
WORK_DIR="$(cd "$WORK_DIR" && pwd)"

# --del: remove this agent's isolated config for the work dir, then exit. Only
# touches the isolated ~/.docker-agent path — never -H host config or -c custom.
if [ "$DEL" -eq 1 ]; then
  if [ "$ISOLATE" -ne 1 ]; then
    echo "run-claude.sh: --del only removes the isolated config; not valid with -H or -c" >&2
    exit 2
  fi
  if [ -n "$DEL_NAME" ]; then
    # Named form: needs no repo, for a checkout that is already gone.
    STORE="$(store_by_name "$DEL_NAME" run-claude.sh)" || exit 1
    PROJ="$DEL_NAME"
  else
    _id="$(store_repo_id "$WORK_DIR" run-claude.sh)" || exit 1
    PROJ="$(store_label "$WORK_DIR")"
    STORE="$(store_dir_for "$_id" "$PROJ")"
  fi
  DEL_DIR="$STORE/$SUB"
  if [ ! -e "$DEL_DIR" ]; then
    echo "--del: nothing to delete at $DEL_DIR"; exit 0
  fi
  printf 'About to delete %s\nType the project name (%s) to confirm: ' "$DEL_DIR" "$PROJ"
  read -r _ans
  [ "$_ans" = "$PROJ" ] || { echo "aborted"; exit 1; }
  rm -rf "$DEL_DIR"
  [ -e "$DEL_DIR.json" ] && rm -f "$DEL_DIR.json"        # claude's sibling .json
  store_prune "$STORE"                                   # prune parent if now empty
  echo "deleted $DEL_DIR"
  exit 0
fi

# AGENT_DIR: what --edit opens. For claude it is the config dir itself; yuck
# nests its claude config in it, except -H, which uses the host ~/.claude.
if [ "$ISOLATE" -eq 1 ]; then
  # Per-project AND per-agent, keyed to the repo's root commit rather than the
  # folder name: ~/.docker-agent/<repo-name>-<root12>/<claude|yuck>
  [ "$NO_GIT_INIT" -eq 1 ] || store_git_init "$WORK_DIR" run-claude.sh || exit 1
  _id="$(store_repo_id "$WORK_DIR" run-claude.sh)" || exit 1
  AGENT_DIR="$(store_dir_for "$_id" "$(store_label "$WORK_DIR")")/$SUB"
elif [ "$HOST" -eq 1 ] && [ "$SUB" = yuck ]; then
  AGENT_DIR="$HOME/.yuck-home"
else
  AGENT_DIR="$CONFIG_DIR"
fi
mkdir -p "$AGENT_DIR"; AGENT_DIR="$(cd "$AGENT_DIR" && pwd)"
CONFIG_DIR="$AGENT_DIR"
if [ "$SUB" = yuck ]; then
  if [ "$HOST" -eq 1 ]; then CONFIG_DIR="$HOME/.claude"; else CONFIG_DIR="$AGENT_DIR/claude"; fi
fi
if [ "$ISOLATE" -eq 1 ]; then
  # Seed credentials so the fresh isolated config is already logged in.
  if [ ! -e "$CONFIG_DIR/.credentials.json" ] && [ -e "$HOME/.claude/.credentials.json" ]; then
    mkdir -p "$CONFIG_DIR"
    cp "$HOME/.claude/.credentials.json" "$CONFIG_DIR/.credentials.json"
  fi
fi

mkdir -p "$CONFIG_DIR"; CONFIG_DIR="$(cd "$CONFIG_DIR" && pwd)"
# Global skills (`npx skills add -g`) keep their canonical copy in
# ~/.agents/skills, outside the mounted ~/.claude. Keep it under the config dir
# so it persists, as .agents/ since agents/ is Claude's subagent dir.
mkdir -p "$CONFIG_DIR/.agents"
# Claude keeps a sibling ~/.claude.json file alongside the config dir. It must
# exist as a file before the bind mount, or Docker creates a *directory* there.
# Claude parses it as JSON, so an empty file (plain `touch`) trips a startup
# "JSON Parse error: Unexpected EOF" — seed it with {} when missing or empty.
CONFIG_JSON="${CONFIG_DIR}.json"
# Claude stores login (oauthAccount/userID) and onboarding state in this sibling
# file, not in the config dir. A fresh isolated config with an empty {} here
# would re-prompt for login + theme on every new project, so seed just those
# keys from the host ~/.claude.json. No project history or caches are carried
# over from the host, keeping the per-project config isolated. The bundled
# default MCP servers (claude-default-config/claude.json) ARE merged in so every
# new config gets them. Falls back to {} if the file already has content, isn't
# isolated, or python3/host config is absent (an empty file would trip
# "JSON Parse error: Unexpected EOF" on startup).
HOST_JSON="$HOME/.claude.json"
DEFAULT_JSON="$SCRIPT_DIR/claude-default-config/claude.json"
if [ ! -s "$CONFIG_JSON" ]; then
  if [ "$ISOLATE" -eq 1 ] && [ -s "$HOST_JSON" ] && command -v python3 >/dev/null 2>&1; then
    HOST_JSON="$HOST_JSON" CONFIG_JSON="$CONFIG_JSON" DEFAULT_JSON="$DEFAULT_JSON" \
    SEED_KEYS="oauthAccount userID hasCompletedOnboarding lastOnboardingVersion firstStartTime" \
    python3 -c 'import json, os
src = json.load(open(os.environ["HOST_JSON"]))
keys = os.environ["SEED_KEYS"].split()
out = {k: src[k] for k in keys if k in src}
dj = os.environ.get("DEFAULT_JSON")
if dj and os.path.exists(dj):
    out.update(json.load(open(dj)))
json.dump(out, open(os.environ["CONFIG_JSON"], "w"))' \
      || printf '{}\n' > "$CONFIG_JSON"
  elif [ -s "$DEFAULT_JSON" ]; then
    cp "$DEFAULT_JSON" "$CONFIG_JSON"
  else
    printf '{}\n' > "$CONFIG_JSON"
  fi
fi

# Seed the bundled default config into a Claude config dir that has none yet
# (no settings.json). cp -rn never clobbers, so a seeded .credentials.json and
# any existing config survive. Applies to -i, default, and -c; -H's ~/.claude
# already has a settings.json so it's left untouched.
DEFAULT_CONFIG="$SCRIPT_DIR/claude-default-config"
if [ ! -e "$CONFIG_DIR/settings.json" ] && [ -d "$DEFAULT_CONFIG/claude" ]; then
  cp -rn "$DEFAULT_CONFIG/claude/." "$CONFIG_DIR/" || true
fi
# yuck's own files: seed yuck-default-config/ (yuck.toml) into its home, no-clobber.
YUCK_DEFAULT="$SCRIPT_DIR/yuck-default-config"
if [ "$SUB" = yuck ]; then
  YUCK_HOME="$AGENT_DIR/home"
  mkdir -p "$YUCK_HOME"
  cp -rn "$YUCK_DEFAULT/." "$YUCK_HOME/" || true
fi

# --reseed: overwrite the bundled files and the default claude.json keys with the
# repo defaults, then exit. Everything else in the config dir (credentials,
# memory, sessions, history, plugin caches) and claude.json (login, per-project
# state) is left alone. -H is refused above so the host ~/.claude is never reset.
if [ "$RESEED" -eq 1 ]; then
  command -v python3 >/dev/null 2>&1 || { echo "run-claude.sh: --reseed needs python3" >&2; exit 1; }
  cp "$CONFIG_DIR/settings.json" "$CONFIG_DIR/settings.json.bak"
  cp "$CONFIG_JSON" "$CONFIG_DIR/claude.json.bak"
  cp -r "$DEFAULT_CONFIG/claude/." "$CONFIG_DIR/"
  CONFIG_DIR="$CONFIG_DIR" CONFIG_JSON="$CONFIG_JSON" DEFAULT_JSON="$DEFAULT_JSON" \
  python3 -c 'import json, os
d = os.environ["CONFIG_DIR"]
# An installed plugin missing from enabledPlugins can fall back to enabled
# (its defaultEnabled), so pin every installed plugin the defaults skip to false.
s = json.load(open(d + "/settings.json"))
ip = d + "/plugins/installed_plugins.json"
if os.path.exists(ip):
    for p in json.load(open(ip)).get("plugins", {}):
        s.setdefault("enabledPlugins", {}).setdefault(p, False)
json.dump(s, open(d + "/settings.json", "w"), indent=2)
cj = json.load(open(os.environ["CONFIG_JSON"]))
if os.path.exists(os.environ["DEFAULT_JSON"]):
    cj.update(json.load(open(os.environ["DEFAULT_JSON"])))
json.dump(cj, open(os.environ["CONFIG_JSON"], "w"), indent=2)'
  echo "reseeded $CONFIG_DIR from defaults (old: settings.json.bak, claude.json.bak)"
  if [ "$SUB" = yuck ]; then
    (cd "$YUCK_DEFAULT" && find . -type f) | while read -r f; do
      [ -e "$YUCK_HOME/$f" ] && cp "$YUCK_HOME/$f" "$YUCK_HOME/$f.bak"
      mkdir -p "$(dirname "$YUCK_HOME/$f")"
      cp "$YUCK_DEFAULT/$f" "$YUCK_HOME/$f"
      echo "reseeded $YUCK_HOME/${f#./} (old: .bak)"
    done
  fi
  exit 0
fi

# --edit: open the resolved (now-seeded) host config dir in an editor, then exit.
if [ "$EDIT" -eq 1 ]; then
  ED="${VISUAL:-${EDITOR:-}}"
  [ -z "$ED" ] && { command -v nvim >/dev/null 2>&1 && ED=nvim || ED=vi; }
  cd "$AGENT_DIR" && exec $ED .
fi

# --mem-from / --mem-to: one-shot copy of the work-dir memory dir between the host
# Claude config and the resolved config dir, then exit (no container). Claude keys
# memory by cwd: the host slug is WORK_DIR with '/' and '.' collapsed to '-', and
# inside the container cwd is always /work -> slug '-work'. Memory dir only.
if [ "$MEM_FROM" -eq 1 ] || [ "$MEM_TO" -eq 1 ]; then
  HOST_SLUG="$(printf '%s' "$WORK_DIR" | sed 's/[/.]/-/g')"
  HOST_MEM="$HOME/.claude/projects/$HOST_SLUG/memory"
  CONF_MEM="$CONFIG_DIR/projects/-work/memory"
  if [ "$MEM_FROM" -eq 1 ]; then
    if [ -d "$HOST_MEM" ]; then
      mkdir -p "$CONF_MEM"
      cp -a "$HOST_MEM/." "$CONF_MEM/"
      echo "memory: copied host -> $CONF_MEM"
    else
      echo "memory: no host memory at $HOST_MEM (nothing to copy)"
    fi
  else
    if [ -d "$CONF_MEM" ]; then
      mkdir -p "$HOST_MEM"
      cp -a "$CONF_MEM/." "$HOST_MEM/"
      echo "memory: copied $CONF_MEM -> host ($HOST_MEM)"
    else
      echo "memory: no config memory at $CONF_MEM (nothing to copy)"
    fi
  fi
  exit 0
fi

AGENT_MOUNTS=()
[ "$SUB" = yuck ] && AGENT_MOUNTS=(-v "$YUCK_HOME":/home/dev/.yuck-home)
hc_bridge_opts
AGENT_MOUNTS+=(${HC_MOUNTS[@]+"${HC_MOUNTS[@]}"})

# --- Named container: a persistent sandbox we exec claude into ---
# The container itself idles (sleep infinity); each invocation runs claude via
# `exec`, so the container survives claude exiting. Mounts are fixed when
# the container is first created -> -c/-i/-w only matter on that first call.
if [ -n "$NAME" ]; then
  if ctr_exists "$NAME"; then
    # Exists already: just make sure it is running, then re-enter it.
    ctr_running "$NAME" || "$ENGINE" start "$NAME" >/dev/null
  else
    # First time: create the idle container with the resolved mounts.
    "$ENGINE" run -d --name "$NAME" $USER_FLAG \
      ${ENGINE_RUN_OPTS[@]+"${ENGINE_RUN_OPTS[@]}"} \
      -v "$CONFIG_DIR":/home/dev/.claude \
      -v "$CONFIG_DIR/.agents":/home/dev/.agents \
      -v "$CONFIG_JSON":/home/dev/.claude.json \
      -v "$WORK_DIR":/work \
      -v "$SCCACHE_CACHE":/home/dev/.cache/sccache \
      -v "$CARGO_HOST/git":/home/dev/.cargo/git \
      -v "$CARGO_HOST/registry":/home/dev/.cargo/registry \
      ${AGENT_MOUNTS[@]+"${AGENT_MOUNTS[@]}"} \
      ${GIT_ENV[@]+"${GIT_ENV[@]}"} \
      -w /work \
      --entrypoint agent-entry \
      "$IMAGE" sleep infinity >/dev/null
  fi
  exec "$ENGINE" exec -it $USER_FLAG ${HC_ENV[@]+"${HC_ENV[@]}"} -w /work "$NAME" "$AGENT_CMD" "$@"
fi

# --- Unnamed: throwaway container, removed on exit ---
exec "$ENGINE" run --rm -it $USER_FLAG \
  ${ENGINE_RUN_OPTS[@]+"${ENGINE_RUN_OPTS[@]}"} \
  -v "$CONFIG_DIR":/home/dev/.claude \
  -v "$CONFIG_DIR/.agents":/home/dev/.agents \
  -v "$CONFIG_JSON":/home/dev/.claude.json \
  -v "$WORK_DIR":/work \
  -v "$SCCACHE_CACHE":/home/dev/.cache/sccache \
  -v "$CARGO_HOST/git":/home/dev/.cargo/git \
  -v "$CARGO_HOST/registry":/home/dev/.cargo/registry \
  ${AGENT_MOUNTS[@]+"${AGENT_MOUNTS[@]}"} \
  ${GIT_ENV[@]+"${GIT_ENV[@]}"} \
  ${HC_ENV[@]+"${HC_ENV[@]}"} \
  -w /work \
  "$IMAGE" "$@"

# Docker-Agent

Docker images for agentic development:

1. **`agentic-dev-base`** — a language/tooling base image (Rust, Node.js, Bun, Python3, plus the common Unix toolkit).
2. **`agentic-claude`** — base + the Claude Code CLI as entrypoint.
3. **`agentic-pi`** — base + the [Pi coding agent](https://pi.dev) as entrypoint.
4. **`agentic-goose`** — base + the [goose](https://github.com/aaif-goose/goose) agent as entrypoint.

Each agent image runs against a bind-mounted codebase and a bind-mounted config
dir, as a non-root `dev` user whose UID/GID match the host owner of mounted files.

## Contents

### `agentic-dev-base` (Debian 13 "trixie" slim)

| Tool | Version (at build time) |
|------|-------------------------|
| Rust | latest stable + `clippy`, `rustfmt`, `rust-analyzer`, `wasm32-unknown-unknown` target |
| Node.js | 22.x LTS (NodeSource) |
| Bun | latest |
| Python | 3.13 (distro) |
| uv | latest (from `ghcr.io/astral-sh/uv`) |
| Tooling | `git`, `ripgrep`, `fd`, `jq`, `fzf`, `bat`, `neovim`, `curl`, `wget`, `unzip`, build-essential |
| `rtk` | token-compressing proxy (prebuilt release binary, pinned via `RTK_TAG`) — shared by every agent |
| `sccache` | Rust compiler cache (via `cargo binstall`, pinned via `SCCACHE_VERSION`); wired as `RUSTC_WRAPPER`, cache shared across agents |

Image size: ~1.7 GB. Caches, docs, and man pages are stripped to keep it lean.

**Rust compiler cache (sccache).** The base image bundles
[sccache](https://github.com/mozilla/sccache) and sets `RUSTC_WRAPPER=sccache`, so
every cargo build in any agent container is cached. The cache persists on the host
at `~/.cache/sccache` (override with `SCCACHE_DIR`) and is bind-mounted into each
container, so it is shared across all agents and with host builds. Check hit rates
inside a container with `sccache --show-stats`.

**Cargo source caches.** The host's `~/.cargo/git` and `~/.cargo/registry` (override
the cargo home via `CARGO_HOME`) are bind-mounted at `/home/dev/.cargo/git` and
`/home/dev/.cargo/registry`, read-write. Agents inside the container can read the
source code of crates (extracted under `registry/src`, git checkouts under
`git/checkouts`) and the caches stay shared with host builds.

### `agentic-claude`

Adds, on top of the base:

- `@anthropic-ai/claude-code` — the CLI (entrypoint).

`rtk` (the token-compressing proxy the host `PreToolUse(Bash)` hook calls via
`rtk hook claude`) lives in `agentic-dev-base`, so this and every other agent
image inherit it.

The repo ships a default Claude config in `claude-default-config/` (model,
security deny rules, auto-mode reads outside `/work` left unblocked via
`blockReadsOutsideWorkingDirectories: false`, statusline, the `rtk` Bash hook,
plugin set + marketplaces, and an `aiproxy` MCP server in `claude.json` that
reaches the host's aiproxy `/mcp` multiplexer on `:9999` via
`host.docker.internal`, selecting `searxng,ctx7,brain` like pi's `aiproxy.json`).
`run-claude.sh` seeds it into any config dir that has no config yet — i.e. lacks
`settings.json` — covering `-i` isolated, the default, and custom `-c` dirs.
Existing config is never overwritten (it copies no-clobber, so a seeded
`.credentials.json` survives). Credentials, the context7 MCP server (API key),
and runtime state are intentionally excluded from the bundle. To push updated
defaults into a config that already exists, run `run-claude.sh --reseed`.

### `agentic-yuck`

Our Rust harness, built `FROM agentic-claude` so yuck's Claude Code subagent
kind finds `claude`. yuck has no remote: `build.sh` passes the checkout at
`$YUCK_SRC` (default `../yuck`) as the `yuck` build context and skips the image
when it's missing. Cargo registry + target are BuildKit cache mounts, so
rebuilds are incremental.

`run-yuck.sh` is a thin wrapper over `run-claude.sh` (same flags). yuck keeps
one agent dir: `<store>/yuck` (isolated), the `-c` dir, or `~/.yuck-home` (`-H`):

- `claude/` + `claude.json` — its own Claude config for the Claude Code
  subagent, seeded from `claude-default-config/` and the host login exactly like
  agent-claude (`-H` uses the host `~/.claude` instead).
- `home/` → `/home/dev/.yuck-home`; `XDG_CONFIG_HOME`/`XDG_DATA_HOME` point under
  it, so sessions (`--resume`/`--continue`) and AFT state persist. Its
  `config/yuck/yuck.toml` is seeded from `yuck-default-config/` (aiproxy on the
  host, placeholder key like pi's `aiproxy.json`).

`--edit` opens the agent dir, `--reseed` resets both the Claude defaults and the
`yuck-default-config/` files (old ones kept as `.bak`), `--del` removes the whole
yuck agent dir and leaves agent-claude's store alone.

The bash sandbox (user + mount namespaces) works under rootless Podman. Docker
Engine's default seccomp blocks it; yuck then falls back to command checks.

### `agentic-pi`

Adds `@earendil-works/pi-coding-agent` (binary `pi`) on top of the base.

The repo ships a default Pi config in `pi-default-config/` (plugin list,
keybindings, caveman + magic-context settings, the `rtk` and static-working-indicator extensions). `run-pi.sh`
seeds it into any config dir that has no config yet — i.e. lacks
`agent/settings.json` — covering `-i` isolated, the default `~/.pi`, and custom
`-c` dirs. Existing config is never overwritten (it copies no-clobber, so a
seeded `auth.json` survives). Auth, installed npm packages, cloned plugin git
repos, sessions, and runtime DBs are intentionally excluded from the bundle. To
push updated defaults into a config that already exists, run `run-pi.sh --reseed`.

### `agentic-goose`

Adds the `goose` CLI on top of the base. Built with `GOOSE_DISABLE_KEYRING=1`
so it uses file-based secrets (`~/.config/goose/secrets.yaml`) instead of a
system keyring, which doesn't exist in a container.
Sessions (`sessions.db`, for `goose session -r` and chat recall) persist in
`<config>/share`, mounted at `~/.local/share/goose`.

The repo ships a default goose config in `goose-default-config/`: the host
aiproxy as a custom provider (`custom_providers/aiproxy.json`, default model
`opencode-go/deepseek-v4.1-flash` like pi, with its pi.dev catalog limits: 1M
context, 384k output, thinking `high`; goose's session id is sent as
`x-opencode-session`; `openai-codex/gpt-6.1-terra` is listed too, 500k context,
thinking `high`) and as an MCP server, nothing else. Switch model mid-session
with `/model <aiproxy model id>`; models not listed in `aiproxy.json` get goose's
128k default context. goose fills in its own built-in
extensions (developer, analyze, todo, skills, …) with upstream defaults on load.
`run-goose.sh` seeds it into any config dir with no `config.yaml` yet. To push
updated defaults into a config that already exists, run `run-goose.sh --reseed`.

## Build

The easiest path is `./build.sh`, which builds the base image first, then each
agent image with `UID`/`GID` matching your host user:

```bash
./build.sh              # base + all agents
./build.sh claude pi    # base + only the named agents
./build.sh --base-only  # just the base image
./build.sh --no-cache   # extra flags are forwarded to docker build
```

Or build by hand:

```bash
# 1. Base image
docker build -t agentic-dev-base:latest .

# 2. Agent images (UID/GID match your host user)
docker build -f Dockerfile.claude \
  --build-arg UID="$(id -u)" --build-arg GID="$(id -g)" -t agentic-claude:latest .
docker build -f Dockerfile.pi \
  --build-arg UID="$(id -u)" --build-arg GID="$(id -g)" -t agentic-pi:latest .
docker build -f Dockerfile.goose \
  --build-arg UID="$(id -u)" --build-arg GID="$(id -g)" -t agentic-goose:latest .
```

Build args:

- `UID` / `GID` — owner of mounted files (default `1000`), all agent images.
- `RTK_TAG` — rtk release tag to download as a prebuilt binary (default `v1.2.0`), base image.
- `MOLD_VERSION` — mold linker release to download as a prebuilt binary (default `3.0.0`), base image. Cargo links native targets with it.
- `SCCACHE_VERSION` — sccache version for `cargo binstall`, bare semver (default `0.17.0`), base image.

## Install (optional)

To run the helper scripts from any directory, symlink them onto your `PATH`:

```bash
./install.sh        # symlinks into ~/.local/bin (override with BIN=...)
```

This creates:

| Command | Script |
|---------|--------|
| `agent-claude` | `run-claude.sh` |
| `agent-pi` | `run-pi.sh` |
| `agent-goose` | `run-goose.sh` |
| `agent-yuck` | `run-yuck.sh` |
| `agent-build` | `build.sh` |

Then, from anywhere:

```bash
cd ~/code/myproj && agent-claude
```

The commands are **symlinks**, so editing a `run-*.sh` in the repo updates the
installed command immediately; moving or deleting the repo breaks the links.
`./install.sh` only puts the scripts on `PATH` — the images must already be
built (see **Build**). Remove the links with `./uninstall.sh`.

If `~/.local/bin` isn't on your `PATH`, `install.sh` prints how to add it
(`fish_add_path ~/.local/bin` for fish).

## Run

One helper script per agent — same flags, different defaults. Run them in place
with `./run-<agent>.sh`, or as `agent-<agent>` after `./install.sh`:

By default each script uses an **isolated** per-project config dir; the host
config dir below is used only with `-H`:

| Script | Agent | Host config dir (`-H`) |
|--------|-------|------------------------|
| `./run-claude.sh` | Claude Code | `~/.claude` (+ `~/.claude.json`) |
| `./run-pi.sh` | Pi | `~/.pi` |
| `./run-goose.sh` | goose | `~/.config/goose` |
| `./run-yuck.sh` | yuck | `~/.claude` for its Claude subagent; yuck home `~/.yuck-home` |

```bash
./run-claude.sh [-i | -H | -c CONFIG_DIR] [-w WORK_DIR] [-n NAME] [--edit] [--del] \
                [--reseed] [--no-git-init] [--mem-from | --mem-to] [-- <agent args>]
```

| Flag | Meaning | Default |
|------|---------|---------|
| _(none)_ | Isolated per-project config in `~/.docker-agent/<repo-name>-<root12>/<agent>`, seeded from the host so it stays logged in. Keyed to the repo's root commit, so renaming or moving the checkout still finds it — the work dir must be a git repo with at least one commit. Every runner creates one for you (`git init` + empty root commit; refuses `$HOME`) unless `--no-git-init` | **the default** |
| `-i` | Force the isolated config (explicit form of the default) | — |
| `-H` | Use the host config dir directly (the agent default in the table above) | — |
| `-c CONFIG_DIR` | Use a custom config dir | — |
| `--edit` | Open the resolved config dir in your editor (`$VISUAL`/`$EDITOR`/`nvim`/`vi`) and exit — no container | — |
| `--del [STORE]` | Delete this agent's isolated config, then exit — no container. Prompts you to type the name back to confirm. Isolated config only (refuses `-H`/`-c`); prunes the store dir once empty; never touches `~/.docker-agent/gitconfig`. With no `STORE` the work dir's repo names the store; pass a store directory name to delete one whose checkout is already gone (a miss prints the list) | — |
| `--reseed` | Reset the config's settings to the bundled defaults, then exit — no container. Claude: resets from `claude-default-config/`. Overwrites the bundled files (`settings.json`, …) and the default `claude.json` keys (`mcpServers`), and pins plugins the defaults no longer enable to off. Credentials, memory, sessions, history and plugin caches stay; the old files are kept as `settings.json.bak` / `claude.json.bak` in the config dir. Pi: overwrites every file in `pi-default-config/`, keeping each replaced one as `<file>.bak`; auth, packages and sessions stay. Goose: overwrites every file in `goose-default-config/`, keeping each replaced one as `<file>.bak` (including `secrets.yaml`); sessions stay. Refuses `-H` | — |
| `--no-git-init` | Don't auto `git init` / root-commit a work dir that lacks one; fail with instructions instead | — |
| `--mem-from` | Copy the work-dir memory **from** host into the config dir, then exit — no container (Claude only) | — |
| `--mem-to` | Copy the work-dir memory **to** host from the config dir, then exit — no container (Claude only) | — |
| `-w WORK_DIR` | Codebase mounted to `/work` | current directory |
| `-n NAME` | Reuse a persistent named container instead of a throwaway one | — |
| `-- …` | Everything after `--` is passed to the agent | — |

`-i`, `-H` and `-c` are mutually exclusive. Each invocation defaults to an
isolated, per-project config dir; pass `-H` to use your live host config instead.

`--edit` resolves and seeds the config dir the script would mount (respecting
`-i`/`-H`/`-c`), opens it in your editor, and exits without launching a
container.

`--mem-from` / `--mem-to` (Claude only) copy the working dir's memory between the
host Claude config and the resolved config dir, then exit. Claude keys memory by
cwd, and the container's cwd is always `/work` (slug `-work`), so its memory lives
under `<config-dir>/projects/-work/memory` while the host's lives under
`~/.claude/projects/<host-slug>/memory`. `--mem-from` seeds the container from the
host; `--mem-to` writes the container's memory back. Memory dir only (no session
logs); point-in-time copy, last writer wins. The two are mutually exclusive and
respect `-i`/`-H`/`-c` and `-w`.

`run-pi.sh` and `run-goose.sh` take the same flags (except the Claude-only
`--mem-from`/`--mem-to`). `run-goose.sh` with no extra args starts an
interactive `goose session`.

Examples:

```bash
./run-claude.sh                                   # isolated config + current dir (default)
./run-claude.sh -H                                # host ~/.claude config
./run-claude.sh -w ~/code/myproj                  # isolated config, a different repo
./run-claude.sh -c ~/.claude-sandbox -w /tmp/x    # custom config + repo
./run-claude.sh -n myproj                         # create/reuse "myproj"
./run-claude.sh --mem-from                        # seed container memory from host
./run-claude.sh --mem-to                          # save container memory back to host
./run-claude.sh -- --version                      # pass args through to claude
```

### Named (persistent) containers

By default each run uses a throwaway container (`--rm`, gone on exit). With
`-n NAME` the container persists and is reused:

- **First call** with a name creates an idle container (it runs `sleep
  infinity` in the background) with the mounts from `-c`/`-w`, then execs
  `claude` into it. It runs with `--init`, so processes each session leaves
  behind are reaped instead of piling up as zombies.
- **Later calls** with the same name re-enter that same container — no second
  container is created.
- Because mounts are fixed when the container is created, `-c`/`-w` only take
  effect on the first call. Remove it with `docker rm -f NAME` to recreate with
  new mounts.

### What gets mounted

| Host | Container | Notes |
|------|-----------|-------|
| `CONFIG_DIR` (`~/.claude`) | `/home/dev/.claude` | plugins, skills, hooks, history, **credentials** |
| `<CONFIG_DIR>.json` (`~/.claude.json`) | `/home/dev/.claude.json` | project/trust state, MCP servers, enabled plugins |
| `WORK_DIR` (`$PWD`) | `/work` | your codebase, read-write |
| `~/.docker-agent/gitconfig` (generated) | `/home/dev/.gitconfig` (`GIT_CONFIG_GLOBAL`) | host global git identity, fallback only — read-only |
| `SCCACHE_CACHE` (`~/.cache/sccache`) | `/home/dev/.cache/sccache` | shared Rust compiler cache, read-write |
| `CARGO_HOST/git` (`~/.cargo/git`) | `/home/dev/.cargo/git` | shared cargo git source cache, read-write |
| `CARGO_HOST/registry` (`~/.cargo/registry`) | `/home/dev/.cargo/registry` | shared cargo registry/crate source cache, read-write |

The trust/config JSON convention is `<config-dir>.json` — so `~/.claude` pairs
with `~/.claude.json`, and `~/.claude-sandbox` pairs with `~/.claude-sandbox.json`
(auto-created on first run). A custom config dir is created if it doesn't exist.

## herdr-core (hc) bridge

Agents in [herdr-core](https://herdr.dev/core/) terminals can talk to each other
with `hc send/read/wait/run`, but a mounted hc socket would give a container a
shell as you on the host (hc has no per-client permissions). So every agent
image ships `bin/hc-shim` as `hc`, and the host runs `agent-hc-broker`
(`bin/hc-broker`), which allows only `ls`, `get`, `read`, `wait`, `send` (no
`--force`) and `run`, and only against terminals labeled `sandbox=1`.
`run [--agent claude|pi|goose|yuck] [--name n] ["task"]` starts that
`agent-*` runner (default claude), labeled `sandbox=1`, in the calling
terminal's folder; yuck has no interactive task argument, so `hc wait` it and
`hc send` the task.

```bash
agent-hc claude              # or pi / goose / yuck; -n NAME, -d to not attach
agent-hc pi -- --continue    # runner args as usual; agent args after --
```

`agent-hc` starts the broker if needed, runs the agent in hc as `<repo>-<agent>`
labeled `sandbox=1`, and attaches (or reattaches if it is already live). The
broker exits by itself a minute after the last `sandbox=1` terminal is gone
(`HC_BROKER_IDLE_MS`); its log is `$XDG_RUNTIME_DIR/hc-broker/log`.

Every runner mounts `$XDG_RUNTIME_DIR/hc-broker` (only that dir) and passes
`HC_TERMINAL_ID` when they exist; for a named container (`-n`) the broker dir
must exist when the container is first created. Sandboxed agents can still type
into each other, so keep host agents out of `sandbox=1`. Linux only (it relies on
a bind-mounted Unix socket).

## Plugins

The Claude image bakes in **no** plugins. They load at runtime from the mounted
config dir, so the container sees exactly the plugins your host has enabled. A
fresh isolated config is seeded from `claude-default-config/` (see above), which
enables (in `settings.json`):

- **superpowers** — skills + SessionStart hook.
- **caveman** — output-compression mode hooks.
- **code-simplifier** — code cleanup skill.
- **i-have-adhd** — ADHD-shaped output; always-on via the seeded
  `.i-have-adhd-always` flag (delete it from the config dir to opt out).
- **ponytail** — minimal-code mode hooks.
- **idle-compact** — local mod in `mods/idle-compact/`, loaded via
  `env.CLAUDE_CODE_PLUGIN_DIRS`: compacts after 55 idle minutes, before the 1h
  prompt cache expires (edit `IDLE_MS` in `hooks/register.ts` for API-key 5m caches).
- **statusline** — `statusline.mjs` (Node stdlib + git, no npm dep), wired as
  `statusLine`: model, context tokens/%, git branch and +/- lines on one line;
  5h/7d rate-limit % and reset countdown on the next. Replaces `ccstatusline`.

`caveman`, `i-have-adhd` and `ponytail` come from GitHub marketplaces declared
in the seeded `settings.json`; the rest come from the built-in
`claude-plugins-official` marketplace.

Hooks that call host binaries are satisfied in the image: `rtk` (Bash hook).

## Running on macOS

Every runner and `build.sh` work with [Apple `container`](https://github.com/apple/container)
as well as docker. The engine is picked from `$ENGINE`, falling back to docker
when it is on PATH and to `container` otherwise:

```bash
container system start                 # once per boot
ENGINE=container ./build.sh pi
cd ~/code/myproj && ENGINE=container /path/to/run-pi.sh
```

Set `ENGINE` in your shell (`set -Ux ENGINE container` in fish) to stop typing it.

Three things differ under `container`, all handled in `lib/engine.sh`:

- **Containers run as root.** Host directories are shared over virtiofs, which
  exposes every bind mount as `root:root` regardless of the host owner, so the
  UID-matched `dev` user could not write `/work`. Root maps back to your host
  user on write. This is the same path rootless Docker already took.
- **Each container is its own VM.** The stock cpu/memory allocation sits below
  what a Rust build wants, so runs get `-c 4 -m 8g` — override with
  `AGENT_CPUS` / `AGENT_MEMORY`.
- **`container list` has no `--filter`**, so named containers are looked up by
  grepping its id list.

Two macOS notes: use **macOS 26** (on 15, vmnet isolates containers from each
other and `--network` errors out), and install **bash 5** (`brew install bash`)
— the stock 3.2 is from 2007 and these scripts are only guarded against its
empty-array behaviour, not tested on it.

## Tests

Cover the store resolver in `lib/store.sh` — repo identity, rename/move
survival, legacy migration, the git-repo gate, and `--del`. Each runs against a
sandboxed `HOME` in a temp dir and never starts a container, so they are safe to
run anywhere and never touch your real `~/.docker-agent`.

```bash
./test/store.sh          # resolver behaviour, in depth, via run-pi.sh
./test/store-agents.sh   # all four runners resolve identically
./test/engine.sh         # every runner builds the same command for both engines
./test/hc-broker.sh      # hc-broker allowlist (fake hc) and shim round trip
```

`test/engine.sh` stubs both engines with a script that echoes its argv, so it
never builds or runs anything either.

## Notes & caveats

- **How a project's store is found.** The isolated store lives at
  `~/.docker-agent/<repo-name>-<root12>/<agent>`, where `<root12>` is the first 12
  characters of the repository's root commit. Lookup globs on the `-<root12>`
  suffix alone and never reads the `<repo-name>` prefix, so renaming or moving a
  checkout keeps resolving to the same store — the prefix just goes stale, which
  is cosmetic. A store created under the old folder-name scheme is migrated to the
  new name the first time it is seen. Three things break the link:
  - **Shallow clones.** A `--depth` clone has no reachable root commit; the walk
    returns the graft boundary instead. That is stable for that clone but differs
    from a full clone of the same repo, so the two get separate stores.
  - **Rewritten history.** `git filter-repo`, `rebase --root`, squashing all
    history, or a fresh `git init` all mint a new root commit. The lookup then
    misses and you get a new, empty store; the old one is still on disk under the
    old suffix. Recover it with `mv ~/.docker-agent/<old> ~/.docker-agent/<new>`.
  - **Repos that share a root commit.** Two repos whose first commits are
    byte-identical — same author, message, tree, and timestamp, which is easy to
    hit with scripted `git commit --allow-empty -m init` — have the same identity
    and therefore one store. The runners print a `note: reusing store ...` line
    when a store is reached under a different label than it was created with, so
    this shows up rather than silently merging two projects' config.

- **Git identity.** The runners seed your host's *global* `user.name` / `user.email`
  into the container as its global git config (a generated, read-only
  `~/.docker-agent/gitconfig` mounted at `/home/dev/.gitconfig`). A repo's own
  identity in `/work/.git/config` always wins (git precedence: local > global); the
  host identity is only the fallback. If the host has no global identity, nothing is
  injected.
- **Credentials exposure.** The default isolated config is *seeded* with a copy
  of your host credentials (e.g. `~/.claude/.credentials.json`) so the agent
  stays logged in — that copy lives in `~/.docker-agent/<repo-name>-<root12>/<agent>` and any
  code the agent runs can read it. The default Claude settings deny `Read`/`Edit`
  on `~/.claude/.credentials.json` and any Bash command that names
  `.credentials.json`. The Bash rule is what catches `cat`: the `rtk` hook
  rewrites `cat FILE` to `rtk read FILE`, which the `Read` rule alone no longer
  recognises. Neither stops code that reaches the file without naming it (a
  glob, a script file). `-H` exposes the live host credentials
  directly. Use an API key if you want no credential material in the container.
- **Trust prompt.** The repo mounts at `/work`, which differs from its host
  path. Claude trusts directories by absolute path, so the first run shows a
  trust prompt. Accept once — it persists into the mounted config JSON.
- **Default config is isolated, not shared.** By default each project gets its
  own config dir, so edits the agent makes (history, sessions, trust) stay
  per-project. Use `-H` to share — and write back to — your live host config.

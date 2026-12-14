#!/usr/bin/env bash
# Run yuck in a container (image agentic-yuck, built FROM agentic-claude).
#
# Thin wrapper over run-claude.sh (AGENT_CMD=yuck): same flags. yuck keeps one
# agent dir -- ~/.docker-agent/<repo>-<root12>/yuck (isolated, the default),
# the -c dir, or ~/.yuck-home with -H -- holding:
#   claude/ + claude.json  Claude config for yuck's Claude Code subagent, seeded
#                          from claude-default-config/ + host login like
#                          agent-claude (-H: host ~/.claude instead)
#   home/                  -> /home/dev/.yuck-home: sessions, AFT state and
#                          config/yuck/yuck.toml seeded from yuck-default-config/
#   --edit    opens the agent dir
#   --reseed  resets both the claude defaults and yuck-default-config/ files (.bak kept)
#   --del     deletes the whole yuck agent dir (agent-claude's store is untouched)
#
# Examples:
#   run-yuck.sh                    # interactive yuck on cwd
#   run-yuck.sh -- -p "fix tests"  # headless
#   run-yuck.sh -- --continue      # resume last session
set -euo pipefail
SOURCE="${BASH_SOURCE[0]}"
while [ -h "$SOURCE" ]; do
  DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
  SOURCE="$(readlink "$SOURCE")"
  [ "${SOURCE#/}" = "$SOURCE" ] && SOURCE="$DIR/$SOURCE"
done
IMAGE="${IMAGE:-agentic-yuck:latest}" AGENT_CMD=yuck \
  exec "$(cd -P "$(dirname "$SOURCE")" && pwd)/run-claude.sh" "$@"

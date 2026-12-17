#!/usr/bin/env bash
# Original-side parity runner for the Harbor MicroPerf adapter.
#
# Upstream MicroPerf ships the agent prompt (agents/prompt.txt) and the
# measurement pipeline (scripts/benchmark.sh) but no agent runner. For each
# task and run this script:
#   1. copies the injected instance into a fresh workspace (prepare.py agent);
#   2. runs a CLI agent there on upstream's prompt, invoked the same way Harbor's
#      agent of the same name invokes it;
#   3. copies the pristine instance and the strong-base reference (prepare.py baselines);
#   4. measures degraded, reference and agent versions with upstream's
#      scripts/benchmark.sh (3 iterations each), in that order;
#   5. scores with the paper's formula (score.py).
#
# Usage:
#   harbor_parity/run_parity.sh --agent codex|claude-code --model MODEL \
#       [--runs N] [--out DIR] [--agent-timeout SEC] TASK [TASK...]
#   TASK: hotel-c2, microperf-martian-nh, hotelreservation-c2, ...
#
# Credentials (parity API from the Harbor team):
#   codex:       OPENAI_API_KEY, OPENAI_BASE_URL
#   claude-code: ANTHROPIC_API_KEY, ANTHROPIC_BASE_URL
#
# Host requirements: x86-64 Linux, docker + docker compose, python3, the agent
# CLI on PATH (pin the same version Harbor uses), and Lua 5.1 luasocket
# (Debian/Ubuntu: apt-get install lua-socket) for the prebuilt wrk2.
#
# Output: <out>/<task>/run<k>/ with agent.log, measure-*/ (benchmark.sh logs and
# results.tsv), score.json; <out>/summary.tsv has one line per trial.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
AGENT="" MODEL="" RUNS=1 OUT="$ROOT/results/parity" AGENT_TIMEOUT=7200   # upstream budget: 2 h per instance
TASKS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --agent) AGENT="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --runs) RUNS="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --agent-timeout) AGENT_TIMEOUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) TASKS+=("$1"); shift ;;
  esac
done
[ -n "$AGENT" ] && [ -n "$MODEL" ] && [ ${#TASKS[@]} -gt 0 ] || { sed -n '15,20p' "$0"; exit 2; }
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

# Same Lua search paths as the Harbor image: the prebuilt wrk2 embeds LuaJIT,
# whose default paths do not include Debian's lua-socket location.
export LUA_PATH="/usr/share/lua/5.1/?.lua;/usr/share/lua/5.1/?/init.lua;;"
export LUA_CPATH="/usr/lib/x86_64-linux-gnu/lua/5.1/?.so;;"

preflight() {
  [ "$(uname -m)" = "x86_64" ] || { echo "needs an x86-64 host (prebuilt wrk2 is x86-64)" >&2; exit 1; }
  docker compose version >/dev/null || { echo "docker compose not available" >&2; exit 1; }
  [ -f /usr/share/lua/5.1/socket.lua ] || { echo "luasocket missing: apt-get install lua-socket" >&2; exit 1; }
  case "$AGENT" in
    codex) command -v codex >/dev/null || { echo "codex CLI not on PATH" >&2; exit 1; } ;;
    claude-code) command -v claude >/dev/null || { echo "claude CLI not on PATH" >&2; exit 1; } ;;
    *) echo "unsupported agent $AGENT (codex, claude-code)" >&2; exit 2 ;;
  esac
}

agent_version() {
  case "$AGENT" in
    codex) codex --version 2>/dev/null | head -1 ;;
    claude-code) claude --version 2>/dev/null | head -1 ;;
  esac
}

# Mirrors harbor/agents/installed/{codex,claude_code}.py: prompt on stdin,
# approvals off, JSON event stream logged.
run_agent() { # work_dir prompt log
  local work="$1" prompt="$2" log="$3"
  case "$AGENT" in
    codex)
      local base_flag=()
      # codex reads the base URL from its config, not from the environment.
      [ -n "${OPENAI_BASE_URL:-}" ] && base_flag=(-c "openai_base_url=\"$OPENAI_BASE_URL\"")
      (cd "$work" && timeout "$AGENT_TIMEOUT" codex exec \
          --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check \
          --model "$MODEL" --json --enable unified_exec ${base_flag[@]+"${base_flag[@]}"} -- - \
          < "$prompt") > "$log" 2>&1 ;;
    claude-code)
      (cd "$work" && timeout "$AGENT_TIMEOUT" env \
          ANTHROPIC_MODEL="$MODEL" \
          ANTHROPIC_DEFAULT_OPUS_MODEL="$MODEL" ANTHROPIC_DEFAULT_SONNET_MODEL="$MODEL" \
          ANTHROPIC_DEFAULT_HAIKU_MODEL="$MODEL" ANTHROPIC_SMALL_FAST_MODEL="$MODEL" \
          CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 IS_SANDBOX=1 \
          claude --verbose --output-format=stream-json --dangerously-skip-permissions --print \
          < "$prompt") > "$log" 2>&1 ;;
  esac
}

# The agent may leave containers running; stop them before measuring.
cleanup_stacks() { # work_dir
  local f
  while IFS= read -r f; do
    (cd "$(dirname "$f")" && docker compose -f "$(basename "$f")" down -v --remove-orphans) >/dev/null 2>&1
  done < <(find "$1" -maxdepth 2 -name 'docker-compose.y*ml')
}

preflight
VERSION="$(agent_version)"
SUMMARY="$OUT/summary.tsv"
[ -f "$SUMMARY" ] || echo -e "task\trun\tagent\tagent_version\tmodel\treward\tagent_exit\treason" > "$SUMMARY"
echo "agent=$AGENT ($VERSION) model=$MODEL runs=$RUNS out=$OUT"

for task in "${TASKS[@]}"; do
  for run in $(seq 1 "$RUNS"); do
    trial="$OUT/$task/run$run"
    # Rerun only trials with no score; a null reward means a baseline failed (infra).
    if [ -f "$trial/score.json" ] && ! grep -q '"reward": null' "$trial/score.json"; then
      echo "skip $task run$run (done)"; continue
    fi
    rm -rf "$trial"
    python3 "$HERE/prepare.py" agent "$ROOT" "$task" "$trial" || exit 1
    # shellcheck disable=SC1091
    source "$trial/trial.env"

    echo "[$(date '+%F %T')] $task run$run: agent"
    run_agent "$WORK_DIR" "$trial/prompt.txt" "$trial/agent.log"
    agent_exit=$?
    echo "    agent exit $agent_exit"
    cleanup_stacks "$WORK_DIR"
    # Flag (do not block) runs where the agent looked outside its workspace at the reference.
    grep -q 'strong-base' "$trial/agent.log" && echo "    WARNING: agent.log mentions strong-base; check it" | tee "$trial/WARNING"

    python3 "$HERE/prepare.py" baselines "$ROOT" "$task" "$trial" || exit 1
    for version in degraded reference agent; do
      echo "[$(date '+%F %T')] $task run$run: measure $version"
      bash "$ROOT/scripts/benchmark.sh" "$trial/$version" "$trial/measure-$version" > /dev/null
    done
    python3 "$HERE/score.py" "$trial" | sed 's/^/    /'
    python3 - "$trial/score.json" "$task" "$run" "$AGENT" "$VERSION" "$MODEL" "$agent_exit" >> "$SUMMARY" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))
print("\t".join(sys.argv[2:7] + [str(s["reward"]), sys.argv[7], s["reason"]]))
EOF
  done
done
echo "summary: $SUMMARY"

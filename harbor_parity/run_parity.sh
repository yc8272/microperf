#!/usr/bin/env bash
# Original-side parity runner for the Harbor MicroPerf adapter.
#
# Upstream MicroPerf ships the agent prompt (agents/prompt.txt) and the
# measurement pipeline (scripts/benchmark.sh) but no agent runner. For each
# task and run this script:
#   1. copies the injected instance into a fresh workspace (prepare.py agent);
#   2. runs a CLI agent on upstream's prompt inside a container (agent.Dockerfile)
#      that sees only that workspace, mounted at /workspace/system, with its own
#      Docker daemon; the CLI is invoked as Harbor's agent of the same name does;
#   3. copies the pristine instance and the strong-base reference (prepare.py baselines);
#   4. measures degraded, reference and agent versions with upstream's
#      scripts/benchmark.sh (3 iterations each), in that order, on the host;
#   5. scores with the paper's formula (score.py).
#
# Infrastructure failures: if a baseline measurement is incomplete (reward null),
# the agent's work is kept and all three versions are measured again, up to
# --measure-attempts times. Rerunning the script also re-measures (never re-runs
# the agent for) a trial whose agent finished. summary.tsv counts the attempts.
#
# Usage:
#   harbor_parity/run_parity.sh --agent codex|claude-code --agent-version V --model MODEL \
#       [--runs N] [--out DIR] [--agent-timeout SEC] [--measure-attempts N] TASK [TASK...]
#   harbor_parity/run_parity.sh --agent nop [--runs N] [--out DIR] TASK [TASK...]
#   TASK: hotel-c2, microperf-martian-nh, hotelreservation-c2, ...
#   nop leaves the workspace untouched (like Harbor's nop agent): it measures
#   L_D and L_R, and the score of an agent that changes nothing.
#
# Credentials (parity API from the Harbor team), passed into the container by name:
#   codex:       OPENAI_API_KEY, OPENAI_BASE_URL
#   claude-code: ANTHROPIC_API_KEY, ANTHROPIC_BASE_URL
#
# Host requirements: x86-64 Linux, docker (privileged containers) + docker
# compose, python3, and Lua 5.1 luasocket (Debian/Ubuntu: apt-get install
# lua-socket) for the prebuilt wrk2.
#
# Output: <out>/<task>/run<k>/ with agent.log, measure-*/ (benchmark.sh logs and
# results.tsv), score.json; <out>/summary.tsv has one line per trial.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
AGENT="" AGENT_VERSION="" MODEL="" RUNS=1 OUT="$ROOT/results/parity"
AGENT_TIMEOUT=7200   # upstream budget: 2 h per instance
MEASURE_ATTEMPTS=2
TASKS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --agent) AGENT="$2"; shift 2 ;;
    --agent-version) AGENT_VERSION="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --runs) RUNS="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --agent-timeout) AGENT_TIMEOUT="$2"; shift 2 ;;
    --measure-attempts) MEASURE_ATTEMPTS="$2"; shift 2 ;;
    -h|--help) sed -n '2,36p' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) TASKS+=("$1"); shift ;;
  esac
done
[ "$AGENT" = nop ] && { AGENT_VERSION="${AGENT_VERSION:--}"; MODEL="${MODEL:--}"; }
[ -n "$AGENT" ] && [ -n "$AGENT_VERSION" ] && [ -n "$MODEL" ] && [ ${#TASKS[@]} -gt 0 ] \
  || { sed -n '21,27p' "$0"; exit 2; }
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

# Same Lua search paths as the Harbor image: the prebuilt wrk2 embeds LuaJIT,
# whose default paths do not include Debian's lua-socket location.
export LUA_PATH="/usr/share/lua/5.1/?.lua;/usr/share/lua/5.1/?/init.lua;;"
export LUA_CPATH="/usr/lib/x86_64-linux-gnu/lua/5.1/?.so;;"

case "$AGENT" in
  codex) PACKAGE="@openai/codex@$AGENT_VERSION"; KEYS=(OPENAI_API_KEY OPENAI_BASE_URL) ;;
  claude-code) PACKAGE="@anthropic-ai/claude-code@$AGENT_VERSION"; KEYS=(ANTHROPIC_API_KEY ANTHROPIC_BASE_URL) ;;
  nop) PACKAGE=""; KEYS=() ;;
  *) echo "unsupported agent $AGENT (codex, claude-code, nop)" >&2; exit 2 ;;
esac
IMAGE="microperf-parity-agent:$AGENT-$AGENT_VERSION"

preflight() {
  [ "$(uname -m)" = "x86_64" ] || { echo "needs an x86-64 host (prebuilt wrk2 is x86-64)" >&2; exit 1; }
  docker compose version >/dev/null || { echo "docker compose not available" >&2; exit 1; }
  [ -f /usr/share/lua/5.1/socket.lua ] || { echo "luasocket missing: apt-get install lua-socket" >&2; exit 1; }
  [ "$AGENT" = nop ] && return 0
  local k
  for k in ${KEYS[@]+"${KEYS[@]}"}; do [ -n "${!k:-}" ] || echo "warning: $k is not set" >&2; done
  echo "building $IMAGE"
  docker build -q -t "$IMAGE" --build-arg AGENT_PACKAGE="$PACKAGE" \
    -f "$HERE/agent.Dockerfile" "$HERE" >/dev/null || { echo "agent image build failed" >&2; exit 1; }
}

# Runs inside the agent container. Mirrors harbor/agents/installed/{codex,claude_code}.py:
# prompt on stdin, approvals off, JSON event stream logged.
AGENT_SCRIPT='
start-dockerd > /var/log/start-dockerd.log 2>&1 || echo "warning: dockerd did not start" >&2
case "$AGENT" in
  codex)
    base_flag=()
    # codex reads the base URL from its config, not from the environment.
    [ -n "${OPENAI_BASE_URL:-}" ] && base_flag=(-c "openai_base_url=\"$OPENAI_BASE_URL\"")
    timeout "$AGENT_TIMEOUT" codex exec \
      --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check \
      --model "$MODEL" --json --enable unified_exec ${base_flag[@]+"${base_flag[@]}"} -- - < /tmp/prompt.txt ;;
  claude-code)
    ANTHROPIC_MODEL="$MODEL" \
    ANTHROPIC_DEFAULT_OPUS_MODEL="$MODEL" ANTHROPIC_DEFAULT_SONNET_MODEL="$MODEL" \
    ANTHROPIC_DEFAULT_HAIKU_MODEL="$MODEL" ANTHROPIC_SMALL_FAST_MODEL="$MODEL" \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 IS_SANDBOX=1 \
    timeout "$AGENT_TIMEOUT" claude --verbose --output-format=stream-json \
      --dangerously-skip-permissions --print < /tmp/prompt.txt ;;
esac
rc=$?
# Hand the workspace back to the host user (the agent runs as root).
chown -R "$HOST_UID:$HOST_GID" /workspace/system
exit $rc
'

run_agent() { # work_dir prompt log
  local work="$1" prompt="$2" log="$3" name rc k
  [ "$AGENT" = nop ] && { echo "nop: workspace left unchanged" > "$log"; return 0; }
  name="microperf-parity-$$-$RANDOM"
  local env_args=()
  for k in "${KEYS[@]}"; do env_args+=(-e "$k"); done   # values come from this environment
  # The anonymous /var/lib/docker volume (inner image store) is removed with the container.
  timeout $((AGENT_TIMEOUT + 900)) docker run --rm --name "$name" --privileged \
    -v /var/lib/docker \
    -v "$work:/workspace/system" -v "$prompt:/tmp/prompt.txt:ro" -w /workspace/system \
    "${env_args[@]}" -e AGENT="$AGENT" -e MODEL="$MODEL" -e AGENT_TIMEOUT="$AGENT_TIMEOUT" \
    -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
    "$IMAGE" bash -c "$AGENT_SCRIPT" > "$log" 2>&1
  rc=$?
  docker rm -f "$name" >/dev/null 2>&1
  return $rc
}

reward_of() { # trial -> prints the reward ("None" when not scored)
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["reward"])' "$1/score.json" 2>/dev/null || echo None
}

measure() { # task run trial -> sets ATTEMPTS
  local task="$1" run="$2" trial="$3" k=0 version prev
  # Reload the instance identifiers when resuming an existing submission.
  # shellcheck disable=SC1091
  source "$trial/trial.env"
  ATTEMPTS=$(cat "$trial/measure.attempts" 2>/dev/null || echo 0)
  while [ "$k" -lt "$MEASURE_ATTEMPTS" ]; do
    k=$((k + 1)); prev=$ATTEMPTS; ATTEMPTS=$((ATTEMPTS + 1)); echo "$ATTEMPTS" > "$trial/measure.attempts"
    # Keep a failed attempt's measurements for the record; measure afresh.
    if ls -d "$trial"/measure-* >/dev/null 2>&1; then
      mkdir -p "$trial/failed-measurements/attempt$prev"
      mv "$trial"/measure-* "$trial/failed-measurements/attempt$prev/"
      [ -f "$trial/score.json" ] && mv "$trial/score.json" "$trial/failed-measurements/attempt$prev/"
    fi
    rm -rf "$trial/degraded" "$trial/reference"
    python3 "$HERE/prepare.py" baselines "$ROOT" "$task" "$trial" || exit 1
    for version in degraded reference agent; do
      echo "[$(date '+%F %T')] $task run$run: measure $version (attempt $ATTEMPTS)"
      PARITY_PRISTINE="$trial/degraded/instances/$SYSTEM/$VARIANT" \
        bash "$ROOT/scripts/benchmark.sh" "$trial/$version" "$trial/measure-$version" > /dev/null
    done
    python3 "$HERE/score.py" "$trial" | sed 's/^/    /'
    [ "$(reward_of "$trial")" != "None" ] && return 0
  done
  return 0
}

preflight
if [ "$AGENT" = nop ]; then VERSION="-"; else
VERSION="$(docker run --rm -e AGENT="$AGENT" "$IMAGE" bash -c \
  'case "$AGENT" in codex) codex --version ;; *) claude --version ;; esac' 2>/dev/null | head -1)"
fi
SUMMARY="$OUT/summary.tsv"
[ -f "$SUMMARY" ] || echo -e "task\trun\tagent\tagent_version\tmodel\treward\tagent_exit\tmeasure_attempts\treason" > "$SUMMARY"
echo "agent=$AGENT ($VERSION) model=$MODEL runs=$RUNS out=$OUT"

for task in "${TASKS[@]}"; do
  for run in $(seq 1 "$RUNS"); do
    trial="$OUT/$task/run$run"
    if [ -f "$trial/score.json" ] && [ "$(reward_of "$trial")" != "None" ]; then
      echo "skip $task run$run (done)"; continue
    fi
    if [ -f "$trial/agent.exit" ]; then
      # The agent finished earlier and only the measurement failed: keep its work.
      echo "[$(date '+%F %T')] $task run$run: agent done earlier (exit $(cat "$trial/agent.exit")), re-measuring"
    else
      rm -rf "$trial"
      python3 "$HERE/prepare.py" agent "$ROOT" "$task" "$trial" || exit 1
      # shellcheck disable=SC1091
      source "$trial/trial.env"
      echo "[$(date '+%F %T')] $task run$run: agent"
      run_agent "$WORK_DIR" "$trial/prompt.txt" "$trial/agent.log"
      echo $? > "$trial/agent.exit"
      echo "    agent exit $(cat "$trial/agent.exit")"
    fi
    measure "$task" "$run" "$trial"
    python3 - "$trial/score.json" "$task" "$run" "$AGENT" "$VERSION" "$MODEL" "$(cat "$trial/agent.exit")" "$ATTEMPTS" >> "$SUMMARY" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))
print("\t".join(sys.argv[2:7] + [str(s["reward"]), sys.argv[7], sys.argv[8], s["reason"]]))
EOF
  done
done
echo "summary: $SUMMARY"

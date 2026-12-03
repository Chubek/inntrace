#!/usr/bin/env bash
# Container entry point and small process supervisor.
#
# The default `serve` command starts the sandboxed Lightpanda browser and the
# authenticated InnTRACE MCP control panel.  Collection is opt-in because live
# providers require an operator licence and credentials.
set -Eeuo pipefail

APP=${INNTRACE_APP:-/opt/inntrace}
STATE=${INNTRACE_STATE:-/var/lib/inntrace}
WORK=${INNTRACE_WORKSPACE:-$STATE/workspace}
LOGS=${INNTRACE_LOG_DIR:-/var/log/inntrace}
TOML=${INNTRACE_TOML:-$WORK/InnTRACE.toml}
BROWSER_BIN=${INNTRACE_LIGHTPANDA:-$APP/third_party/browser/zig-out/bin/lightpanda}
STOP_FILE=$STATE/.stopping

umask 077
mkdir -p "$STATE" "$WORK" "$LOGS"
rm -f "$STOP_FILE"

log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

seed() {
  if [ ! -f "$TOML" ]; then
    mkdir -p "$(dirname "$TOML")"
    cp "$APP/InnTRACE.toml.example" "$TOML"
    chmod 0600 "$TOML"
    log "created $TOML from the example"
  fi
  export INNTRACE_TOML="$TOML"

  # An empty competitor map is valid and lets dataset_put add URLs through
  # MCP without shipping the example's placeholder host.
  local competitor_file
  if [ -n "${INNTRACE_COMPETITORS:-}" ]; then
    competitor_file=$INNTRACE_COMPETITORS
  else
    competitor_file="$(dirname "$TOML")/competitors.json"
  fi
  if [ ! -f "$competitor_file" ]; then
    printf '{}\n' > "$competitor_file"
    chmod 0600 "$competitor_file"
    log "created empty $competitor_file"
  fi
}

prepare_token() {
  if [ -n "${INNTRACE_MCP_TOKEN:-}" ]; then
    return
  fi
  local token_file
  token_file=${INNTRACE_MCP_TOKEN_FILE:-$STATE/mcp.token}
  mkdir -p "$(dirname "$token_file")"
  if [ ! -s "$token_file" ]; then
    python3 -c 'import secrets; print(secrets.token_hex(32))' > "$token_file"
    chmod 0600 "$token_file"
    log "generated MCP bearer token in $token_file"
  fi
  INNTRACE_MCP_TOKEN=$(tr -d '\r\n' < "$token_file")
  export INNTRACE_MCP_TOKEN INNTRACE_MCP_TOKEN_FILE=$token_file
}

kill_tree() {
  local pid=$1 signal=${2:-TERM} child
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    kill_tree "$child" "$signal"
  done
  kill -"$signal" "$pid" 2>/dev/null || true
}

declare -a supervisors=()

cleanup() {
  trap - TERM INT
  touch "$STOP_FILE"
  local pid
  for pid in "${supervisors[@]}"; do
    kill_tree "$pid" TERM
  done
  for pid in "${supervisors[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  rm -f "$STATE"/.pid.* "$STOP_FILE"
  exit 0
}

supervise() {
  local name=$1
  shift
  local status
  while [ ! -e "$STOP_FILE" ]; do
    log "starting $name"
    "$@" >>"$LOGS/$name.log" 2>&1 &
    local pid=$!
    printf '%s\n' "$pid" > "$STATE/.pid.$name"
    if wait "$pid"; then
      status=0
    else
      status=$?
    fi
    rm -f "$STATE/.pid.$name"
    [ -e "$STOP_FILE" ] && break
    log "$name exited with status $status; restarting in 5s"
    sleep 5 &
    wait $! 2>/dev/null || true
  done
}

wait_for_port() {
  local host=$1 port=$2 seconds=${3:-60}
  local deadline=$((SECONDS + seconds))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if (exec 3<>"/dev/tcp/$host/$port"; exec 3>&- 3<&-) 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

serve() {
  seed
  prepare_token
  cd "$WORK"

  if [ "${INNTRACE_MCP_HOST:-0.0.0.0}" = "0.0.0.0" ] && \
     [ "${INNTRACE_MCP_ALLOWED_HOSTS:-*}" = "*" ]; then
    log "MCP is bound to all interfaces; access is protected by the bearer token only"
  fi

  if [ "${INNTRACE_START_BROWSER:-1}" != 0 ]; then
    test -x "$BROWSER_BIN" || {
      log "Lightpanda is not executable: $BROWSER_BIN"
      exit 1
    }
    supervise browser "$APP/bin/inntrace-browser" "$BROWSER_BIN" &
    supervisors+=("$!")
  fi

  supervise mcp "$APP/.venv/bin/python" "$APP/bin/mcp.py" --http &
  supervisors+=("$!")

  if [ "${INNTRACE_START_WORK:-0}" = 1 ]; then
    supervise work ruby "$APP/inntrace.rb" work &
    supervisors+=("$!")
  fi

  if [ "${INNTRACE_START_COMPETITORS:-0}" = 1 ]; then
    if [ "${INNTRACE_START_BROWSER:-1}" != 0 ]; then
      wait_for_port 127.0.0.1 "${INNTRACE_BROWSER_PORT:-18893}" 60 || \
        log "Lightpanda did not open its MCP port; competitor workers will retry"
    fi
    supervise competitors ruby "$APP/inntrace.rb" competitors-work &
    supervisors+=("$!")
  fi

  trap cleanup TERM INT
  log "InnTRACE started; MCP token file: ${INNTRACE_MCP_TOKEN_FILE:-$STATE/mcp.token}"
  wait
}

command=${1:-serve}
if [ "$#" -gt 0 ]; then
  shift
fi

case "$command" in
  serve)
    serve
    ;;
  harness|inntrace-harness)
    prepare_token
    exec "$APP/.venv/bin/python" "$APP/bin/inntrace-harness" "$@"
    ;;
  inntrace|cli)
    seed
    cd "$WORK"
    exec ruby "$APP/inntrace.rb" "$@"
    ;;
  ruby)
    exec ruby "$@"
    ;;
  browser)
    exec "$APP/bin/inntrace-browser" "$BROWSER_BIN" "$@"
    ;;
  shell|bash)
    exec bash "$@"
    ;;
  *)
    exec "$command" "$@"
    ;;
esac

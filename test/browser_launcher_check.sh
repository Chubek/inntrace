#!/bin/sh
# Verify bin/inntrace-browser maps the proxy settings to Lightpanda argv.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT INT TERM
OUT=$TMP/args
cat > "$TMP/fake-lightpanda" <<'SH'
#!/bin/sh
printf '%s\n' "$@" > "$OUTFILE"
SH
chmod 0755 "$TMP/fake-lightpanda"
export OUTFILE=$OUT
export INNTRACE_BROWSER_SANDBOX=none
export INNTRACE_BROWSER_MODE=live
export INNTRACE_BROWSER_PORT=18893

# Live mode with both proxy options.
export INNTRACE_BROWSER_PROXY='http://user:pass@proxy.example:8080'
export INNTRACE_BROWSER_PROXY_BEARER_TOKEN='secret-token'
sh "$ROOT/bin/inntrace-browser" "$TMP/fake-lightpanda"
grep -q -- '--http-proxy' "$OUT"
grep -q -- 'http://user:pass@proxy.example:8080' "$OUT"
grep -q -- '--proxy-bearer-token' "$OUT"
grep -q -- 'secret-token' "$OUT"
grep -q -- '--block-private-networks' "$OUT"
grep -q -- '--obey-robots' "$OUT"

# No proxy options: no proxy argv.
: > "$OUT"
unset INNTRACE_BROWSER_PROXY INNTRACE_BROWSER_PROXY_BEARER_TOKEN
sh "$ROOT/bin/inntrace-browser" "$TMP/fake-lightpanda"
if grep -q -- '--http-proxy' "$OUT"; then
  echo 'unexpected --http-proxy with no proxy configured' >&2
  exit 1
fi

# Invalid proxy URLs are rejected before Lightpanda starts.
export INNTRACE_BROWSER_MODE=live
export INNTRACE_BROWSER_PROXY='ftp://proxy.example:8080'
unset INNTRACE_BROWSER_PROXY_BEARER_TOKEN
if sh "$ROOT/bin/inntrace-browser" "$TMP/fake-lightpanda" > "$TMP/invalid.out" 2>&1; then
  echo 'invalid proxy URL was accepted' >&2
  exit 1
fi
grep -q 'http:// or https://' "$TMP/invalid.out"
export INNTRACE_BROWSER_PROXY='http://'
if sh "$ROOT/bin/inntrace-browser" "$TMP/fake-lightpanda" > "$TMP/no-host.out" 2>&1; then
  echo 'proxy URL without a host was accepted' >&2
  exit 1
fi
grep -q 'with a host' "$TMP/no-host.out"

# Fixture mode deliberately rejects an outbound proxy.
export INNTRACE_BROWSER_MODE=fixture
export INNTRACE_BROWSER_PROXY='http://proxy.example:8080'
if sh "$ROOT/bin/inntrace-browser" "$TMP/fake-lightpanda" > "$TMP/fixture.out" 2>&1; then
  echo 'fixture mode accepted an outbound proxy' >&2
  exit 1
fi
grep -q 'fixture mode' "$TMP/fixture.out"

# The debugging agent uses the same proxy options through bin/inntrace-agent.
AGENT_HOME=$TMP/agent-home
mkdir -p "$AGENT_HOME"
cat > "$TMP/fake-agent" <<'SH'
#!/usr/bin/sh
printf '%s\n' "$@" > /agent/args
SH
chmod 0755 "$TMP/fake-agent"
export INNTRACE_AGENT_HOME=$AGENT_HOME
export INNTRACE_BROWSER_MODE=live
export INNTRACE_BROWSER_PROXY='http://proxy.example:8080'
export INNTRACE_BROWSER_PROXY_BEARER_TOKEN='secret-token'
bash "$ROOT/bin/inntrace-agent" "$TMP/fake-agent"
grep -q -- '--http-proxy' "$AGENT_HOME/args"
grep -q -- '--proxy-bearer-token' "$AGENT_HOME/args"
grep -q -- '--block-private-networks' "$AGENT_HOME/args"

export INNTRACE_BROWSER_MODE=fixture
if bash "$ROOT/bin/inntrace-agent" "$TMP/fake-agent" > "$TMP/agent-fixture.out" 2>&1; then
  echo 'agent fixture mode accepted an outbound proxy' >&2
  exit 1
fi
grep -q 'fixture mode' "$TMP/agent-fixture.out"

echo 'Browser launcher proxy checks passed'

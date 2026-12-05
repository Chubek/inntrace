# Run InnTRACE in Docker

The image is self-contained: it builds Lightpanda from the checked-out
`third_party/browser` submodule, installs Ruby, Python and the MCP SDK,
compiles the bundled TeX82 report engine, and runs the browser behind
Bubblewrap. No Lightpanda release binary is downloaded at runtime.

## Build

```sh
git submodule update --init third_party/browser
docker build -t inntrace .
```

The browser is built for the build host's architecture. For an ARM host use
`docker build --platform linux/arm64 -t inntrace .`; the Zig and V8 archives
are selected from `TARGETARCH`. The Debian suite is pinned to `trixie`, which
is also the runtime image, so the browser and its glibc match.

The browser source is copied into the builder stage. Set
`--build-arg ZIG_VERSION=...`, `V8_VERSION=...`, or `ZIG_V8_TAG=...` only when
deliberately updating the pinned browser toolchain; the defaults match the
versions used by `third_party/browser`. The Zig x86-64 and ARM64 SHA-256
values are build arguments too.

## Start the remote data harness

The default command starts two processes:

* `Lightpanda` on loopback `127.0.0.1:18893`, with its browser MCP tools.
* The InnTRACE MCP control panel on `0.0.0.0:8765` at `/mcp`.

The MCP endpoint requires a bearer token. On first start the entrypoint writes
a random 64-character token to `/var/lib/inntrace/mcp.token` (mode `0600`).
The token is not printed. Read it with:

```sh
docker run --rm -d --name inntrace \
  -p 8765:8765 \
  -v inntrace-data:/var/lib/inntrace \
  inntrace

docker exec inntrace cat /var/lib/inntrace/mcp.token
```

The data volume contains the SQLite databases, the generated `InnTRACE.toml`,
the competitor map, logs and the token. Removing the container does not remove
the volume. To use a host directory instead, mount it at `/var/lib/inntrace`
and make it writable by uid 1000 (`inntrace`).

`bin/inntrace-harness` is installed in the image and accepts the endpoint,
token and a tool or report:

```sh
docker exec inntrace inntrace-harness tools
docker exec inntrace inntrace-harness call diagnostics
docker exec inntrace inntrace plan          # create the demo queue first
docker exec inntrace inntrace-harness report status
docker exec inntrace inntrace-harness report observations demo-alder 2027-01-15 2 1
```

The demo database is created by `plan` (and by `ingest` or `work`). A fresh
container has configuration and an empty competitor map, but no survey rows
until one of those commands runs.

The same harness runs outside the container when its Python dependencies are
available:

```sh
export INNTRACE_MCP_URL=http://127.0.0.1:8765/mcp
export INNTRACE_MCP_TOKEN="$(docker exec inntrace cat /var/lib/inntrace/mcp.token)"
./bin/inntrace-harness report capacity
```

Any MCP Streamable HTTP client can use `http://HOST:8765/mcp` with
`Authorization: Bearer TOKEN`. The endpoint has no transport encryption.
Terminate TLS in a reverse proxy before exposing it beyond a trusted network.

The image sets `INNTRACE_MCP_ALLOWED_HOSTS=*`, which disables the SDK's
DNS-rebinding host check because the external Docker hostname is not known
when the process starts. The bearer token is then the only application-level
access control, and the MCP panel can edit datasets and control services;
treat the token as an administrator credential. To restore host checking, set
`INNTRACE_MCP_HOST=127.0.0.1` for loopback-only use, or set
`INNTRACE_MCP_ALLOWED_HOSTS` to the exact `host:port` values and, for browser
clients, `INNTRACE_MCP_ALLOWED_ORIGINS`.

### Use the browser sandbox

`bin/inntrace-browser` uses Bubblewrap with a private user/PID/IPC/UTS
namespace, an ephemeral `/tmp`, a read-only browser binary and no inherited
environment. It also blocks private networks in live mode and obeys
`robots.txt`.

Some container runtimes reject the namespace operations Bubblewrap needs. If
the browser log reports a Bubblewrap namespace error, run the container with a
seccomp profile that permits them while keeping the non-root `inntrace` user,
for example:

```sh
docker run --security-opt seccomp=unconfined ...
```

If the host cannot permit those namespaces at all, set
`INNTRACE_BROWSER_SANDBOX=none` to run the same browser process without the
extra Bubblewrap layer. That removes an important isolation boundary; only do
it when another sandbox or a dedicated host provides equivalent isolation.

## Fetch remote pages directly

The browser binary is also available as `lightpanda`, so the container is a
general remote-data harness as well as an InnTRACE collector:

```sh
docker exec inntrace lightpanda fetch --obey-robots --dump markdown \
  --log-level error https://example.com/
docker exec inntrace lightpanda fetch --obey-robots --dump structured_data \
  --log-level error https://example.com/
```

This direct invocation runs as the unprivileged `inntrace` user but outside
Bubblewrap. It is useful for inspecting a page or developing selectors; use the
managed `browser` service for collection. The browser still obeys
`robots.txt` and, in live mode, the managed launcher blocks private networks.
A direct `lightpanda fetch` does not inherit those network restrictions, so do
not pass it untrusted URLs.

## Collect data

Collection is off by default. The generated configuration uses the offline
`demo` provider, so it is safe to inspect reports without credentials. Enable
the survey worker with:

```sh
docker run --rm -d --name inntrace \
  -p 8765:8765 \
  -v inntrace-data:/var/lib/inntrace \
  -e INNTRACE_START_WORK=1 \
  inntrace
```

For a live provider, mount a writable directory containing the configuration
and its relative JSON files. Paths inside `InnTRACE.toml` are resolved relative
to that file:

```sh
docker run --rm -d --name inntrace \
  -p 8765:8765 \
  -v "$PWD/config:/var/lib/inntrace/workspace" \
  -e INNTRACE_TOML=/var/lib/inntrace/workspace/InnTRACE.toml \
  -e INNTRACE_START_WORK=1 \
  inntrace
```

The directory must be writable by uid 1000 because SQLite creates its database
there by default. Use `[paths] database` in the TOML or `INNTRACE_DB` to put
it on a separate writable volume. Put credentials in environment variables or
a file readable by uid 1000; do not bake them into the image. Live survey
collection still requires the provider agreement, explicit daily/monthly caps
and `retention_authorized = true` described in the [provider
guide](providers.md).

Enable the competitor browser collector only after `competitors.json` contains
authorized URLs:

```sh
docker run --rm -d --name inntrace \
  -p 8765:8765 \
  -v inntrace-data:/var/lib/inntrace \
  -e INNTRACE_START_COMPETITORS=1 \
  -e INNTRACE_RETENTION_AUTHORIZED=yes \
  -e INNTRACE_BROWSER_DAILY_REQUESTS=40 \
  inntrace
```

For an outbound browser proxy in Docker, pass the environment overrides
directly; the container's browser supervisor does not expand `[browser]` TOML
values into its environment:

```sh
-e INNTRACE_BROWSER_PROXY=http://proxy.example:8080 \
-e INNTRACE_BROWSER_PROXY_BEARER_TOKEN=... \
```

Restart the container after changing the competitor map or TOML. The
competitor database records a mode; do not switch the same volume between
`live` and `fixture` without changing the database path.

## Inspect logs and health

Service output is written to `/var/log/inntrace/{browser,mcp,work,competitors}.log`
inside the volume. The container health check only verifies that the MCP
listener is accepting connections.

```sh
docker logs inntrace
docker exec inntrace tail -n 50 /var/log/inntrace/mcp.log
docker exec inntrace /opt/inntrace/.venv/bin/python /opt/inntrace/bin/mcp.py --check
```

The image also exposes the `inntrace` CLI (and a plain `ruby` interpreter):

```sh
docker run --rm inntrace inntrace help
docker run --rm inntrace inntrace providers
docker run --rm inntrace inntrace validate
```

For local fixture verification, use `INNTRACE_BROWSER_MODE=fixture` on both the
browser and competitor workers, point `INNTRACE_COMPETITORS` at the loopback
fixture URLs, and use the separate fixture database default described in the
[competitor browser guide](competitor-browser.md#read-the-data).

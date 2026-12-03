# syntax=docker/dockerfile:1.7
#
# InnTRACE, with the Lightpanda browser built from third_party/browser.
#
# Build:
#   docker build -t inntrace .
#
# Run the MCP control panel and the sandboxed browser:
#   docker run --rm -p 8765:8765 -v inntrace-data:/var/lib/inntrace inntrace
#
# The image deliberately builds Lightpanda from the checked-out submodule
# rather than downloading a release binary.  Pin the three browser inputs
# below when reproducing a build.

ARG DEBIAN_SUITE=trixie

FROM debian:${DEBIAN_SUITE}-slim AS browser-builder

ARG DEBIAN_FRONTEND=noninteractive
ARG TARGETARCH
ARG ZIG_VERSION=0.17.0
ARG ZIG_SHA256_X86_64=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026
ARG ZIG_SHA256_AARCH64=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8
ARG V8_VERSION=15.5.35.13
ARG ZIG_V8_TAG=v0.6.4

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential ca-certificates clang curl git libglib2.0-dev \
      make pkg-config xz-utils \
 && rm -rf /var/lib/apt/lists/*

# Install Rust for the html5ever/renderer bridge in third_party/browser/src/rust.
RUN curl --fail --silent --show-error --location --retry 3 --retry-delay 2 \
      -o /tmp/rustup.sh https://sh.rustup.rs \
 && sh /tmp/rustup.sh --profile minimal -y \
 && rm -f /tmp/rustup.sh
ENV PATH="/root/.cargo/bin:${PATH}"

# Install the exact Zig release required by third_party/browser/build.zig.zon.
RUN set -eux; \
    case "${TARGETARCH:-amd64}" in \
      amd64) zig_arch=x86_64; zig_sha="${ZIG_SHA256_X86_64}" ;; \
      arm64) zig_arch=aarch64; zig_sha="${ZIG_SHA256_AARCH64}" ;; \
      *) echo "Unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl --fail --location --retry 3 --retry-delay 2 \
      -o "/tmp/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz" \
      "https://ziglang.org/download/${ZIG_VERSION}/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz"; \
    echo "${zig_sha}  /tmp/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz" | sha256sum -c -; \
    tar -xJf "/tmp/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz" -C /usr/local/lib; \
    ln -s "/usr/local/lib/zig-${zig_arch}-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig; \
    zig version

# Build the browser from the checked-out submodule.
COPY third_party/browser /src/browser
WORKDIR /src/browser

RUN set -eux; \
    case "${TARGETARCH:-amd64}" in \
      amd64) v8_arch=x86_64 ;; \
      arm64) v8_arch=aarch64 ;; \
      *) echo "Unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    mkdir -p v8; \
    curl --fail --location --retry 3 --retry-delay 2 \
      -o v8/libc_v8.a \
      "https://github.com/lightpanda-io/zig-v8-fork/releases/download/${ZIG_V8_TAG}/libc_v8_${V8_VERSION}_linux_${v8_arch}.a"

RUN zig build -Doptimize=fast \
      -Dprebuilt_v8_path=v8/libc_v8.a \
      snapshot_creator -- src/snapshot.bin

RUN zig build -Doptimize=fast \
      -Dsnapshot_path=../../snapshot.bin \
      -Dprebuilt_v8_path=v8/libc_v8.a \
      -Dorderfile=orderfile/lightpanda.ld

# Build the bundled TeX82 report engine in the same stage so the runtime does
# not need a C toolchain.
COPY bin/TeX82.c /tmp/TeX82.c
RUN mkdir -p /out && cc -std=gnu11 -O2 /tmp/TeX82.c -o /out/tex82 -lm


FROM debian:${DEBIAN_SUITE}-slim AS python-builder

ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates python3 python3-venv \
 && rm -rf /var/lib/apt/lists/*

COPY bin/requirements-mcp.txt /tmp/requirements-mcp.txt
RUN python3 -m venv /opt/inntrace-venv \
 && /opt/inntrace-venv/bin/pip install --disable-pip-version-check --no-cache-dir \
      -r /tmp/requirements-mcp.txt


FROM debian:${DEBIAN_SUITE}-slim

ARG DEBIAN_FRONTEND=noninteractive
LABEL org.opencontainers.image.title="InnTRACE" \
      org.opencontainers.image.description="Accommodation price surveys with a sandboxed Lightpanda browser"

# bubblewrap is used by bin/inntrace-browser; tini makes the shell supervisor
# behave as PID 1.  TeX Live supplies kpsewhich and cmtt10.tfm for MCP reports.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bubblewrap ca-certificates curl jq passwd procps python3 \
      ruby sqlite3 texlive-base texlive-binaries texlive-fonts-recommended \
      tini \
 && rm -rf /var/lib/apt/lists/*

RUN groupadd --system --gid 1000 inntrace \
 && useradd --system --uid 1000 --gid inntrace --home-dir /var/lib/inntrace \
      --shell /usr/sbin/nologin inntrace

COPY --from=python-builder /opt/inntrace-venv /opt/inntrace-venv
COPY . /opt/inntrace
COPY --from=browser-builder /src/browser/zig-out/bin/lightpanda \
      /opt/inntrace/third_party/browser/zig-out/bin/lightpanda
COPY --from=browser-builder /out/tex82 /opt/inntrace/bin/tex82

RUN ln -s /opt/inntrace-venv /opt/inntrace/.venv \
 && chmod 0755 \
      /opt/inntrace/bin/inntrace-agent \
      /opt/inntrace/bin/inntrace-browser \
      /opt/inntrace/bin/inntrace-harness \
      /opt/inntrace/bin/inntrace-service \
      /opt/inntrace/bin/tex82 \
      /opt/inntrace/docker/entrypoint.sh \
      /opt/inntrace/third_party/browser/zig-out/bin/lightpanda \
 && printf '%s\n' '#!/bin/sh' 'exec ruby /opt/inntrace/inntrace.rb "$@"' \
      > /usr/local/bin/inntrace \
 && printf '%s\n' '#!/bin/sh' 'exec /opt/inntrace/.venv/bin/python /opt/inntrace/bin/inntrace-harness "$@"' \
      > /usr/local/bin/inntrace-harness \
 && chmod 0755 /usr/local/bin/inntrace /usr/local/bin/inntrace-harness \
 && ln -s /opt/inntrace/third_party/browser/zig-out/bin/lightpanda /usr/local/bin/lightpanda \
 && install -d -m 0755 -o root -g root /opt/inntrace/third_party/browser/zig-out/bin \
 && install -d -m 0700 -o inntrace -g inntrace \
      /var/lib/inntrace /var/lib/inntrace/workspace /var/lib/inntrace/logs \
 && rm -rf /var/log/inntrace \
 && ln -s /var/lib/inntrace/logs /var/log/inntrace \
 && install -d -m 0755 -o root -g root /etc/inntrace

ENV INNTRACE_STATE=/var/lib/inntrace \
    INNTRACE_TOML=/var/lib/inntrace/workspace/InnTRACE.toml \
    INNTRACE_LIGHTPANDA=/opt/inntrace/third_party/browser/zig-out/bin/lightpanda \
    INNTRACE_MCP_HOST=0.0.0.0 \
    INNTRACE_MCP_ALLOWED_HOSTS='*' \
    INNTRACE_MCP_TOKEN_FILE=/var/lib/inntrace/mcp.token \
    PATH="/usr/local/bin:/opt/inntrace-venv/bin:/opt/inntrace/bin:${PATH}" \
    LANG=C.UTF-8

WORKDIR /opt/inntrace
USER inntrace

EXPOSE 8765
VOLUME ["/var/lib/inntrace"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD python3 -c 'import socket; socket.create_connection(("127.0.0.1", 8765), 3).close()'

ENTRYPOINT ["/usr/bin/tini", "--", "/opt/inntrace/docker/entrypoint.sh"]
CMD ["serve"]

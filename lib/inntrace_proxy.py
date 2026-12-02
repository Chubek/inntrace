"""Foreground reverse proxy configurations for the InnTRACE HTTP service."""

import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid

from inntrace_services import QUICK_TUNNEL_ORIGIN

PROXIES = ("cloudflared", "nginx", "caddy", "apache2")
DNS_LABEL = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
QUICK_ORIGIN = re.compile(rf"https://{DNS_LABEL}\.trycloudflare\.com")
QUICK_BANNER = re.compile(rf"\|\s*({QUICK_ORIGIN.pattern})\s*\|")
QUICK_RATE_LIMIT = re.compile(r"quick tunnel provisioning failed with status 429\b", re.IGNORECASE)
QUICK_TUNNEL_RATE_LIMITED = "rate-limited"


def read_quick_tunnel_state():
    try:
        fd = os.open(QUICK_TUNNEL_ORIGIN, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as file:
            if not stat.S_ISREG(os.fstat(file.fileno()).st_mode):
                return None
            value = file.read(128).decode("ascii").rstrip("\n")
            return value if value == QUICK_TUNNEL_RATE_LIMITED or QUICK_ORIGIN.fullmatch(value) else None
    except (OSError, UnicodeError):
        return None


def read_quick_tunnel_origin():
    state = read_quick_tunnel_state()
    return None if state == QUICK_TUNNEL_RATE_LIMITED else state


def write_quick_tunnel_state(value):
    fd, candidate = tempfile.mkstemp(dir=QUICK_TUNNEL_ORIGIN.parent, prefix=".cloudflare-origin-")
    try:
        with os.fdopen(fd, "w", encoding="ascii") as file:
            file.write(value + "\n")
        os.replace(candidate, QUICK_TUNNEL_ORIGIN)
    finally:
        Path(candidate).unlink(missing_ok=True)


def relay_quick_tunnel_output(output):
    rate_limited = False
    for line in output:
        sys.stderr.write(line)
        sys.stderr.flush()
        if match := QUICK_BANNER.search(line):
            write_quick_tunnel_state(match[1])
            rate_limited = False
        elif QUICK_RATE_LIMIT.search(line):
            write_quick_tunnel_state(QUICK_TUNNEL_RATE_LIMITED)
            rate_limited = True
    return rate_limited


def run_quick_tunnel(command):
    QUICK_TUNNEL_ORIGIN.unlink(missing_ok=True)
    stopping = False
    process = None

    def stop(*_):
        nonlocal stopping
        stopping = True
        if process is not None:
            process.terminate()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    delay = 15
    try:
        while not stopping:
            with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  encoding="utf-8", errors="replace") as process:
                try:
                    if stopping:
                        process.terminate()
                    rate_limited = relay_quick_tunnel_output(process.stdout)
                    status = process.wait()
                finally:
                    if process.poll() is None:
                        process.terminate()
            if stopping:
                break
            if not rate_limited:
                return status
            print(f"Cloudflare rate-limited Quick Tunnel provisioning (HTTP 429); retrying in {delay}s",
                  file=sys.stderr, flush=True)
            retry_at = time.monotonic() + delay
            while not stopping and (remaining := retry_at - time.monotonic()) > 0:
                time.sleep(min(remaining, 0.5))
            delay = min(delay * 2, 300)
        return 0
    finally:
        QUICK_TUNNEL_ORIGIN.unlink(missing_ok=True)


def port_number(value, label, minimum=1024):
    if type(value) is not int or not minimum <= value <= 65535:
        raise ValueError(f"{label} must be an integer in {minimum}..65535")
    return value


def mcp_port(config, deployment):
    port = deployment.get("mcp_port", config.table("mcp").get("port", 8765))
    return port_number(port, "MCP port")


class Proxy:
    def __init__(self, config, deployment):
        self.settings = config.table("proxy") | deployment.get("proxy", {})
        self.kind = self.settings.get("kind")
        self.origin = None
        self.quick_tunnel = False
        # A deployed host must explicitly be provisioned again to add/remove the daemon.
        if deployment.get("init") and "proxy" not in deployment:
            self.kind = None
        if self.kind is None:
            return
        if self.kind not in PROXIES:
            raise ValueError(f"Unknown reverse proxy: {self.kind}")
        upstream_port = mcp_port(config, deployment)
        self.upstream = f"127.0.0.1:{upstream_port}"
        if self.kind == "cloudflared":
            named = "public_origin" in deployment or any(
                key in self.settings for key in ("hostname", "tunnel", "credentials")
            )
            self.quick_tunnel = deployment.get("quick_tunnel", not named)
            if self.quick_tunnel:
                return
        self.hostname = self.settings.get("hostname", "")
        if not isinstance(self.hostname, str) or not re.fullmatch(rf"{DNS_LABEL}(?:\.{DNS_LABEL})+", self.hostname):
            raise ValueError("Set proxy.hostname to the public DNS name (without scheme or port)")
        if self.kind == "cloudflared":
            self.origin = f"https://{self.hostname}"
            tunnel = self.settings.get("tunnel")
            try:
                self.tunnel = str(uuid.UUID(str(tunnel)))
            except ValueError:
                raise ValueError("Set proxy.tunnel to a Cloudflare named tunnel UUID") from None
            self.credentials = self.file(config, "credentials")
        else:
            port = self.settings.get("port", 8443)
            self.port = port_number(port, "Proxy port")
            if self.port == upstream_port:
                raise ValueError("The proxy and MCP must use different ports")
            self.origin = f"https://{self.hostname}:{self.port}"
            self.certificate = self.file(config, "certificate")
            self.private_key = self.file(config, "private_key")
            if self.kind == "apache2":
                self.modules = self.file(config, "apache_modules", "/usr/lib/apache2/modules", directory=True)

    def file(self, config, key, default=None, *, directory=False):
        value = self.settings.get(key, default)
        if not isinstance(value, str) or not value:
            raise ValueError(f"Set proxy.{key}")
        path = (config.path.parent / value).absolute()
        if not re.fullmatch(r"[/A-Za-z0-9_.+-]+", str(path)):
            raise ValueError(f"Unsupported characters in proxy.{key}")
        if not (path.is_dir() if directory else path.is_file()):
            raise ValueError(f"proxy.{key} does not exist: {path}")
        return path

    def command(self, directory):
        binary = shutil.which(self.kind) or (shutil.which("httpd") if self.kind == "apache2" else None)
        if not binary:
            raise ValueError(f"Install {self.kind} on the target server")
        if self.kind == "cloudflared":
            path = directory / "cloudflared.yml"
            command = [binary, "--no-autoupdate", "tunnel", "--config", str(path)]
            if self.quick_tunnel:
                path.write_text("{}\n", encoding="ascii")
                return [*command, "--url", f"http://{self.upstream}", "--http-host-header", self.upstream,
                        "--metrics", "127.0.0.1:0", "--loglevel", "info"]
            path.write_text(json.dumps({
                "tunnel": self.tunnel,
                "credentials-file": str(self.credentials),
                "ingress": [
                    {"hostname": self.hostname, "service": f"http://{self.upstream}",
                     "originRequest": {"httpHostHeader": self.upstream}},
                    {"service": "http_status:404"},
                ],
            }), encoding="utf-8")
            return [*command, "run"]
        if self.kind == "nginx":
            path = directory / "nginx.conf"
            build = subprocess.run([binary, "-V"], capture_output=True, text=True, check=True).stderr
            temp_paths = "\n    ".join(f'{name}_temp_path "{directory}/{name}";'
                                      for name in ("client_body", "proxy", "fastcgi", "uwsgi", "scgi")
                                      if f"--without-http_{name}_module" not in build)
            path.write_text(f"""\
daemon off;
worker_processes 1;
error_log stderr;
pid "{directory}/nginx.pid";
lock_file "{directory}/nginx.lock";
events {{ worker_connections 128; }}
http {{
    access_log off;
    {temp_paths}
    server {{
        listen 0.0.0.0:{self.port} ssl;
        server_name {self.hostname};
        ssl_certificate "{self.certificate}";
        ssl_certificate_key "{self.private_key}";
        ssl_protocols TLSv1.2 TLSv1.3;
        client_max_body_size 4m;
        location = /mcp {{
            proxy_pass http://{self.upstream};
            proxy_http_version 1.1;
            proxy_set_header Host {self.upstream};
            proxy_buffering off;
            proxy_read_timeout 180s;
        }}
        location / {{ return 404; }}
    }}
}}
""", encoding="utf-8")
            return [binary, "-p", str(directory) + "/", "-e", "stderr", "-c", str(path)]
        if self.kind == "caddy":
            path = directory / "Caddyfile"
            path.write_text(f"""\
{{
    admin off
    auto_https off
    skip_install_trust
}}
https://{self.hostname}:{self.port} {{
    tls "{self.certificate}" "{self.private_key}"
    handle /mcp {{
        reverse_proxy {self.upstream} {{
            header_up Host {self.upstream}
            flush_interval -1
        }}
    }}
    handle {{
        respond 404
    }}
}}
""", encoding="utf-8")
            return [binary, "run", "--adapter", "caddyfile", "--config", str(path)]
        path = directory / "httpd.conf"
        static = subprocess.check_output([binary, "-l"], text=True).split()
        modules = ""
        if not any(name.startswith(("mod_mpm_", "event.", "worker.", "prefork.")) for name in static):
            modules += f'LoadModule mpm_event_module "{self.modules}/mod_mpm_event.so"\n'
        for module in ("unixd", "authz_core", "ssl", "proxy", "proxy_http", "headers"):
            if f"mod_{module}.c" not in static:
                modules += f'LoadModule {module}_module "{self.modules}/mod_{module}.so"\n'
        path.write_text(f"""\
ServerRoot "{directory}"
{modules}
User "#{os.getuid()}"
Group "#{os.getgid()}"
PidFile "{directory}/httpd.pid"
Listen 0.0.0.0:{self.port}
ServerName {self.hostname}:{self.port}
ErrorLog /dev/stderr
SSLEngine on
SSLProtocol -all +TLSv1.2 +TLSv1.3
SSLCertificateFile "{self.certificate}"
SSLCertificateKeyFile "{self.private_key}"
ProxyRequests Off
ProxyTimeout 180
ProxyPassMatch "^(/mcp)$" "http://{self.upstream}$1"
<Location "/">
    Require all denied
</Location>
<LocationMatch "^/mcp$">
    Require all granted
    RequestHeader set Host "{self.upstream}"
</LocationMatch>
""", encoding="utf-8")
        return [binary, "-f", str(path), "-DFOREGROUND"]

    def run(self, *, check=False):
        with tempfile.TemporaryDirectory(prefix="inntrace-proxy-") as work:
            command = self.command(Path(work))
            if check:
                if self.quick_tunnel:
                    return subprocess.run([command[0], "--version"], check=True).returncode
                inputs = ("credentials",) if self.kind == "cloudflared" else ("certificate", "private_key")
                for key in inputs:
                    with getattr(self, key).open("rb"):
                        pass
                if self.kind == "cloudflared":
                    check_command = command[:-1] + ["ingress", "validate"]
                elif self.kind == "caddy":
                    check_command = [command[0], "validate", *command[2:]]
                else:
                    check_command = command + ["-t"]
                return subprocess.run(check_command, check=True).returncode
            if self.quick_tunnel:
                return run_quick_tunnel(command)
            with subprocess.Popen(command) as process:
                signal.signal(signal.SIGTERM, lambda *_: process.terminate())
                signal.signal(signal.SIGINT, lambda *_: process.terminate())
                return process.wait()

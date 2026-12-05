"""MCP tools for the InnTRACE control panel."""

import argparse
import base64
import fcntl
from functools import wraps
import hmac
import json
import logging
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import textwrap
from typing import Any, Literal
from urllib.parse import urlsplit

from inntrace_config import Config, ROOT
from inntrace_proxy import mcp_port, read_quick_tunnel_origin
from inntrace_services import INSTALL, LOGS, enabled_services, load_deployment, mcp_token_file, service_command

LOGGER = logging.getLogger("inntrace.mcp")
MAX_JSON = 2 * 1024 * 1024
Dataset = Literal["competitors", "survey_properties", "legacy_properties"]
Report = Literal["status", "capacity", "audit", "attempts", "presets", "observations",
                 "history", "changes", "query", "nightly", "competitors-status"]
Service = Literal["work", "mcp", "browser", "competitors", "proxy"]
Action = Literal["start", "stop", "restart"]


def run_command(command, *, environment=None, cwd=None, timeout=90, check=True):
    with tempfile.TemporaryFile() as output:
        result = subprocess.run(command, env=environment, cwd=cwd, timeout=timeout, check=False,
                                stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
        if result.returncode and check:
            output.seek(max(0, output.tell() - 2048))
            message = output.read().decode("utf-8", errors="replace").strip()
            raise RuntimeError(message or f"Command exited with status {result.returncode}")
        if output.tell() > MAX_JSON:
            raise ValueError("Command output exceeded 2 MiB; narrow the report")
        output.seek(0)
        return result.returncode, output.read().decode("utf-8", errors="replace")


def read_json(path, default=None):
    try:
        with path.open("rb") as file:
            data = file.read(MAX_JSON + 1)
    except FileNotFoundError:
        if default is not None:
            return default
        raise
    if len(data) > MAX_JSON:
        raise ValueError("Dataset exceeded 2 MiB")
    result = json.loads(data)
    if not isinstance(result, dict):
        raise ValueError("Dataset must be a JSON object")
    return result


class Panel:
    def __init__(self, config, deployment):
        self.config = config
        self.deployment = deployment
        self.environment = config.environment() | config.ruby_overrides()
        if config.path.is_file():
            self.environment["INNTRACE_TOML"] = str(config.path)

    def ruby(self, command, *args, **overrides):
        env = self.environment | overrides
        with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as diagnostics:
            result = subprocess.run(["ruby", str(ROOT / "inntrace.rb"), command, *args], env=env,
                                    timeout=90, stdin=subprocess.DEVNULL, stdout=output, stderr=diagnostics)
            if result.returncode:
                diagnostics.seek(max(0, diagnostics.tell() - 2048))
                error = diagnostics.read().decode("utf-8", errors="replace").strip()
                raise RuntimeError(error or f"{command} exited with status {result.returncode}")
            if output.tell() > MAX_JSON:
                raise ValueError("Report exceeded 2 MiB; narrow the report")
            output.seek(0)
            return output.read().decode("utf-8")

    def dataset(self, name):
        env = self.environment
        base = self.config.path.parent
        if name == "competitors":
            return Path(env.get("INNTRACE_COMPETITORS", base / "competitors.json")), "INNTRACE_COMPETITORS"
        if name == "survey_properties":
            if "INNTRACE_CONFIG" not in env:
                raise ValueError("Set paths.survey or INNTRACE_CONFIG to manage survey properties")
            return Path(env["INNTRACE_CONFIG"]), "INNTRACE_CONFIG"
        if env.get("INNTRACE_CONFIG"):
            raise ValueError("The multi-provider survey is active; use survey_properties")
        if "INNTRACE_PROPERTIES" not in env and env.get("INNTRACE_PROVIDER", "demo") == "demo":
            raise ValueError("Set paths.properties or INNTRACE_PROPERTIES to edit the legacy dataset")
        return Path(env.get("INNTRACE_PROPERTIES", base / "properties.json")), "INNTRACE_PROPERTIES"

    def entries(self, name, key=None):
        path, _ = self.dataset(name)
        data = read_json(path, {} if name == "competitors" else None)
        entries = data["properties"] if name == "survey_properties" else data
        if not isinstance(entries, dict):
            raise ValueError("Properties must be a JSON object")
        return {"entries": entries} if key is None else {"key": key, "value": entries[key]}

    def edit(self, name, key, value, *, remove=False):
        if not 1 <= len(key.encode("utf-8")) <= 512 or any(ord(char) < 32 or ord(char) == 127 for char in key):
            raise ValueError("Supply a nonempty property key of at most 512 bytes without control characters")
        path, setting = self.dataset(name)
        # Use the same lock for alternate paths to the same file.
        path = path.resolve()
        lock_path = path.with_name(f".{path.name}.inntrace.lock")
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            data = read_json(path, {} if name == "competitors" else None)
            entries = data["properties"] if name == "survey_properties" else data
            if not isinstance(entries, dict):
                raise ValueError("Properties must be a JSON object")
            if remove:
                if key not in entries:
                    raise ValueError(f"No entry for {key}")
                del entries[key]
            else:
                entries[key] = value
            encoded = (json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + "\n").encode()
            if len(encoded) > MAX_JSON:
                raise ValueError("Dataset exceeded 2 MiB")
            fd, candidate = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
            try:
                with os.fdopen(fd, "wb") as file:
                    if path.exists():
                        os.fchmod(file.fileno(), stat.S_IMODE(path.stat().st_mode) & 0o666)
                    file.write(encoded)
                    file.flush()
                    os.fsync(file.fileno())
                command = "competitors-validate" if name == "competitors" else "validate"
                self.ruby(command, **{setting: candidate})
                os.replace(candidate, path)
                dirfd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    os.fsync(dirfd)
                finally:
                    os.close(dirfd)
            finally:
                Path(candidate).unlink(missing_ok=True)
        LOGGER.info("Dataset %s: %s entry", name, "removed" if remove else "saved")
        service = "competitors" if name == "competitors" else "work"
        return {"dataset": name, "key": key, "removed": remove, "restart_to_apply": service}

    def report(self, command, arguments):
        if len(arguments) > 250 or any(len(arg.encode()) > 512 or "\0" in arg for arg in arguments):
            raise ValueError("Use up to 250 report arguments of at most 512 bytes each")
        return json.loads(self.ruby(command, *arguments))

    def tex_dvi(self, source, directory):
        engine = self.config.path_value("mcp", "tex_engine", ROOT / "bin" / "tex82")
        if not os.access(engine, os.X_OK):
            raise ValueError("Build bin/TeX82.c into bin/tex82 or set mcp.tex_engine")
        data = ROOT / "bin" / "data"
        data = data if data.is_dir() else None
        fonts = self.config.path_value("mcp", "tex_fonts")
        if not fonts and data and (data / "cmtt10.tfm").is_file():
            fonts = data
        if not fonts and shutil.which("kpsewhich"):
            code, path = run_command(["kpsewhich", "cmtt10.tfm"], check=False)
            if code == 0 and path.strip():
                fonts = Path(path.strip()).parent
        if not fonts or not (fonts / "cmtt10.tfm").is_file():
            raise ValueError("Set mcp.tex_fonts to the directory containing cmtt10.tfm")
        (directory / "report.tex").write_text(source, encoding="ascii")
        fonts_paths = [str(fonts)]
        if data:
            fonts_paths.append(str(data))
        inputs_paths = [str(directory)]
        formats_paths = []
        if data:
            inputs_paths.append(str(data))
            formats_paths.append(str(data))
        formats_paths.append(str(directory))
        env = {
            "TEXFONTS": ":".join(dict.fromkeys(fonts_paths)),
            "TEXINPUTS": ":".join(dict.fromkeys(inputs_paths)),
            "TEXFORMATS": ":".join(dict.fromkeys(formats_paths)),
        }
        run_command([str(engine), "report.tex"], environment=env, cwd=directory, timeout=20)
        with (directory / "report.dvi").open("rb") as file:
            data = file.read(MAX_JSON + 1)
        if len(data) > MAX_JSON:
            raise ValueError("TeX82 output exceeded 2 MiB")
        return data


def tex_source(command, report):
    # Feed only generated plain TeX to TeX82. Escape every active/special input character.
    escapes = {char: rf"\char{ord(char)}{{}}" for char in r"\{}$&#^_%~"}
    escapes[" "] = r"\ "

    def safe(line):
        parts = [escapes.get(char, char) for char in line]
        # TeX82's input buffer holds 500 bytes per physical line, including escape sequences.
        return "%\n".join("".join(parts[index:index + 38]) for index in range(0, len(parts), 38))

    lines = [f"InnTRACE report: {command}", ""]
    report_lines = json.dumps(report, ensure_ascii=True, indent=2).splitlines()
    for line in report_lines:
        lines.extend(textwrap.wrap(line, width=76, drop_whitespace=False) or [""])
        if len(lines) > 520:
            lines = lines[:519] + ["[Report truncated; narrow the query or use the JSON report.]"]
            break
    pages = []
    for start in range(0, len(lines), 48):
        page = "\n".join(rf"\hbox{{\strutbox {safe(line)}}}" for line in lines[start:start + 48])
        pages.append(f"\\shipout\\vbox{{\n{page}\n}}")
    preamble = r"""\catcode123=1
\catcode125=2
\catcode37=14
\font\reportfont=cmtt10
\reportfont
\def\strutbox{\vrule height8pt depth3pt width0pt }
"""
    return preamble + "\n".join(pages) + "\n\\end\n"


def build_server(panel, port, public_origin=None, *, host="127.0.0.1", allowed_hosts=None,
                 allowed_origins=None):
    from anyio import to_thread
    from mcp import types
    from mcp.server.fastmcp import FastMCP
    from mcp.server.transport_security import TransportSecuritySettings

    host = host or "127.0.0.1"

    def host_port(name):
        return f"[{name}]:{port}" if ":" in name else f"{name}:{port}"

    hosts = list(dict.fromkeys((host_port("127.0.0.1"), host_port("localhost"), host_port(host))))
    origins = [f"http://{name}" for name in hosts]
    if public_origin:
        origins.append(public_origin)
        hosts.append(urlsplit(public_origin).netloc)
    if allowed_hosts:
        hosts = allowed_hosts
    if allowed_origins:
        origins = allowed_origins
    # A wildcard is an explicit request to rely on the bearer token alone.  It
    # is useful behind a container port mapping, where the external Host is
    # not known when the process starts.
    dns_rebinding = "*" not in hosts and "*" not in origins
    server = FastMCP("InnTRACE", json_response=True, stateless_http=True, transport_security=TransportSecuritySettings(
        enable_dns_rebinding_protection=dns_rebinding, allowed_hosts=hosts, allowed_origins=origins))

    def background_tool(**options):
        def register(function):
            @wraps(function)
            async def wrapped(*args, **kwargs):
                return await to_thread.run_sync(lambda: function(*args, **kwargs))

            return server.tool(**options)(wrapped)

        return register

    @background_tool()
    def report(command: Report, arguments: list[str] | None = None) -> dict[str, Any]:
        """Run an existing read-only report. Use Ruby CLI argument order and YYYY-MM-DD dates."""
        return {"command": command, "data": panel.report(command, arguments or [])}

    @background_tool(structured_output=False)
    def tex_report(command: Report, arguments: list[str] | None = None, compile_dvi: bool = True):
        """Return a TeX report source file and, by default, a DVI compiled with TeX82."""
        source = tex_source(command, panel.report(command, arguments or []))
        content = [types.EmbeddedResource(type="resource", resource=types.TextResourceContents(
            uri="inntrace://reports/report.tex", mimeType="application/x-tex", text=source))]
        if compile_dvi:
            with tempfile.TemporaryDirectory(prefix="inntrace-tex-") as work:
                try:
                    binary = panel.tex_dvi(source, Path(work))
                except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
                    content.append(types.TextContent(type="text", text=f"TeX source attached; DVI failed: {error}"))
                else:
                    content.append(types.EmbeddedResource(type="resource", resource=types.BlobResourceContents(
                        uri="inntrace://reports/report.dvi", mimeType="application/x-dvi",
                        blob=base64.b64encode(binary).decode("ascii"))))
        return content

    @background_tool()
    def dataset_list(dataset: Dataset, key: str | None = None) -> dict[str, Any]:
        """Read a configured dataset, or one property by key."""
        return panel.entries(dataset, key)

    @background_tool()
    def dataset_put(dataset: Dataset, key: str, value: str | list[str] | dict[str, str]) -> dict[str, Any]:
        """Add or replace a property. Use a URL/list for competitors, a provider-to-ID object for survey, or an ID for legacy."""
        if dataset == "legacy_properties" and not isinstance(value, str):
            raise ValueError("A legacy listing ID must be a string")
        return panel.edit(dataset, key, value)

    @background_tool()
    def dataset_remove(dataset: Dataset, key: str) -> dict[str, Any]:
        """Remove a property from a configured dataset. Stored observations are retained."""
        return panel.edit(dataset, key, None, remove=True)

    @background_tool()
    def diagnostics() -> dict[str, Any]:
        """Check configuration, SQLite file availability, and managed daemon state."""
        checks = {}
        for command in ("validate", "competitors-validate"):
            try:
                checks[command] = {"ok": True, "detail": panel.ruby(command).strip()}
            except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
                checks[command] = {"ok": False, "detail": str(error)}
        databases = {}
        for name, setting, default in (
            ("survey", "INNTRACE_DB", panel.environment.get("INNTRACE_DB") or Config.default_database(panel.environment)),
            ("competitors", "INNTRACE_COMPETITOR_DB", "competitors-fixture.sqlite3"
             if panel.environment.get("INNTRACE_BROWSER_MODE") == "fixture" else "competitors.sqlite3"),
        ):
            path = Path(panel.environment.get(setting, ROOT / default))
            databases[name] = {"exists": path.is_file(), "path": str(path)}
        return {"configuration": checks, "databases": databases,
                "services": {service: state(service) for service in enabled_services(panel.deployment)}}

    def state(service):
        action = "is-active" if panel.deployment.get("init") == "systemd" else "status"
        code, output = run_command(service_command(panel.deployment, service, action), check=False, timeout=10)
        return {"running": code == 0, "detail": output.strip()}

    @background_tool()
    def service_status(service: Service) -> dict[str, Any]:
        """Get the current state of a managed daemon."""
        return state(service)

    @background_tool()
    def service_control(service: Literal["work", "browser", "competitors"], action: Action) -> dict[str, Any]:
        """Start, stop or restart a collector or browser daemon via the installed init manager."""
        command = service_command(panel.deployment, service, action)
        with (INSTALL / ".deploy.lock").open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                raise ValueError("Deployment is in progress; retry after it completes") from None
            LOGGER.info("Service %s: %s requested", service, action)
            run_command(command, timeout=120)
            return state(service)

    @background_tool()
    def logs(service: Service, lines: int = 50) -> dict[str, Any]:
        """Return up to 500 recent lines from a managed daemon's log."""
        service_command(panel.deployment, service, "status")
        if not 1 <= lines <= 500:
            raise ValueError("lines must be between 1 and 500")
        with (LOGS / f"{service}.log").open("rb") as file:
            size = file.seek(0, os.SEEK_END)
            file.seek(max(0, size - 256 * 1024))
            if size > 256 * 1024:
                file.readline()
            content = file.read(256 * 1024).decode("utf-8", errors="replace")
        return {"service": service, "lines": content.splitlines()[-lines:]}

    return server


def serve_http(server, port, token, *, quick_tunnel=False, host="127.0.0.1"):
    import uvicorn
    from starlette.responses import Response

    app = server.streamable_http_app()
    expected = f"Bearer {token}".encode("ascii")

    async def authenticated(scope, receive, send):
        if scope["type"] == "http":
            headers = dict(scope["headers"])
            if not hmac.compare_digest(headers.get(b"authorization", b""), expected):
                response = Response(status_code=401, headers={"WWW-Authenticate": "Bearer"})
                await response(scope, receive, send)
                return

            if quick_tunnel and (origin := read_quick_tunnel_origin()):
                # Admit only the current Cloudflare hostname through the SDK's loopback checks.
                allowed = {b"host": urlsplit(origin).netloc.encode("ascii"), b"origin": origin.encode("ascii")}
                local = {b"host": f"127.0.0.1:{port}".encode("ascii"),
                         b"origin": f"http://127.0.0.1:{port}".encode("ascii")}
                scope = {**scope, "headers": [
                    (key, local[key] if value == allowed.get(key) else value) for key, value in scope["headers"]
                ]}

            async def no_cache(message):
                if message["type"] == "http.response.start":
                    message["headers"].append((b"cache-control", b"no-store"))
                await send(message)

            await app(scope, receive, no_cache)
            return
        await app(scope, receive, send)

    uvicorn.run(authenticated, host=host, port=port, proxy_headers=False)


def main():
    parser = argparse.ArgumentParser(description="InnTRACE MCP control panel (stdio or authenticated HTTP).")
    parser.add_argument("--config", type=Path, help="override INNTRACE_TOML for standalone operation")
    parser.add_argument("--http", action="store_true", help="serve Streamable HTTP at /mcp")
    parser.add_argument("--check", action="store_true", help="validate MCP configuration and exit")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    os.umask(0o077)
    try:
        config = Config(args.config)
        deployment = load_deployment()
        port = mcp_port(config, deployment)
        panel = Panel(config, deployment)
        host = os.environ.get("INNTRACE_MCP_HOST", "127.0.0.1")
        if not host or any(char.isspace() or char in "/\\" for char in host):
            raise ValueError("INNTRACE_MCP_HOST must be an IP address or hostname")

        def split(name):
            value = os.environ.get(name)
            return [item.strip() for item in value.split(",") if item.strip()] if value else None

        public_origin = os.environ.get("INNTRACE_MCP_PUBLIC_ORIGIN") or deployment.get("public_origin")
        server = build_server(panel, port, public_origin, host=host,
                              allowed_hosts=split("INNTRACE_MCP_ALLOWED_HOSTS"),
                              allowed_origins=split("INNTRACE_MCP_ALLOWED_ORIGINS"))
        if args.http:
            token = os.environ.get("INNTRACE_MCP_TOKEN")
            if not token:
                token_path = os.environ.get("INNTRACE_MCP_TOKEN_FILE")
                path = Path(token_path) if token_path else mcp_token_file(config, deployment)
                token = path.read_text(encoding="ascii").strip() if path else ""
            if not token.isascii() or not 32 <= len(token) <= 512 or any(not 33 <= ord(c) <= 126 for c in token):
                raise ValueError("HTTP needs a 32–512 character ASCII bearer token without spaces")
            if not args.check:
                serve_http(server, port, token, quick_tunnel=deployment.get("quick_tunnel", False), host=host)
        elif not args.check:
            server.run(transport="stdio")
    except ModuleNotFoundError as error:
        if error.name != "mcp":
            raise
        parser.exit(1, "Install the MCP dependencies from bin/requirements-mcp.txt.\n")
    except (OSError, ValueError) as error:
        parser.exit(1, f"InnTRACE MCP: {error}\n")

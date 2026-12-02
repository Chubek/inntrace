#!/usr/bin/env python3
"""Package InnTRACE and install a release on a Linux host."""

import argparse
from contextlib import contextmanager
import fcntl
import getpass
import grp
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / "lib"))

from inntrace_config import Config, DATA_FILES
from inntrace_proxy import PROXIES, QUICK_TUNNEL_RATE_LIMITED, Proxy, mcp_port, port_number, read_quick_tunnel_state
from inntrace_services import (
    ACTIONS, ACTION_SERVICES, CURRENT, DEPLOYMENT_FILE, ETC, INSTALL, LOGS, QUICK_TUNNEL_ORIGIN, STATE,
    enabled_services, mcp_token_file,
)

USER = "inntrace"
WORKSPACE = STATE / "workspace"
TOML = WORKSPACE / "InnTRACE.toml"
TOKEN = ETC / "mcp.token"
CONFIG_INPUTS = ("mcp_port", "token_file", "lightpanda")
REMOTE_PATH = "/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin"
SOURCE = ("inntrace.rb", "lib", "sql", "bin", "docs", "test", "third_party", "README.md",
          "InnTRACE.toml.example", "properties.example.json", "competitors.example.json", "trace.example.json")
RUBY_GEMS = {
    "net/http": "net-http", "bigdecimal": "bigdecimal", "json": "json", "date": "date", "time": "time",
    "zlib": "zlib", "stringio": "stringio", "open3": "open3", "tmpdir": "tmpdir", "digest": "digest",
    "fileutils": "fileutils", "fiddle": "fiddle", "securerandom": "securerandom",
}


def command_path(name):
    value = shutil.which(name)
    if not value:
        raise ValueError(f"Required command not found: {name}")
    return value


def target_address(destination):
    user, separator, host = destination.partition("@")
    if not separator or not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]*", user):
        raise ValueError("Target must be user@ip or user@hostname")
    if host.startswith("[") and host.endswith("]"):
        host = host[1:-1]
    try:
        ipaddress.ip_address(host)
    except ValueError:
        if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.-]*", host):
            raise ValueError("Invalid target IP address or hostname") from None
    return user, host


def package(path, config, settings):
    def source_file(member):
        parts = Path(member.name).parts
        excluded = {".git", "__pycache__", ".venv", ".zig-cache", "zig-out"}
        if excluded.intersection(parts) or member.name.endswith("/tex82"):
            return None
        member.mode = 0o755 if member.isdir() or member.mode & 0o111 else 0o644
        return member

    with tarfile.open(path, "w:gz", compresslevel=3, dereference=False) as archive:
        for item in SOURCE:
            archive.add(root / item, arcname=f"source/{item}", filter=source_file)
        if config.path.is_file():
            archive.add(config.path.resolve(), arcname="seed/InnTRACE.toml")
            for key in DATA_FILES:
                configured = config.table("paths").get(key)
                if configured is None:
                    continue
                source = config.path_value("paths", key)
                relative = Path(configured)
                if relative.is_absolute():
                    continue
                if ".." in relative.parts or relative == Path("InnTRACE.toml"):
                    raise ValueError(f"paths.{key} must stay inside the configuration directory to be uploaded")
                if source.is_file():
                    archive.add(source.resolve(), arcname=f"seed/{relative}")
        with tempfile.TemporaryDirectory() as work:
            file = Path(work) / "settings.json"
            file.write_text(json.dumps(settings), encoding="utf-8")
            archive.add(file, arcname="settings.json")


def deploy(args):
    user, host = target_address(args.destination)
    if args.port is not None:
        port_number(args.port, "Transport port", minimum=1)
    if args.mcp_port is not None:
        port_number(args.mcp_port, "MCP port")
    if args.proxy_port is not None:
        port_number(args.proxy_port, "Proxy port")
    for path in (args.lightpanda, args.token_file):
        if path and not Path(path).is_absolute():
            raise ValueError(f"Supply an absolute path on the remote server: {path}")
    config = Config(args.config)
    proxy = {key: value for key, value in {
        "kind": args.proxy, "hostname": args.proxy_host, "port": args.proxy_port,
        "certificate": args.proxy_cert, "private_key": args.proxy_key, "tunnel": args.cloudflare_tunnel,
        "credentials": args.cloudflare_credentials, "apache_modules": args.apache_modules,
    }.items() if value is not None}
    settings = {key: getattr(args, key) for key in CONFIG_INPUTS if getattr(args, key) is not None}
    settings.update(init=args.init, proxy_options=proxy)
    if not (root / "bin/TeX82.c").is_file():
        raise ValueError("The deployment needs bin/TeX82.c to build the report engine")
    temp = os.environ.get("TMPDIR")
    with tempfile.TemporaryDirectory(prefix="inntrace-deploy-", dir=temp) as work:
        archive = Path(work) / "inntrace.tar.gz"
        package(archive, config, settings)
        with archive.open("rb") as file:
            digest = hashlib.file_digest(file, "sha256").hexdigest()
        install = (
            f'printf "%s  %s\\n" {digest} "$stage/payload" | sha256sum -c && '
            'mkdir "$stage/package" && tar -xpzf "$stage/payload" --no-same-owner -C "$stage/package" && '
            'if [ "$(id -u)" -eq 0 ]; then '
            'python3 "$stage/package/source/bin/deploy.py" --install "$stage/package"; '
            'else sudo -n -- python3 "$stage/package/source/bin/deploy.py" --install "$stage/package"; fi'
        )
        setup = "umask 077; stage=$(mktemp -d) && trap 'rm -rf -- \"$stage\"' EXIT"
        if args.transport == "ssh":
            remote = f'set -eu; {setup}; cat > "$stage/payload"; {install}'
            with archive.open("rb") as file:
                status = subprocess.run(["ssh", "-T", "-p", str(args.port or 22), "-l", user, "--", host, remote],
                                        stdin=file).returncode
        else:
            if not sys.stdin.isatty():
                raise ValueError("Telnet deployment needs a terminal for the remote login password")
            command_path("telnet")
            command_path("expect")
            password = getpass.getpass(f"Telnet password for {user}@{host} (sent in cleartext): ")
            status = subprocess.run(["expect", str(root / "bin/deploy-telnet.exp"), host, str(args.port or 23),
                                     user, str(archive), setup, install, secrets.token_hex(16)],
                                    env=os.environ | {"INNTRACE_TELNET_PASSWORD": password}).returncode
        if status:
            raise ValueError(f"{args.transport.upper()} deployment failed (exit status {status})")


def run(args, **options):
    return subprocess.run([str(arg) for arg in args], check=True, **options)


def as_service(args, **options):
    return run(["runuser", "-u", USER, "--", *args], **options)


def verify_prerequisites(init, previous):
    for name in ("ruby", "sqlite3", "cc", "sudo", "visudo", "runuser", "flock"):
        command_path(name)
    run(["ruby", "-e", 'abort "Ruby 3.1+ is required" if RUBY_VERSION.split(".").first(2).map(&:to_i).then { |v| (v <=> [3, 1]) < 0 }'])
    result = run(["sqlite3", ":memory:", "SELECT sqlite_version(), json_valid('{}');"],
                 capture_output=True, text=True).stdout.strip()
    version, json_support = result.split("|")
    if tuple(map(int, version.split("."))) < (3, 38, 0) or json_support != "1":
        raise ValueError("SQLite 3.38+ with JSON support is required")
    if run(["stat", "-f", "-c", "%T", "/dev/shm"], capture_output=True, text=True).stdout.strip() != "tmpfs":
        raise ValueError("/dev/shm must be mounted as tmpfs")
    if previous.get("init", init) != init:
        raise ValueError("Init manager differs from the existing installation; remove the old service registration first")
    if init == "systemd":
        command_path("systemctl")
        if not Path("/run/systemd/system").is_dir():
            raise ValueError("systemd is not running on this target; select the target's active init manager")
    else:
        usage = run([command_path("start-stop-daemon"), "--help"], capture_output=True, text=True).stdout
        if not all(option in usage for option in ("--status", "--no-close", "--chdir", "--make-pidfile")):
            raise ValueError("SysV mode requires the dpkg version of start-stop-daemon")
        if not (shutil.which("update-rc.d") or shutil.which("chkconfig")):
            raise ValueError("SysV mode requires update-rc.d or chkconfig")
        if Path("/run/systemd/system").is_dir():
            raise ValueError("This host is running systemd; use --systemd")


def install_ruby_gems(release):
    probe = """
      ARGV.each do |library|
        begin
          require library
        rescue LoadError
          puts library
        end
      end
    """
    result = as_service(["ruby", "-e", probe, *RUBY_GEMS], capture_output=True, text=True)
    missing = [RUBY_GEMS[library] for library in result.stdout.splitlines()]
    if missing:
        run([command_path("gem"), "install", "--no-document", "--install-dir", release / ".gems", *missing])


def create_paths():
    try:
        account = pwd.getpwnam(USER)
    except KeyError:
        if not any(group.gr_name == USER for group in grp.getgrall()):
            run(["groupadd", "--system", USER])
        run(["useradd", "--system", "--gid", USER, "--home-dir", WORKSPACE, "--shell", "/usr/sbin/nologin", USER])
        account = pwd.getpwnam(USER)
    group = grp.getgrnam(USER)
    if account.pw_uid == 0 or account.pw_gid != group.gr_gid:
        raise ValueError("The inntrace service account must be unprivileged with primary group inntrace")
    for path in (STATE, ETC, LOGS):
        run(["install", "-d", "-m", "0750", "-o", "root", "-g", USER, path])
    run(["install", "-d", "-m", "0700", "-o", USER, "-g", USER, WORKSPACE])
    for path, data in ((TOKEN, secrets.token_urlsafe(48) + "\n"), (ETC / "credentials.env", "")):
        if not path.exists():
            write_admin_file(path, data, 0o640, group.gr_gid)


def write_admin_file(path, data, mode=0o644, gid=0):
    fd, temp = tempfile.mkstemp(prefix=".inntrace-", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as file:
            os.fchmod(file.fileno(), mode)
            os.fchown(file.fileno(), 0, gid)
            file.write(data)
        os.replace(temp, path)
    finally:
        Path(temp).unlink(missing_ok=True)


def seed(directory):
    if os.getuid() != pwd.getpwnam(USER).pw_uid:
        raise ValueError("Seeding runs as the service user")
    os.umask(0o077)
    for source in sorted(directory.rglob("*")):
        path = WORKSPACE / source.relative_to(directory)
        if source.is_file():
            path.parent.mkdir(parents=True, exist_ok=True)
            try:
                with path.open("xb") as file:
                    file.write(source.read_bytes())
            except FileExistsError:
                pass
    if not TOML.exists():
        shutil.copyfile(root / "InnTRACE.toml.example", TOML)
    config = Config(TOML)
    path = config.path_value("paths", "competitors", "competitors.json")
    if not path.exists() and path.resolve() == WORKSPACE / "competitors.json":
        path.write_text("{}\n", encoding="utf-8")


def settings_for(config, incoming, previous):
    settings = {key: previous[key] for key in CONFIG_INPUTS if key in previous}
    settings.update({key: incoming[key] for key in CONFIG_INPUTS if key in incoming})
    settings.update(init=incoming["init"], sudo=command_path("sudo"))
    if settings["init"] == "systemd":
        settings["systemctl"] = command_path("systemctl")
    mcp_port(config, settings)
    lightpanda = settings.get("lightpanda")
    if lightpanda:
        if not Path(lightpanda).is_file() or not os.access(lightpanda, os.X_OK):
            raise ValueError(f"Lightpanda is not executable on the target: {lightpanda}")
        command_path("bwrap")
        settings["lightpanda"] = str(Path(lightpanda).resolve())
    options = previous.get("proxy_options", {})
    incoming_proxy = incoming["proxy_options"]
    if "kind" in incoming_proxy and incoming_proxy["kind"] != previous.get("proxy", {}).get("kind"):
        options = {}
    options = options | incoming_proxy
    settings["proxy_options"] = options
    kind = options.get("kind", config.table("proxy").get("kind"))
    if kind and kind != "none":
        settings["proxy"] = options | {"kind": kind}
        proxy = Proxy(config, settings)
        if proxy.quick_tunnel:
            settings["quick_tunnel"] = True
        else:
            settings["public_origin"] = proxy.origin
    return settings


def unit_text(service):
    dependencies = {"proxy": "mcp", "competitors": "browser"}
    after = "After=network-online.target\nWants=network-online.target"
    if service in dependencies:
        dependency = f"inntrace-{dependencies[service]}.service"
        after += f"\nAfter={dependency}\nWants={dependency}"
    return f"""\
[Unit]
Description=InnTRACE {service}
{after}

[Service]
User={USER}
Group={USER}
WorkingDirectory={WORKSPACE}
ExecStart={CURRENT}/bin/inntrace-service {service}
Environment=PATH={REMOTE_PATH}
UMask=0077
Restart=on-failure
RestartSec=5
TimeoutStopSec=60
StandardOutput=append:{LOGS}/{service}.log
StandardError=inherit

[Install]
WantedBy=multi-user.target
"""


def init_text(service):
    extra = {"proxy": " inntrace-mcp", "competitors": " inntrace-browser"}.get(service, "")
    return f"""\
#!/bin/sh
### BEGIN INIT INFO
# Provides:          inntrace-{service}
# Required-Start:    $remote_fs $network{extra}
# Required-Stop:     $remote_fs $network{extra}
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: InnTRACE {service}
### END INIT INFO
exec {CURRENT}/bin/inntrace-init {service} "$@"
"""


def manager(settings, action, service, *, check=True):
    unit = f"inntrace-{service}"
    if settings["init"] == "systemd":
        args = [settings["systemctl"], action, f"{unit}.service"]
    elif action in ("enable", "disable"):
        if shutil.which("update-rc.d"):
            args = ["update-rc.d", "-f", unit, "remove"] if action == "disable" else ["update-rc.d", unit, "defaults"]
        else:
            args = ["chkconfig", "--del" if action == "disable" else "--add", unit]
    else:
        args = [f"/etc/init.d/{unit}", action]
    try:
        return subprocess.run(args, check=check)
    except FileNotFoundError:
        if check:
            raise


def service_files(settings, old):
    systemd = settings["init"] == "systemd"
    directory = Path("/etc/systemd/system" if systemd else "/etc/init.d")
    suffix = ".service" if systemd else ""
    for service in reversed(enabled_services(old)):
        if service not in enabled_services(settings):
            manager(old, "disable", service, check=False)
            (directory / f"inntrace-{service}{suffix}").unlink(missing_ok=True)
    entries = []
    for service in enabled_services(settings):
        path = directory / f"inntrace-{service}{suffix}"
        write_admin_file(path, unit_text(service) if systemd else init_text(service),
                         mode=0o644 if systemd else 0o755)
        log = LOGS / f"{service}.log"
        if not log.exists():
            run(["install", "-m", "0640", "-o", USER, "-g", USER, "/dev/null", log])
        if service in ACTION_SERVICES:
            executable = settings["systemctl"] if systemd else str(path)
            entries.extend(f"{executable} {action}{' ' + path.name if systemd else ''}" for action in ACTIONS)
    sudoers = Path("/etc/sudoers.d/inntrace")
    if entries:
        with tempfile.TemporaryDirectory() as work:
            rules = Path(work) / "sudoers"
            rules.write_text(f"{USER} ALL=(root) NOPASSWD: {', '.join(entries)}\n", encoding="ascii")
            run(["visudo", "-cf", rules])
            write_admin_file(sudoers, rules.read_text(encoding="ascii"), mode=0o440)
    else:
        sudoers.unlink(missing_ok=True)
    if systemd:
        run([settings["systemctl"], "daemon-reload"])
    for service in enabled_services(settings):
        manager(settings, "enable", service)


def verify_started(settings, config):
    port = mcp_port(config, settings)
    proxy = Proxy(config, settings)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    for _ in range(20):
        try:
            with opener.open(f"http://127.0.0.1:{port}/mcp", timeout=1):
                pass
        except urllib.error.HTTPError as error:
            if error.code == 401:
                break
        except (OSError, urllib.error.URLError):
            pass
        time.sleep(0.5)
    else:
        raise ValueError(f"MCP did not become ready on 127.0.0.1:{port}; see {LOGS / 'mcp.log'}")
    if proxy.kind and proxy.kind != "cloudflared":
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        # Verify the local route with its SNI; the public client verifies the certificate chain.
        tls.check_hostname = False
        tls.verify_mode = ssl.CERT_NONE
        request = f"GET /mcp HTTP/1.1\r\nHost: {proxy.hostname}:{proxy.port}\r\nConnection: close\r\n\r\n".encode("ascii")
        for _ in range(20):
            try:
                with socket.create_connection(("127.0.0.1", proxy.port), timeout=1) as tcp:
                    with tls.wrap_socket(tcp, server_hostname=proxy.hostname) as connection:
                        connection.sendall(request)
                        with connection.makefile("rb") as response:
                            if response.readline(128).split()[1:2] == [b"401"]:
                                break
            except OSError:
                pass
            time.sleep(0.5)
        else:
            raise ValueError(f"{proxy.kind} did not forward /mcp on port {proxy.port}; see {LOGS / 'proxy.log'}")
    action = "is-active" if settings["init"] == "systemd" else "status"
    for service in enabled_services(settings):
        if manager(settings, action, service, check=False).returncode:
            raise ValueError(f"inntrace-{service} is not running; see {LOGS / (service + '.log')}")
    if proxy.quick_tunnel:
        deadline = time.monotonic() + 45
        while True:
            state = read_quick_tunnel_state()
            if state is not None and state != QUICK_TUNNEL_RATE_LIMITED:
                return state
            if time.monotonic() >= deadline:
                if state == QUICK_TUNNEL_RATE_LIMITED:
                    return None
                raise ValueError(f"cloudflared did not announce a Quick Tunnel URL; see {LOGS / 'proxy.log'}")
            time.sleep(0.5)
    return proxy.origin or f"http://127.0.0.1:{port}"


@contextmanager
def release_directory():
    release = Path(tempfile.mkdtemp(prefix="release-", dir=INSTALL))
    release.chmod(0o755)
    try:
        yield release
    finally:
        if not CURRENT.is_symlink() or CURRENT.resolve() != release:
            shutil.rmtree(release)


def activate(release, settings):
    pending = INSTALL / f".current-{secrets.token_hex(8)}"
    pending.symlink_to(release)
    try:
        pending.replace(CURRENT)
    finally:
        pending.unlink(missing_ok=True)
    write_admin_file(DEPLOYMENT_FILE, json.dumps(settings) + "\n")


def install(package_dir):
    if os.geteuid() != 0:
        raise ValueError("The installer needs root or passwordless sudo on the target")
    os.environ["PATH"] = REMOTE_PATH
    os.umask(0o022)
    INSTALL.mkdir(mode=0o755, exist_ok=True)
    with (INSTALL / ".deploy.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        incoming = json.loads((package_dir / "settings.json").read_text(encoding="utf-8"))
        previous = json.loads(DEPLOYMENT_FILE.read_text(encoding="utf-8")) if DEPLOYMENT_FILE.exists() else {}
        old_release = CURRENT.resolve() if CURRENT.is_symlink() else None
        verify_prerequisites(incoming["init"], previous)
        create_paths()
        with release_directory() as release:
            shutil.copytree(package_dir / "source", release, dirs_exist_ok=True, symlinks=True)
            release.chmod(0o755)
            if not previous:
                seed_source = release / ".seed"
                if (package_dir / "seed").is_dir():
                    shutil.copytree(package_dir / "seed", seed_source)
                else:
                    seed_source.mkdir()
                for path in (seed_source, *seed_source.rglob("*")):
                    path.chmod(0o750 if path.is_dir() else 0o640)
                    shutil.chown(path, group=USER)
                try:
                    as_service([sys.executable, release / "bin/deploy.py", "--seed", seed_source])
                finally:
                    shutil.rmtree(seed_source)
            config = Config(TOML)
            settings = settings_for(config, incoming, previous)
            install_ruby_gems(release)
            run([sys.executable, "-m", "venv", release / ".venv"])
            run([release / ".venv/bin/python", "-m", "pip", "--disable-pip-version-check", "install", "--quiet",
                 "-r", release / "bin/requirements-mcp.txt"])
            run(["cc", "-std=gnu11", "-O2", release / "bin/TeX82.c", "-o", release / "bin/tex82", "-lm"])
            candidate = release / ".deployment.json"
            candidate.write_text(json.dumps(settings), encoding="utf-8")
            env = os.environ | {"INNTRACE_DEPLOYMENT": str(candidate), "INNTRACE_TOML": str(TOML)}
            for service in enabled_services(settings):
                if service == "browser":
                    as_service(["test", "-x", settings["lightpanda"]])
                else:
                    as_service([release / "bin/inntrace-service", service, "--check"], env=env)
            candidate.unlink()

            try:
                for service in reversed(enabled_services(previous)):
                    manager(previous, "stop", service)
                if settings.get("quick_tunnel"):
                    QUICK_TUNNEL_ORIGIN.unlink(missing_ok=True)
                activate(release, settings)
                service_files(settings, previous)
                for service in enabled_services(settings):
                    manager(settings, "start", service)
                origin = verify_started(settings, config)
            except (OSError, ValueError, subprocess.SubprocessError):
                for service in reversed(enabled_services(settings)):
                    manager(settings, "stop", service, check=False)
                if old_release and previous:
                    print("Restoring the previous InnTRACE release", file=sys.stderr)
                    activate(old_release, previous)
                    service_files(previous, settings)
                    for service in enabled_services(previous):
                        manager(previous, "start", service)
                else:
                    service_files({"init": settings["init"], "systemctl": settings.get("systemctl")}, settings)
                    CURRENT.unlink(missing_ok=True)
                    DEPLOYMENT_FILE.unlink(missing_ok=True)
                raise
    print(f"InnTRACE deployed. Configuration: {TOML}")
    if origin is None:
        print(f"Cloudflare Quick Tunnel pending: HTTP 429; the proxy will retry. See {LOGS / 'proxy.log'}.")
        print(f"MCP (loopback): http://127.0.0.1:{mcp_port(config, settings)}/mcp")
    else:
        if settings.get("quick_tunnel"):
            print(f"Cloudflare Quick Tunnel: {origin}")
        print(f"MCP: {origin}/mcp")
    print(f"Bearer token file: {mcp_token_file(config, settings)}; logs: {LOGS}")


def parser():
    cli = argparse.ArgumentParser(prog="bin/deploy.sh", description="Deploy InnTRACE and its daemons to a Linux server.")
    cli.add_argument("destination", metavar="USER@IP", help="remote user and IP address or hostname")
    transport = cli.add_mutually_exclusive_group()
    transport.add_argument("--ssh", dest="transport", action="store_const", const="ssh", help="use SSH (default)")
    transport.add_argument("--telnet", dest="transport", action="store_const", const="telnet",
                           help="use interactive, unencrypted Telnet on a trusted network")
    cli.set_defaults(transport="ssh")
    cli.add_argument("--port", type=int, help="SSH or Telnet port (default: 22 or 23)")
    inits = cli.add_mutually_exclusive_group()
    inits.add_argument("--systemd", "--systmd", dest="init", action="store_const", const="systemd",
                       help="install and enable systemd units (default)")
    inits.add_argument("--sysvinit", dest="init", action="store_const", const="sysvinit",
                       help="install and enable SysV init scripts with dpkg start-stop-daemon")
    cli.set_defaults(init="systemd")
    cli.add_argument("--config", type=Path, help="seed this local TOML and its relative JSON files on first install")
    browser = cli.add_mutually_exclusive_group()
    browser.add_argument("--lightpanda", metavar="REMOTE_PATH", help="enable browser daemons with this remote executable")
    browser.add_argument("--no-browser", dest="lightpanda", action="store_const", const="",
                         help="disable previously installed browser daemons")
    cli.add_argument("--mcp-port", type=int, help="MCP loopback port (default: TOML setting or 8765)")
    cli.add_argument("--mcp-token-file", dest="token_file", metavar="REMOTE_PATH",
                     help="use this remote bearer-token file instead of the generated token")
    proxies = cli.add_mutually_exclusive_group()
    for kind in PROXIES:
        flags = [f"--{kind}"] if kind != "cloudflared" else ["--cloudflared", "--claudflared"]
        help_text = f"enable the {kind} MCP proxy"
        if kind == "cloudflared":
            help_text = "enable Cloudflare Tunnel and print the MCP URL (Quick Tunnel without named settings)"
        proxies.add_argument(*flags, dest="proxy", action="store_const", const=kind, help=help_text)
    proxies.add_argument("--no-proxy", dest="proxy", action="store_const", const="none", help="disable the MCP proxy")
    cli.add_argument("--proxy-host", help="public MCP DNS hostname")
    cli.add_argument("--proxy-port", type=int, help="HTTPS listener port for nginx, Caddy or Apache (default: 8443)")
    cli.add_argument("--proxy-cert", help="remote TLS fullchain for nginx, Caddy or Apache")
    cli.add_argument("--proxy-key", help="remote TLS key for nginx, Caddy or Apache")
    cli.add_argument("--apache-modules", help="remote Apache module directory (default: /usr/lib/apache2/modules)")
    cli.add_argument("--cloudflare-tunnel", help="Cloudflare named tunnel UUID")
    cli.add_argument("--cloudflare-credentials", help="remote Cloudflare tunnel credentials JSON")
    return cli


if __name__ == "__main__":
    try:
        if len(sys.argv) == 3 and sys.argv[1] == "--install":
            install(Path(sys.argv[2]))
        elif len(sys.argv) == 3 and sys.argv[1] == "--seed":
            seed(Path(sys.argv[2]))
        else:
            deploy(parser().parse_args())
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"InnTRACE deployment: {error}")

"""Shared deployment paths and daemon names."""

import json
import os
from pathlib import Path

STATE = Path("/var/lib/inntrace")
ETC = Path("/etc/inntrace")
LOGS = Path("/var/log/inntrace")
INSTALL = Path("/opt/inntrace")
CURRENT = INSTALL / "current"
DEPLOYMENT_FILE = ETC / "deployment.json"
QUICK_TUNNEL_ORIGIN = STATE / "workspace" / ".cloudflare-origin"
SERVICES = ("work", "browser", "competitors", "mcp", "proxy")
ACTION_SERVICES = ("work", "browser", "competitors")
ACTIONS = ("start", "stop", "restart")


def load_deployment():
    path = os.environ.get("INNTRACE_DEPLOYMENT")
    if path:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    return {}


def mcp_token_file(config, deployment):
    if "token_file" in deployment:
        return config.path.parent / deployment["token_file"]
    return config.path_value("mcp", "token_file", ETC / "mcp.token" if deployment else None)


def enabled_services(deployment):
    if not deployment.get("init"):
        return ()
    return tuple(service for service in SERVICES
                 if service in ("work", "mcp")
                 or service in ("browser", "competitors") and deployment.get("lightpanda")
                 or service == "proxy" and deployment.get("proxy"))


def service_command(deployment, service, action):
    if service not in enabled_services(deployment):
        raise ValueError(f"{service} is not a managed service on this host")
    unit = f"inntrace-{service}"
    if deployment["init"] == "systemd":
        args = [deployment["systemctl"], action, f"{unit}.service"]
    else:
        args = [f"/etc/init.d/{unit}", action]
    if action in ACTIONS:
        return [deployment["sudo"], "-n", *args]
    return args

#!/usr/bin/env python3
"""Shared TOML settings for the Ruby CLI and the deployed services."""

import json
import os
from pathlib import Path
import sys
import tomllib
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parents[1]
PATHS = {
    "survey": "INNTRACE_CONFIG",
    "properties": "INNTRACE_PROPERTIES",
    "contracts": "INNTRACE_CONTRACTS",
    "database": "INNTRACE_DB",
    "competitors": "INNTRACE_COMPETITORS",
    "competitor_database": "INNTRACE_COMPETITOR_DB",
    "competitor_demand": "INNTRACE_COMPETITOR_DEMAND",
}
DATA_FILES = ("survey", "properties", "contracts", "competitors", "competitor_demand")
SETTINGS = {
    "survey": {
        "provider": ("INNTRACE_PROVIDER", str),
        "market": ("INNTRACE_MARKET", str),
        "retention_authorized": ("INNTRACE_RETENTION_AUTHORIZED", bool),
        "spacing_seconds": ("INNTRACE_SPACING", int),
        "daily_requests": ("INNTRACE_DAILY_REQUESTS", int),
        "monthly_requests": ("INNTRACE_MONTHLY_REQUESTS", int),
    },
    "browser": {
        "mode": ("INNTRACE_BROWSER_MODE", str),
        "port": ("INNTRACE_BROWSER_PORT", int),
        "daily_requests": ("INNTRACE_BROWSER_DAILY_REQUESTS", int),
        "spacing_seconds": ("INNTRACE_BROWSER_SPACING", int),
        "fixture_port": ("INNTRACE_BROWSER_FIXTURE_PORT", int),
        "proxy": ("INNTRACE_BROWSER_PROXY", str),
        "proxy_bearer_token": ("INNTRACE_BROWSER_PROXY_BEARER_TOKEN", str),
    },
    "mcp": {
        "report_provider": ("INNTRACE_REPORT_PROVIDER", str),
        "report_profile": ("INNTRACE_REPORT_PROFILE", str),
    },
    "agent": {
        "provider": ("INNTRACE_AGENT_PROVIDER", str),
        "auth": ("INNTRACE_AGENT_AUTH", str),
        "model": ("INNTRACE_AGENT_MODEL", str),
        "base_url": ("INNTRACE_AGENT_BASE_URL", str),
        "url": ("INNTRACE_AGENT_URL", str),
        "task": ("INNTRACE_AGENT_TASK", str),
        "trace": ("INNTRACE_AGENT_TRACE", str),
        "save": ("INNTRACE_AGENT_SAVE", str),
        "api_key": ("INNTRACE_AGENT_API_KEY", str),
    },
}


class Config:
    def __init__(self, path=None):
        explicit = path or os.environ.get("INNTRACE_TOML")
        self.path = Path(explicit or ROOT / "InnTRACE.toml").absolute()
        if explicit or self.path.exists():
            with self.path.open("rb") as file:
                self.data = tomllib.load(file)
        else:
            self.data = {}

    def table(self, section):
        table = self.data.get(section, {})
        if not isinstance(table, dict):
            raise ValueError(f"{section} must be a TOML table")
        return table

    def path_value(self, section, key, default=None):
        value = self.table(section).get(key, default)
        if value is None:
            return None
        if not isinstance(value, (str, Path)) or not str(value) or "\0" in str(value):
            raise ValueError(f"{section}.{key} must be a nonempty path")
        return self.path.parent / value

    def environment(self):
        env = os.environ.copy()
        for key, name in PATHS.items():
            path = self.path_value("paths", key)
            if path is not None:
                env.setdefault(name, str(path))
        for section, keys in SETTINGS.items():
            for key, (name, kind) in keys.items():
                value = self.table(section).get(key)
                if value is None:
                    continue
                if type(value) is not kind or isinstance(value, str) and (not value or "\0" in value):
                    raise ValueError(f"{section}.{key} must be a {kind.__name__}")
                env.setdefault(name, {True: "yes", False: "no"}[value] if kind is bool else str(value))
        browser = self.table("browser")
        proxy = browser.get("proxy")
        if proxy is not None:
            if not isinstance(proxy, str) or not proxy or "\0" in proxy or any(ch.isspace() for ch in proxy):
                raise ValueError("browser.proxy must be a nonempty URL without whitespace or NUL")
            parsed = urlsplit(proxy)
            if parsed.scheme not in ("http", "https") or not parsed.hostname:
                raise ValueError("browser.proxy must be an http(s) URL with a host")
        token = browser.get("proxy_bearer_token")
        if token is not None and (
            not isinstance(token, str) or not token or "\0" in token or any(ch.isspace() for ch in token)
        ):
            raise ValueError("browser.proxy_bearer_token must be a nonempty token without whitespace or NUL")
        base_url = env.get("INNTRACE_AGENT_BASE_URL")
        if base_url:
            env.setdefault("OPENAI_BASE_URL", base_url)
        home = self.path_value("agent", "home")
        if home is not None:
            env.setdefault("INNTRACE_AGENT_HOME", str(home))
        key = self.table("agent").get("api_key")
        key_file = self.table("agent").get("api_key_file")
        if key is not None and key_file is not None:
            raise ValueError("Set only one of agent.api_key and agent.api_key_file")
        if key_file is not None:
            path = self.path_value("agent", "api_key_file")
            env.setdefault("INNTRACE_AGENT_API_KEY_FILE", str(path))
        return env

    def ruby_overrides(self):
        env = self.environment()
        if self.path.is_file():
            if "INNTRACE_DB" not in env:
                env["INNTRACE_DB"] = str(self.path.parent / self.default_database(env))
            mode = env.get("INNTRACE_BROWSER_MODE", "live")
            name = "competitors-fixture.sqlite3" if mode == "fixture" else "competitors.sqlite3"
            env.setdefault("INNTRACE_COMPETITOR_DB", str(self.path.parent / name))
            env.setdefault("INNTRACE_COMPETITORS", str(self.path.parent / "competitors.json"))
            if env.get("INNTRACE_PROVIDER", "demo") != "demo":
                env.setdefault("INNTRACE_PROPERTIES", str(self.path.parent / "properties.json"))
        return {key: value for key, value in env.items() if key not in os.environ}

    @staticmethod
    def default_database(env):
        provider = env.get("INNTRACE_PROVIDER", "demo")
        if env.get("INNTRACE_CONFIG"):
            return "trace.sqlite3"
        if provider not in {"demo", "booking", "booking-sandbox", "google", "booking-search"}:
            raise ValueError("Unknown INNTRACE_PROVIDER")
        return f"{provider}.sqlite3"


if __name__ == "__main__":
    try:
        config = Config(sys.argv[1])
        print(json.dumps(config.ruby_overrides()))
    except (OSError, ValueError) as error:
        sys.exit(f"InnTRACE configuration: {error}")

#!/usr/bin/env python3
"""Check the [browser] proxy settings in InnTRACE.toml."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "lib"))
from inntrace_config import Config  # noqa: E402


def check(condition, message):
    if not condition:
        raise AssertionError(message)


def clean_env():
    env = os.environ.copy()
    for name in ("INNTRACE_BROWSER_PROXY", "INNTRACE_BROWSER_PROXY_BEARER_TOKEN", "INNTRACE_TOML"):
        env.pop(name, None)
    return env


with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "InnTRACE.toml"
    path.write_text(
        '[browser]\n'
        'mode = "live"\n'
        'proxy = "http://user:pass@proxy.example:8080"\n'
        'proxy_bearer_token = "secret-token"\n',
        encoding="utf-8",
    )

    config = Config(path)
    env = config.environment()
    check(env.get("INNTRACE_BROWSER_PROXY") == "http://user:pass@proxy.example:8080",
          "browser.proxy was not mapped to INNTRACE_BROWSER_PROXY")
    check(env.get("INNTRACE_BROWSER_PROXY_BEARER_TOKEN") == "secret-token",
          "browser.proxy_bearer_token was not mapped")
    check(env.get("INNTRACE_BROWSER_MODE") == "live", "browser.mode was lost")

    os.environ["INNTRACE_BROWSER_PROXY"] = "http://env.example:3128"
    overridden = Config(path).environment()
    check(overridden.get("INNTRACE_BROWSER_PROXY") == "http://env.example:3128",
          "environment override did not win over TOML")
    del os.environ["INNTRACE_BROWSER_PROXY"]

    result = subprocess.run(
        [sys.executable, str(ROOT / "lib" / "inntrace_config.py"), str(path)],
        env=clean_env(), capture_output=True, text=True, check=True,
    )
    overrides = json.loads(result.stdout)
    check(overrides.get("INNTRACE_BROWSER_PROXY") == "http://user:pass@proxy.example:8080",
          "CLI override output omitted browser.proxy")
    check(overrides.get("INNTRACE_BROWSER_PROXY_BEARER_TOKEN") == "secret-token",
          "CLI override output omitted browser.proxy_bearer_token")

    for bad in ("not-a-url", "ftp://proxy.example:8080", "http:// proxy.example",
                "http://", "http:///no-host", ""):
        path.write_text(f'[browser]\nproxy = "{bad}"\n', encoding="utf-8")
        try:
            Config(path).environment()
        except ValueError:
            pass
        else:
            raise AssertionError(f"invalid browser.proxy accepted: {bad!r}")

    path.write_text('[browser]\nproxy_bearer_token = "has space"\n', encoding="utf-8")
    try:
        Config(path).environment()
    except ValueError:
        pass
    else:
        raise AssertionError("browser.proxy_bearer_token accepted whitespace")

print("Config proxy checks passed")

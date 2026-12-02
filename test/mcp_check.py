#!/usr/bin/env python3
"""Offline end-to-end checks for the MCP server and its Ruby-backed datasets."""

import asyncio
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
from unittest.mock import patch

import httpx
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from mcp.client.streamable_http import streamable_http_client

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "lib"))
from inntrace_config import Config
RUBY = ["ruby", str(ROOT / "inntrace.rb")]
MCP = [sys.executable, str(ROOT / "bin/mcp.py")]


async def checked(session, name, **args):
    result = await session.call_tool(name, arguments=args)
    assert not result.isError, result
    return result


async def stdio_test(work, env, compile_dvi):
    async with stdio_client(StdioServerParameters(command=MCP[0], args=MCP[1:], env=env)) as (read, write):
        async with ClientSession(read, write) as session:
            assert (await session.initialize()).serverInfo.name == "InnTRACE"
            tools = {tool.name for tool in (await session.list_tools()).tools}
            assert {"report", "tex_report", "diagnostics", "logs", "service_control"} <= tools
            diagnostics = await checked(session, "diagnostics")
            assert diagnostics.structuredContent["configuration"]["validate"]["ok"]
            report = await checked(session, "report", command="attempts")
            assert report.structuredContent["data"][0]["outcome"] == "success"
            await checked(session, "dataset_put", dataset="survey_properties", key="birch", value={"demo": "2"})
            await checked(session, "dataset_put", dataset="competitors", key="alder",
                          value="https://booking.com/hotel/nl/alder.html")
            old = (work / "competitors.json").read_bytes()
            invalid = await session.call_tool("dataset_put", arguments={
                "dataset": "competitors", "key": "alder", "value": "https://example.com/hotel/nl/alder.html"
            })
            assert invalid.isError
            assert (work / "competitors.json").read_bytes() == old
            await checked(session, "dataset_remove", dataset="competitors", key="alder")
            result = await checked(session, "dataset_list", dataset="competitors")
            assert result.structuredContent["entries"] == {}
            tex = await checked(session, "tex_report", command="attempts", compile_dvi=compile_dvi)
            assert tex.content[0].resource.mimeType == "application/x-tex"
            if compile_dvi:
                assert tex.content[1].type == "resource", tex.content
                assert tex.content[1].resource.mimeType == "application/x-dvi"


async def http_test(port, env):
    token = "offline-mcp-test-token-for-loopback-only"
    address = f"http://127.0.0.1:{port}/mcp"
    proc = subprocess.Popen([*MCP, "--http"], env=env | {"INNTRACE_MCP_TOKEN": token})
    try:
        async with httpx.AsyncClient(headers={"Authorization": f"Bearer {token}"}) as client:
            for _ in range(50):
                try:
                    response = await client.get(address, headers={"Authorization": "Bearer wrong"})
                    break
                except httpx.ConnectError:
                    await asyncio.sleep(.1)
            else:
                raise RuntimeError("MCP HTTP did not start")
            assert response.status_code == 401
            assert (await client.get(address, headers={"Origin": "https://invalid.example"})).status_code == 403
            async with streamable_http_client(address, http_client=client) as (read, write, _):
                async with ClientSession(read, write) as session:
                    assert (await session.initialize()).serverInfo.name == "InnTRACE"
                    await checked(session, "diagnostics")
    finally:
        proc.terminate()
        proc.wait(timeout=10)


def main(work):
    env = {key: value for key, value in os.environ.items() if not key.startswith("INNTRACE_")}
    config = work / "InnTRACE.toml"
    env["INNTRACE_TOML"] = str(config)
    subprocess.run([*RUBY, "init"], env=env, check=True)
    init = config.read_bytes()
    assert subprocess.run([*RUBY, "init"], env=env, capture_output=True).returncode != 0
    assert config.read_bytes() == init
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    survey = {"properties": {"alder": {"demo": "1"}}, "providers": {"demo": {"contract": "offline"}},
              "profiles": [{"guests": [1], "nights": [1]}]}
    contracts = {"offline": {"provider": "demo", "policy": {"daily_requests": 1000}}}
    (work / "trace.json").write_text(json.dumps(survey))
    (work / "contracts.json").write_text(json.dumps(contracts))
    text = f'[paths]\nsurvey = "trace.json"\ncontracts = "contracts.json"\n[mcp]\nport = {port}\n'
    compile_dvi = shutil.which("cc") and shutil.which("kpsewhich")
    if compile_dvi:
        font = subprocess.run(["kpsewhich", "cmtt10.tfm"], capture_output=True, text=True)
        compile_dvi = font.returncode == 0
        if compile_dvi:
            engine = work / "tex82"
            subprocess.run(["cc", "-std=gnu11", "-O2", str(ROOT / "bin/TeX82.c"), "-o", engine, "-lm"], check=True)
            text += f'tex_engine = {json.dumps(str(engine))}\ntex_fonts = {json.dumps(str(Path(font.stdout.strip()).parent))}\n'
    config.write_text(text)
    subprocess.run([*RUBY, "ingest", "1"], env=env, cwd=work, check=True)
    agent = work / "agent.toml"
    key = work / "openai.key"
    key.write_text("file-key\n", encoding="utf-8")
    agent.write_text(
        '[agent]\nprovider = "openai"\nauth = "api_key"\nmodel = "gpt-5"\n'
        'base_url = "https://gateway.example/v1"\nhome = "agent-state"\n'
        f'api_key_file = {json.dumps(str(key))}\n',
        encoding="utf-8",
    )
    with patch.dict(os.environ, {}, clear=True):
        settings = Config(agent).environment()
    assert settings["INNTRACE_AGENT_PROVIDER"] == "openai"
    assert settings["INNTRACE_AGENT_AUTH"] == "api_key"
    assert settings["INNTRACE_AGENT_MODEL"] == "gpt-5"
    assert settings["INNTRACE_AGENT_BASE_URL"] == "https://gateway.example/v1"
    assert settings["INNTRACE_AGENT_HOME"] == str(work / "agent-state")
    assert settings["INNTRACE_AGENT_API_KEY_FILE"] == str(key)
    assert settings["OPENAI_BASE_URL"] == "https://gateway.example/v1"
    asyncio.run(stdio_test(work, env, compile_dvi))
    asyncio.run(http_test(port, env))
    print(f"MCP checks passed (TeX82 DVI: {'tested' if compile_dvi else 'font/compiler unavailable'})")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="inntrace-mcp-") as directory:
        main(Path(directory))

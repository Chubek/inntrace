#!/usr/bin/env python3
"""Entrypoint for the InnTRACE MCP control panel."""

from pathlib import Path
import sys

if __name__ == "__main__":
    root = Path(__file__).resolve().parents[1]
    # Do not let this script shadow the installed `mcp` SDK.
    sys.path[:] = [str(root / "lib"), *(
        entry for entry in sys.path if Path(entry or ".").resolve() != root / "bin"
    )]
    from inntrace_mcp import main

    main()

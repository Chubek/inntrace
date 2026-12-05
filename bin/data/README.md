# Bundled TeX data for TeX82

These files make the bundled `bin/TeX82.c` / `bin/tex82` report engine
self-contained on hosts without a TeX installation.

They were copied from the operator's TeX Live tree:

- Environment variable: `TEXMF_MAIN`, falling back to `TEXMFMAIN` when the
  former is unset.
- Source in this installation: `/mnt/aleph/texlive/2024`.
- TeX Live version: 2024 (TeX82-compatible format).

Contents:

| File | Source | Purpose |
| --- | --- | --- |
| `cmtt10.tfm` | `texmf-dist/fonts/tfm/public/cm/cmtt10.tfm` | Typewriter font used by generated reports |
| `plain.fmt` | `texmf-var/web2c/tex/tex.fmt` | Plain-TeX format; TeX82 looks for `plain.fmt` by default |
| `plain.tex` | `texmf-dist/tex/plain/base/plain.tex` | Plain-TeX source for format rebuilding |
| `hyphen.tex` | `texmf-dist/tex/generic/hyphen/hyphen.tex` | Plain-TeX hyphenation patterns |
| `cm*.tfm` | `texmf-dist/fonts/tfm/public/cm/` | Computer Modern metrics preloaded by plain TeX |
| `manfnt.tfm` | `texmf-dist/fonts/tfm/public/knuth-lib/manfnt.tfm` | Plain-TeX logo/symbol font metrics |

The GUI report exporter and the MCP TeX report tool use this directory as a
fallback for `TEXFONTS`, `TEXINPUTS`, and `TEXFORMATS`. `[mcp].tex_fonts` and
`INNTRACE_TEX_FONTS` still take precedence. The format is host-independent only
for the bundled TeX82 build; if you replace the engine, rebuild or replace
`plain.fmt` with a format produced by that engine.

Licenses remain those of the Knuth Computer Modern fonts, plain TeX, and the
TeX Live distribution. See the TeX Live documentation for redistribution terms.

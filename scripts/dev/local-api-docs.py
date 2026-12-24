#!/usr/bin/env python3
"""Keep the Pichi Local API guide (docs/local-api/) in one piece.

    python3 scripts/dev/local-api-docs.py               copy openapi.yaml into index.html
    python3 scripts/dev/local-api-docs.py --pdf OUT.pdf  the same, then print the guide to OUT.pdf

index.html is one file that can be sent to an integrator, so it carries its own copy of
openapi.yaml. Tests/test_local_api_docs.py fails when the copy or the documented contract is
behind the code. The PDF is the page's own print layout, printed by a headless Chrome with a
temporary profile.
"""

from __future__ import annotations

import argparse
import pathlib
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
GUIDE = ROOT / "docs" / "local-api"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
OPEN_TAG = '<script type="application/yaml" id="openapi">\n'
CLOSE_TAG = "</script>"


def embedded(page: str) -> str:
    """The OpenAPI text carried by the page."""
    start = page.index(OPEN_TAG) + len(OPEN_TAG)
    return page[start:page.index(CLOSE_TAG, start)]


def embed(page: str, openapi: str) -> str:
    """The page with its OpenAPI copy replaced."""
    if CLOSE_TAG in openapi:
        raise ValueError("openapi.yaml must not contain " + CLOSE_TAG)
    if not openapi.endswith("\n"):
        openapi += "\n"
    start = page.index(OPEN_TAG) + len(OPEN_TAG)
    return page[:start] + openapi + page[page.index(CLOSE_TAG, start):]


def pdf_command(chrome: str, profile: str, page: pathlib.Path, output: pathlib.Path) -> list[str]:
    return [chrome, "--headless=new", "--disable-gpu", "--no-first-run", f"--user-data-dir={profile}",
            "--virtual-time-budget=10000", "--no-pdf-header-footer", "--generate-pdf-document-outline",
            f"--print-to-pdf={output}", page.as_uri()]


def main(arguments: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--pdf", type=pathlib.Path, metavar="OUT.pdf", help="also print the guide to this file")
    parser.add_argument("--chrome", default=CHROME, help="the Chrome or Chromium program that prints the PDF")
    options = parser.parse_args(arguments)

    page = GUIDE / "index.html"
    before = page.read_text(encoding="utf-8")
    after = embed(before, (GUIDE / "openapi.yaml").read_text(encoding="utf-8"))
    if after != before:
        page.write_text(after, encoding="utf-8")
    print("index.html: " + ("updated" if after != before else "current"))

    if options.pdf:
        output = options.pdf.resolve()
        output.unlink(missing_ok=True)
        with tempfile.TemporaryDirectory(prefix="local-api-docs-") as profile:
            result = subprocess.run(pdf_command(options.chrome, profile, page, output), capture_output=True, text=True,
                                    timeout=120, check=False)
        if not output.is_file() or not output.read_bytes().startswith(b"%PDF-"):
            print(result.stderr.strip() or f"Chrome wrote no PDF (exit {result.returncode})", file=sys.stderr)
            return 1
        print(f"PDF: {output} ({output.stat().st_size // 1024} KB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

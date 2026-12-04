"""Effectful tool invocation and browser/Node bundle packaging."""

import html
import json
import shutil
import subprocess
import tempfile
import textwrap
import webbrowser
from contextlib import suppress
from dataclasses import dataclass
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import quote

from . import vocab
from .excepts import UserError
from .source import Loc

__all__ = ["FEATURES", "Bundle", "build", "execute"]


#
# Public API
#


def build(
    wat: str,
    output: Path,
    target: vocab.Target,
    loc: Loc,
) -> Bundle:
    """Write <output>.wasm, the target's runtime modules, and an entry beside them.

    The entry is main.mjs for NodeJS and <output>.html for the browser.
    """
    output.parent.mkdir(parents=True, exist_ok=True)
    wasm_path = output.with_suffix(".wasm")
    assemble(wat, wasm_path, loc)
    copy_runtime(output, target)
    start = START.format(target=target, wasm=json.dumps("./" + wasm_path.name))
    return Bundle(wasm_path, write_entry(output, target, start))


def execute(bundle: Bundle, loc: Loc) -> int:
    if bundle.entry.suffix == ".mjs":
        return run_with_node(bundle, loc)
    serve_page(bundle)
    return 0


@dataclass(frozen=True)
class Bundle:
    wasm: Path
    entry: Path


#
# Tool invocation
#


# Every Wasm feature Node and browsers run: not custom descriptors, whose exact
# references they reject, nor the compact import section they cannot read.
FEATURES = (
    "--all-features",
    "--disable-custom-descriptors",
    "--disable-compact-imports",
)


def assemble(wat: str, wasm_path: Path, loc: Loc) -> None:
    with tempfile.TemporaryDirectory(prefix="snail-") as directory:
        source = Path(directory) / "input.wat"
        binary = Path(directory) / "input.wasm"
        source.write_text(wat)
        run(("wasm-as", str(source), "-o", str(binary), *FEATURES), loc)
        run(("wasm-opt", str(binary), "-o", str(wasm_path), "-O1", *FEATURES), loc)


def copy_runtime(output: Path, target: vocab.Target) -> None:
    for module in ("common", target):
        name = f"snail_runtime_{module}.mjs"
        shutil.copyfile(Path(__file__).with_name(name), output.with_name(name))


def write_entry(output: Path, target: vocab.Target, start: str) -> Path:
    if target == "nodejs":
        entry = output.with_name("main.mjs")
        entry.write_text(start, encoding="utf-8")
        return entry
    entry = output.with_suffix(".html")
    page = PAGE.format(title=html.escape(output.name), start=start)
    entry.write_text(page, encoding="utf-8")
    return entry


def run_with_node(bundle: Bundle, loc: Loc) -> int:
    command = ("node", str(bundle.entry.resolve()))
    try:
        return subprocess.run(command, check=False).returncode
    except OSError as error:
        raise UserError(loc, "tool-failed", f"cannot run node: {error}") from error
    except KeyboardInterrupt:
        return 130


def serve_page(bundle: Bundle) -> None:
    directory = str(bundle.entry.parent.resolve())
    handler = partial(SimpleHTTPRequestHandler, directory=directory)
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        url = f"http://127.0.0.1:{server.server_port}/{quote(bundle.entry.name)}"
        print(f"Serving {url} (Ctrl-C to stop)", flush=True)
        webbrowser.open(url)
        with suppress(KeyboardInterrupt):
            server.serve_forever()


def run(command: tuple[str, ...], loc: Loc) -> None:
    try:
        result = subprocess.run(command, capture_output=True, text=True, check=False)
    except OSError as error:
        raise UserError(
            loc, "tool-failed", f"cannot run {command[0]}: {error}"
        ) from error
    if result.returncode:
        raise UserError(
            loc,
            "tool-failed",
            f"{command[0]} failed:\n{result.stderr.strip() or result.stdout.strip()}",
        )


#
# Entry points
#

# Instantiate the program with the target's runtime and start it.
START = textwrap.dedent(
    """\
    import {{ instantiate }} from "./snail_runtime_{target}.mjs";

    const instance = await instantiate(new URL({wasm}, import.meta.url));
    instance.exports.main();
    """
)

PAGE = textwrap.dedent(
    """\
    <!doctype html>
    <meta charset="utf-8">
    <title>{title}</title>
    <pre id="output"></pre>
    <script type="module">
    {start}</script>
    """
)

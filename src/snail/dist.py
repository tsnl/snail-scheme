"""Effectful tool invocation and browser/Node bundle packaging."""

import html
import json
import subprocess
import tempfile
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

__all__ = ["Bundle", "build", "execute"]


#
# Public API
#


def build(
    wat: str,
    output: Path,
    target: vocab.Target,
    loc: Loc,
) -> Bundle:
    output.parent.mkdir(parents=True, exist_ok=True)
    wasm_path = output.with_suffix(".wasm")
    script_path = output.with_suffix(".mjs")
    html_path = output.with_suffix(".html") if target == "browser" else None
    with tempfile.TemporaryDirectory(prefix="snail-") as directory:
        temporary = Path(directory)
        source = temporary / "input.wat"
        binary = temporary / "input.wasm"
        linked = temporary / "linked.wasm"
        runtime = build_runtime(temporary, loc, target)
        source.write_text(wat)
        run(("wasm-as", str(source), "-o", str(binary), "--all-features"), loc)
        if runtime.binary is not None:
            run(
                (
                    "wasm-merge",
                    str(binary),
                    "snail",
                    str(runtime.binary),
                    "snail_runtime",
                    "-o",
                    str(linked),
                    "--all-features",
                ),
                loc,
            )
        run(
            (
                "wasm-opt",
                str(linked if runtime.binary else binary),
                "-o",
                str(wasm_path),
                "-O1",
                "--all-features",
            ),
            loc,
        )
    runtime_name = f"{target}.min.mjs"
    output.with_name(runtime_name).write_text(runtime.javascript, encoding="utf-8")
    if runtime.source_map is not None:
        output.with_name(f"{target}.min.js.map").write_text(
            runtime.source_map, encoding="utf-8"
        )
    script_path.write_text(loader(wasm_path.name, runtime_name), encoding="utf-8")
    if html_path is not None:
        html_path.write_text(
            f'<!doctype html>\n<meta charset="utf-8">\n<title>{html.escape(output.name)}</title>\n<pre id="output"></pre>\n<script type="module" src="./{html.escape(script_path.name, quote=True)}"></script>\n'
        )
    return Bundle(wasm_path, script_path, html_path)


def execute(bundle: Bundle, loc: Loc) -> int:
    if bundle.html is None:
        try:
            return subprocess.run(
                ("node", "--enable-source-maps", str(bundle.script.resolve())),
                check=False,
            ).returncode
        except OSError as error:
            raise UserError(loc, f"cannot run node: {error}") from error
        except KeyboardInterrupt:
            return 130
    handler = partial(
        SimpleHTTPRequestHandler, directory=str(bundle.html.parent.resolve())
    )
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        url = f"http://127.0.0.1:{server.server_port}/{quote(bundle.html.name)}"
        print(f"Serving {url} (Ctrl-C to stop)", flush=True)
        webbrowser.open(url)
        with suppress(KeyboardInterrupt):
            server.serve_forever()
    return 0


@dataclass(frozen=True)
class Bundle:
    wasm: Path
    script: Path
    html: Path | None


#
# Bundled runtime build
#


@dataclass(frozen=True)
class Runtime:
    javascript: str
    binary: Path | None = None
    source_map: str | None = None


def build_runtime(directory: Path, loc: Loc, target: vocab.Target) -> Runtime:
    assets = Path(__file__).with_name("runtime")
    try:
        javascript = (assets / f"{target}.min.js").read_text(encoding="utf-8")
        source_map = (assets / f"{target}.min.js.map").read_text(encoding="utf-8")
    except FileNotFoundError as error:
        raise UserError(
            loc,
            "runtime assets are missing; run make runtime before building the compiler wheel",
        ) from error
    source = Path(__file__).with_name("runtime.wat")
    if not source.is_file():
        return Runtime(javascript, source_map=source_map)
    binary = directory / "runtime.wasm"
    run(("wasm-as", str(source), "-o", str(binary), "--all-features"), loc)
    return Runtime(javascript, binary, source_map)


#
# Tool and loader helpers
#


def run(command: tuple[str, ...], loc: Loc) -> None:
    try:
        result = subprocess.run(command, capture_output=True, text=True, check=False)
    except OSError as error:
        raise UserError(loc, f"cannot run {command[0]}: {error}") from error
    if result.returncode:
        raise UserError(
            loc,
            f"{command[0]} failed:\n{result.stderr.strip() or result.stdout.strip()}",
        )


def loader(filename: str, runtime_name: str) -> str:
    return (
        f"import {{ instantiate }} from {json.dumps('./' + runtime_name)};\n"
        f"export const instance = await instantiate(new URL({json.dumps('./' + filename)}, import.meta.url));\n"
        "export const main = instance.exports.main;\n"
        "main();\n"
    )

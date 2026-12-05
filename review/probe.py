"""Run probe cases against the middle worktree's compiler. Usage:
probe.py CASEFILE...  Each case file: lines before a line `---` are
declarations, lines after are main's body (show(...) prints)."""
import subprocess, sys, tempfile, textwrap
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))
import test_backend as tb
from snail import dist, lower, modules, wasm
from snail.excepts import UserError

CHECK = """\
import { readFile } from "node:fs/promises";
import { instantiate } from "./snail_runtime_common.mjs";
const bytes = await readFile(new URL("./NAME", import.meta.url));
const instance = await instantiate(bytes, (text) => process.stdout.write(text));
try { instance.exports.main(); } catch (e) { console.log("TRAP: " + e.message); }
console.log("live blocks: " + instance.exports.snail_live_blocks());
"""


def run(program: str) -> str:
    file = tb.parse(program)
    wat = wasm.emit(lower.lower((modules.Source("main", file),), "Main", "wasm32"))
    with tempfile.TemporaryDirectory() as directory:
        bundle = dist.build(wat, Path(directory) / "main", "nodejs", file.loc)
        script = bundle.entry.with_name("checked.mjs")
        script.write_text(CHECK.replace("NAME", bundle.wasm.name))
        try:
            result = subprocess.run(
                (tb.NODE, str(script)), capture_output=True, text=True, check=False, timeout=15
            )
        except subprocess.TimeoutExpired as hung:
            out = hung.stdout or b""
            out = out.decode() if isinstance(out, bytes) else out
            return "HUNG after 15 s; output so far: " + out
        return result.stdout + (" STDERR: " + result.stderr[-300:] if result.stderr else "")


for name in sys.argv[1:]:
    text = Path(name).read_text()
    declarations, _, body = text.partition("\n---\n")
    program = tb.main_program(body.rstrip("\n"), declarations)
    print(f"=== {Path(name).name}", flush=True)
    try:
        print("   ", run(program).replace("\n", " | "), flush=True)
    except UserError as error:
        print(f"    refused: {error.id}: {error}", flush=True)
    except Exception as error:  # noqa: BLE001
        text = str(error) or repr(error)
        extra = (getattr(error, "stdout", "") or "") + " || " + (getattr(error, "stderr", "") or "")
        print("    FAILED:", type(error).__name__, text[-400:].replace("\n", " | "), flush=True)
        print("    out/err:", str(extra)[:500].replace("\n", " | "), flush=True)

"""lirdump.py CASEFILE [substring]: print the LIR of functions whose name contains substring."""
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))
import test_backend as tb
from snail import lir, lower, modules
text = Path(sys.argv[1]).read_text()
declarations, _, body = text.partition("\n---\n")
program = tb.main_program(body.rstrip("\n"), declarations)
module = lower.lower((modules.Source("main", tb.parse(program)),), "Main", "wasm32")
want = sys.argv[2] if len(sys.argv) > 2 else ""
for f in module.functions:
    if want in f.name:
        print(lir.format_function(f), "\n")

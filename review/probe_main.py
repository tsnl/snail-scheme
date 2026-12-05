"""Same as probe.py, but with origin/main's compiler sources shadowing the checkout's."""
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "main" / "src"))
import runpy
sys.argv[0] = str(HERE / "probe.py")
runpy.run_path(str(HERE / "probe.py"), run_name="__main__")

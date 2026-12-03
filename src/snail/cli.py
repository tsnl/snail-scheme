"""Parse, check, lower, and compile Snail programs."""

import argparse
import re
from hashlib import sha256
from pathlib import Path
from pprint import pformat
from typing import cast

from . import dist, lir, lower, modules, source, vocab, wasm
from .excepts import UserError
from .parser import Parser

__all__ = ["main"]


#
# Public API
#


def main() -> None:
    args_parser = argparse.ArgumentParser(
        description="Compile a Snail entry class to WasmGC."
    )
    commands = args_parser.add_subparsers(dest="command", required=True)
    for command in ("build", "run"):
        subparser = commands.add_parser(
            command, help=f"{command.capitalize()} a Snail program"
        )
        configure_arguments(subparser)
    args = args_parser.parse_args()
    path = cast(Path, args.path)
    entry = cast(str, args.entry)
    mode = cast(str, args.emit)
    command = cast(str, args.command)
    if re.fullmatch(r"(?:_[0-9_]*)?[A-Z][a-zA-Z0-9_]*", entry) is None:
        args_parser.error("entry struct must be a type identifier")
    digest = sha256(str(path.resolve()).encode("utf-8")).hexdigest()[:8]
    directory = Path("build/snail") / f"{path.stem}-{digest}-{entry}"
    output = directory / entry
    parser = Parser()
    try:
        text = path.read_bytes().decode("utf-8")
        tree = parser.parse(source.File(path=path, text=text))
        if mode == "ast":
            write_output(
                output.with_suffix(".ast"), pformat(tree, sort_dicts=False) + "\n"
            )
            return
        arch = cast(vocab.Arch, args.arch)
        module = lower.lower(modules.load(path, parser), entry, arch)
        if mode == "check":
            return
        if mode == "lir":
            write_output(output.with_suffix(".lir"), lir.format_lir(module))
            return
        wat = wasm.emit(module)
        if mode == "wat":
            write_output(output.with_suffix(".wat"), wat)
            return
        bundle = dist.build(
            wat,
            output,
            cast(vocab.Target, args.target),
            tree.loc,
        )
        if command == "run":
            raise SystemExit(dist.execute(bundle, tree.loc))
        print(bundle.entry)
    except UserError as error:
        args_parser.exit(
            1, f"{error.loc.as_link()}: error[{error.id}]: {error.message}\n"
        )
    except (OSError, UnicodeError) as error:
        args_parser.exit(1, f"{error}\n")


#
# Shared command arguments
#


def configure_arguments(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("path", type=Path, help="Snail source file")
    parser.add_argument("entry", help="class containing static main()")
    parser.add_argument("--target", choices=("nodejs", "browser"), default="nodejs")
    parser.add_argument(
        "--arch",
        choices=("wasm32", "wasm64"),
        default="wasm32",
        help="how wide an address is; USize follows it",
    )
    parser.add_argument(
        "--emit", choices=("ast", "check", "lir", "wat", "bundle"), default="bundle"
    )


#
# Output files
#


def write_output(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    print(path)


if __name__ == "__main__":
    main()

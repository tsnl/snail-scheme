"""Parse, check, lower, and compile Snail programs."""

import argparse
import re
from dataclasses import dataclass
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
    command_line = argparse.ArgumentParser(
        description="Compile a Snail entry struct to Wasm."
    )
    commands = command_line.add_subparsers(dest="command", required=True)
    for command in ("build", "run"):
        help_ = f"{command.capitalize()} a Snail program"
        configure_arguments(commands.add_parser(command, help=help_))
    options = Options.of(command_line.parse_args())
    if re.fullmatch(r"(?:_[0-9_]*)?[A-Z][a-zA-Z0-9_]*", options.entry) is None:
        command_line.error("entry struct must be a type identifier")
    try:
        compile_program(options)
    except UserError as error:
        message = f"{error.loc.as_link()}: error[{error.id}]: {error.message}\n"
        command_line.exit(1, message)
    except (OSError, UnicodeError) as error:
        command_line.exit(1, f"{error}\n")


@dataclass(frozen=True)
class Options:
    command: str
    path: Path
    entry: str
    emit: str
    arch: vocab.Arch
    target: vocab.Target
    copies: str

    @staticmethod
    def of(args: argparse.Namespace) -> Options:
        return Options(
            cast(str, args.command),
            cast(Path, args.path),
            cast(str, args.entry),
            cast(str, args.emit),
            cast(vocab.Arch, args.arch),
            cast(vocab.Target, args.target),
            cast(str, args.copies),
        )

    @property
    def output(self) -> Path:
        """Where a program's files go: a directory of its own under build/."""
        digest = sha256(str(self.path.resolve()).encode("utf-8")).hexdigest()[:8]
        directory = Path("build/snail") / f"{self.path.stem}-{digest}-{self.entry}"
        return directory / self.entry


def compile_program(options: Options) -> None:
    """Go as far as `--emit` asks, and write or run what is there."""
    path, output, parser = options.path, options.output, Parser()
    tree = parser.parse(source.File(path=path, text=path.read_bytes().decode("utf-8")))
    if options.emit == "ast":
        text = pformat(tree, sort_dicts=False) + "\n"
        return write_output(output.with_suffix(".ast"), text)
    sources = modules.load(path, parser)
    if options.copies == "list":
        return list_unwritten_copies(sources, options)
    explicit = options.copies == "explicit"
    module = lower.lower(sources, options.entry, options.arch, explicit)
    if options.emit == "check":
        return None
    if options.emit == "lir":
        return write_output(output.with_suffix(".lir"), lir.format_lir(module))
    wat = wasm.emit(module)
    if options.emit == "wat":
        return write_output(output.with_suffix(".wat"), wat)
    bundle = dist.build(wat, output, options.target, tree.loc)
    if options.command == "run":
        raise SystemExit(dist.execute(bundle, tree.loc))
    print(bundle.entry)
    return None


def list_unwritten_copies(
    sources: tuple[modules.Source, ...], options: Options
) -> None:
    for copy in lower.unwritten_copies(sources, options.entry, options.arch):
        print(f"{copy.loc.as_link()}: `{copy.name}` is copied")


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
    parser.add_argument(
        "--copies",
        choices=("implicit", "explicit", "list"),
        default="implicit",
        help="whether a copy must be written `*x`, or list those that are not",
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

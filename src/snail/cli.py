"""Command-line entry point for parsing Snail files."""

import argparse
from pathlib import Path
from pprint import pprint
from typing import cast

from . import source
from .excepts import UserError
from .parser import Parser

__all__ = ["main"]


#
# Public API
#


def main() -> None:
    args_parser = argparse.ArgumentParser(
        description="Parse a Snail file and print its AST."
    )
    args_parser.add_argument("path", type=Path, help="Snail source file")
    args = args_parser.parse_args()
    path = cast(Path, args.path)
    parser = Parser()
    try:
        # Decode bytes directly to preserve CRLF and source offsets.
        text = path.read_bytes().decode("utf-8")
        tree = parser.parse(source.File(path=path, text=text))
    except UserError as error:
        args_parser.exit(1, f"{error.loc.as_link()}: {error.message}\n")
    except (OSError, UnicodeError) as error:
        args_parser.exit(1, f"{error}\n")
    pprint(tree, sort_dicts=False)


if __name__ == "__main__":
    main()

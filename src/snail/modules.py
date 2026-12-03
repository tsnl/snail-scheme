"""Find a program's modules: each file is one, named by its path from the root.

The entry file's directory is the root, so `import { geo.points { Point } }`
reads `geo/points.snail` beside it. The prelude is a module too, which every
module imports whole without saying so.
"""

from dataclasses import dataclass
from functools import cache
from pathlib import Path

from . import ast, source
from .excepts import UserError
from .parser import Parser

__all__ = ["Source", "load", "prelude"]


#
# Public API
#


@dataclass(frozen=True)
class Source:
    """A parsed module and its name."""

    name: str
    file: ast.File


def load(entry: Path, parser: Parser) -> tuple[Source, ...]:
    """The entry's module first, then every module its imports reach."""
    root = entry.parent
    sources: dict[str, Source] = {}
    pending: list[tuple[str, Path, ast.Import | None]] = [(entry.stem, entry, None)]
    while pending:
        name, path, cause = pending.pop(0)
        if name in sources:
            continue
        sources[name] = Source(name, parse(path, parser, cause))
        pending.extend(
            (i.module, root.joinpath(*i.module.split(".")).with_suffix(".snail"), i)
            for i in sources[name].file.imports
        )
    return tuple(sources.values())


@cache
def prelude() -> Source:
    path = Path(__file__).with_name("prelude.snail")
    return Source("prelude", parse(path, Parser(), None))


#
# Reading a module
#


def parse(path: Path, parser: Parser, cause: ast.Import | None) -> ast.File:
    try:
        text = path.read_bytes().decode("utf-8")
    except FileNotFoundError:
        if cause is None:
            raise
        raise UserError(
            cause.loc, "missing-module", f"no module {cause.module} at {path}"
        ) from None
    return parser.parse(source.File(path, text))

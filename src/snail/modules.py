"""Find a program's modules: each file is one, named by its path from the root.

The entry file's directory is the root, so `import { geo.points { Point } }`
reads `geo/points.snail` beside it. The common library is the modules in
`src/common`, which come with the compiler: `import { common.utf8 { Utf8 } }`
reads one of them, whatever is beside the entry. `common.prelude` is the one
every module imports whole without saying so.
"""

from dataclasses import dataclass
from functools import cache
from pathlib import Path

from . import ast, source
from .excepts import UserError
from .parser import Parser

__all__ = ["Source", "in_library", "library", "load", "prelude"]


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
            # The library's modules are part of every program already.
            if not in_library(i.module)
        )
    return tuple(sources.values())


@cache
def library() -> tuple[Source, ...]:
    """The common library: every module in `src/common`, each named `common.`
    and its path from there."""
    parser = Parser()
    return tuple(
        Source(
            ".".join((LIBRARY.name, *path.relative_to(LIBRARY).with_suffix("").parts)),
            parse(path, parser, None),
        )
        for path in sorted(LIBRARY.rglob("*.snail"))
    )


def prelude() -> Source:
    """The library module that every module imports whole."""
    return next(s for s in library() if s.name == f"{LIBRARY.name}.prelude")


def in_library(name: str) -> bool:
    """Whether a module's name is one of the library's to give: `common` and
    every name under it."""
    return name.split(".")[0] == LIBRARY.name


#
# Reading a module
#


LIBRARY = Path(__file__).parent.with_name("common")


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

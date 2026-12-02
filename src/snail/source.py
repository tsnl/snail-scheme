"""Source locations shared by the AST and diagnostics."""

from dataclasses import dataclass
from pathlib import Path

__all__ = ["Cursor", "File", "Loc", "Span"]


#
# Public API
#


@dataclass(frozen=True)
class Loc:
    source: File
    span: Span

    def as_link(self) -> str:
        """Return path:line:column, using one-based display coordinates."""
        return f"{self.source.path}:{self.span.beg.line + 1}:{self.span.beg.column + 1}"


#
# Location components
#


@dataclass(frozen=True)
class Span:
    """Half-open source interval [beg, end)."""

    beg: Cursor
    end: Cursor


@dataclass(frozen=True)
class Cursor:
    """Zero-based UTF-8 byte offset, line, and byte column."""

    offset: int
    line: int
    column: int


@dataclass(frozen=True)
class File:
    path: Path
    text: str

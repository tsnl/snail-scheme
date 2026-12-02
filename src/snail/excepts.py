"""Structured user-facing errors; presentation belongs to the CLI."""

from dataclasses import dataclass

from .source import Loc

__all__ = ["TypeCheckError", "UserError"]


#
# Public API
#


@dataclass(frozen=True)
class UserError(Exception):
    loc: Loc
    message: str


class TypeCheckError(UserError):
    pass

"""Structured user-facing errors; presentation belongs to the CLI."""

from dataclasses import dataclass
from typing import Literal

from .source import Loc

__all__ = ["DiagnosticId", "TypeCheckError", "UserError"]


#
# Public API
#


@dataclass(frozen=True)
class UserError(Exception):
    """A located error, identified by a stable ID that tests and tools match on."""

    loc: Loc
    id: DiagnosticId
    message: str


class TypeCheckError(UserError):
    pass


#
# Diagnostic IDs
#


type DiagnosticId = Literal[
    "ambiguous-method",
    "argument-count",
    "spike-limit",
    "array-too-long",
    "bound-cycle",
    "cannot-infer",
    "duplicate-name",
    "extern-signature",
    "field-mismatch",
    "infinite-size",
    "invalid-conversion",
    "invalid-entry",
    "invalid-escape",
    "invalid-format",
    "invalid-syntax",
    "literal-out-of-range",
    "missing-annotation",
    "missing-case",
    "missing-field",
    "missing-implementation",
    "missing-method",
    "missing-module",
    "missing-symbol",
    "non-exhaustive-match",
    "not-a-place",
    "not-borrowed",
    "not-tail",
    "borrow-conflict",
    "not-dropped",
    "not-owned",
    "not-a-closure",
    "not-a-struct",
    "not-a-trait",
    "not-a-trait-method",
    "not-an-array",
    "not-an-enum",
    "not-constant",
    "not-derivable",
    "not-pod",
    "orphan-impl",
    "overlapping-impls",
    "override",
    "pattern-mismatch",
    "receiver-mismatch",
    "refutable-pattern",
    "signature-mismatch",
    "size-mismatch",
    "specialization-limit",
    "tool-failed",
    "trait-as-type",
    "type-argument-count",
    "type-mismatch",
    "unbounded-type-parameter",
    "unconstrained-type-parameter",
    "undefined-operator",
    "unreachable-arm",
    "unsatisfied-bound",
    "unused-value",
]

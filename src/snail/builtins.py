"""Primitive types: their Wasm representation, operators, conversions and views.

Operators and conversions have loose signatures: an operator takes two values of
one type, and a conversion takes any primitive. Lowering asks these tables for
the instruction that implements one at concrete types, and reports the operator
as undefined when the table has none. Nothing else checks them.

Integers wrap around: `+`, `-` and `*` drop the bits that do not fit. `/` and
`%` round toward zero and trap on a zero divisor, and the least value of a
signed type divided by -1 traps. A shift count is taken modulo the type's
width.

An instruction is a template of folded WAT, with `{0}` and `{1}` for operands.
"""

import math
import struct
from collections.abc import Mapping
from typing import Literal

from . import lir, vocab
from . import types as t

__all__ = [
    "BITS",
    "BYTES",
    "SIGNED",
    "VALTYPES",
    "binary",
    "conversion",
    "float_fits",
    "literal_fits",
    "overflow",
    "reinterpret",
    "unary",
    "valtype",
]


#
# Public API
#


# Every primitive but Text is a Wasm scalar.
VALTYPES: Mapping[vocab.PrimitiveType, lir.ValType] = {
    "Int8": "i32",
    "Int16": "i32",
    "Int32": "i32",
    "Int64": "i64",
    "UInt8": "i32",
    "UInt16": "i32",
    "UInt32": "i32",
    "UInt64": "i64",
    "Float32": "f32",
    "Float64": "f64",
    "Bool": "i32",
    "Unit": "i32",
}

# How many bits a value takes in memory. A narrow integer and a Bool take
# fewer than the i32 that holds them in a local; USize takes a pointer's.
BITS: Mapping[vocab.PrimitiveType, Literal[0, 8, 16, 32, 64]] = {
    "Unit": 0,
    "Int8": 8,
    "UInt8": 8,
    "Bool": 8,
    "Int16": 16,
    "UInt16": 16,
    "Int32": 32,
    "UInt32": 32,
    "Float32": 32,
    "Int64": 64,
    "UInt64": 64,
    "Float64": 64,
}

# Text wraps a span of its UTF-8 bytes, and is represented as one.
BYTES = t.SpanType(t.PrimitiveType("UInt8"))


def valtype(name: vocab.PrimitiveType, pointer: lir.ValType) -> lir.ValType:
    """The Wasm type that holds a number or a Bool. A USize is as wide as an
    address, so it takes the pointer's type."""
    return pointer if name == "USize" else VALTYPES[name]


def unary(
    operator: vocab.UnaryOperator, name: vocab.PrimitiveType, pointer: lir.ValType
) -> str | None:
    v = None if name == "Text" else valtype(name, pointer)
    match operator:
        case "+" if name in NUMBERS:
            return "{0}"
        case "-" if name in FLOATS:
            return f"({v}.neg {{0}})"
        case "-" if name in SIGNED:
            return wrap(name, f"({v}.sub ({v}.const 0) {{0}})")
        case "~" if name in INTEGERS:
            return wrap(name, f"({v}.xor {{0}} ({v}.const -1))")
        case "!" if name == "Bool":
            return "(i32.eqz {0})"
        case _:
            return None


def binary(
    operator: vocab.BinaryOperator,
    name: vocab.PrimitiveType,
    pointer: lir.ValType,
) -> tuple[str, vocab.PrimitiveType] | None:
    """The instruction for two operands of type `name`, and its result type.

    `and` and `or` are control flow, not instructions; lowering handles them.
    """
    if name == "Text":
        return None
    v = valtype(name, pointer)
    if operator in ("==", "!=") and name != "Unit":
        return f"({v}.{OPCODES[operator]} {{0}} {{1}})", "Bool"
    if operator in ("<", "<=", ">", ">=") and name in NUMBERS:
        return f"({v}.{OPCODES[operator]}{sign_of(name)} {{0}} {{1}})", "Bool"
    made = arithmetic(operator, name, v) if name in NUMBERS else None
    if made is None and name in INTEGERS:
        made = integer_operation(operator, name, v)
    return None if made is None else (made, name)


def arithmetic(
    operator: vocab.BinaryOperator, name: vocab.PrimitiveType, v: lir.ValType
) -> str | None:
    if operator in ("+", "-", "*"):
        return wrap(name, f"({v}.{OPCODES[operator]} {{0}} {{1}})")
    if operator == "/":
        # Not wrapped: a quotient fits its type unless `overflow` says it does not.
        return f"({v}.div{sign_of(name)} {{0}} {{1}})"
    return None


def integer_operation(
    operator: vocab.BinaryOperator, name: vocab.PrimitiveType, v: lir.ValType
) -> str | None:
    # Wasm takes a shift count modulo 32 or 64; a narrow type has its own width.
    count = (
        f"(i32.and {{1}} (i32.const {WIDTHS[name] - 1}))" if name in WIDTHS else "{1}"
    )
    match operator:
        case ">>":
            return wrap(name, f"({v}.shr{sign_of(name)} {{0}} {count})")
        case "<<":
            return wrap(name, f"({v}.shl {{0}} {count})")
        case "%":
            return wrap(name, f"({v}.rem{sign_of(name)} {{0}} {{1}})")
        case "&" | "|" | "^":
            return wrap(name, f"({v}.{OPCODES[operator]} {{0}} {{1}})")
        case _:
            return None


def sign_of(name: vocab.PrimitiveType) -> str:
    """What an instruction that minds the sign ends in; a float's has none."""
    return "_u" if name in UNSIGNED else "_s" if name in SIGNED else ""


def overflow(operator: vocab.BinaryOperator, name: vocab.PrimitiveType) -> str | None:
    """A test of a result `{0}`, before it is wrapped, that the instruction
    should have trapped on.

    Wasm traps when the least Int32 or Int64 is divided by -1. The least Int8
    or Int16 is divided in an i32, where the quotient fits, so it is tested.
    """
    if operator == "/" and name in SIGNED and name in WIDTHS:
        return f"(i32.eq {{0}} (i32.const {1 << (WIDTHS[name] - 1)}))"
    return None


def conversion(
    source: vocab.PrimitiveType, target: vocab.PrimitiveType, pointer: lir.ValType
) -> str | None:
    """Convert between numbers.

    A float converts to an integer by rounding toward zero and saturating at
    the type's least and greatest values; NaN converts to 0. An integer
    converts to a narrower one by dropping the bits that do not fit.
    """
    if source == target:
        return "{0}"
    if source not in NUMBERS or target not in NUMBERS:
        return None
    s, v = valtype(source, pointer), valtype(target, pointer)
    if source in FLOATS:
        return wrap(target, from_float(s, target, pointer))
    if target in FLOATS:
        return f"({v}.convert_{s}{sign_of(source)} {{0}})"
    if s == v:
        return wrap(target, "{0}")
    if v == "i64":
        return f"(i64.extend_i32{sign_of(source)} {{0}})"
    return wrap(target, "(i32.wrap_i64 {0})")


def from_float(
    s: lir.ValType, target: vocab.PrimitiveType, pointer: lir.ValType
) -> str:
    v = valtype(target, pointer)
    if target in FLOATS:
        return f"({v}.{'promote' if v == 'f64' else 'demote'}_{s} {{0}})"
    if target not in WIDTHS:
        return f"({v}.trunc_sat_{s}{sign_of(target)} {{0}})"
    # A narrow integer lives in an i32, so it saturates as a float first.
    low, high = limits(target, pointer)
    clamped = f"({s}.min ({s}.max {{0}} ({s}.const {low})) ({s}.const {high}))"
    return f"(i32.trunc_sat_{s}{sign_of(target)} {clamped})"


def reinterpret(
    source: vocab.PrimitiveType, target: vocab.PrimitiveType, pointer: lir.ValType
) -> str:
    """The bits of one number as another number of the same size."""
    s, v = valtype(source, pointer), valtype(target, pointer)
    if s != v:
        return f"({v}.reinterpret_{s} {{0}})"
    # Two integers of one size differ only in how a narrow one fills its i32.
    same = conversion(source, target, pointer)
    assert same is not None
    return same


#
# Number classes and instruction pieces
#


SIGNED: tuple[vocab.PrimitiveType, ...] = ("Int8", "Int16", "Int32", "Int64")
UNSIGNED: tuple[vocab.PrimitiveType, ...] = (
    "UInt8",
    "UInt16",
    "UInt32",
    "UInt64",
    "USize",
)
INTEGERS = SIGNED + UNSIGNED
FLOATS: tuple[vocab.PrimitiveType, ...] = ("Float32", "Float64")
NUMBERS = INTEGERS + FLOATS

OPCODES: Mapping[vocab.BinaryOperator, str] = {
    "==": "eq",
    "!=": "ne",
    "<": "lt",
    "<=": "le",
    ">": "gt",
    ">=": "ge",
    "+": "add",
    "-": "sub",
    "*": "mul",
    "%": "rem",
    ">>": "shr",
    "&": "and",
    "|": "or",
    "^": "xor",
    "<<": "shl",
}


# The integers narrower than the i32 that holds them.
WIDTHS: Mapping[vocab.PrimitiveType, int] = {
    "Int8": 8,
    "UInt8": 8,
    "Int16": 16,
    "UInt16": 16,
}


def limits(name: vocab.PrimitiveType, pointer: lir.ValType) -> tuple[int, int]:
    """The least and greatest values of an integer type."""
    bits = WIDTHS.get(name, 64 if valtype(name, pointer) == "i64" else 32)
    if name in UNSIGNED:
        return 0, (1 << bits) - 1
    return -(1 << (bits - 1)), (1 << (bits - 1)) - 1


def literal_fits(value: int, name: vocab.PrimitiveType, pointer: lir.ValType) -> bool:
    """Whether an integer literal, with its sign, is a value of the type."""
    low, high = limits(name, pointer)
    return low <= value <= high


def float_fits(value: float, name: vocab.PrimitiveType) -> bool:
    """Whether a float literal is finite once rounded to the type."""
    if name == "Float64":
        return math.isfinite(value)
    try:
        struct.pack("f", value)
    except OverflowError:
        return False
    return True


def wrap(name: vocab.PrimitiveType, instruction: str) -> str:
    """Bring a result back into range: narrow integers live in an i32."""
    match name:
        case "Int8":
            return f"(i32.extend8_s {instruction})"
        case "Int16":
            return f"(i32.extend16_s {instruction})"
        case "UInt8":
            return f"(i32.and {instruction} (i32.const 255))"
        case "UInt16":
            return f"(i32.and {instruction} (i32.const 65535))"
        case _:
            return instruction

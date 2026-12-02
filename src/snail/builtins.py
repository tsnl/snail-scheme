"""Primitive types: their Wasm representation, operators, conversions and views.

Operators and conversions have loose signatures: an operator takes two values of
one type, and a conversion takes any primitive. Lowering asks these tables for
the instruction that implements one at concrete types, and reports the operator
as undefined when the table has none. Nothing else checks them.

An instruction is a template of folded WAT, with `{0}` and `{1}` for operands.
"""

from collections.abc import Mapping

from . import lir, vocab
from . import types as t

__all__ = [
    "BYTES",
    "VALTYPES",
    "binary",
    "conversion",
    "literal_fits",
    "reference_equality",
    "unary",
    "views",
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
    # Targets are 32-bit: USize sizes memory and counts and indexes arrays.
    "USize": "i32",
    "Float32": "f32",
    "Float64": "f64",
    "Bool": "i32",
    "Unit": "i32",
}

# Text wraps a span of its UTF-8 bytes, and is represented as one.
BYTES = t.SpanType(t.PrimitiveType("UInt8"))


def views(type_: t.PrimitiveType) -> Mapping[str, t.Type]:
    """Builtin methods that return their receiver unchanged, typed anew."""
    return {"utf8": BYTES} if type_.name == "Text" else {}


def unary(operator: vocab.UnaryOperator, name: vocab.PrimitiveType) -> str | None:
    v = VALTYPES.get(name)
    match operator:
        case "+" if name in NUMBERS:
            return "{0}"
        case "-" if name in FLOATS:
            return f"({v}.neg {{0}})"
        case "-" if name in INTEGERS:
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
) -> tuple[str, vocab.PrimitiveType] | None:
    """The instruction for two operands of type `name`, and its result type.

    `&&` and `||` are control flow, not instructions; lowering handles them.
    """
    if name == "Text":
        return None
    v = VALTYPES[name]
    sign = "_u" if name in UNSIGNED else "_s" if name in SIGNED else ""
    if operator in ("==", "!=") and name != "Unit":
        return f"({v}.{OPCODES[operator]} {{0}} {{1}})", "Bool"
    if operator in ("<", "<=", ">", ">=") and name in NUMBERS:
        return f"({v}.{OPCODES[operator]}{sign} {{0}} {{1}})", "Bool"
    if operator in ("+", "-", "*") and name in NUMBERS:
        return wrap(name, f"({v}.{OPCODES[operator]} {{0}} {{1}})"), name
    if operator == "/" and name in NUMBERS:
        return wrap(name, f"({v}.div{sign} {{0}} {{1}})"), name
    if operator in ("%", ">>") and name in INTEGERS:
        return wrap(name, f"({v}.{OPCODES[operator]}{sign} {{0}} {{1}})"), name
    if operator in ("&", "|", "^", "<<") and name in INTEGERS:
        return wrap(name, f"({v}.{OPCODES[operator]} {{0}} {{1}})"), name
    return None


def reference_equality(operator: vocab.BinaryOperator) -> str | None:
    """Identity comparison of two references of one type."""
    match operator:
        case "==":
            return "(ref.eq {0} {1})"
        case "!=":
            return "(i32.eqz (ref.eq {0} {1}))"
        case _:
            return None


def conversion(source: vocab.PrimitiveType, target: vocab.PrimitiveType) -> str | None:
    """Convert between numbers; a float converts to an integer by saturating."""
    if source == target:
        return "{0}"
    if source not in NUMBERS or target not in NUMBERS:
        return None
    s, v = VALTYPES[source], VALTYPES[target]
    from_sign = "_u" if source in UNSIGNED else "_s"
    to_sign = "_u" if target in UNSIGNED else "_s"
    match source in FLOATS, target in FLOATS:
        case False, False if s == v:
            converted = "{0}"
        case False, False:
            converted = (
                f"(i64.extend_i32{from_sign} {{0}})"
                if v == "i64"
                else "(i32.wrap_i64 {0})"
            )
        case False, True:
            converted = f"({v}.convert_{s}{from_sign} {{0}})"
        case True, False:
            converted = f"({v}.trunc_sat_{s}{to_sign} {{0}})"
        case True, True:
            converted = f"({v}.{'promote' if v == 'f64' else 'demote'}_{s} {{0}})"
    return wrap(target, converted)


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


def literal_fits(value: int, name: vocab.PrimitiveType) -> bool:
    """Whether an integer literal is a value of the type.

    A literal in an expression is never negative: `-1` negates `1`. A pattern's
    literal carries its sign.
    """
    widths: Mapping[vocab.PrimitiveType, int] = {
        "Int8": 8,
        "UInt8": 8,
        "Int16": 16,
        "UInt16": 16,
    }
    bits = widths.get(name, 64 if VALTYPES[name] == "i64" else 32)
    if name in UNSIGNED:
        return 0 <= value < 1 << bits
    return -(1 << (bits - 1)) <= value < 1 << (bits - 1)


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

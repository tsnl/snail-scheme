"""Immutable, explicitly typed SSA records shared by lowering and emission."""

from dataclasses import dataclass
from typing import Literal

from . import vocab
from .source import Loc

__all__ = [
    "Block",
    "Branch",
    "Function",
    "Instruction",
    "Jump",
    "Layout",
    "Module",
    "Opcode",
    "Ref",
    "Return",
    "Scalar",
    "Type",
    "Value",
    "format_lir",
]


#
# Public API
#


def format_lir(module: Module) -> str:
    layouts = tuple(
        f"%{layout.name} = {'array' if layout.is_array else 'record'} {{ "
        + ", ".join(format_type(field) for field in layout.fields)
        + " }"
        for layout in module.layouts
    )
    return (
        "\n\n".join(
            (*layouts, *(format_function(function) for function in module.functions))
        )
        + "\n"
    )


@dataclass(frozen=True)
class Module:
    functions: tuple[Function, ...]
    layouts: tuple[Layout, ...]
    entry: str
    loc: Loc


@dataclass(frozen=True)
class Function:
    name: str
    parameters: tuple[Value, ...]
    result: Type
    blocks: tuple[Block, ...]
    link_name: str | None = None


@dataclass(frozen=True)
class Block:
    name: str
    parameters: tuple[Value, ...]
    instructions: tuple[Instruction, ...]
    terminator: Return | Jump | Branch


@dataclass(frozen=True)
class Instruction:
    result: Value
    opcode: Opcode
    operands: tuple[Value, ...] = ()
    immediate: str | int | float = ""


type Opcode = Literal[
    "const",
    "unary",
    "binary",
    "record",
    "array",
    "get",
    "index",
    "call",
    "test",
    "cast",
    "identity",
]
type Type = Scalar | Ref


@dataclass(frozen=True)
class Value:
    name: str
    type: Type


@dataclass(frozen=True)
class Return:
    value: Value


@dataclass(frozen=True)
class Jump:
    target: str
    arguments: tuple[Value, ...] = ()


@dataclass(frozen=True)
class Branch:
    condition: Value
    yes: str
    no: str


@dataclass(frozen=True)
class Layout:
    name: str
    fields: tuple[Type, ...]
    is_array: bool = False
    tag: int = 0


@dataclass(frozen=True)
class Scalar:
    name: vocab.PrimitiveType


@dataclass(frozen=True)
class Ref:
    name: str


#
# Readable IR formatting
#


def format_function(function: Function) -> str:
    parameters = ", ".join(
        format_type(v.type) + " %" + v.name for v in function.parameters
    )
    signature = f"@{function.name}({parameters}) -> {format_type(function.result)}"
    if function.link_name is not None:
        return f"extern {signature} from {function.link_name!r}"
    blocks = "\n".join(format_block(block) for block in function.blocks)
    return f"define {signature} {{\n{blocks}\n}}"


def format_block(block: Block) -> str:
    parameters = ", ".join(
        format_type(v.type) + " %" + v.name for v in block.parameters
    )
    instructions = tuple(
        f"  %{i.result.name}: {format_type(i.result.type)} = {i.opcode} "
        + (str(i.immediate) + " " if i.immediate != "" else "")
        + ", ".join("%" + v.name for v in i.operands)
        for i in block.instructions
    )
    match block.terminator:
        case Return(value=value):
            term = "return %" + value.name
        case Jump(target=target, arguments=arguments):
            term = (
                "jump "
                + target
                + "("
                + ", ".join("%" + v.name for v in arguments)
                + ")"
            )
        case Branch(condition=condition, yes=yes, no=no):
            term = f"branch %{condition.name}, {yes}, {no}"
        case _:  # pyright: ignore[reportUnnecessaryComparison]
            raise NotImplementedError()
    return f"{block.name}({parameters}):\n" + "\n".join((*instructions, "  " + term))


def format_type(type_: Type) -> str:
    return "%" + type_.name if isinstance(type_, Ref) else type_.name

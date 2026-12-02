"""Translate typed SSA blocks directly into WasmGC text."""

from dataclasses import dataclass

from . import lir
from .excepts import UserError

__all__ = ["emit"]


#
# Public API
#


def emit(module: lir.Module) -> str:
    return Emitter(module).emit_module()


#
# Module, layout, and function translation
#


@dataclass(frozen=True)
class Emitter:
    module: lir.Module

    def emit_module(self) -> str:
        types = self.emit_layout_groups(self.module.layouts, frozenset())
        imports = "\n".join(
            self.emit_function(f)
            for f in self.module.functions
            if f.link_name is not None
        )
        functions = "\n".join(
            self.emit_function(f) for f in self.module.functions if f.link_name is None
        )
        return f'(module\n{types}\n{imports}\n{functions}\n(export "main" (func ${self.module.entry}))\n{self.byte_accessors()}\n)\n'

    def emit_layout_groups(
        self,
        remaining: tuple[lir.Layout, ...],
        emitted: frozenset[str],
    ) -> str:
        if not remaining:
            return ""
        first = remaining[0]
        reachable = layout_dependencies(first.name, self.module.layouts)
        group = tuple(
            layout
            for layout in remaining
            if layout.name in reachable
            and first.name in layout_dependencies(layout.name, self.module.layouts)
        )
        names = frozenset(layout.name for layout in group)
        dependencies = (
            frozenset(
                dep
                for layout in group
                for dep in layout_dependencies(layout.name, self.module.layouts)
            )
            - names
            - emitted
        )
        if dependencies:
            dependency = next(
                layout for layout in remaining if layout.name in dependencies
            )
            ordered = (
                dependency,
                *(layout for layout in remaining if layout.name != dependency.name),
            )
            return self.emit_layout_groups(ordered, emitted)
        body = "\n".join(
            self.emit_layout(layout)
            for layout in sorted(group, key=lambda layout: layout.name)
        )
        rest = tuple(layout for layout in remaining if layout.name not in names)
        return (
            "(rec\n" + body + "\n)\n" + self.emit_layout_groups(rest, emitted | names)
        )

    def emit_layout(self, layout: lir.Layout) -> str:
        if layout.is_array:
            element = layout.fields[0]
            storage = "i8" if element == lir.Scalar("UInt8") else value_type(element)
            return f"(type ${layout.name} (array {storage}))"
        fields = " ".join(f"(field {value_type(field)})" for field in layout.fields)
        return f"(type ${layout.name} (struct (field i32) {fields}))"

    def emit_function(self, function: lir.Function) -> str:
        parameters = " ".join(
            f"(param ${v.name} {value_type(v.type)})" for v in function.parameters
        )
        result = (
            ""
            if function.link_name is not None and function.result == lir.Scalar("Unit")
            else f"(result {value_type(function.result)})"
        )
        if function.link_name is not None:
            return f'(import "snail_runtime" {quote(function.link_name)} (func ${function.name} {parameters} {result}))'
        values = tuple(
            v
            for b in function.blocks
            for v in (*b.parameters, *(i.result for i in b.instructions))
        )
        locals_ = " ".join(f"(local ${v.name} {value_type(v.type)})" for v in values)
        blocks = "\n".join(
            self.emit_block(block, index, function)
            for index, block in enumerate(function.blocks)
        )
        return f"(func ${function.name} {parameters} {result}\n(local $pc i32) {locals_}\n(loop $dispatch\n{blocks}\n(unreachable))\n(unreachable))"

    def emit_block(self, block: lir.Block, index: int, function: lir.Function) -> str:
        instructions = "\n".join(
            f"(local.set ${i.result.name} {self.emit_instruction(i)})"
            for i in block.instructions
        )
        terminator = self.emit_terminator(block.terminator, function)
        return f"(if (i32.eq (local.get $pc) (i32.const {index})) (then\n{instructions}\n{terminator}))"

    def emit_terminator(
        self,
        term: lir.Return | lir.Jump | lir.Branch,
        function: lir.Function,
    ) -> str:
        match term:
            case lir.Return(value=value):
                return f"(return {get(value)})"
            case lir.Jump(target=target, arguments=arguments):
                block = next(b for b in function.blocks if b.name == target)
                # Parallel block-parameter transfer: evaluate all sources first.
                values = "\n".join(get(v) for v in arguments)
                assignments = "\n".join(
                    f"(local.set ${p.name})" for p in reversed(block.parameters)
                )
                index = next(
                    i for i, b in enumerate(function.blocks) if b.name == target
                )
                return f"{values}\n{assignments}\n(local.set $pc (i32.const {index}))\n(br $dispatch)"
            case lir.Branch(condition=condition, yes=yes, no=no):
                yes_index = next(
                    i for i, b in enumerate(function.blocks) if b.name == yes
                )
                no_index = next(
                    i for i, b in enumerate(function.blocks) if b.name == no
                )
                return f"(local.set $pc (select (i32.const {yes_index}) (i32.const {no_index}) {get(condition)}))\n(br $dispatch)"
            case _:  # pyright: ignore[reportUnnecessaryComparison]
                raise NotImplementedError()

    def byte_accessors(self) -> str:
        layout = next(
            (
                layout_
                for layout_ in self.module.layouts
                if layout_.is_array and layout_.fields == (lir.Scalar("UInt8"),)
            ),
            None,
        )
        if layout is None:
            return ""
        return f"""(func (export "snail_bytes_length") (param $bytes (ref null ${layout.name})) (result i32)
    (array.len (local.get $bytes)))
(func (export "snail_bytes_get") (param $bytes (ref null ${layout.name})) (param $index i32) (result i32)
    (array.get_u ${layout.name} (local.get $bytes) (local.get $index)))"""

    #
    # SSA instruction translation
    #

    def emit_instruction(self, instruction: lir.Instruction) -> str:
        value, operands, immediate = (
            instruction.result,
            instruction.operands,
            instruction.immediate,
        )
        args = " ".join(map(get, operands))
        match instruction.opcode:
            case "const":
                return f"({value_type(value.type)}.const {immediate})"
            case "identity":
                return get(operands[0])
            case "array":
                assert isinstance(value.type, lir.Ref)
                return f"(array.new_fixed ${value.type.name} {len(operands)} {args})"
            case "record":
                assert isinstance(value.type, lir.Ref)
                layout = next(
                    layout_
                    for layout_ in self.module.layouts
                    if layout_.name == value.type.name
                )
                return f"(struct.new ${layout.name} (i32.const {layout.tag}) {args})"
            case "get":
                receiver = operands[0]
                assert isinstance(receiver.type, lir.Ref) and isinstance(immediate, int)
                return f"(struct.get ${receiver.type.name} {immediate + 1} {args})"
            case "index":
                receiver = operands[0]
                assert isinstance(receiver.type, lir.Ref)
                layout = next(
                    layout_
                    for layout_ in self.module.layouts
                    if layout_.name == receiver.type.name
                )
                suffix = "_u" if layout.fields[0] == lir.Scalar("UInt8") else ""
                return f"(array.get{suffix} ${receiver.type.name} {args})"
            case "call":
                function = next(f for f in self.module.functions if f.name == immediate)
                call = f"(call ${immediate} {args})"
                return (
                    f"(block (result i32) {call} (i32.const 0))"
                    if function.link_name is not None
                    and function.result == lir.Scalar("Unit")
                    else call
                )
            case "unary":
                return self.emit_unary(instruction)
            case "binary":
                return self.emit_binary(instruction)
            case "test":
                layout = next(
                    (
                        layout_
                        for layout_ in self.module.layouts
                        if layout_.name == immediate
                    ),
                    None,
                )
                if layout is None or not isinstance(operands[0].type, lir.Ref):
                    raise UserError(
                        self.module.loc,
                        "downcasts currently require boxed reference types",
                    )
                test = f"(ref.test (ref ${layout.name}) {args})"
                if layout.tag:
                    tag = f"(struct.get ${layout.name} 0 (ref.cast (ref ${layout.name}) {args}))"
                    return f"(if (result i32) {test} (then (i32.eq {tag} (i32.const {layout.tag}))) (else (i32.const 0)))"
                return test
            case "cast":
                assert isinstance(value.type, lir.Ref)
                return f"(ref.cast (ref ${value.type.name}) {args})"
            case _:  # pyright: ignore[reportUnnecessaryComparison]
                raise NotImplementedError()

    def emit_unary(self, instruction: lir.Instruction) -> str:
        operand = instruction.operands[0]
        if not isinstance(operand.type, lir.Scalar):
            raise UserError(self.module.loc, "unary operators require numeric operands")
        type_ = value_type(operand.type)
        value = get(operand)
        match instruction.immediate:
            case "+":
                return value
            case "!" | "truth":
                comparison = "eq" if instruction.immediate == "!" else "ne"
                return f"({type_}.{comparison} {value} ({type_}.const 0))"
            case "-":
                return normalize(
                    f"({type_}.neg {value})"
                    if type_.startswith("f")
                    else f"({type_}.sub ({type_}.const 0) {value})",
                    operand.type,
                )
            case "~":
                if type_.startswith("f"):
                    raise UserError(
                        self.module.loc, "bitwise negation requires an integer"
                    )
                return normalize(
                    f"({type_}.xor {value} ({type_}.const -1))", operand.type
                )
            case _:
                raise NotImplementedError()

    def emit_binary(self, instruction: lir.Instruction) -> str:
        left, right = instruction.operands
        operator = instruction.immediate
        args = f"{get(left)} {get(right)}"
        if isinstance(left.type, lir.Ref):
            if operator not in ("==", "!="):
                raise UserError(
                    self.module.loc, "operator is not defined for reference values"
                )
            equality = f"(ref.eq {args})"
            return equality if operator == "==" else f"(i32.eqz {equality})"
        type_ = value_type(left.type)
        floating = type_.startswith("f")
        suffix = "u" if left.type.name.startswith("UInt") else "s"
        match operator:
            case "+":
                op = "add"
            case "-":
                op = "sub"
            case "*":
                op = "mul"
            case "/":
                op = "div" if floating else "div_" + suffix
            case "%":
                op = "rem_" + suffix
            case "==":
                op = "eq"
            case "!=":
                op = "ne"
            case "<":
                op = "lt" if floating else "lt_" + suffix
            case "<=":
                op = "le" if floating else "le_" + suffix
            case ">":
                op = "gt" if floating else "gt_" + suffix
            case ">=":
                op = "ge" if floating else "ge_" + suffix
            case "&":
                op = "and"
            case "|":
                op = "or"
            case "^":
                op = "xor"
            case "<<":
                op = "shl"
            case ">>":
                op = "shr_" + suffix
            case _:
                raise NotImplementedError()
        if floating and operator in ("%", "&", "|", "^", "<<", ">>"):
            raise UserError(
                self.module.loc, "integer operator used on a floating-point value"
            )
        result = f"({type_}.{op} {args})"
        return normalize(result, instruction.result.type)


#
# Representation helpers
#


def layout_dependencies(
    name: str,
    layouts: tuple[lir.Layout, ...],
    seen: frozenset[str] = frozenset(),
) -> frozenset[str]:
    if name in seen:
        return seen
    layout = next(layout for layout in layouts if layout.name == name)
    return frozenset[str]().union(
        seen,
        (name,),
        *(
            layout_dependencies(field.name, layouts, seen | {name})
            for field in layout.fields
            if isinstance(field, lir.Ref)
        ),
    )


def value_type(type_: lir.Type) -> str:
    if isinstance(type_, lir.Ref):
        return f"(ref null ${type_.name})"
    match type_.name:
        case "Int64" | "UInt64":
            return "i64"
        case "Float32":
            return "f32"
        case "Float64":
            return "f64"
        case (
            "Int8" | "Int16" | "Int32" | "UInt8" | "UInt16" | "UInt32" | "Bool" | "Unit"
        ):
            return "i32"
        case _:
            raise NotImplementedError()


def get(value: lir.Value) -> str:
    return f"(local.get ${value.name})"


def normalize(expression: str, type_: lir.Type) -> str:
    if type_ == lir.Scalar("Int8"):
        return f"(i32.extend8_s {expression})"
    if type_ == lir.Scalar("Int16"):
        return f"(i32.extend16_s {expression})"
    if type_ == lir.Scalar("UInt8"):
        return f"(i32.and {expression} (i32.const 255))"
    if type_ == lir.Scalar("UInt16"):
        return f"(i32.and {expression} (i32.const 65535))"
    return expression


def quote(text: str) -> str:
    # WAT strings use byte escapes, not JSON's Unicode escapes.
    return (
        '"'
        + "".join(
            chr(b) if 32 <= b < 127 and b not in (34, 92) else f"\\{b:02x}"
            for b in text.encode()
        )
        + '"'
    )

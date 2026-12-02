"""Print the lowered program as WasmGC text.

Every decision is already made in the IR, so printing cannot fail. Two things
are settled here because they are properties of where an expression sits:

- A call in tail position becomes `return_call`, so recursion runs in constant
  stack. Recursion is the language's only loop, which makes this required.
- A `let` or sequence in operand position is wrapped in a block; in a body or a
  branch, its instructions run in line.

All types share one recursion group. Types in one group are distinct even when
their fields match, so `ref.test` tells structs apart without a tag.
"""

from collections.abc import Iterator

from . import lir

__all__ = ["emit"]


#
# Public API
#


def emit(module: lir.Module) -> str:
    functions = module.functions
    sections = (
        "(rec\n" + "\n".join(map(emit_layout, module.layouts)) + ")"
        if module.layouts
        else "",
        *(emit_import(f) for f in functions if f.link_name is not None),
        *map(emit_vtable, module.vtables),
        declare_references(module.vtables),
        *(emit_function(f) for f in functions if f.link_name is None),
        f'(export "main" (func {ident(module.entry)}))',
        byte_accessors(module.layouts),
    )
    return "(module\n" + "\n".join(s for s in sections if s) + ")\n"


#
# Types and module fields
#


def emit_layout(layout: lir.Layout) -> str:
    match layout:
        case lir.Struct(name=name, fields=fields):
            spelled = " ".join(f"(field {value_type(f)})" for f in fields)
            return f"(type {ident(name)} (struct {spelled}))"
        case lir.Array(name=name, element=element, packed=packed):
            return f"(type {ident(name)} (array {'i8' if packed else value_type(element)}))"
        case lir.Signature(name=name, parameters=parameters, result=result):
            spelled = " ".join(f"(param {value_type(p)})" for p in parameters)
            return (
                f"(type {ident(name)} (func {spelled} (result {value_type(result)})))"
            )


def emit_import(function: lir.Function) -> str:
    """Import an extern. A Unit result is the i32 a JS `undefined` converts to: 0."""
    assert function.link_name is not None
    return (
        f'(import "snail_runtime" {quote(function.link_name)} '
        f"(func {ident(function.name)} {signature(function)}))"
    )


def emit_vtable(vtable: lir.Vtable) -> str:
    references = " ".join(f"(ref.func {ident(f)})" for f in vtable.functions)
    layout = ident(vtable.layout)
    return f"(global {ident(vtable.name)} (ref {layout}) (struct.new {layout} {references}))"


def declare_references(vtables: tuple[lir.Vtable, ...]) -> str:
    """A function taken by `ref.func` must be declared as referenced."""
    functions = " ".join(ident(f) for v in vtables for f in v.functions)
    return f"(elem declare func {functions})" if functions else ""


def emit_function(function: lir.Function) -> str:
    assert function.body is not None
    declared = f" (type {ident(function.signature)})" if function.signature else ""
    locals_ = dict(lets(function.body))
    spelled = "".join(
        f"\n  (local {ident(n)} {value_type(t)})" for n, t in locals_.items()
    )
    body = indent(sequence(function.body, tail=True))
    return f"(func {ident(function.name)}{declared} {signature(function)}{spelled}\n{body})"


def signature(function: lir.Function) -> str:
    parameters = " ".join(
        f"(param {ident(p.name)} {value_type(p.type)})" for p in function.parameters
    )
    return f"{parameters} (result {value_type(function.result)})"


def byte_accessors(layouts: tuple[lir.Layout, ...]) -> str:
    """Let the runtime read byte arrays, which are opaque to JavaScript."""
    bytes_ = next((a for a in layouts if isinstance(a, lir.Array) and a.packed), None)
    if bytes_ is None:
        return ""
    name = ident(bytes_.name)
    return (
        f'(func (export "snail_bytes_length") (param $bytes (ref null {name})) (result i32)\n'
        f"  (array.len (local.get $bytes)))\n"
        f'(func (export "snail_bytes_get") (param $bytes (ref null {name})) (param $index i32) (result i32)\n'
        f"  (array.get_u {name} (local.get $bytes) (local.get $index)))"
    )


#
# Expressions
#


def sequence(expr: lir.Expr, tail: bool) -> tuple[str, ...]:
    """Instructions that leave the expression's value on the stack."""
    match expr:
        case lir.Let(name=name, value=value, body=body):
            return (
                f"(local.set {ident(name)} {operand(value)})",
                *sequence(body, tail),
            )
        case lir.Seq(first=first, then=then):
            return (f"(drop {operand(first)})", *sequence(then, tail))
        case _:
            return (instruction(expr, tail),)


def operand(expr: lir.Expr) -> str:
    """One folded instruction, as an operand must be."""
    instructions = sequence(expr, tail=False)
    if len(instructions) == 1:
        return instructions[0]
    return f"(block (result {value_type(expr.type)})\n{indent(instructions)})"


def instruction(expr: lir.Expr, tail: bool) -> str:
    match expr:
        case lir.Const(type=type_, value=value):
            return f"({type_.valtype}.const {value})"
        case lir.Local(name=name):
            return f"(local.get {ident(name)})"
        case lir.If(condition=condition, then=then, otherwise=otherwise):
            return (
                f"(if (result {value_type(expr.type)}) {operand(condition)}\n"
                f"  (then\n{indent(sequence(then, tail), 2)})\n"
                f"  (else\n{indent(sequence(otherwise, tail), 2)}))"
            )
        case lir.Builtin(template=template, operands=values):
            return template.format(*map(operand, values))
        case lir.Call(function=function, arguments=arguments):
            call = "return_call" if tail else "call"
            return f"({call} {ident(function)} {operands(arguments)})"
        case lir.CallRef(signature=signature_, callee=callee, arguments=arguments):
            call = "return_call_ref" if tail else "call_ref"
            return f"({call} {ident(signature_)} {operands((*arguments, callee))})"
        case lir.New(layout=layout, operands=values):
            return f"(struct.new {ident(layout)} {operands(values)})"
        case lir.NewArray(layout=layout, elements=elements):
            return f"(array.new_fixed {ident(layout)} {len(elements)} {operands(elements)})"
        case lir.Get(layout=layout, index=index, receiver=receiver):
            return f"(struct.get {ident(layout)} {index} {operand(receiver)})"
        case lir.Index(layout=layout, receiver=receiver, index=index, packed=packed):
            get = "array.get_u" if packed else "array.get"
            return f"({get} {ident(layout)} {operand(receiver)} {operand(index)})"
        case lir.Global(name=name):
            return f"(global.get {ident(name)})"
        case lir.Test(layout=layout, value=value):
            return f"(ref.test (ref {ident(layout)}) {operand(value)})"
        case lir.Cast(layout=layout, value=value):
            return f"(ref.cast (ref null {ident(layout)}) {operand(value)})"
        case lir.Let() | lir.Seq():
            return operand(expr)


def lets(expr: lir.Expr) -> Iterator[tuple[str, lir.Type]]:
    """Every local a body binds, with its type."""
    if isinstance(expr, lir.Let):
        yield expr.name, expr.value.type
    for child in children(expr):
        yield from lets(child)


def children(expr: lir.Expr) -> tuple[lir.Expr, ...]:
    match expr:
        case lir.Const() | lir.Local() | lir.Global():
            return ()
        case lir.Let(value=value, body=body):
            return (value, body)
        case lir.Seq(first=first, then=then):
            return (first, then)
        case lir.If(condition=condition, then=then, otherwise=otherwise):
            return (condition, then, otherwise)
        case lir.Builtin(operands=values) | lir.New(operands=values):
            return values
        case lir.Call(arguments=arguments):
            return arguments
        case lir.CallRef(callee=callee, arguments=arguments):
            return (*arguments, callee)
        case lir.NewArray(elements=elements):
            return elements
        case lir.Get(receiver=receiver):
            return (receiver,)
        case lir.Index(receiver=receiver, index=index):
            return (receiver, index)
        case lir.Test(value=value) | lir.Cast(value=value):
            return (value,)


#
# Spelling
#


def value_type(type_: lir.Type) -> str:
    match type_:
        case lir.Scalar(valtype=valtype):
            return valtype
        case lir.Ref(layout=layout):
            return f"(ref null {ident(layout)})"
        case lir.Object():
            return "eqref"
        case lir.Func(signature=signature_):
            return f"(ref {ident(signature_)})"


def ident(name: str) -> str:
    """A quoted identifier, so names can read as source spells them."""
    return f'$"{name}"'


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


def operands(exprs: tuple[lir.Expr, ...]) -> str:
    return " ".join(map(operand, exprs))


def indent(lines: tuple[str, ...], depth: int = 1) -> str:
    prefix = "  " * depth
    return "\n".join(prefix + line.replace("\n", "\n" + prefix) for line in lines)

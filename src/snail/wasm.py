"""Print the lowered program as WasmGC text.

Every decision is already made in the IR, so printing cannot fail. Three things
are settled here because they are properties of where an expression sits:

- A call in tail position becomes `return_call`, so recursion runs in constant
  stack. Recursion is the language's only loop, which makes this required.
- A `let` or sequence in operand position is wrapped in a block; in a body or a
  branch, its instructions run in line.
- A `let` gets a Wasm local of its own. A Wasm local belongs to its whole
  function, so a name that the function binds more than once is numbered.

All types share one recursion group, so types may refer to one another freely.
"""

from collections.abc import Iterator, Mapping
from dataclasses import replace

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
        *(f"(data {ident(d.name)} {quote(d.content)})" for d in module.data),
        declare_references(functions),
        *(emit_function(f) for f in functions if f.link_name is None),
    )
    return "(module\n" + "\n".join(s for s in sections if s) + ")\n"


#
# Types and module fields
#


def emit_layout(layout: lir.Layout) -> str:
    match layout:
        case lir.Struct(name=name, fields=fields, parent=parent, open=open_):
            spelled = f"(struct {' '.join(f'(field {value_type(f)})' for f in fields)})"
            if parent is not None:
                spelled = f"(sub final {ident(parent)} {spelled})"
            elif open_:
                spelled = f"(sub {spelled})"
            return f"(type {ident(name)} {spelled})"
        case lir.Array(name=name, element=element, packed=packed, writable=writable):
            spelled = "i8" if packed else value_type(element)
            if writable:
                spelled = f"(mut {spelled})"
            return f"(type {ident(name)} (array {spelled}))"
        case lir.Signature(name=name, parameters=parameters, result=result_):
            spelled = " ".join(
                f"(param {value_type(p)})"
                for p in parameters
                if not isinstance(p, lir.Empty)
            )
            return f"(type {ident(name)} (func {spelled}{result(result_)}))"


def emit_import(function: lir.Function) -> str:
    """Import an extern. A Unit result is the i32 a JS `undefined` converts to: 0."""
    assert function.link_name is not None
    return (
        f'(import "snail_runtime" {quote(function.link_name)} '
        f"(func {ident(function.name)} {signature(function)}))"
    )


def declare_references(functions: tuple[lir.Function, ...]) -> str:
    """A function taken by `ref.func` must be declared as referenced."""
    named = dict.fromkeys(
        e.function
        for f in functions
        if f.body is not None
        for e in walk(f.body)
        if isinstance(e, lir.RefFunc)
    )
    return f"(elem declare func {' '.join(map(ident, named))})" if named else ""


def walk(expr: lir.Expr) -> Iterator[lir.Expr]:
    yield expr
    for child in children(expr):
        yield from walk(child)


def emit_function(function: lir.Function) -> str:
    assert function.body is not None
    scoped = scope_lets(function.body, function.parameters)
    locals_ = {n: t for n, t in lets(scoped) if not isinstance(t, lir.Empty)}
    spelled = "".join(
        f"\n  (local {ident(n)} {value_type(t)})" for n, t in locals_.items()
    )
    body = indent(sequence(scoped, tail=True))
    export = f" (export {quote(function.export)})" if function.export else ""
    if function.signature is not None:
        export += f" (type {ident(function.signature)})"
    return (
        f"(func {ident(function.name)}{export} {signature(function)}{spelled}\n{body})"
    )


def scope_lets(body: lir.Expr, parameters: tuple[lir.Local, ...]) -> lir.Expr:
    """Name each `let` apart from every other binding in its function.

    A `let` binds its name in its body alone, so one function may bind a name
    twice, even at two types: `f(1)(2)` binds `closure@1:1` for each call. The
    first binding of a name keeps it; a later one is numbered.
    """
    taken = {p.name for p in parameters}

    def fresh(name: str) -> str:
        count, candidate = 1, name
        while candidate in taken:
            count += 1
            candidate = f"{name}#{count}"
        taken.add(candidate)
        return candidate

    def rename(expr: lir.Expr, names: Mapping[str, str]) -> lir.Expr:
        match expr:
            case lir.Local(name=name):
                return replace(expr, name=names.get(name, name))
            case lir.Let(name=name, value=value, body=inner):
                value = rename(value, names)
                bound = fresh(name)
                return lir.Let(bound, value, rename(inner, {**names, name: bound}))
            case _:
                return lir.map_children(expr, lambda e: rename(e, names))

    return rename(body, {})


def signature(function: lir.Function) -> str:
    parameters = " ".join(
        f"(param {ident(p.name)} {value_type(p.type)})"
        for p in function.parameters
        if not isinstance(p.type, lir.Empty)
    )
    return f"{parameters}{result(function.result)}"


def result(type_: lir.Type) -> str:
    """A result clause; a type of size zero has none."""
    return "" if isinstance(type_, lir.Empty) else f" (result {value_type(type_)})"


#
# Expressions
#


def sequence(expr: lir.Expr, tail: bool) -> tuple[str, ...]:
    """Instructions that leave the expression's value on the stack.

    A value of size zero leaves nothing, but what computes it still runs.
    """
    match expr:
        case lir.Let(value=value, body=body) if isinstance(value.type, lir.Empty):
            return (*sequence(value, tail=False), *sequence(body, tail))
        case lir.Let(name=name, value=value, body=body):
            return (
                f"(local.set {ident(name)} {operand(value)})",
                *sequence(body, tail),
            )
        case lir.Seq(first=first, then=then):
            return (*discard(first), *sequence(then, tail))
        case lir.New(operands=values) if isinstance(expr.type, lir.Empty):
            return tuple(i for v in values for i in discard(v))
        case lir.NewArray(elements=values) if isinstance(expr.type, lir.Empty):
            return tuple(i for v in values for i in discard(v))
        case lir.Index(receiver=receiver, index=index) if isinstance(
            expr.type, lir.Empty
        ):
            return (*discard(receiver), *discard(index))
        case _:
            return (instruction(expr, tail),)


def discard(expr: lir.Expr) -> tuple[str, ...]:
    """Run an expression for its effects alone."""
    if isinstance(expr.type, lir.Empty):
        return sequence(expr, tail=False)
    return (f"(drop {operand(expr)})",)


def operand(expr: lir.Expr) -> str:
    """One folded instruction, as an operand must be."""
    instructions = sequence(expr, tail=False)
    if len(instructions) == 1:
        return instructions[0]
    if not instructions:
        return "(nop)"
    return f"(block{result(expr.type)}\n{indent(instructions)})"


def instruction(expr: lir.Expr, tail: bool) -> str:
    match expr:
        case lir.Const(type=type_, value=value):
            return f"({type_.valtype}.const {value})"
        case lir.Nothing():
            return "(nop)"
        case lir.Local(type=lir.Empty()):
            return "(nop)"
        case lir.Local(name=name):
            return f"(local.get {ident(name)})"
        case lir.If(condition=condition, then=then, otherwise=otherwise):
            return (
                f"(if{result(expr.type)} {operand(condition)}\n"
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
        case lir.RefFunc(function=function):
            return f"(ref.func {ident(function)})"
        case lir.New(layout=layout, operands=values):
            return f"(struct.new {ident(layout)} {operands(values)})"
        case lir.NewArray(layout=layout, elements=elements):
            return f"(array.new_fixed {ident(layout)} {len(elements)} {operands(elements)})"
        case lir.NewData(layout=layout, data=data, length=length):
            return (
                f"(array.new_data {ident(layout)} {ident(data)}"
                f" (i32.const 0) (i32.const {length}))"
            )
        case lir.Get(layout=layout, index=index, receiver=receiver):
            return f"(struct.get {ident(layout)} {index} {operand(receiver)})"
        case lir.Cast(layout=layout, value=value):
            return f"(ref.cast (ref null {ident(layout)}) {operand(value)})"
        case lir.Unreachable():
            return "(unreachable)"
        case lir.Index(layout=layout, receiver=receiver, index=index, packed=packed):
            get = "array.get_u" if packed else "array.get"
            return f"({get} {ident(layout)} {operand(receiver)} {operand(index)})"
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
        case (
            lir.Const()
            | lir.Nothing()
            | lir.Local()
            | lir.Unreachable()
            | lir.RefFunc()
            | lir.NewData()
        ):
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
        case lir.Cast(value=value):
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
        case lir.Func(signature=signature_):
            return f"(ref {ident(signature_)})"
        case lir.Empty():
            raise AssertionError("a value of size zero has no Wasm type")


def ident(name: str) -> str:
    """A quoted identifier, so names can read as source spells them."""
    return f'$"{name}"'


def quote(text: str | bytes) -> str:
    # WAT strings use byte escapes, not JSON's Unicode escapes.
    content = text.encode() if isinstance(text, str) else text
    return (
        '"'
        + "".join(
            chr(b) if 32 <= b < 127 and b not in (34, 92) else f"\\{b:02x}"
            for b in content
        )
        + '"'
    )


def operands(exprs: tuple[lir.Expr, ...]) -> str:
    return " ".join(map(operand, exprs))


def indent(lines: tuple[str, ...], depth: int = 1) -> str:
    prefix = "  " * depth
    return "\n".join(prefix + line.replace("\n", "\n" + prefix) for line in lines)

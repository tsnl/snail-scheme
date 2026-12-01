//! The syntax of one module, as the parser builds it from the tree.
//!
//! The names here are the grammar's (`grammar.js`): a `definition` node
//! becomes a `Definition`, a `match_arm` a `MatchArm`. What the tree keeps
//! and this does not: parentheses, punctuation, comments, and the ERROR
//! and MISSING nodes, which became feedback and holes.
//!
//! - One `Expr` serves terms and types. `Vec(u8)` is a call, `(A, i64)` a
//!   tuple, `Fn(A) E -> B` a function type and a row, `IO + E`, a binary
//!   expression. Which is which is the checker's to say.
//! - Every node has a `Span`, and a name has its own: `Name`.
//! - `ExprKind::Hole` and `PatternKind::Hole` stand where the text did not
//!   parse. The parser reported that place once, so a later pass reports
//!   nothing about a hole.
//! - Literals are cooked: an integer is its value, a string its
//!   characters. A float keeps its digits, since its width is not known.

use crate::source::Span;
use crate::symbol::Symbol;

/// A name where it is written. A name that did not parse has the empty
/// text, and was reported where it is missing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Name {
    pub symbol: Symbol,
    pub span: Span,
}

// ---- Modules ----

/// A file. Its `export` and `import` declarations come first if it has
/// them, at most one of each; then its declarations, in order.
#[derive(Clone, Debug)]
pub struct Module {
    pub span: Span,
    pub export: Option<ExportDeclaration>,
    pub import: Option<ImportDeclaration>,
    pub declarations: Vec<Declaration>,
}

/// `export { fibonacci, Color }`
#[derive(Clone, Debug)]
pub struct ExportDeclaration {
    pub span: Span,
    pub names: Vec<Name>,
}

/// `import { resin.core.vec { Vec, map } examples.list }`
#[derive(Clone, Debug)]
pub struct ImportDeclaration {
    pub span: Span,
    pub imports: Vec<Import>,
}

/// One module and what is taken from it. Without a list, `names` is `None`
/// and every name the module exports is taken.
#[derive(Clone, Debug)]
pub struct Import {
    pub span: Span,
    pub path: ModulePath,
    pub names: Option<Vec<Name>>,
}

/// `resin.core.vec`
#[derive(Clone, Debug)]
pub struct ModulePath {
    pub span: Span,
    pub segments: Vec<Name>,
}

// ---- Declarations ----

/// An item of a module, with the attributes written before it.
#[derive(Clone, Debug)]
pub struct Declaration {
    pub span: Span,
    pub attributes: Vec<Attribute>,
    pub kind: DeclarationKind,
}

#[derive(Clone, Debug)]
pub enum DeclarationKind {
    Definition(Definition),
    Struct(StructDeclaration),
    Enum(EnumDeclaration),
    Effect(EffectDeclaration),
    Trait(TraitDeclaration),
    Impl(ImplDeclaration),
    Extern(ExternDeclaration),
}

/// `[derive(Eq, Repr)]`
#[derive(Clone, Debug)]
pub struct Attribute {
    pub span: Span,
    pub name: Name,
    pub arguments: Vec<Expr>,
}

/// `for (A: Type, E: Effect) where (A: Ord)`
#[derive(Clone, Debug)]
pub struct Generics {
    pub span: Span,
    pub parameters: Vec<Parameter>,
    pub constraints: Vec<Constraint>,
}

/// `A: Ord`: the type, then the trait it implements.
#[derive(Clone, Debug)]
pub struct Constraint {
    pub span: Span,
    pub type_: Expr,
    pub trait_: Expr,
}

/// `x: A`, in any parameter list but a lambda's and a function type's.
#[derive(Clone, Debug)]
pub struct Parameter {
    pub span: Span,
    pub name: Name,
    pub type_: Expr,
}

/// `def f(x: A) E -> B = body` or `def pi: f64 = 3.14`, at the top level
/// or in a group of local definitions.
#[derive(Clone, Debug)]
pub struct Definition {
    pub span: Span,
    pub generics: Option<Generics>,
    pub name: Name,
    pub kind: DefinitionKind,
    pub body: Expr,
}

#[derive(Clone, Debug)]
pub enum DefinitionKind {
    /// `(x: A) E -> B`
    Function(Header),
    /// `: f64`, the type of a value.
    Value(Expr),
}

/// What a function takes, performs and gives: `(x: A) E -> B`. No row is
/// the empty row. The grammar calls this `_signature`; a `Signature` here
/// is the grammar's `signature`, a member that is declared and not defined.
#[derive(Clone, Debug)]
pub struct Header {
    pub parameters: Vec<Parameter>,
    pub row: Option<Expr>,
    pub result: Expr,
}

/// `struct Vec3(T: Type) { x: T, y: T, z: T }`. `parameters` is `None`
/// when no parentheses are written.
#[derive(Clone, Debug)]
pub struct StructDeclaration {
    pub span: Span,
    pub name: Name,
    pub parameters: Option<Vec<Parameter>>,
    pub fields: Vec<FieldDeclaration>,
}

#[derive(Clone, Debug)]
pub struct FieldDeclaration {
    pub span: Span,
    pub name: Name,
    pub type_: Expr,
}

/// `enum List(T: Type) = Empty | Cons(T, Box(List(T)))`
#[derive(Clone, Debug)]
pub struct EnumDeclaration {
    pub span: Span,
    pub name: Name,
    pub parameters: Option<Vec<Parameter>>,
    pub variants: Vec<Variant>,
}

/// `Cons(T, Box(List(T)))`. `payload` is `None` when no parentheses are
/// written.
#[derive(Clone, Debug)]
pub struct Variant {
    pub span: Span,
    pub name: Name,
    pub payload: Option<Vec<Expr>>,
}

/// `effect Yield(T: Type) = yield: Fn(item: T) -> ()`
#[derive(Clone, Debug)]
pub struct EffectDeclaration {
    pub span: Span,
    pub name: Name,
    pub parameters: Option<Vec<Parameter>>,
    pub operations: Vec<Signature>,
}

/// `trait ToHex = to_hex: Fn(value: Self) -> String`
#[derive(Clone, Debug)]
pub struct TraitDeclaration {
    pub span: Span,
    pub name: Name,
    pub parameters: Option<Vec<Parameter>>,
    pub members: Vec<Signature>,
}

/// A member that is declared and not defined: `raise: Fn(message: String)
/// -> Never`, or an associated type, `Item: Type`.
#[derive(Clone, Debug)]
pub struct Signature {
    pub span: Span,
    pub name: Name,
    pub type_: Expr,
}

/// `impl Vec3(u8): ToHex = fun to_hex(value: Self) -> String = ...`
#[derive(Clone, Debug)]
pub struct ImplDeclaration {
    pub span: Span,
    pub generics: Option<Generics>,
    pub type_: Expr,
    pub trait_: Expr,
    pub members: Vec<ImplMember>,
}

#[derive(Clone, Debug)]
pub enum ImplMember {
    Type(TypeMember),
    Function(Implementation),
}

/// `Item = i64`, or `Mapped(B: Type) = List(B)`.
#[derive(Clone, Debug)]
pub struct TypeMember {
    pub span: Span,
    pub name: Name,
    pub parameters: Option<Vec<Parameter>>,
    pub value: Expr,
}

/// `fun name(x: A) E -> B = body`: a trait's function in an `impl`, or a
/// clause of a `handle`. In a clause the row may be the mark `Return` or
/// `Continue`; that is the checker's to read.
#[derive(Clone, Debug)]
pub struct Implementation {
    pub span: Span,
    pub name: Name,
    pub header: Header,
    pub body: Expr,
}

/// `extern name: Fn(...) IO -> ... = symbol`
#[derive(Clone, Debug)]
pub struct ExternDeclaration {
    pub span: Span,
    pub generics: Option<Generics>,
    pub name: Name,
    pub type_: Expr,
    pub symbol: Option<Expr>,
}

// ---- Expressions ----

#[derive(Clone, Debug)]
pub struct Expr {
    pub span: Span,
    pub kind: ExprKind,
}

#[derive(Clone, Debug)]
pub enum ExprKind {
    /// Text that did not parse, reported once where it is.
    Hole,
    Name(Symbol),
    Literal(Literal),
    /// `()`
    Unit,
    /// `(a, b)`
    Tuple(Vec<Expr>),
    /// `(a; b; c)`: each in turn, and the value is the last.
    Sequence(Vec<Expr>),
    /// `[a, b, c]`
    Array(Vec<Expr>),
    /// `{ v with x = 1.0 }`
    Update {
        value: Box<Expr>,
        fields: Vec<FieldInitializer>,
    },
    /// `continue(answer)`, or `continue(answer) with count = count + 1`,
    /// which also says what the handler's `var`s are from here on.
    Continue {
        answer: Box<Expr>,
        rebindings: Vec<FieldInitializer>,
    },
    /// `f(x, y)`, and also `Vec(u8)`.
    Call {
        function: Box<Expr>,
        arguments: Vec<Expr>,
    },
    /// `v.x`
    Field {
        value: Box<Expr>,
        field: Name,
    },
    /// `List::Cons`, `Self::Item`, `Exn::raise`.
    Path {
        scope: Box<Expr>,
        name: Name,
    },
    /// `e?`
    Try(Box<Expr>),
    /// `Vec3 { x = 1.0, y = 2.0, z = 3.0 }`
    Construct {
        type_: Box<Expr>,
        fields: Vec<FieldInitializer>,
    },
    Binary {
        operator: BinaryOperator,
        left: Box<Expr>,
        right: Box<Expr>,
    },
    Unary {
        operator: UnaryOperator,
        operand: Box<Expr>,
    },
    /// `let pattern: type = value in body`
    Let {
        pattern: Box<Pattern>,
        type_: Option<Box<Expr>>,
        value: Box<Expr>,
        body: Box<Expr>,
    },
    /// `def f(...) = ... def g(...) = ... in body`: one group, in which
    /// each may call each.
    LocalDefinitions {
        definitions: Vec<Definition>,
        body: Box<Expr>,
    },
    If {
        condition: Box<Expr>,
        consequence: Box<Expr>,
        alternative: Box<Expr>,
    },
    Match {
        value: Box<Expr>,
        arms: Vec<MatchArm>,
    },
    /// `handle body with var ... fun ...`
    Handle {
        body: Box<Expr>,
        variables: Vec<HandlerVariable>,
        clauses: Vec<Implementation>,
    },
    /// `|x, y: T| body`, and `|| body` with no parameters.
    Lambda {
        parameters: Vec<LambdaParameter>,
        body: Box<Expr>,
    },
    /// `Fn(A) E -> B` or `FnOnce(item: T) -> ()`.
    FunctionType {
        kind: FunctionKind,
        parameters: Vec<FunctionTypeParameter>,
        row: Option<Box<Expr>>,
        result: Box<Expr>,
    },
}

#[derive(Clone, Debug, PartialEq)]
pub enum Literal {
    Integer(u128),
    /// The digits as written, without underscores: `3.14`, `1e-3`.
    Float(String),
    String(String),
    Char(char),
    Boolean(bool),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BinaryOperator {
    Or,
    And,
    Equal,
    NotEqual,
    Less,
    LessOrEqual,
    Greater,
    GreaterOrEqual,
    Add,
    Subtract,
    Multiply,
    Divide,
    Remainder,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UnaryOperator {
    Not,
    Negate,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FunctionKind {
    Fn,
    FnOnce,
}

/// `x = value`, in a construction, an update or a `continue ... with`.
#[derive(Clone, Debug)]
pub struct FieldInitializer {
    pub span: Span,
    pub name: Name,
    pub value: Expr,
}

/// `| pattern -> body`
#[derive(Clone, Debug)]
pub struct MatchArm {
    pub span: Span,
    pub pattern: Pattern,
    pub body: Expr,
}

/// `var count: i64 = 0`: the handler's state and where it starts.
#[derive(Clone, Debug)]
pub struct HandlerVariable {
    pub span: Span,
    pub name: Name,
    pub type_: Expr,
    pub value: Expr,
}

/// `x`, or `x: T`.
#[derive(Clone, Debug)]
pub struct LambdaParameter {
    pub span: Span,
    pub name: Name,
    pub type_: Option<Expr>,
}

/// `T`, or `item: T`.
#[derive(Clone, Debug)]
pub struct FunctionTypeParameter {
    pub span: Span,
    pub name: Option<Name>,
    pub type_: Expr,
}

// ---- Patterns ----

#[derive(Clone, Debug)]
pub struct Pattern {
    pub span: Span,
    pub kind: PatternKind,
}

#[derive(Clone, Debug)]
pub enum PatternKind {
    /// Text that did not parse, reported once where it is.
    Hole,
    /// `_`
    Wildcard,
    /// A bare name binds what it matches.
    Binding(Symbol),
    /// `-1`, `"text"`, `'c'`, `true`.
    Literal { negated: bool, literal: Literal },
    /// `List::Cons(x, rest)`, or `Color::Red` with no parentheses, when
    /// `arguments` is `None`.
    Constructor {
        constructor: Path,
        arguments: Option<Vec<Pattern>>,
    },
    /// `()`
    Unit,
    /// `(a, b)`
    Tuple(Vec<Pattern>),
    /// `Vec3 { x, y = 0.0 }`
    Struct {
        type_: Path,
        fields: Vec<FieldPattern>,
    },
}

/// `List::Cons`: names joined by `::`. A struct pattern's may be one name.
#[derive(Clone, Debug)]
pub struct Path {
    pub span: Span,
    pub segments: Vec<Name>,
}

/// `y = 0.0`. A field written alone, `x`, binds the field to its own name,
/// and is built as `x = x`.
#[derive(Clone, Debug)]
pub struct FieldPattern {
    pub span: Span,
    pub name: Name,
    pub pattern: Pattern,
}

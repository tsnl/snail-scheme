//! The AST as indented S-expressions, for tests and for `resin parse`.
//!
//! In: a `Module`. Out: text with no spans, the same for the same tree. A
//! node becomes a list headed by what it is; its parts follow, those that
//! may be left out labelled, as in `(def f (parameters (n i32)) (result
//! i32) body)`. A list that fits in 80 columns stays on one line; a longer
//! one keeps its leading atoms on its first line and puts each other part
//! on a line of its own.

use crate::ast::*;

// ---- S-expressions ----

enum Sexp {
    Atom(String),
    List(Vec<Sexp>),
}

fn atom(text: impl ToString) -> Sexp {
    Sexp::Atom(text.to_string())
}

/// `(head part ...)`
fn list(head: &str, parts: impl IntoIterator<Item = Sexp>) -> Sexp {
    Sexp::List(std::iter::once(atom(head)).chain(parts).collect())
}

/// The width a list may take on one line, its indentation included.
const WIDTH: usize = 80;

fn write(out: &mut String, sexp: &Sexp, indent: usize) {
    let flat = flat(sexp);
    let parts = match sexp {
        Sexp::List(parts) if indent + flat.len() > WIDTH => parts,
        _ => return out.push_str(&flat),
    };
    let leading = parts
        .iter()
        .take_while(|part| matches!(part, Sexp::Atom(_)));
    let leading = leading.count();
    out.push('(');
    for (index, part) in parts.iter().enumerate() {
        if index < leading {
            out.push_str(if index == 0 { "" } else { " " });
        } else {
            out.push('\n');
            out.push_str(&" ".repeat(indent + 2));
        }
        write(out, part, indent + 2);
    }
    out.push(')');
}

/// The whole of `sexp` on one line.
fn flat(sexp: &Sexp) -> String {
    match sexp {
        Sexp::Atom(text) => text.clone(),
        Sexp::List(parts) => {
            let parts: Vec<String> = parts.iter().map(flat).collect();
            format!("({})", parts.join(" "))
        }
    }
}

pub fn print_module(module: &Module) -> String {
    let mut out = String::new();
    write(&mut out, &module_sexp(module), 0);
    out.push('\n');
    out
}

// ---- Modules and declarations ----

fn module_sexp(module: &Module) -> Sexp {
    let export = module
        .export
        .iter()
        .map(|export| list("export", names(&export.names)));
    let import = module
        .import
        .iter()
        .map(|import| list("import", import.imports.iter().map(import_sexp)));
    let declarations = module.declarations.iter().map(declaration_sexp);
    list("module", export.chain(import).chain(declarations))
}

fn import_sexp(import: &Import) -> Sexp {
    let path = dotted(&import.path.segments);
    match &import.names {
        Some(imported) => list(&path, names(imported)),
        None => list(&path, [atom("..")]),
    }
}

fn declaration_sexp(declaration: &Declaration) -> Sexp {
    let attributes = declaration.attributes.iter().map(|attribute| {
        let arguments = attribute.arguments.iter().map(expr_sexp);
        list(
            "attribute",
            std::iter::once(name(attribute.name)).chain(arguments),
        )
    });
    let mut sexp = match &declaration.kind {
        DeclarationKind::Definition(definition) => definition_sexp(definition),
        DeclarationKind::Struct(declaration) => struct_sexp(declaration),
        DeclarationKind::Enum(declaration) => enum_sexp(declaration),
        DeclarationKind::Effect(declaration) => {
            let members = declaration.operations.iter().map(function_declaration_sexp);
            named("effect", declaration.name, &declaration.parameters, members)
        }
        DeclarationKind::Trait(declaration) => {
            let members = declaration.members.iter().map(|member| match member {
                TraitMember::Function(function) => function_declaration_sexp(function),
                TraitMember::Value(value) => signature_sexp(value),
            });
            named("trait", declaration.name, &declaration.parameters, members)
        }
        DeclarationKind::Impl(declaration) => impl_sexp(declaration),
        DeclarationKind::Extern(declaration) => extern_sexp(declaration),
    };
    // The attributes go right after the head and the name, if it has one.
    if let Sexp::List(parts) = &mut sexp {
        let at = parts
            .iter()
            .take_while(|part| matches!(part, Sexp::Atom(_)))
            .count();
        parts.splice(at..at, attributes);
    }
    sexp
}

/// `(head name (parameters ...) part ...)`, for the declarations that are
/// a name, optional parameters and a list of parts.
fn named(
    head: &str,
    name_: Name,
    parameters: &Option<Vec<Parameter>>,
    parts: impl IntoIterator<Item = Sexp>,
) -> Sexp {
    let parameters = parameters
        .as_ref()
        .map(|parameters| parameters_sexp(parameters));
    list(
        head,
        [name(name_)].into_iter().chain(parameters).chain(parts),
    )
}

fn definition_sexp(definition: &Definition) -> Sexp {
    let generics = definition.generics.as_ref().map(generics_sexp);
    let kind = match &definition.kind {
        DefinitionKind::Function(header) => header_sexp(header),
        DefinitionKind::Value(type_) => vec![list("type", [expr_sexp(type_)])],
    };
    let parts = [name(definition.name)]
        .into_iter()
        .chain(generics)
        .chain(kind);
    list("def", parts.chain([expr_sexp(&definition.body)]))
}

fn header_sexp(header: &Header) -> Vec<Sexp> {
    let row = header.row.iter().map(|row| list("row", [expr_sexp(row)]));
    let parameters = parameters_sexp(&header.parameters);
    let result = list("result", [expr_sexp(&header.result)]);
    std::iter::once(parameters)
        .chain(row)
        .chain([result])
        .collect()
}

fn generics_sexp(generics: &Generics) -> Sexp {
    let parameters = generics.parameters.iter().map(parameter_sexp);
    let condition = generics.condition.iter();
    let where_ = condition.map(|condition| list("where", [expr_sexp(condition)]));
    list("for", parameters.chain(where_))
}

fn parameters_sexp(parameters: &[Parameter]) -> Sexp {
    list("parameters", parameters.iter().map(parameter_sexp))
}

fn parameter_sexp(parameter: &Parameter) -> Sexp {
    Sexp::List(vec![name(parameter.name), expr_sexp(&parameter.type_)])
}

fn struct_sexp(declaration: &StructDeclaration) -> Sexp {
    let fields = declaration
        .fields
        .iter()
        .map(|field| list("field", [name(field.name), expr_sexp(&field.type_)]));
    named("struct", declaration.name, &declaration.parameters, fields)
}

fn enum_sexp(declaration: &EnumDeclaration) -> Sexp {
    let variants = declaration.variants.iter().map(|variant| {
        let payload = variant.payload.as_ref();
        let payload = payload.map(|types| list("payload", types.iter().map(expr_sexp)));
        list("variant", [name(variant.name)].into_iter().chain(payload))
    });
    named("enum", declaration.name, &declaration.parameters, variants)
}

fn signature_sexp(signature: &Signature) -> Sexp {
    list(
        "signature",
        [name(signature.name), expr_sexp(&signature.type_)],
    )
}

fn impl_sexp(declaration: &ImplDeclaration) -> Sexp {
    let generics = declaration.generics.as_ref().map(generics_sexp);
    let type_ = list("type", [expr_sexp(&declaration.type_)]);
    let trait_ = list("trait", [expr_sexp(&declaration.trait_)]);
    let members = declaration.members.iter().map(|member| match member {
        ImplMember::Type(member) => {
            list("type-member", [name(member.name), expr_sexp(&member.value)])
        }
        ImplMember::Function(function) => function_sexp(function),
    });
    list(
        "impl",
        generics.into_iter().chain([type_, trait_]).chain(members),
    )
}

fn function_sexp(function: &Function) -> Sexp {
    named_function_sexp("fun", function)
}

fn clause_sexp(clause: &Clause) -> Sexp {
    let keyword = match clause.kind {
        ClauseKind::Answer => "fun",
        ClauseKind::Control => "ctl",
    };
    named_function_sexp(keyword, &clause.function)
}

fn named_function_sexp(keyword: &str, function: &Function) -> Sexp {
    let header = header_sexp(&function.header);
    let parts = [name(function.name)].into_iter().chain(header);
    list(keyword, parts.chain([expr_sexp(&function.body)]))
}

fn function_declaration_sexp(function: &FunctionDeclaration) -> Sexp {
    let header = header_sexp(&function.header);
    list("fun", [name(function.name)].into_iter().chain(header))
}

fn extern_sexp(declaration: &ExternDeclaration) -> Sexp {
    let generics = declaration.generics.as_ref().map(generics_sexp);
    let header = header_sexp(&declaration.header);
    let symbol = declaration
        .symbol
        .iter()
        .map(|symbol| list("symbol", [expr_sexp(symbol)]));
    let parts = [name(declaration.name)].into_iter().chain(generics);
    list("extern", parts.chain(header).chain(symbol))
}

// ---- Expressions ----

fn expr_sexp(expr: &Expr) -> Sexp {
    match &expr.kind {
        ExprKind::Hole => atom("<hole>"),
        ExprKind::Name(symbol) => atom(symbol),
        ExprKind::Literal(literal) => literal_sexp(literal),
        ExprKind::Unit => atom("()"),
        ExprKind::Tuple(items) => list("tuple", items.iter().map(expr_sexp)),
        ExprKind::Sequence(items) => list("sequence", items.iter().map(expr_sexp)),
        ExprKind::Array(items) => list("array", items.iter().map(expr_sexp)),
        ExprKind::Update { value, fields } => list(
            "update",
            [expr_sexp(value)].into_iter().chain(initializers(fields)),
        ),
        ExprKind::Call {
            function,
            arguments,
        } => list(
            "call",
            [expr_sexp(function)]
                .into_iter()
                .chain(arguments.iter().map(expr_sexp)),
        ),
        ExprKind::Field { value, field } => list("field", [expr_sexp(value), name(*field)]),
        ExprKind::Try(value) => list("try", [expr_sexp(value)]),
        ExprKind::Construct { type_, fields } => list(
            "construct",
            [expr_sexp(type_)].into_iter().chain(initializers(fields)),
        ),
        ExprKind::Binary {
            operator,
            left,
            right,
        } => list(
            binary_operator(*operator),
            [expr_sexp(left), expr_sexp(right)],
        ),
        ExprKind::Unary { operator, operand } => {
            let head = match operator {
                UnaryOperator::Not => "not",
                UnaryOperator::Negate => "-",
            };
            list(head, [expr_sexp(operand)])
        }
        ExprKind::Reference(place) => list("&", [expr_sexp(place)]),
        ExprKind::Dereference(reference) => list("deref", [expr_sexp(reference)]),
        ExprKind::Let {
            pattern,
            type_,
            value,
            body,
        } => {
            let type_ = type_.iter().map(|type_| list("type", [expr_sexp(type_)]));
            let parts = [pattern_sexp(pattern)].into_iter().chain(type_);
            list("let", parts.chain([expr_sexp(value), expr_sexp(body)]))
        }
        ExprKind::LocalFunctions { functions, body } => {
            let functions = functions.iter().map(function_sexp);
            list("local-functions", functions.chain([expr_sexp(body)]))
        }
        ExprKind::If {
            condition,
            consequence,
            alternative,
        } => list(
            "if",
            [
                expr_sexp(condition),
                expr_sexp(consequence),
                expr_sexp(alternative),
            ],
        ),
        ExprKind::Match { value, arms } => {
            let arms = arms
                .iter()
                .map(|arm| list("arm", [pattern_sexp(&arm.pattern), expr_sexp(&arm.body)]));
            list("match", [expr_sexp(value)].into_iter().chain(arms))
        }
        ExprKind::Handle {
            body,
            variable,
            clauses,
        } => {
            let variable = variable.iter().map(|variable| {
                let parts = [name(variable.name), expr_sexp(&variable.type_)];
                list("var", parts.into_iter().chain([expr_sexp(&variable.value)]))
            });
            let clauses = clauses.iter().map(clause_sexp);
            list(
                "handle",
                [expr_sexp(body)].into_iter().chain(variable).chain(clauses),
            )
        }
        ExprKind::Lambda { parameters, body } => {
            let parameters = parameters.iter().map(|parameter| match &parameter.type_ {
                Some(type_) => Sexp::List(vec![name(parameter.name), expr_sexp(type_)]),
                None => name(parameter.name),
            });
            list(
                "lambda",
                [Sexp::List(parameters.collect()), expr_sexp(body)],
            )
        }
        ExprKind::FunctionType {
            kind,
            parameters,
            row,
            result,
        } => function_type_sexp(*kind, parameters, row.as_deref(), result),
    }
}

fn function_type_sexp(
    kind: FunctionKind,
    parameters: &[FunctionTypeParameter],
    row: Option<&Expr>,
    result: &Expr,
) -> Sexp {
    let parameters = parameters.iter().map(|parameter| match parameter.name {
        Some(name_) => Sexp::List(vec![name(name_), expr_sexp(&parameter.type_)]),
        None => expr_sexp(&parameter.type_),
    });
    let parameters = list("parameters", parameters);
    let row = row.map(|row| list("row", [expr_sexp(row)]));
    let result = list("result", [expr_sexp(result)]);
    let head = match kind {
        FunctionKind::Fn => "Fn",
        FunctionKind::FnOnce => "FnOnce",
    };
    list(head, [parameters].into_iter().chain(row).chain([result]))
}

fn initializers(fields: &[FieldInitializer]) -> impl Iterator<Item = Sexp> + '_ {
    fields
        .iter()
        .map(|field| Sexp::List(vec![name(field.name), expr_sexp(&field.value)]))
}

fn binary_operator(operator: BinaryOperator) -> &'static str {
    match operator {
        BinaryOperator::Or => "or",
        BinaryOperator::And => "and",
        BinaryOperator::Equal => "==",
        BinaryOperator::NotEqual => "!=",
        BinaryOperator::Less => "<",
        BinaryOperator::LessOrEqual => "<=",
        BinaryOperator::Greater => ">",
        BinaryOperator::GreaterOrEqual => ">=",
        BinaryOperator::BelongsTo => ":?",
        BinaryOperator::Add => "+",
        BinaryOperator::Subtract => "-",
        BinaryOperator::Multiply => "*",
        BinaryOperator::Divide => "/",
        BinaryOperator::Remainder => "%",
    }
}

fn literal_sexp(literal: &Literal) -> Sexp {
    match literal {
        Literal::Integer(value) => atom(value),
        Literal::Float(digits) => atom(digits),
        Literal::String(text) => atom(format!("{text:?}")),
        Literal::Char(character) => atom(format!("{character:?}")),
        Literal::Boolean(value) => atom(value),
    }
}

// ---- Patterns and names ----

fn pattern_sexp(pattern: &Pattern) -> Sexp {
    match &pattern.kind {
        PatternKind::Hole => atom("<hole>"),
        PatternKind::Wildcard => atom("_"),
        PatternKind::Binding(symbol) => atom(symbol),
        PatternKind::Literal { negated, literal } => match (negated, literal_sexp(literal)) {
            (true, Sexp::Atom(text)) => atom(format!("-{text}")),
            (_, sexp) => sexp,
        },
        PatternKind::Constructor {
            constructor,
            arguments,
        } => match arguments {
            Some(arguments) => list(&path_text(constructor), arguments.iter().map(pattern_sexp)),
            None => atom(path_text(constructor)),
        },
        PatternKind::Unit => atom("()"),
        PatternKind::Tuple(items) => list("tuple", items.iter().map(pattern_sexp)),
        PatternKind::Struct { type_, fields } => {
            let fields = fields
                .iter()
                .map(|field| Sexp::List(vec![name(field.name), pattern_sexp(&field.pattern)]));
            list("struct", [atom(path_text(type_))].into_iter().chain(fields))
        }
    }
}

fn path_text(path: &Path) -> String {
    let segments: Vec<&str> = path
        .segments
        .iter()
        .map(|name| name.symbol.text())
        .collect();
    segments.join(".")
}

fn dotted(segments: &[Name]) -> String {
    let segments: Vec<&str> = segments.iter().map(|name| name.symbol.text()).collect();
    segments.join(".")
}

/// A name that did not parse is empty, and prints as a hole.
fn name(name: Name) -> Sexp {
    match name.symbol.text() {
        "" => atom("<hole>"),
        text => atom(text),
    }
}

fn names(names_: &[Name]) -> impl Iterator<Item = Sexp> + '_ {
    names_.iter().map(|name_| name(*name_))
}

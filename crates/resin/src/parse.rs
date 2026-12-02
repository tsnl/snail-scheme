//! Text to tree to AST.
//!
//! In: one file's text. Out: its `ast::Module`, and feedback in the
//! `Report` for every place that did not parse or that breaks a rule the
//! grammar leaves to this pass. It never fails: what did not parse becomes
//! a hole, and the rest of the file is still read.
//!
//! The work is in three steps:
//!
//! 1. tree-sitter parses the text into a tree. Where the text does not fit
//!    the grammar, the tree holds ERROR nodes (text it skipped or could not
//!    finish) and MISSING nodes (a token it assumed).
//! 2. One walk over the tree reports each outermost ERROR node and each
//!    MISSING node outside one, once. Nothing inside an ERROR is reported
//!    again, so one mistake is one message.
//! 3. Lowering builds the AST from the tree's nodes and fields, which have
//!    the grammar's names. An ERROR or MISSING node where an expression or
//!    a pattern belongs becomes a hole. A declaration left whole inside an
//!    ERROR at the top level is kept, so the items after a mistake are
//!    still checked. Lowering also checks what the grammar cannot say: that
//!    `export` and `import` come once and first, that an attribute is
//!    followed by a declaration, and that no list names one thing twice.

use std::collections::HashMap;

use tree_sitter::{Language, Node, Parser, Tree};

use crate::ast::*;
use crate::feedback::{Feedback, Kind, Report};
use crate::source::{SourceId, Sources, Span};
use crate::symbol::Symbol;

pub fn parse(source: SourceId, sources: &Sources, report: &mut Report) -> Module {
    let text = sources.get(source).text();
    let language = Language::new(tree_sitter_resin::LANGUAGE);
    let tree = tree(&language, text);
    let root = tree.root_node();
    let mut tokens = Vec::new();
    collect_leaves(root, &mut tokens);
    let mut lowering = Lowering {
        source,
        text,
        language,
        report,
        tokens,
    };
    lowering.report_tree_errors(root, None);
    lowering.module(root)
}

fn tree(language: &Language, text: &str) -> Tree {
    let mut parser = Parser::new();
    parser
        .set_language(language)
        .expect("the grammar's ABI is the library's");
    parser
        .parse(text, None)
        .expect("a parse with no timeout finishes")
}

struct Lowering<'a> {
    source: SourceId,
    text: &'a str,
    language: Language,
    report: &'a mut Report,
    /// Every token of the tree, in the order of the text.
    tokens: Vec<Node<'a>>,
}

/// The named children of `node`, without comments.
fn children(node: Node<'_>) -> Vec<Node<'_>> {
    let mut cursor = node.walk();
    let named = node.named_children(&mut cursor);
    named.filter(|child| child.kind() != "comment").collect()
}

fn children_of_kind<'t>(node: Node<'t>, kind: &str) -> Vec<Node<'t>> {
    let all = children(node).into_iter();
    all.filter(|child| child.kind() == kind).collect()
}

fn field_children<'t>(node: Node<'t>, field: &str) -> Vec<Node<'t>> {
    let mut cursor = node.walk();
    node.children_by_field_name(field, &mut cursor).collect()
}

/// Whether `node` has the token `token` among its own children: whether
/// `Red()` was written with its parentheses, or `-1` with its sign.
fn has_token(node: Node<'_>, token: &str) -> bool {
    let mut cursor = node.walk();
    let mut tokens = node.children(&mut cursor);
    tokens.any(|child| !child.is_named() && child.kind() == token)
}

impl Lowering<'_> {
    fn span(&self, node: Node<'_>) -> Span {
        Span::new(
            self.source,
            node.start_byte() as u32,
            node.end_byte() as u32,
        )
    }

    fn text(&self, node: Node<'_>) -> &str {
        &self.text[node.byte_range()]
    }

    fn error(&mut self, span: Span, message: impl Into<String>) {
        self.report
            .add(Feedback::error(Kind::Syntax, span, message));
    }
}

// ---- Errors in the tree ----

/// A form that begins with a keyword and was not finished, found in an
/// ERROR node by the keywords it holds.
enum Open<'t> {
    Let(Node<'t>),
    If(Node<'t>),
    Match(Node<'t>),
    Handle(Node<'t>),
    LocalFunctions(Node<'t>),
}

impl<'a> Lowering<'a> {
    /// Reports every ERROR and MISSING node under `node`. The walk hands
    /// each node its parent, and nothing here asks a node for its parent or
    /// its siblings: tree-sitter finds those by position, and a missing
    /// token has no width, so two of them in one place are each other's
    /// previous sibling for ever.
    fn report_tree_errors(&mut self, node: Node<'a>, parent: Option<Node<'a>>) {
        if node.is_error() {
            self.report_error_node(node, parent);
        } else if node.is_missing() {
            self.report_missing(node, parent);
        } else if node.has_error() {
            let mut cursor = node.walk();
            for child in node.children(&mut cursor) {
                self.report_tree_errors(child, Some(node));
            }
        }
    }

    /// A token tree-sitter assumed in order to go on: say which, and for a
    /// closing bracket, where its opening one is.
    fn report_missing(&mut self, node: Node<'a>, parent: Option<Node<'a>>) {
        let message = format!("expected {}", describe_missing(node, parent));
        let mut feedback = Feedback::error(Kind::Syntax, self.span(node), message);
        if let Some(opening) = parent.and_then(|parent| opening_bracket(node, parent)) {
            let note = format!("this `{}` is still open", opening.kind());
            feedback = feedback.note(self.span(opening), note);
        }
        self.report.add(feedback);
    }

    /// Text tree-sitter could not fit. If the ERROR holds a form that was
    /// started and not finished, say what it lacks, at its keyword; that is
    /// the common mistake. Otherwise name the token where parsing stopped.
    fn report_error_node(&mut self, node: Node<'a>, parent: Option<Node<'a>>) {
        let at_top_level = parent.is_none_or(|parent| parent.kind() == "source_file");
        if let Some(open) = unfinished_form(node, !at_top_level) {
            let (keyword, message) = match open {
                Open::Let(keyword) => (keyword, "expected `in` after the value of this `let`"),
                Open::If(keyword) => (keyword, "expected `then` after the condition of this `if`"),
                Open::Match(keyword) => {
                    (keyword, "expected `with` after the value of this `match`")
                }
                Open::Handle(keyword) => {
                    (keyword, "expected `with` after the body of this `handle`")
                }
                Open::LocalFunctions(last) => {
                    let span = self.span(last).after();
                    return self.error(span, "expected `in` after these local functions");
                }
            };
            return self.error(self.span(keyword), message);
        }
        match self.unexpected_token(node, at_top_level) {
            Some(token) => {
                let message = format!("unexpected {}", self.describe_token(token));
                self.error(self.span(token), message)
            }
            None => {
                let end = self.text.len() as u32;
                self.error(Span::new(self.source, end, end), "unexpected end of file")
            }
        }
    }

    /// Where parsing stopped. Between items, the ERROR's first token, if it
    /// does not begin an item. Otherwise the first token the parser could
    /// not take in the state it met it in, and failing that, the token just
    /// after the ERROR, at which the parser resumed.
    fn unexpected_token(&self, node: Node<'a>, between_items: bool) -> Option<Node<'a>> {
        let mut leaves = Vec::new();
        collect_leaves(node, &mut leaves);
        let first = leaves.first().copied();
        if between_items && first.is_some_and(|token| !begins_item(token)) {
            return first;
        }
        let refused = leaves
            .iter()
            .find(|token| !self.accepts(token.parse_state(), **token));
        refused.copied().or_else(|| self.token_after(node))
    }

    /// The first token after `node` in the file. A missing token is not
    /// one: it has no text to point at.
    fn token_after(&self, node: Node<'a>) -> Option<Node<'a>> {
        let end = node.end_byte();
        let mut after = self.tokens.iter();
        after
            .find(|token| token.start_byte() >= end && !token.byte_range().is_empty())
            .copied()
    }

    /// Whether the parser could take `token` in `state`. State 0 is where
    /// tree-sitter puts the tokens it skipped while recovering.
    fn accepts(&self, state: u16, token: Node<'_>) -> bool {
        if state == 0 {
            return false;
        }
        let Some(mut lookahead) = self.language.lookahead_iterator(state) else {
            return false;
        };
        lookahead.any(|symbol| symbol == token.grammar_id())
    }

    fn describe_token(&self, token: Node<'_>) -> String {
        let text: String = self.text(token).chars().take(24).collect();
        format!("`{text}`")
    }
}

/// The innermost form in `node`'s own children that was opened by its
/// keyword and not closed by the keyword that must follow.
fn unfinished_form(node: Node<'_>, in_expression: bool) -> Option<Open<'_>> {
    let mut open = Vec::new();
    let mut cursor = node.walk();
    for child in node.children(&mut cursor) {
        match (child.kind(), open.last()) {
            ("let", _) => open.push(Open::Let(child)),
            ("if", _) => open.push(Open::If(child)),
            ("match", _) => open.push(Open::Match(child)),
            ("handle", _) => open.push(Open::Handle(child)),
            ("function", None | Some(Open::Let(_) | Open::LocalFunctions(_))) if in_expression => {
                open.push(Open::LocalFunctions(child))
            }
            ("in", Some(Open::Let(_) | Open::LocalFunctions(_))) => drop(open.pop()),
            ("then", Some(Open::If(_))) => drop(open.pop()),
            ("with", Some(Open::Match(_) | Open::Handle(_))) => drop(open.pop()),
            _ => {}
        }
    }
    open.pop()
}

fn collect_leaves<'t>(node: Node<'t>, leaves: &mut Vec<Node<'t>>) {
    if node.child_count() == 0 {
        if !node.is_extra() {
            leaves.push(node);
        }
        return;
    }
    let mut cursor = node.walk();
    for child in node.children(&mut cursor) {
        collect_leaves(child, leaves);
    }
}

fn begins_item(token: Node<'_>) -> bool {
    let starts = [
        "def", "struct", "enum", "effect", "trait", "impl", "extern", "for", "export", "import",
        "[",
    ];
    starts.contains(&token.kind())
}

/// What a MISSING node stands for. A missing token is named; a missing
/// name stands for whatever its field holds, since tree-sitter inserts a
/// name for any part it found absent.
fn describe_missing(node: Node<'_>, parent: Option<Node<'_>>) -> String {
    if !node.is_named() {
        return format!("`{}`", node.kind());
    }
    let field = parent.and_then(|parent| field_of(parent, node));
    let what = match field {
        Some("name" | "field") => "a name",
        Some("pattern") => "a pattern",
        Some("type" | "result" | "trait" | "row") => "a type",
        _ => "an expression",
    };
    what.to_string()
}

fn field_of(parent: Node<'_>, child: Node<'_>) -> Option<&'static str> {
    let mut cursor = parent.walk();
    let index = parent
        .children(&mut cursor)
        .position(|sibling| sibling.id() == child.id())?;
    parent.field_name_for_child(index as u32)
}

/// For a missing `)`, `]` or `}`, the nearest opening one before it among
/// its parent's children.
fn opening_bracket<'t>(missing: Node<'t>, parent: Node<'t>) -> Option<Node<'t>> {
    let opening = match missing.kind() {
        ")" => "(",
        "]" => "[",
        "}" => "{",
        _ => return None,
    };
    let mut cursor = parent.walk();
    let siblings = parent.children(&mut cursor);
    let before = siblings.take_while(|sibling| sibling.id() != missing.id());
    before.filter(|sibling| sibling.kind() == opening).last()
}

// ---- Modules ----

/// A module as its top-level nodes are read, in order.
struct ModuleParts {
    export: Option<ExportDeclaration>,
    import: Option<ImportDeclaration>,
    declarations: Vec<Declaration>,
    /// Attributes not yet followed by their declaration.
    attributes: Vec<Attribute>,
}

impl Lowering<'_> {
    fn module(&mut self, root: Node<'_>) -> Module {
        let mut nodes = Vec::new();
        top_level_nodes(root, &mut nodes);
        let mut parts = ModuleParts {
            export: None,
            import: None,
            declarations: Vec::new(),
            attributes: Vec::new(),
        };
        for node in nodes {
            self.top_level_node(node, &mut parts);
        }
        self.attributes_without_declaration(&mut parts);
        if let Some(export) = &parts.export {
            self.check_unique(export.names.iter().copied(), "exported name");
        }
        let span = self.span(root);
        let ModuleParts {
            export,
            import,
            declarations,
            ..
        } = parts;
        Module {
            span,
            export,
            import,
            declarations,
        }
    }

    fn top_level_node(&mut self, node: Node<'_>, parts: &mut ModuleParts) {
        match node.kind() {
            "attribute" => {
                let attribute = self.attribute(node);
                parts.attributes.push(attribute);
            }
            "export_declaration" => self.export_declaration(node, parts),
            "import_declaration" => self.import_declaration(node, parts),
            _ => {
                let Some(kind) = self.declaration_kind(node) else {
                    return;
                };
                let attributes = std::mem::take(&mut parts.attributes);
                let span = self.span(node);
                parts.declarations.push(Declaration {
                    span,
                    attributes,
                    kind,
                });
            }
        }
    }

    fn export_declaration(&mut self, node: Node<'_>, parts: &mut ModuleParts) {
        self.check_header_position(node, "export", parts);
        let span = self.span(node);
        let names = self.names(field_children(node, "name"));
        match &mut parts.export {
            Some(first) => {
                self.report_second_header(span, first.span, "export");
                first.names.extend(names);
            }
            None => parts.export = Some(ExportDeclaration { span, names }),
        }
    }

    fn import_declaration(&mut self, node: Node<'_>, parts: &mut ModuleParts) {
        self.check_header_position(node, "import", parts);
        let span = self.span(node);
        let imports: Vec<Import> = children_of_kind(node, "import")
            .into_iter()
            .map(|import| self.import(import))
            .collect();
        match &mut parts.import {
            Some(first) => {
                self.report_second_header(span, first.span, "import");
                first.imports.extend(imports);
            }
            None => parts.import = Some(ImportDeclaration { span, imports }),
        }
    }

    fn import(&mut self, node: Node<'_>) -> Import {
        let path = node
            .child_by_field_name("path")
            .map(|path| self.module_path(path));
        let names = node.child_by_field_name("names").map(|names| {
            let names = self.names(field_children(names, "name"));
            self.check_unique(names.iter().copied(), "imported name");
            names
        });
        let span = self.span(node);
        let path = path.unwrap_or(ModulePath {
            span,
            segments: Vec::new(),
        });
        Import { span, path, names }
    }

    fn module_path(&mut self, node: Node<'_>) -> ModulePath {
        let segments = self.names(children_of_kind(node, "identifier"));
        ModulePath {
            span: self.span(node),
            segments,
        }
    }

    /// `export` and `import` come before every declaration, and an
    /// attribute cannot stand before them.
    fn check_header_position(&mut self, node: Node<'_>, keyword: &str, parts: &mut ModuleParts) {
        self.attributes_without_declaration(parts);
        if let Some(first) = parts.declarations.first() {
            let message = format!("`{keyword}` must come before the module's declarations");
            let feedback = Feedback::error(Kind::Syntax, self.span(node), message)
                .note(first.span, "the first declaration is here");
            self.report.add(feedback);
        }
    }

    fn report_second_header(&mut self, span: Span, first: Span, keyword: &str) {
        let message = format!("a module has one `{keyword}` declaration, and this is a second");
        let feedback =
            Feedback::error(Kind::Syntax, span, message).note(first, "the first is here");
        self.report.add(feedback);
    }

    fn attributes_without_declaration(&mut self, parts: &mut ModuleParts) {
        for attribute in std::mem::take(&mut parts.attributes) {
            self.error(
                attribute.span,
                "expected a declaration after this attribute",
            );
        }
    }
}

/// The nodes that stand for items, in order. A declaration left whole
/// inside an ERROR is taken out of it; the rest of the ERROR is skipped,
/// as it was reported. The root itself is an ERROR when nothing in the
/// file could be finished.
fn top_level_nodes<'t>(node: Node<'t>, nodes: &mut Vec<Node<'t>>) {
    for child in children(node) {
        if child.is_error() {
            top_level_nodes(child, nodes);
        } else if !node.is_error() || !child.has_error() {
            nodes.push(child);
        }
    }
}

// ---- Declarations ----

impl Lowering<'_> {
    fn declaration_kind(&mut self, node: Node<'_>) -> Option<DeclarationKind> {
        let kind = match node.kind() {
            "definition" => DeclarationKind::Definition(self.definition(node)),
            "struct_declaration" => DeclarationKind::Struct(self.struct_declaration(node)),
            "enum_declaration" => DeclarationKind::Enum(self.enum_declaration(node)),
            "effect_declaration" => DeclarationKind::Effect(self.effect_declaration(node)),
            "trait_declaration" => DeclarationKind::Trait(self.trait_declaration(node)),
            "impl_declaration" => DeclarationKind::Impl(self.impl_declaration(node)),
            "extern_declaration" => DeclarationKind::Extern(self.extern_declaration(node)),
            _ => return None,
        };
        Some(kind)
    }

    fn attribute(&mut self, node: Node<'_>) -> Attribute {
        Attribute {
            span: self.span(node),
            name: self.name_field(node, "name"),
            arguments: self.exprs(field_children(node, "argument")),
        }
    }

    fn definition(&mut self, node: Node<'_>) -> Definition {
        let kind = match node.child_by_field_name("type") {
            Some(type_) => DefinitionKind::Value(self.expr(type_)),
            None => DefinitionKind::Function(self.header(node)),
        };
        Definition {
            span: self.span(node),
            generics: self.generics(node),
            name: self.name_field(node, "name"),
            kind,
            body: self.field_expr(node, "body"),
        }
    }

    /// The grammar's `_signature`, whose fields lie in `node` itself.
    fn header(&mut self, node: Node<'_>) -> Header {
        let parameters = node.child_by_field_name("parameters");
        Header {
            parameters: parameters.map_or(Vec::new(), |list| self.parameters(list)),
            row: node.child_by_field_name("row").map(|row| self.expr(row)),
            result: self.field_expr(node, "result"),
        }
    }

    fn generics(&mut self, node: Node<'_>) -> Option<Generics> {
        let generics = node.child_by_field_name("generics")?;
        let constraints = children_of_kind(generics, "constraint").into_iter();
        let constraints = constraints.map(|constraint| Constraint {
            span: self.span(constraint),
            type_: self.field_expr(constraint, "type"),
            trait_: self.field_expr(constraint, "trait"),
        });
        let constraints = constraints.collect();
        let parameters = generics.child_by_field_name("parameters");
        Some(Generics {
            span: self.span(generics),
            parameters: parameters.map_or(Vec::new(), |list| self.parameters(list)),
            constraints,
        })
    }

    /// A `parameters` node: `(x: A, y: B)`.
    fn parameters(&mut self, node: Node<'_>) -> Vec<Parameter> {
        let parameters: Vec<Parameter> = children_of_kind(node, "parameter")
            .into_iter()
            .map(|parameter| Parameter {
                span: self.span(parameter),
                name: self.name_field(parameter, "name"),
                type_: self.field_expr(parameter, "type"),
            })
            .collect();
        self.check_unique(
            parameters.iter().map(|parameter| parameter.name),
            "parameter",
        );
        parameters
    }

    /// The parameters a declaration may be written with, or `None` when it
    /// is written without parentheses.
    fn optional_parameters(&mut self, node: Node<'_>) -> Option<Vec<Parameter>> {
        let parameters = node.child_by_field_name("parameters")?;
        Some(self.parameters(parameters))
    }

    fn struct_declaration(&mut self, node: Node<'_>) -> StructDeclaration {
        let fields: Vec<FieldDeclaration> = children_of_kind(node, "field_declaration")
            .into_iter()
            .map(|field| FieldDeclaration {
                span: self.span(field),
                name: self.name_field(field, "name"),
                type_: self.field_expr(field, "type"),
            })
            .collect();
        self.check_unique(fields.iter().map(|field| field.name), "field");
        StructDeclaration {
            span: self.span(node),
            name: self.name_field(node, "name"),
            parameters: self.optional_parameters(node),
            fields,
        }
    }

    fn enum_declaration(&mut self, node: Node<'_>) -> EnumDeclaration {
        let variants: Vec<Variant> = children_of_kind(node, "variant")
            .into_iter()
            .map(|variant| Variant {
                span: self.span(variant),
                name: self.name_field(variant, "name"),
                payload: has_token(variant, "(")
                    .then(|| self.exprs(field_children(variant, "payload"))),
            })
            .collect();
        self.check_unique(variants.iter().map(|variant| variant.name), "variant");
        EnumDeclaration {
            span: self.span(node),
            name: self.name_field(node, "name"),
            parameters: self.optional_parameters(node),
            variants,
        }
    }

    fn effect_declaration(&mut self, node: Node<'_>) -> EffectDeclaration {
        let operations: Vec<FunctionDeclaration> = children_of_kind(node, "function_declaration")
            .into_iter()
            .map(|operation| self.function_declaration(operation))
            .collect();
        let names = operations.iter().map(|operation| operation.name);
        self.check_unique(names, "operation");
        EffectDeclaration {
            span: self.span(node),
            name: self.name_field(node, "name"),
            parameters: self.optional_parameters(node),
            operations,
        }
    }

    fn trait_declaration(&mut self, node: Node<'_>) -> TraitDeclaration {
        let members: Vec<TraitMember> = children(node)
            .into_iter()
            .filter_map(|member| match member.kind() {
                "function_declaration" => {
                    Some(TraitMember::Function(self.function_declaration(member)))
                }
                "signature" => Some(TraitMember::Value(self.signature(member))),
                _ => None,
            })
            .collect();
        self.check_unique(members.iter().map(TraitMember::name), "member");
        TraitDeclaration {
            span: self.span(node),
            name: self.name_field(node, "name"),
            parameters: self.optional_parameters(node),
            members,
        }
    }

    fn function_declaration(&mut self, node: Node<'_>) -> FunctionDeclaration {
        FunctionDeclaration {
            span: self.span(node),
            name: self.name_field(node, "name"),
            header: self.header(node),
        }
    }

    fn signature(&mut self, node: Node<'_>) -> Signature {
        Signature {
            span: self.span(node),
            name: self.name_field(node, "name"),
            type_: self.field_expr(node, "type"),
        }
    }

    fn impl_declaration(&mut self, node: Node<'_>) -> ImplDeclaration {
        let members: Vec<ImplMember> = children(node)
            .into_iter()
            .filter_map(|member| match member.kind() {
                "type_member" => Some(ImplMember::Type(self.type_member(member))),
                "function" => Some(ImplMember::Function(self.function(member))),
                _ => None,
            })
            .collect();
        let names = members.iter().map(|member| match member {
            ImplMember::Type(member) => member.name,
            ImplMember::Function(member) => member.name,
        });
        self.check_unique(names, "member");
        ImplDeclaration {
            span: self.span(node),
            generics: self.generics(node),
            type_: self.field_expr(node, "type"),
            trait_: self.field_expr(node, "trait"),
            members,
        }
    }

    fn type_member(&mut self, node: Node<'_>) -> TypeMember {
        TypeMember {
            span: self.span(node),
            name: self.name_field(node, "name"),
            value: self.field_expr(node, "value"),
        }
    }

    fn function(&mut self, node: Node<'_>) -> Function {
        Function {
            span: self.span(node),
            name: self.name_field(node, "name"),
            header: self.header(node),
            body: self.field_expr(node, "body"),
        }
    }

    fn extern_declaration(&mut self, node: Node<'_>) -> ExternDeclaration {
        ExternDeclaration {
            span: self.span(node),
            generics: self.generics(node),
            name: self.name_field(node, "name"),
            header: self.header(node),
            symbol: node
                .child_by_field_name("symbol")
                .map(|symbol| self.expr(symbol)),
        }
    }
}

// ---- Expressions ----

impl Lowering<'_> {
    fn expr(&mut self, node: Node<'_>) -> Expr {
        let span = self.span(node);
        if node.is_error() || node.is_missing() {
            return Expr {
                span,
                kind: ExprKind::Hole,
            };
        }
        let kind = match node.kind() {
            "identifier" => ExprKind::Name(Symbol::intern(self.text(node))),
            "integer" | "float" | "string" | "char" | "boolean" => match self.literal(node) {
                Some(literal) => ExprKind::Literal(literal),
                None => ExprKind::Hole,
            },
            "unit" => ExprKind::Unit,
            "parenthesized_expression" => return self.only_child(node),
            "tuple_expression" => ExprKind::Tuple(self.exprs(children(node))),
            "sequence_expression" => self.sequence(node),
            "array_expression" => ExprKind::Array(self.exprs(children(node))),
            "update_expression" => ExprKind::Update {
                value: self.boxed(node, "value"),
                fields: self.initializers(node, "field"),
            },
            "call_expression" => ExprKind::Call {
                function: self.boxed(node, "function"),
                arguments: self.exprs(field_children(node, "argument")),
            },
            "method_call_expression" => self.method_call(node),
            "reference_expression" => ExprKind::Reference(self.boxed(node, "place")),
            "dereference_expression" => ExprKind::Dereference(self.boxed(node, "reference")),
            "field_expression" => ExprKind::Field {
                value: self.boxed(node, "value"),
                field: self.name_field(node, "field"),
            },
            "try_expression" => ExprKind::Try(self.boxed(node, "value")),
            "construct_expression" => ExprKind::Construct {
                type_: self.boxed(node, "type"),
                fields: self.initializers(node, "field"),
            },
            "binary_expression" => self.binary(node),
            "unary_expression" => self.unary(node),
            "let_expression" => self.let_expression(node),
            "local_functions" => self.local_functions(node),
            "if_expression" => self.if_expression(node),
            "match_expression" => self.match_expression(node),
            "handle_expression" => self.handle_expression(node),
            "lambda" => self.lambda(node),
            "function_type" => self.function_type(node),
            other => unreachable!("the grammar has no expression `{other}`"),
        };
        Expr { span, kind }
    }

    fn exprs(&mut self, nodes: Vec<Node<'_>>) -> Vec<Expr> {
        nodes.into_iter().map(|node| self.expr(node)).collect()
    }

    /// The expression in `node`'s field `field`. A field is absent only in
    /// a node that holds an ERROR, which was reported.
    fn field_expr(&mut self, node: Node<'_>, field: &str) -> Expr {
        match node.child_by_field_name(field) {
            Some(child) => self.expr(child),
            None => self.absent(node, "an expression"),
        }
    }

    fn boxed(&mut self, node: Node<'_>, field: &str) -> Box<Expr> {
        Box::new(self.field_expr(node, field))
    }

    fn absent(&mut self, node: Node<'_>, what: &str) -> Expr {
        let span = self.span(node).after();
        if !node.has_error() {
            self.error(span, format!("expected {what}"));
        }
        Expr {
            span,
            kind: ExprKind::Hole,
        }
    }

    /// `(e)`: the parentheses leave no node.
    fn only_child(&mut self, node: Node<'_>) -> Expr {
        match children(node).first() {
            Some(&inner) => self.expr(inner),
            None => self.absent(node, "an expression"),
        }
    }

    /// The `field_initializer` children of `node`, each name at most once.
    fn initializers(&mut self, node: Node<'_>, what: &str) -> Vec<FieldInitializer> {
        let initializers: Vec<FieldInitializer> = children_of_kind(node, "field_initializer")
            .into_iter()
            .map(|initializer| FieldInitializer {
                span: self.span(initializer),
                name: self.name_field(initializer, "name"),
                value: self.field_expr(initializer, "value"),
            })
            .collect();
        self.check_unique(
            initializers.iter().map(|initializer| initializer.name),
            what,
        );
        initializers
    }

    fn binary(&mut self, node: Node<'_>) -> ExprKind {
        let operator = match node
            .child_by_field_name("operator")
            .map(|token| token.kind())
        {
            Some("or") => BinaryOperator::Or,
            Some("and") => BinaryOperator::And,
            Some("==") => BinaryOperator::Equal,
            Some("!=") => BinaryOperator::NotEqual,
            Some("<") => BinaryOperator::Less,
            Some("<=") => BinaryOperator::LessOrEqual,
            Some(">") => BinaryOperator::Greater,
            Some(">=") => BinaryOperator::GreaterOrEqual,
            Some("+") => BinaryOperator::Add,
            Some("-") => BinaryOperator::Subtract,
            Some("*") => BinaryOperator::Multiply,
            Some("/") => BinaryOperator::Divide,
            Some("%") => BinaryOperator::Remainder,
            other => unreachable!("the grammar has no binary operator {other:?}"),
        };
        ExprKind::Binary {
            operator,
            left: self.boxed(node, "left"),
            right: self.boxed(node, "right"),
        }
    }

    fn unary(&mut self, node: Node<'_>) -> ExprKind {
        let operator = match node
            .child_by_field_name("operator")
            .map(|token| token.kind())
        {
            Some("not") => UnaryOperator::Not,
            _ => UnaryOperator::Negate,
        };
        ExprKind::Unary {
            operator,
            operand: self.boxed(node, "operand"),
        }
    }

    /// The grammar reads `a; b; c` as `a; (b; c)`. Here it is one list.
    fn sequence(&mut self, node: Node<'_>) -> ExprKind {
        let mut items = vec![self.field_expr(node, "first")];
        let mut rest = node.child_by_field_name("rest");
        while let Some(next) = rest.filter(|next| next.kind() == "sequence_expression") {
            items.push(self.field_expr(next, "first"));
            rest = next.child_by_field_name("rest");
        }
        items.push(match rest {
            Some(last) => self.expr(last),
            None => self.absent(node, "an expression"),
        });
        ExprKind::Sequence(items)
    }

    /// `xs:append(more)` is `append(xs, more)`, and is built as that call:
    /// no later pass knows which was written.
    fn method_call(&mut self, node: Node<'_>) -> ExprKind {
        let receiver = self.field_expr(node, "receiver");
        let function = match node.child_by_field_name("method") {
            Some(method) => self.method_name(method),
            None => self.absent(node, "a name"),
        };
        let mut arguments = vec![receiver];
        arguments.extend(self.exprs(field_children(node, "argument")));
        ExprKind::Call {
            function: Box::new(function),
            arguments,
        }
    }

    /// A `method_name` token is the colon and the name: `:append`.
    fn method_name(&mut self, node: Node<'_>) -> Expr {
        let token = self.span(node);
        let name = self.text(node).trim_start_matches(':');
        Expr {
            span: Span::new(self.source, token.start + 1, token.end),
            kind: ExprKind::Name(Symbol::intern(name)),
        }
    }

    /// The grammar reads an `if` with no `else`, so that the text after it
    /// is read too. It is refused here, at its keyword.
    fn if_expression(&mut self, node: Node<'_>) -> ExprKind {
        let condition = self.boxed(node, "condition");
        let consequence = self.boxed(node, "consequence");
        let alternative = match node.child_by_field_name("alternative") {
            Some(alternative) => self.expr(alternative),
            None => self.missing_else(node),
        };
        ExprKind::If {
            condition,
            consequence,
            alternative: Box::new(alternative),
        }
    }

    fn missing_else(&mut self, node: Node<'_>) -> Expr {
        let keyword = node
            .child(0)
            .map_or(self.span(node), |keyword| self.span(keyword));
        if !node.has_error() {
            self.error(keyword, "expected `else`: an `if` has two branches");
        }
        Expr {
            span: self.span(node).after(),
            kind: ExprKind::Hole,
        }
    }

    fn let_expression(&mut self, node: Node<'_>) -> ExprKind {
        let pattern = self.field_pattern(node, "pattern");
        self.check_bindings(&pattern);
        ExprKind::Let {
            pattern: Box::new(pattern),
            type_: node
                .child_by_field_name("type")
                .map(|type_| Box::new(self.expr(type_))),
            value: self.boxed(node, "value"),
            body: self.boxed(node, "body"),
        }
    }

    fn local_functions(&mut self, node: Node<'_>) -> ExprKind {
        let functions: Vec<Function> = children_of_kind(node, "function")
            .into_iter()
            .map(|function| self.function(function))
            .collect();
        let names = functions.iter().map(|function| function.name);
        self.check_unique(names, "local function");
        ExprKind::LocalFunctions {
            functions,
            body: self.boxed(node, "body"),
        }
    }

    fn match_expression(&mut self, node: Node<'_>) -> ExprKind {
        let arms = children_of_kind(node, "match_arm").into_iter().map(|arm| {
            let pattern = self.field_pattern(arm, "pattern");
            self.check_bindings(&pattern);
            let body = self.field_expr(arm, "body");
            MatchArm {
                span: self.span(arm),
                pattern,
                body,
            }
        });
        let arms = arms.collect();
        ExprKind::Match {
            value: self.boxed(node, "value"),
            arms,
        }
    }

    fn handle_expression(&mut self, node: Node<'_>) -> ExprKind {
        let variable = self.handler_variable(node).map(Box::new);
        let clauses: Vec<Function> = children_of_kind(node, "function")
            .into_iter()
            .map(|clause| self.function(clause))
            .collect();
        self.check_unique(clauses.iter().map(|clause| clause.name), "clause");
        ExprKind::Handle {
            body: self.boxed(node, "body"),
            variable,
            clauses,
        }
    }

    /// A handler's state is one `var`. The grammar reads any number, so
    /// that a second is reported as what it is.
    fn handler_variable(&mut self, node: Node<'_>) -> Option<HandlerVariable> {
        let mut variables = children_of_kind(node, "handler_variable").into_iter();
        let first = variables.next()?;
        for second in variables {
            let message = "a handler has one `var`, its state: \
                           put the parts in a tuple or a struct";
            let feedback = Feedback::error(Kind::Syntax, self.span(second), message);
            let feedback = feedback.note(self.span(first), "the first is here");
            self.report.add(feedback);
        }
        Some(HandlerVariable {
            span: self.span(first),
            name: self.name_field(first, "name"),
            type_: self.field_expr(first, "type"),
            value: self.field_expr(first, "value"),
        })
    }

    fn lambda(&mut self, node: Node<'_>) -> ExprKind {
        let parameters: Vec<LambdaParameter> = children_of_kind(node, "lambda_parameter")
            .into_iter()
            .map(|parameter| LambdaParameter {
                span: self.span(parameter),
                name: self.name_field(parameter, "name"),
                type_: parameter
                    .child_by_field_name("type")
                    .map(|type_| self.expr(type_)),
            })
            .collect();
        self.check_unique(
            parameters.iter().map(|parameter| parameter.name),
            "parameter",
        );
        ExprKind::Lambda {
            parameters,
            body: self.boxed(node, "body"),
        }
    }

    /// `item: T`, or `T` alone. A colon that touches the name after it is
    /// a call, so `Fn(item:Vec(u8))` would be a parameter with no name,
    /// of type `Vec(item, u8)`. Nobody means that, and it is refused.
    fn function_type_parameter(&mut self, node: Node<'_>) -> FunctionTypeParameter {
        let name = node.child_by_field_name("name");
        let type_ = node.child_by_field_name("type");
        let call_of_a_name = type_.filter(|type_| {
            let receiver = type_.child_by_field_name("receiver");
            type_.kind() == "method_call_expression"
                && receiver.is_some_and(|receiver| receiver.kind() == "identifier")
        });
        if let (None, Some(call)) = (name, call_of_a_name) {
            let message = "this colon touches the name after it, so it is a call: \
                           write a space after the colon to name the parameter";
            self.error(self.span(call), message);
        }
        FunctionTypeParameter {
            span: self.span(node),
            name: name.map(|name| self.name(name)),
            type_: self.field_expr(node, "type"),
        }
    }

    fn function_type(&mut self, node: Node<'_>) -> ExprKind {
        let kind = match node.child_by_field_name("kind").map(|token| token.kind()) {
            Some("FnOnce") => FunctionKind::FnOnce,
            _ => FunctionKind::Fn,
        };
        let parameters: Vec<FunctionTypeParameter> =
            children_of_kind(node, "function_type_parameter")
                .into_iter()
                .map(|parameter| self.function_type_parameter(parameter))
                .collect();
        let names = parameters.iter().filter_map(|parameter| parameter.name);
        self.check_unique(names, "parameter");
        ExprKind::FunctionType {
            kind,
            parameters,
            row: node
                .child_by_field_name("row")
                .map(|row| Box::new(self.expr(row))),
            result: self.boxed(node, "result"),
        }
    }
}

// ---- Literals ----

impl Lowering<'_> {
    /// The value of a literal token, or `None`, reported, when it has none.
    fn literal(&mut self, node: Node<'_>) -> Option<Literal> {
        let literal = match node.kind() {
            "integer" => Literal::Integer(self.integer(node)?),
            "float" => Literal::Float(self.text(node).replace('_', "")),
            "string" => Literal::String(self.unescape(node)),
            "char" => Literal::Char(self.unescape(node).chars().next().unwrap_or('\u{fffd}')),
            "boolean" => Literal::Boolean(self.text(node) == "true"),
            other => unreachable!("the grammar has no literal `{other}`"),
        };
        Some(literal)
    }

    /// `1_000`, `0xff`, `0b1010`, as a `u128`. Which integer type it is,
    /// and whether it fits, is the checker's to say.
    fn integer(&mut self, node: Node<'_>) -> Option<u128> {
        let text = self.text(node);
        let (digits, radix) = match (text.strip_prefix("0x"), text.strip_prefix("0b")) {
            (Some(digits), _) => (digits, 16),
            (_, Some(digits)) => (digits, 2),
            _ => (text, 10),
        };
        let digits = digits.replace('_', "");
        let message = match u128::from_str_radix(&digits, radix) {
            Ok(value) => return Some(value),
            Err(_) if digits.is_empty() => format!("the integer `{text}` has no digits"),
            Err(_) => format!("the integer `{text}` is too large: the largest is 2^128 - 1"),
        };
        let span = self.span(node);
        self.error(span, message);
        None
    }

    /// The characters between a string's or a char's quotes, with each
    /// escape replaced by what it stands for. A bad escape is reported
    /// where it is written and stands for U+FFFD.
    fn unescape(&mut self, node: Node<'_>) -> String {
        let start = node.start_byte() + 1;
        let mut rest = &self.text[start..node.end_byte() - 1];
        let mut offset = start;
        let mut out = String::new();
        while let Some(at) = rest.find('\\') {
            out.push_str(&rest[..at]);
            let (character, length) = self.escape(&rest[at..], offset + at);
            out.push(character);
            rest = &rest[at + length..];
            offset += at + length;
        }
        out.push_str(rest);
        out
    }

    /// The escape at the start of `text`, which is at byte `at` of the
    /// file, and how many bytes it takes.
    fn escape(&mut self, text: &str, at: usize) -> (char, usize) {
        let letter = text[1..].chars().next().unwrap_or('\\');
        let simple = match letter {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '0' => '\0',
            '\\' | '"' | '\'' => letter,
            'x' => return self.hex_escape(text, at),
            'u' => return self.unicode_escape(text, at),
            _ => {
                let length = 1 + letter.len_utf8();
                let message = format!(
                    "unknown escape `{}`: expected one of `\\n \\r \\t \\0 \\\\ \\\" \\' \\x \\u`",
                    &text[..length]
                );
                return self.bad_escape(at, length, message);
            }
        };
        (simple, 2)
    }

    /// `\x41`: two hex digits, at most `7f`, as in Rust, since a string is
    /// its UTF-8 and a larger `\x` could be mistaken for a byte.
    fn hex_escape(&mut self, text: &str, at: usize) -> (char, usize) {
        let digits = text
            .get(2..4)
            .filter(|digits| digits.bytes().all(|b| b.is_ascii_hexdigit()));
        let Some(digits) = digits else {
            return self.bad_escape(at, 2, "expected two hex digits after `\\x`".to_string());
        };
        let value = u8::from_str_radix(digits, 16).unwrap();
        if value > 0x7f {
            let message = format!("`\\x{digits}` is above `\\x7f`: write it as `\\u{{{digits}}}`");
            return self.bad_escape(at, 4, message);
        }
        (value as char, 4)
    }

    /// `\u{1F600}`: one to six hex digits naming a Unicode scalar value.
    fn unicode_escape(&mut self, text: &str, at: usize) -> (char, usize) {
        let braced = text[2..]
            .strip_prefix('{')
            .and_then(|rest| rest.split_once('}'));
        let Some((digits, _)) = braced else {
            let message = "expected `{` and hex digits and `}` after `\\u`".to_string();
            return self.bad_escape(at, 2, message);
        };
        let length = 2 + 1 + digits.len() + 1;
        let value = u32::from_str_radix(digits, 16)
            .ok()
            .filter(|_| digits.len() <= 6);
        match value.and_then(char::from_u32) {
            Some(character) => (character, length),
            None => {
                let message = format!("`{}` is not a Unicode scalar value", &text[..length]);
                self.bad_escape(at, length, message)
            }
        }
    }

    fn bad_escape(&mut self, at: usize, length: usize, message: String) -> (char, usize) {
        let span = Span::new(self.source, at as u32, (at + length) as u32);
        self.error(span, message);
        ('\u{fffd}', length)
    }
}

// ---- Patterns ----

impl Lowering<'_> {
    fn pattern(&mut self, node: Node<'_>) -> Pattern {
        let span = self.span(node);
        if node.is_error() || node.is_missing() {
            return Pattern {
                span,
                kind: PatternKind::Hole,
            };
        }
        let kind = match node.kind() {
            "wildcard_pattern" => PatternKind::Wildcard,
            "identifier" => PatternKind::Binding(Symbol::intern(self.text(node))),
            "unit" => PatternKind::Unit,
            "literal_pattern" => self.literal_pattern(node),
            "constructor_pattern" => PatternKind::Constructor {
                constructor: self.path(node.child_by_field_name("constructor"), node),
                arguments: has_token(node, "(")
                    .then(|| self.patterns(field_children(node, "argument"))),
            },
            "tuple_pattern" => PatternKind::Tuple(self.patterns(children(node))),
            "struct_pattern" => self.struct_pattern(node),
            other => unreachable!("the grammar has no pattern `{other}`"),
        };
        Pattern { span, kind }
    }

    fn patterns(&mut self, nodes: Vec<Node<'_>>) -> Vec<Pattern> {
        nodes.into_iter().map(|node| self.pattern(node)).collect()
    }

    fn field_pattern(&mut self, node: Node<'_>, field: &str) -> Pattern {
        match node.child_by_field_name(field) {
            Some(child) => self.pattern(child),
            None => {
                let span = self.absent(node, "a pattern").span;
                Pattern {
                    span,
                    kind: PatternKind::Hole,
                }
            }
        }
    }

    fn literal_pattern(&mut self, node: Node<'_>) -> PatternKind {
        let literal = children(node)
            .first()
            .and_then(|&token| self.literal(token));
        match literal {
            Some(literal) => PatternKind::Literal {
                negated: has_token(node, "-"),
                literal,
            },
            None => PatternKind::Hole,
        }
    }

    fn struct_pattern(&mut self, node: Node<'_>) -> PatternKind {
        let fields: Vec<FieldPattern> = children_of_kind(node, "field_pattern")
            .into_iter()
            .map(|field| {
                let name = self.name_field(field, "name");
                let pattern = match field.child_by_field_name("pattern") {
                    Some(pattern) => self.pattern(pattern),
                    None => Pattern {
                        span: name.span,
                        kind: PatternKind::Binding(name.symbol),
                    },
                };
                FieldPattern {
                    span: self.span(field),
                    name,
                    pattern,
                }
            })
            .collect();
        self.check_unique(fields.iter().map(|field| field.name), "field");
        let type_ = self.path(node.child_by_field_name("type"), node);
        PatternKind::Struct { type_, fields }
    }

    /// A `path` node, `List.Cons`, or a lone name, as a struct pattern's
    /// type may be.
    fn path(&mut self, node: Option<Node<'_>>, parent: Node<'_>) -> Path {
        let Some(node) = node else {
            let span = self.span(parent).after();
            return Path {
                span,
                segments: Vec::new(),
            };
        };
        let segments = match node.kind() {
            "path" => self.names(children_of_kind(node, "identifier")),
            _ => vec![self.name(node)],
        };
        Path {
            span: self.span(node),
            segments,
        }
    }

    /// Every name a pattern binds may be bound once.
    fn check_bindings(&mut self, pattern: &Pattern) {
        let mut names = Vec::new();
        bindings(pattern, &mut names);
        self.check_unique(names, "binding");
    }
}

fn bindings(pattern: &Pattern, names: &mut Vec<Name>) {
    match &pattern.kind {
        PatternKind::Binding(symbol) => names.push(Name {
            symbol: *symbol,
            span: pattern.span,
        }),
        PatternKind::Constructor {
            arguments: Some(items),
            ..
        }
        | PatternKind::Tuple(items) => items.iter().for_each(|item| bindings(item, names)),
        PatternKind::Struct { fields, .. } => fields
            .iter()
            .for_each(|field| bindings(&field.pattern, names)),
        _ => {}
    }
}

// ---- Names ----

impl Lowering<'_> {
    /// An `identifier` node as a name. A MISSING one has no text, so its
    /// name is empty, as `Name` allows.
    fn name(&mut self, node: Node<'_>) -> Name {
        let missing = node.is_error() || node.is_missing();
        let symbol = Symbol::intern(if missing { "" } else { self.text(node) });
        Name {
            symbol,
            span: self.span(node),
        }
    }

    fn names(&mut self, nodes: Vec<Node<'_>>) -> Vec<Name> {
        nodes.into_iter().map(|node| self.name(node)).collect()
    }

    fn name_field(&mut self, node: Node<'_>, field: &str) -> Name {
        match node.child_by_field_name(field) {
            Some(child) => self.name(child),
            None => {
                let span = self.absent(node, "a name").span;
                Name {
                    symbol: Symbol::intern(""),
                    span,
                }
            }
        }
    }

    /// Report each name in `names` that an earlier one in the same list
    /// already has, with a note at the first.
    fn check_unique(&mut self, names: impl IntoIterator<Item = Name>, what: &str) {
        let mut first: HashMap<Symbol, Span> = HashMap::new();
        for name in names {
            if name.symbol.text().is_empty() {
                continue;
            }
            match first.get(&name.symbol) {
                Some(&first) => {
                    let message = format!("{what} `{}` appears twice", name.symbol);
                    let feedback = Feedback::error(Kind::Syntax, name.span, message)
                        .note(first, "the first is here");
                    self.report.add(feedback);
                }
                None => drop(first.insert(name.symbol, name.span)),
            }
        }
    }
}

// ---- Tests ----

#[cfg(test)]
mod tests {
    use super::*;
    use crate::print::print_module;

    fn parsed(text: &str) -> (String, String) {
        let mut sources = Sources::new();
        let id = sources.add("test.resin", text);
        let mut report = Report::new();
        let module = parse(id, &sources, &mut report);
        (print_module(&module), report.render(&sources))
    }

    #[test]
    fn integers_are_cooked_in_every_base() {
        let (tree, feedback) = parsed("def x: Array(u8, 3) = [1_000, 0xff, 0b1_01]");
        assert_eq!(feedback, "");
        assert!(tree.contains("(array 1000 255 5)"), "{tree}");
    }

    #[test]
    fn escapes_are_decoded_and_a_bad_one_is_reported_where_it_is() {
        let (tree, feedback) = parsed(r#"def s: Str = "a\n\x41\u{e9}\q""#);
        assert!(tree.contains("\"a\\nAé\u{fffd}\""), "{tree}");
        assert!(feedback.starts_with("test.resin:1:28: syntax error: unknown escape `\\q`"));
    }

    #[test]
    fn parentheses_leave_no_node() {
        let (tree, _) = parsed("def x: (i64, i64) = ((1); (2, 3))");
        let expected = "(module (def x (type (tuple i64 i64)) (sequence 1 (tuple 2 3))))\n";
        assert_eq!(tree, expected);
    }

    #[test]
    fn a_body_takes_the_whole_of_a_sequence_and_a_branch_takes_none() {
        let (tree, feedback) = parsed("def f() -> T = let y = 1 in a; b; c");
        assert_eq!(feedback, "");
        let expected = "(module (def f (parameters) (result T) (let y 1 (sequence a b c))))\n";
        assert_eq!(tree, expected);
        let (tree, _) = parsed("def g() -> T = if c then a else b; d");
        assert!(tree.contains("(sequence (if c a b) d)"), "{tree}");
    }

    #[test]
    fn a_reference_takes_the_whole_path_after_it() {
        let (tree, feedback) = parsed("def x: i64 = sum(&b.items) + f(&at(xs, 0))");
        assert_eq!(feedback, "");
        let expected = "(+ (call sum (& (field b items))) (call f (& (call at xs 0))))";
        assert!(tree.contains(expected), "{tree}");
        let (tree, _) = parsed("def y: u32 = at(&counts, bin).* * 2");
        assert!(
            tree.contains("(* (deref (call at (& counts) bin)) 2)"),
            "{tree}"
        );
    }

    #[test]
    fn a_call_written_with_a_colon_is_a_call_with_the_receiver_first() {
        let (tree, feedback) = parsed("def x: u64 = xs:append(more):length()");
        assert_eq!(feedback, "");
        let expected = "(module (def x (type u64) (call length (call append xs more))))\n";
        assert_eq!(tree, expected);
        let (tree, feedback) = parsed("def y: u64 = &b.items:at(0).*");
        assert_eq!(feedback, "");
        assert!(
            tree.contains("(deref (call at (& (field b items)) 0))"),
            "{tree}"
        );
        let (tree, _) = parsed("def z: u64 = &r.*:clone():size()");
        assert!(
            tree.contains("(call size (call clone (& (deref r))))"),
            "{tree}"
        );
    }

    #[test]
    fn continue_is_a_name_and_a_handler_has_one_var() {
        let text = "def f() -> () = handle g() with
            var n: i64 = 0
            fun next() Continue(i64) -> () = continue(state(), 1)";
        let (tree, feedback) = parsed(text);
        assert_eq!(feedback, "");
        assert!(tree.contains("(var n i64 0)"), "{tree}");
        assert!(tree.contains("(call continue (call state) 1)"), "{tree}");
    }

    #[test]
    fn a_name_bound_twice_in_one_pattern_is_reported() {
        let (_, feedback) = parsed("def f(p: (i64, i64)) -> i64 = let (x, x) = p in x");
        assert!(feedback.contains("binding `x` appears twice"), "{feedback}");
        assert!(feedback.contains("note: the first is here"), "{feedback}");
    }
}

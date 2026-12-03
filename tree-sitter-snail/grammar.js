/**
 * @file Snail grammar for tree-sitter
 * @author Nikhil Idiculla <nikhil.idiculla@gmail.com>
 * @license MIT
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

const PREC = {
    match: -4,
    binding: -3,
    conditional: -2,
    sequence: -1,
    // A bar is also what separates match arms, so bitwise or binds loosest:
    // an arm's body then ends at a bar unless the next arm cannot follow.
    bitwise_or: 0,
    logical_or: 1,
    logical_and: 2,
    bitwise_xor: 4,
    bitwise_and: 5,
    equality: 6,
    relational: 7,
    shift: 8,
    additive: 9,
    multiplicative: 10,
    unary: 11,
    postfix: 12,
};

export default grammar({
    name: "snail",

    extras: $ => [/\s/, $._comment],

    word: $ => $.lid,

    // A parameter list is one of its two forms, so a def and an abstract def
    // share their prefix until a body's "=" tells them apart.
    inline: $ => [$.param_list],

    // A doc prefix may start the next member or the next top-level definition.
    conflicts: $ => [[$.struct], [$.trait], [$.impl], [$.binary_expr, $.match_arm]],

    // Formers delimit definitions and expressions even without newlines.
    reserved: {
        global: _ => [
            "struct", "enum", "self", "trait", "impl", "for", "def", "let",
            "export", "import",
            "match", "with",
            "if", "then", "else", "in", "true", "false", "extern", "from",
        ],
    },

    supertypes: $ => [
        $.expr,
        $.primary_expr,
        $.postfix_expr,
        $.type,
    ],

    rules: {
        file: $ => seq(
            repeat(field("docs", $.module_doc)),
            repeat(choice($.export, $.import, $.struct, $.enum, $.trait, $.impl)),
        ),

        //
        // Modules
        //

        // Each file is a module. `export { Point }` exports Point's bundle:
        // the declaration and its impls.
        export: $ => seq("export", "{", comma(field("name", $.tid)), "}"),

        // `import { geo.points { Point } }` reads geo/points.snail.
        import: $ => seq("import", "{", repeat(field("group", $.import_group)), "}"),
        import_group: $ => seq(
            field("module", $.module_path),
            "{",
            comma(field("name", $.tid)),
            "}",
        ),
        module_path: $ => sep1($.lid, "."),

        //
        // Definitions
        //

        // `[derive(PartialEq, Eq)]` asks for the impls a trait can write
        // itself, from the fields or cases.
        attribute: $ => seq(
            "[",
            "derive",
            "(",
            comma(field("trait", $.tid)),
            ")",
            "]",
        ),

        // A struct is its fields. Its methods are in impl blocks.
        struct: $ => seq(
            repeat(field("docs", $.definition_doc)),
            repeat(field("attribute", $.attribute)),
            "struct",
            field("name", $.tid),
            optional(field("formals", $.formal_list)),
            "=",
            field("field_list", repeat($.field_decl)),
        ),

        // `enum Color = Red | Green | Rgb(UInt8, UInt8, UInt8)`, the first bar
        // optional, so each case may start a line.
        enum: $ => seq(
            repeat(field("docs", $.definition_doc)),
            repeat(field("attribute", $.attribute)),
            "enum",
            field("name", $.tid),
            optional(field("formals", $.formal_list)),
            "=",
            optional("|"),
            sep1(field("case", $.enum_case), "|"),
        ),

        enum_case: $ => seq(
            field("name", $.tid),
            optional(seq("(", comma1(field("payload", $.type)), ")")),
        ),

        // `trait Eq: PartialEq =`: a type that implements Eq implements
        // PartialEq too, and a bound of Eq gives PartialEq's methods.
        // A method without a body is required of each impl; one with a body
        // serves every impl, which cannot replace it.
        trait: $ => seq(
            repeat(field("docs", $.definition_doc)),
            "trait",
            field("name", $.tid),
            optional(seq(":", sep1(field("super", $.type), "+"))),
            "=",
            repeat(field("body", choice($.def, $.abstract_def))),
        ),

        // `impl T =` gives T methods of its own; `impl T: Trait =` implements
        // a trait for it. Type parameters come first: `for<T: Show> impl ...`.
        impl: $ => seq(
            repeat(field("docs", $.definition_doc)),
            optional(seq("for", field("formals", $.formal_list))),
            "impl",
            field("type", $.type),
            optional(seq(":", field("trait", $.type))),
            "=",
            field("def_list", repeat(choice($.def, $.extern))),
        ),

        field_decl: $ => seq(
            repeat(field("docs", $.definition_doc)),
            field("declaration", $.param),
        ),

        def: $ => seq(
            repeat(field("docs", $.definition_doc)),
            "def",
            field("name", $.lid),
            optional(field("formals", $.formal_list)),
            field("params", $.param_list),
            optional(seq("->", field("return_type", $.type))),
            "=",
            field("body", $.expr),
        ),

        abstract_def: $ => seq(
            repeat(field("docs", $.definition_doc)),
            "def",
            field("name", $.lid),
            optional(field("formals", $.formal_list)),
            field("params", $.param_list),
            optional(seq("->", field("return_type", $.type))),
        ),

        extern: $ => seq(
            repeat(field("docs", $.definition_doc)),
            "extern",
            field("name", $.lid),
            field("params", $.plain_param_list),
            optional(seq("->", field("return_type", $.type))),
            "from",
            field("link_name", $.string_literal),
        ),

        //
        // Expressions
        //

        expr: $ => choice(
            $.postfix_expr,
            $.unary_expr,
            $.binary_expr,
            $.sequence_expr,
        ),

        primary_expr: $ => choice(
            $.int_expr,
            $.float_expr,
            $.string_expr,
            $.bool_expr,
            $.record_expr,
            $.array_expr,
            $.lid_expr,
            $.paren_expr,
            $.let_expr,
            $.if_expr,
            $.match_expr,
            $.lambda_expr,
            $.conversion_expr,
        ),

        // `|x: Int32| x + 1`, or `|| e` taking nothing. A closure copies what
        // it mentions; it cannot name itself, so it is never recursive.
        lambda_expr: $ => prec.right(PREC.binding, seq(
            choice("||", seq("|", comma(field("param", $.lambda_param)), "|")),
            field("body", $.expr),
        )),

        lambda_param: $ => seq(
            field("name", $.lid),
            optional(seq(":", field("type", $.type))),
        ),

        // An arm's body may contain a bitwise or; the parser keeps both
        // readings of a bar until the next arm's "->" settles it. A match in
        // an arm that is not the last is written in parentheses.
        match_expr: $ => prec.right(PREC.match, seq(
            "match",
            field("value", $.expr),
            "with",
            optional("|"),
            sep1(field("arm", $.match_arm), "|"),
        )),

        match_arm: $ => seq(
            field("pattern", $.pattern),
            "->",
            field("body", $.expr),
        ),

        // A case is always written with its enum: `List.Cons(x, rest)`. A bare
        // name binds.
        pattern: $ => choice(
            $.hole,
            $.lid,
            $.literal_pattern,
            $.case_pattern,
            $.struct_pattern,
        ),

        literal_pattern: $ => choice(
            seq(optional(field("negative", "-")), field("value", choice($.int_literal, $.float_literal))),
            field("value", choice($.string_literal, "true", "false")),
            seq("(", ")"),
        ),

        case_pattern: $ => seq(
            field("type", $.tid),
            ".",
            field("case", $.tid),
            optional(seq("(", comma1(field("argument", $.pattern)), ")")),
        ),

        // `Point { x, y = 0 }`: `x` alone binds the field to its own name.
        struct_pattern: $ => seq(
            field("type", $.tid),
            "{",
            comma(field("field", $.field_pattern)),
            "}",
        ),

        field_pattern: $ => seq(
            field("name", $.lid),
            optional(seq("=", field("pattern", $.pattern))),
        ),

        bool_expr: _ => field("value", choice("true", "false")),

        array_expr: $ => seq("[", comma(field("element", $.expr)), "]"),

        record_expr: $ => seq("{", comma($.record_field), "}"),
        record_field: $ => seq(
            field("name", $.lid),
            "=",
            field("value", $.expr),
        ),

        int_expr: $ => field("value", $.int_literal),
        float_expr: $ => field("value", $.float_literal),
        string_expr: $ => field("value", $.string_literal),
        lid_expr: $ => field("name", choice($.lid, "self")),

        // An empty pair of parentheses is the unit expression.
        paren_expr: $ => seq("(", optional(field("value", $.expr)), ")"),

        let_expr: $ => prec.right(PREC.binding, seq(
            "let",
            field("name", $.lid),
            optional(seq(":", field("type", $.type))),
            "=",
            field("init", $.expr),
            "in",
            field("body", $.expr),
        )),

        if_expr: $ => prec.right(PREC.conditional, seq(
            "if",
            field("condition", $.expr),
            "then",
            field("consequence", $.expr),
            "else",
            field("alternative", $.expr),
        )),

        // A primitive type applied to a value converts it.
        conversion_expr: $ => seq(
            field("type", $.primitive_type),
            "(",
            field("value", $.expr),
            ")",
        ),

        postfix_expr: $ => choice(
            $.primary_expr, $.construction_expr, $.case_expr, $.call_expr,
            $.index_expr,
            $.method_call_expr,
            $.static_method_call_expr,
            $.dot_expr,
        ),

        // Calling a closure: `f(x)`. `x.f(y)` is a method, so a closure held
        // in a field is called as `(x.f)(y)`.
        call_expr: $ => prec.left(PREC.postfix, seq(
            field("callee", $.postfix_expr),
            field("arguments", $.argument_list),
        )),

        // `Color.Red`, or with a payload `Color.Rgb(1, 2, 3)`.
        // Right-associative, so a payload binds to its case, not to a call.
        case_expr: $ => prec.right(PREC.postfix + 1, seq(
            field("type", $.id_type),
            ".",
            field("case", $.tid),
            optional(field("arguments", $.argument_list)),
        )),

        construction_expr: $ => prec.left(PREC.postfix, seq(
            field("type", $.id_type),
            "{",
            comma(field("field", $.record_field)),
            "}",
        )),

        index_expr: $ => prec.left(PREC.postfix, seq(
            field("receiver", $.postfix_expr),
            "[",
            field("index", $.expr),
            "]",
        )),

        method_call_expr: $ => prec.left(PREC.postfix + 1, seq(
            field("receiver", $.postfix_expr),
            ".",
            field("method", $.lid),
            optional(field("type_arguments", $.type_argument_list)),
            field("arguments", $.argument_list),
        )),

        static_method_call_expr: $ => prec.left(PREC.postfix + 1, seq(
            field("receiver", $.id_type),
            ".",
            field("method", $.lid),
            optional(field("type_arguments", $.type_argument_list)),
            field("arguments", $.argument_list),
        )),

        dot_expr: $ => prec.left(PREC.postfix, seq(
            field("receiver", $.postfix_expr),
            ".",
            field("member", $.lid),
        )),

        unary_expr: $ => prec(PREC.unary, seq(
            field("operator", choice("+", "-", "!", "~")),
            field("operand", $.expr),
        )),

        binary_expr: $ => {
            /** @type {[number, RuleOrLiteral][]} */
            const operators = [
                [PREC.logical_or, "||"],
                [PREC.logical_and, "&&"],
                [PREC.bitwise_or, "|"],
                [PREC.bitwise_xor, "^"],
                [PREC.bitwise_and, "&"],
                [PREC.equality, choice("==", "!=")],
                [PREC.relational, choice("<", "<=", ">", ">=")],
                [PREC.shift, choice("<<", ">>")],
                [PREC.additive, choice("+", "-")],
                [PREC.multiplicative, choice("*", "/", "%")],
            ];
            const choice_arms = operators.map(
                ([precedence, operator]) => prec.left(
                    precedence,
                    seq(field("left", $.expr),
                        field("operator", operator),
                        field("right", $.expr))
                )
            );
            return choice(...choice_arms);
        },

        sequence_expr: $ => prec.left(PREC.sequence, seq(
            field("left", $.expr),
            field("operator", ";"),
            field("right", $.expr),
        )),

        //
        // Type specifiers
        //

        type: $ => choice(
            $.id_type, $.primitive_type, $.record_type, $.array_type, $.fn_type,
        ),

        // A closure's type: `Fn(Int32, Int32) -> Bool`.
        fn_type: $ => prec.right(seq(
            "Fn",
            "(",
            comma(field("param", $.type)),
            ")",
            "->",
            field("result", $.type),
        )),
        record_type: $ => seq("{", comma($.param), "}"),
        id_type: $ => seq(
            field("name", $.tid),
            optional(field("arguments", $.type_argument_list)),
        ),

        primitive_type: _ => choice(
            "Int8", "Int16", "Int32", "Int64",
            "UInt8", "UInt16", "UInt32", "UInt64", "USize",
            "Float32", "Float64", "Text", "Bool", "Unit",
        ),

        // `[3]Int32` holds three; `[]Int32` is a span, a view of any count.
        array_type: $ => seq(
            "[",
            optional(field("length", $.const)),
            "]",
            field("element", $.type),
        ),

        // A constant known when the program is compiled. Only Int64 for now.
        const: $ => field("value", $.int_literal),

        //
        // Terminals
        //

        // Identifiers start with a letter or underscore, as in the skeleton.
        // The first actual letter determines the category, even in _12Name.
        tid: _ => /(_[0-9_]*)?[A-Z][a-zA-Z0-9_]*/,
        lid: _ => /(_[0-9_]*)?[a-z][a-zA-Z0-9_]*/,
        hole: _ => /_[0-9_]*/,

        int_literal: _ => /[0-9]+/,
        float_literal: _ => token(choice(
            /[0-9]+\.[0-9]+([eE][+-]?[0-9]+)?/,
            /[0-9]+[eE][+-]?[0-9]+/,
        )),

        string_literal: _ => token(seq(
            '"',
            repeat(choice(/[^"\\\r\n]/, /\\[^\r\n]/)),
            '"',
        )),

        module_doc: _ => token(seq("#!", /[^\r\n]*/)),
        definition_doc: _ => token(seq("##", /[^\r\n]*/)),
        _comment: _ => token(seq("#", optional(seq(/[^!#\r\n]/, /[^\r\n]*/)))),

        //
        // Helpers
        //

        formal_list: $ => seq("<", comma1(field("formal", $.formal)), ">"),
        // `T: Show + Eq`: each bound is a trait T implements.
        formal: $ => seq(
            field("name", $.tid),
            optional(seq(":", sep1(field("bound", $.type), "+"))),
        ),
        type_argument_list: $ => seq("<", comma1(field("type", $.type)), ">"),

        param_list: $ => choice($.self_param_list, $.plain_param_list),
        self_param_list: $ => seq("(", field("self", "self"), optional(choice(
            field("trailing_comma", ","),
            seq(",", comma1($.param)),
        )), ")"),
        plain_param_list: $ => seq("(", comma($.param), ")"),
        param: $ => seq(
            field("name", $.lid),
            ":",
            field("type", $.type),
        ),

        argument_list: $ => seq("(", comma(field("argument", $.expr)), ")"),
    },
});

/** @param {RuleOrLiteral} rule */
function comma(rule) {
    return optional(comma1(rule));
}

/**
 * @param {RuleOrLiteral} rule
 * @param {string} separator
 */
function sep1(rule, separator) {
    return seq(rule, repeat(seq(separator, rule)));
}

/** @param {RuleOrLiteral} rule */
function comma1(rule) {
    return seq(
        rule,
        repeat(seq(",", rule)),
        optional(field("trailing_comma", ",")),
    );
}

/**
 * @file Snail grammar for tree-sitter
 * @author Nikhil Idiculla <nikhil.idiculla@gmail.com>
 * @license MIT
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

export default grammar({
    name: "snail",

    // Doc comments are extras like any comment, so they never decide a parse;
    // the AST builder gives each run of them to the node that follows it.
    extras: $ => [/\s/, $._comment, $.module_doc, $.definition_doc],

    word: $ => $.lid,

    // A parameter list is one of its two forms, so a def and an abstract def
    // share their prefix until a body's "=" tells them apart.
    inline: $ => [$.param_list],

    // None: the parse table is deterministic. Precedence settles the rest.
    conflicts: _ => [],

    // Formers delimit definitions and expressions even without newlines.
    reserved: {
        global: _ => [
            "struct", "enum", "self", "trait", "impl", "for", "def", "let",
            "export", "import", "derive",
            "match", "with",
            "if", "then", "else", "in", "true", "false", "extern", "from",
        ],
    },

    supertypes: $ => [
        $.type,
    ],

    rules: {
        file: $ => seq(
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
        // `derive(PartialEq, Eq)` asks for the impls a trait can write
        // itself, from the fields or cases. `derive` is reserved, so it can
        // never continue an expression.
        attribute: $ => seq(
            "derive",
            "(",
            comma(field("trait", $.tid)),
            ")",
        ),

        // A struct is its fields. Its methods are in impl blocks.
        struct: $ => seq(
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
            "trait",
            field("name", $.tid),
            optional(seq(":", sep1(field("super", $.type), "+"))),
            "=",
            repeat(field("body", choice($.def, $.abstract_def))),
        ),

        // `impl T =` gives T methods of its own; `impl T: Trait =` implements
        // a trait for it. Type parameters come first: `for<T: Show> impl ...`.
        impl: $ => seq(
            optional(seq("for", field("formals", $.formal_list))),
            "impl",
            field("type", $.type),
            optional(seq(":", field("trait", $.type))),
            "=",
            field("def_list", repeat(choice($.def, $.extern))),
        ),

        field_decl: $ => seq(
            field("declaration", $.param),
        ),

        def: $ => seq(
            "def",
            field("name", $.lid),
            optional(field("formals", $.formal_list)),
            field("params", $.param_list),
            optional(seq("->", field("return_type", $.type))),
            "=",
            field("body", $._expr),
        ),

        abstract_def: $ => seq(
            "def",
            field("name", $.lid),
            optional(field("formals", $.formal_list)),
            field("params", $.param_list),
            optional(seq("->", field("return_type", $.type))),
        ),

        extern: $ => seq(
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

        //
        // Expressions, loosest first
        //
        // As in the yacc grammar for C (doc/c-grammar/c.y), precedence is the
        // shape of the rules: a level's operands come from the level below it, and
        // every level is left-associative. `let`, `if`, `match` and closures run
        // as far right as they can, so none is an operand of an operator: an
        // expression may end in one, after a `;` if anything comes first.
        //

        _expr: $ => choice(
            $._sequence,
            alias($._sequence_then_open, $.sequence_expr),
            $._open,
        ),

        _sequence_then_open: $ => binary($._sequence, ";", $._open),

        _open: $ => choice($.let_expr, $.if_expr, $.match_expr, $.lambda_expr),

        _sequence: $ => choice($._bit_or, alias($._sequence_operation, $.sequence_expr)),
        _sequence_operation: $ => binary($._sequence, ";", $._bit_or),

        _bit_or: $ => choice($._logic_or, alias($._bit_or_operation, $.binary_expr)),
        _bit_or_operation: $ => binary($._bit_or, "|", $._logic_or),

        _logic_or: $ => choice($._logic_and, alias($._logic_or_operation, $.binary_expr)),
        _logic_or_operation: $ => binary($._logic_or, "||", $._logic_and),

        _logic_and: $ => choice($._bit_xor, alias($._logic_and_operation, $.binary_expr)),
        _logic_and_operation: $ => binary($._logic_and, "&&", $._bit_xor),

        _bit_xor: $ => choice($._bit_and, alias($._bit_xor_operation, $.binary_expr)),
        _bit_xor_operation: $ => binary($._bit_xor, "^", $._bit_and),

        _bit_and: $ => choice($._equality, alias($._bit_and_operation, $.binary_expr)),
        _bit_and_operation: $ => binary($._bit_and, "&", $._equality),

        _equality: $ => choice($._relational, alias($._equality_operation, $.binary_expr)),
        _equality_operation: $ => binary($._equality, choice("==", "!="), $._relational),

        _relational: $ => choice($._shift, alias($._relational_operation, $.binary_expr)),
        _relational_operation: $ => binary($._relational, choice("<", "<=", ">", ">="), $._shift),

        _shift: $ => choice($._additive, alias($._shift_operation, $.binary_expr)),
        _shift_operation: $ => binary($._shift, choice("<<", ">>"), $._additive),

        _additive: $ => choice($._multiplicative, alias($._additive_operation, $.binary_expr)),
        _additive_operation: $ => binary($._additive, choice("+", "-"), $._multiplicative),

        _multiplicative: $ => choice($._unary, alias($._multiplicative_operation, $.binary_expr)),
        _multiplicative_operation: $ => binary($._multiplicative, choice("*", "/", "%"), $._unary),

        _unary: $ => choice($._closed_expr, alias($._unary_operation, $.unary_expr)),
        _unary_operation: $ => seq(
            field("operator", choice("+", "-", "!", "~")),
            field("operand", $._unary),
        ),

        // A match arm's body: no bare bar, since a bar starts the next arm, and
        // no match outside parentheses, since its arms would take the rest.
        _arm_expr: $ => choice(
            $._arm_sequence,
            alias($._arm_sequence_then_open, $.sequence_expr),
            $._arm_open,
        ),

        _arm_sequence_then_open: $ => binary($._arm_sequence, ";", $._arm_open),

        _arm_open: $ => choice(
            alias($._arm_let, $.let_expr),
            alias($._arm_if, $.if_expr),
            alias($._arm_lambda, $.lambda_expr),
        ),

        _arm_sequence: $ => choice(
            $._logic_or,
            alias($._arm_sequence_operation, $.sequence_expr),
        ),
        _arm_sequence_operation: $ => binary($._arm_sequence, ";", $._logic_or),

        let_expr: $ => seq(
            "let",
            field("name", $.lid),
            optional(seq(":", field("type", $.type))),
            "=",
            field("init", $._expr),
            "in",
            field("body", $._expr),
        ),

        _arm_let: $ => seq(
            "let",
            field("name", $.lid),
            optional(seq(":", field("type", $.type))),
            "=",
            field("init", $._expr),
            "in",
            field("body", $._arm_expr),
        ),

        if_expr: $ => seq(
            "if",
            field("condition", $._expr),
            "then",
            field("consequence", $._expr),
            "else",
            field("alternative", $._expr),
        ),

        _arm_if: $ => seq(
            "if",
            field("condition", $._expr),
            "then",
            field("consequence", $._expr),
            "else",
            field("alternative", $._arm_expr),
        ),

        // `|x: Int32| x + 1`, or `|| e` taking nothing. A closure copies what
        // it mentions; it cannot name itself, so it is never recursive.
        lambda_expr: $ => seq(
            choice("||", seq("|", comma(field("param", $.lambda_param)), "|")),
            field("body", $._expr),
        ),

        _arm_lambda: $ => seq(
            choice("||", seq("|", comma(field("param", $.lambda_param)), "|")),
            field("body", $._arm_expr),
        ),

        // What a postfix operator applies to: every form but the open ones,
        // which need parentheses here.
        _closed_expr: $ => choice(
            $.int_expr,
            $.float_expr,
            $.string_expr,
            $.bool_expr,
            $.record_expr,
            $.array_expr,
            $.lid_expr,
            $.paren_expr,
            $.conversion_expr,
            $.construction_expr,
            $.case_expr,
            $.call_expr,
            $.index_expr,
            $.method_call_expr,
            $.static_method_call_expr,
            $.dot_expr,
        ),

        // A match in an arm is written in parentheses, or its arms would take
        // the arms after it.
        match_expr: $ => seq(
            "match",
            field("value", $._expr),
            "with",
            optional("|"),
            sep1(field("arm", $.match_arm), "|"),
        ),

        match_arm: $ => seq(
            field("pattern", $.pattern),
            "->",
            field("body", $._arm_expr),
        ),

        lambda_param: $ => seq(
            field("name", $.lid),
            optional(seq(":", field("type", $.type))),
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

        array_expr: $ => seq("[", comma(field("element", $._expr)), "]"),

        record_expr: $ => seq("{", comma($.record_field), "}"),
        record_field: $ => seq(
            field("name", $.lid),
            "=",
            field("value", $._expr),
        ),

        int_expr: $ => field("value", $.int_literal),
        float_expr: $ => field("value", $.float_literal),
        string_expr: $ => field("value", $.string_literal),
        lid_expr: $ => field("name", choice($.lid, "self")),

        // An empty pair of parentheses is the unit expression.
        paren_expr: $ => seq("(", optional(field("value", $._expr)), ")"),

        // A primitive type applied to a value converts it.
        conversion_expr: $ => seq(
            field("type", $.primitive_type),
            "(",
            field("value", $._expr),
            ")",
        ),

        // Calling a closure: `f(x)`. `x.f(y)` is a method, so a closure held
        // in a field is called as `(x.f)(y)`.
        call_expr: $ => seq(
            field("callee", $._callee),
            field("arguments", $.argument_list),
        ),

        _callee: $ => choice(
            $.lid_expr,
            $.paren_expr,
            $.call_expr,
            $.index_expr,
            $.method_call_expr,
            $.static_method_call_expr,
        ),

        // `Color.Red`, or with a payload `Color.Rgb(1, 2, 3)`.
        case_expr: $ => seq(
            field("type", $.id_type),
            ".",
            field("case", $.tid),
            optional(field("arguments", $.argument_list)),
        ),

        construction_expr: $ => seq(
            field("type", $.id_type),
            "{",
            comma(field("field", $.record_field)),
            "}",
        ),

        index_expr: $ => seq(
            field("receiver", $._closed_expr),
            "[",
            field("index", $._expr),
            "]",
        ),

        // Explicit type arguments follow `::`, since `x.f < y` compares.
        method_call_expr: $ => seq(
            field("receiver", $._closed_expr),
            ".",
            field("method", $.lid),
            optional(seq("::", field("type_arguments", $.type_argument_list))),
            field("arguments", $.argument_list),
        ),

        static_method_call_expr: $ => seq(
            field("receiver", $.id_type),
            ".",
            field("method", $.lid),
            optional(field("type_arguments", $.type_argument_list)),
            field("arguments", $.argument_list),
        ),

        dot_expr: $ => seq(
            field("receiver", $._closed_expr),
            ".",
            field("member", $.lid),
        ),

        //
        // Type specifiers
        //

        type: $ => choice(
            $.id_type, $.primitive_type, $.record_type, $.array_type, $.fn_type,
        ),

        // A closure's type: `Fn(Int32, Int32) -> Bool`.
        fn_type: $ => seq(
            "Fn",
            "(",
            comma(field("param", $.type)),
            ")",
            "->",
            field("result", $.type),
        ),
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

        argument_list: $ => seq("(", comma(field("argument", $._expr)), ")"),
    },
});

/** @param {RuleOrLiteral} rule */
function comma(rule) {
    return optional(comma1(rule));
}

/**
 * `left operator right`, the one shape of every binary level: a level's left
 * operand is the level itself, so it is left-associative, and its right
 * operand is the level below it.
 *
 * @param {RuleOrLiteral} left
 * @param {RuleOrLiteral} operator
 * @param {RuleOrLiteral} right
 */
function binary(left, operator, right) {
    return seq(
        field("left", left),
        field("operator", operator),
        field("right", right),
    );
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

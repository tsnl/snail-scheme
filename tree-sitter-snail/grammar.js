/**
 * @file Snail grammar for tree-sitter
 * @author Nikhil Idiculla <nikhil.idiculla@gmail.com>
 * @license MIT
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

// Binary operators from loosest to tightest; each level is left-associative.
// Precedence is the shape of the grammar, not annotations: each level's
// operands come from the next, so the generator reports any real ambiguity.
// A bar also separates match arms, so bitwise or binds loosest, and an arm's
// body leaves it out.
const LEVELS = [
    {node: "sequence_expr", operators: [";"]},
    {node: "binary_expr", operators: ["|"], bar: true},
    {node: "binary_expr", operators: ["||"]},
    {node: "binary_expr", operators: ["&&"]},
    {node: "binary_expr", operators: ["^"]},
    {node: "binary_expr", operators: ["&"]},
    {node: "binary_expr", operators: ["==", "!="]},
    {node: "binary_expr", operators: ["<", "<=", ">", ">="]},
    {node: "binary_expr", operators: ["<<", ">>"]},
    {node: "binary_expr", operators: ["+", "-"]},
    {node: "binary_expr", operators: ["*", "/", "%"]},
];

// Where an expression stands decides which of three variants it is:
// `full` wherever brackets or keywords enclose it; `arm` for the last arm of a
// match, which has no bare bar; `mid` for any other arm, which also cannot end
// in a match, since that match would take the arms after it.
const VARIANTS = [
    {name: "full", bar: true, match: true},
    {name: "arm", bar: false, match: true},
    {name: "mid", bar: false, match: false},
];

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

        // An expression is closed, so an operator may follow it, or open: it
        // ends in `let`, `if`, a closure or `match`, which run as far right as
        // they can, so nothing follows. Only a last operand may be open.
        _expr: $ => $._full_expr,
        _full_expr: $ => choice($._full_closed_0, $._full_open_0),
        _arm_expr: $ => choice($._nobar_closed_0, $._arm_open_0),
        _mid_expr: $ => choice($._nobar_closed_0, $._mid_open_0),

        ...expressionLevels(),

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

        // A match in an arm that is not the last is written in parentheses:
        // its arms would take every bar after it.
        match_expr: $ => seq(
            "match",
            field("value", $._expr),
            "with",
            optional("|"),
            repeat(seq(field("arm", alias($._mid_arm, $.match_arm)), "|")),
            field("arm", alias($._last_arm, $.match_arm)),
        ),

        _mid_arm: $ => seq(
            field("pattern", $.pattern),
            "->",
            field("body", $._mid_expr),
        ),

        _last_arm: $ => seq(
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

//
// Expression levels, generated from LEVELS for each variant
//

/**
 * The rules of every level, closed and open, for each variant.
 *
 * `_<family>_closed_<i>` is level i of a closed expression: `full` with a bar,
 * `nobar` without. `_<variant>_open_<i>` ends in an open form: its operators
 * take a closed left operand and an open right one. Below the last level come
 * unary operators, then the closed forms or the variant's open forms. Nodes
 * keep their names: every level of a binary operator is a `binary_expr`.
 *
 * @returns {Record<string, (($: GrammarSymbols<string>) => RuleOrLiteral)>}
 */
function expressionLevels() {
    /** @type {Record<string, (($: GrammarSymbols<string>) => RuleOrLiteral)>} */
    const rules = {};
    for (const family of ["full", "nobar"]) {
        const levels = LEVELS.filter(level => family === "full" || !level.bar);
        levels.forEach((level, i) => {
            const name = `_${family}_closed_${i}`;
            rules[`${name}_operation`] = $ => operation(level, $[name], $[`_${family}_closed_${i + 1}`]);
            rules[name] = $ => choice(
                alias($[`${name}_operation`], $[level.node]),
                $[`_${family}_closed_${i + 1}`],
            );
        });
        const unary = `_${family}_closed_${levels.length}`;
        rules[`${unary}_operation`] = $ => prefix($[unary]);
        rules[unary] = $ => choice(
            alias($[`${unary}_operation`], $.unary_expr),
            $._closed_expr,
        );
    }
    for (const variant of VARIANTS) {
        const family = variant.bar ? "full" : "nobar";
        const levels = LEVELS.filter(level => variant.bar || !level.bar);
        const v = variant.name;
        const body = `_${v}_expr`;
        levels.forEach((level, i) => {
            const name = `_${v}_open_${i}`;
            rules[`${name}_operation`] = $ => operation(level, $[`_${family}_closed_${i}`], $[`_${v}_open_${i + 1}`]);
            rules[name] = $ => choice(
                alias($[`${name}_operation`], $[level.node]),
                $[`_${v}_open_${i + 1}`],
            );
        });
        const unary = `_${v}_open_${levels.length}`;
        rules[`${unary}_operation`] = $ => prefix($[unary]);
        rules[unary] = $ => choice(
            alias($[`${unary}_operation`], $.unary_expr),
            alias($[`_${v}_let`], $.let_expr),
            alias($[`_${v}_if`], $.if_expr),
            alias($[`_${v}_lambda`], $.lambda_expr),
            ...(variant.match ? [$.match_expr] : []),
        );
        rules[`_${v}_let`] = $ => seq(
            "let",
            field("name", $.lid),
            optional(seq(":", field("type", $.type))),
            "=",
            field("init", $._expr),
            "in",
            field("body", $[body]),
        );
        rules[`_${v}_if`] = $ => seq(
            "if",
            field("condition", $._expr),
            "then",
            field("consequence", $._expr),
            "else",
            field("alternative", $[body]),
        );
        // `|x: Int32| x + 1`, or `|| e` taking nothing. A closure copies what
        // it mentions; it cannot name itself, so it is never recursive.
        rules[`_${v}_lambda`] = $ => seq(
            choice("||", seq("|", comma(field("param", $.lambda_param)), "|")),
            field("body", $[body]),
        );
    }
    return rules;
}

/**
 * @param {{operators: string[]}} level
 * @param {RuleOrLiteral} left
 * @param {RuleOrLiteral} right
 */
function operation(level, left, right) {
    return seq(
        field("left", left),
        field(
            "operator",
            level.operators.length === 1 ? level.operators[0] : choice(...level.operators),
        ),
        field("right", right),
    );
}

/** @param {RuleOrLiteral} operand */
function prefix(operand) {
    return seq(
        field("operator", choice("+", "-", "!", "~")),
        field("operand", operand),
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

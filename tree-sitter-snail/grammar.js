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

    // A def's `params` is the self or the plain list itself.
    inline: $ => [$.param_list],

    // None: the parse table is deterministic, and nothing declares a
    // precedence. The shape of the rules settles every choice.
    conflicts: _ => [],

    // Formers delimit definitions and expressions even without newlines.
    reserved: {
        global: _ => [
            "struct", "enum", "self", "trait", "impl", "for", "def", "let",
            "export", "import", "derive", "fmt", "const",
            "match", "with", "and", "or",
            "if", "then", "else", "in", "true", "false", "extern", "from",
        ],
    },

    supertypes: $ => [
        $.type,
    ],

    rules: {
        // A file is one module: what it exports, what it imports, then its
        // definitions. A file that exports or imports nothing leaves that
        // clause out; when both are written, the export comes first.
        file: $ => seq(
            optional(field("export", $.export)),
            optional(field("import", $.import)),
            repeat(field("definition", choice(
                $.struct, $.enum, $.trait, $.impl, $.constant,
            ))),
        ),

        //
        // Modules
        //

        // Each file is a module. `export { Point }` exports Point's bundle:
        // the declaration and its impls. A const is exported by its name.
        export: $ => seq("export", "{", comma(field("name", $._exported)), "}"),
        _exported: $ => choice($.tid, $.lid),

        // `import { geo.points { Point } }` reads geo/points.snail.
        import: $ => seq("import", "{", repeat(field("group", $.import_group)), "}"),
        import_group: $ => seq(
            field("module", $.module_path),
            "{",
            comma(field("name", $._exported)),
            "}",
        ),
        module_path: $ => sep1($.lid, "."),

        //
        // Definitions
        //

        // `derive(PartialEq, Eq)` after a struct or an enum, by convention on
        // a line of its own, asks for the impls a trait can write itself, from
        // the fields or cases. `derive` is reserved, so it can never continue
        // an expression.
        attribute: $ => seq(
            "derive",
            "(",
            comma(field("trait", $.tid)),
            ")",
        ),

        // A struct is its fields, in braces like a record type:
        // `struct Vec2 { x: Float32, y: Float32 }`. One with no fields has no
        // braces either: `struct Marker`. Its methods are in impl blocks.
        struct: $ => seq(
            "struct",
            field("name", $.tid),
            optional(field("formals", $.formal_list)),
            optional(seq("{", comma1(field("field", $.field_decl)), "}")),
            repeat(field("attribute", $.attribute)),
        ),

        // `enum Color = Red | Green | Rgb { r: UInt8, g: UInt8, b: UInt8 }`,
        // the first bar optional, so each case may start a line.
        enum: $ => seq(
            "enum",
            field("name", $.tid),
            optional(field("formals", $.formal_list)),
            "=",
            optional("|"),
            sep1(field("case", $.enum_case), "|"),
            repeat(field("attribute", $.attribute)),
        ),

        // A case holds its values as named fields, like a struct, and one
        // with none has no braces.
        enum_case: $ => seq(
            field("name", $.tid),
            optional(seq("{", comma1(field("field", $.field_decl)), "}")),
        ),

        // `trait Eq: PartialEq =`: a type that implements Eq implements
        // PartialEq too, and a bound of Eq gives PartialEq's methods.
        // A method without a body is required of each impl; one with a body
        // serves every impl, which cannot replace it. A trait with no
        // methods has no `=` either: `trait Any`.
        trait: $ => seq(
            "trait",
            field("name", $.tid),
            optional(seq(":", sep1(field("super", $.type), "+"))),
            optional(seq("=", repeat1(field("body", choice($.def, $.abstract_def))))),
        ),

        // `impl T =` gives T methods of its own; `impl T: Trait =` implements
        // a trait for it. Type parameters come first: `for<T: Show> impl ...`.
        // An impl with no methods has no `=` either: `impl Int8: Eq`. A method
        // is defined here or, as an `extern def`, imported from the host.
        impl: $ => seq(
            optional(seq("for", field("formals", $.formal_list))),
            "impl",
            field("type", $.type),
            optional(seq(":", field("trait", $.type))),
            optional(seq("=", field("def_list", repeat1(choice($.def, $.extern_def))))),
        ),

        // `const tau: Float64 = 6.283185307179586`: a value named for the
        // whole module and worked out when the program is compiled. For now
        // the value is a literal: a number, or an array or record of them.
        // `const` is reserved, so it can never continue the expression of
        // the def before it.
        constant: $ => seq(
            "const",
            field("name", $.lid),
            ":",
            field("type", $.type),
            "=",
            field("value", $._expr),
        ),

        field_decl: $ => seq(
            field("declaration", $.param),
        ),

        // A def, an abstract def and an extern def share their signature.
        // An omitted return type is Unit.
        _signature: $ => seq(
            "def",
            field("name", $.lid),
            optional(field("formals", $.formal_list)),
            field("params", $.param_list),
            optional(seq("->", field("return_type", $.type))),
        ),

        def: $ => seq($._signature, "=", field("body", $._expr)),

        // Required of each impl of the trait that declares it.
        abstract_def: $ => $._signature,

        // A method the host supplies, imported under its link name. It takes
        // no type parameters.
        extern_def: $ => seq(
            "extern",
            $._signature,
            "from",
            field("link_name", $.string_literal),
        ),

        //
        // Expressions, loosest first
        //
        // As in the yacc grammar for C (doc/c-grammar/c.y), precedence is the
        // shape of the rules: a ladder of tiers, each an expression of the
        // tier just tighter or one of its own forms. `tier` writes a binary
        // tier. `let`, `if`, `match` and closures run as far right as they
        // can, so none is an operand of an operator: an expression may end in
        // one, after a `;` if anything comes first.
        //

        _expr: $ => choice(
            $._sequence_expr,
            alias($._sequence_then_open, $.sequence_expr),
            $._open_expr,
        ),

        _sequence_then_open: $ => binary($._sequence_expr, ";", $._open_expr),

        _open_expr: $ => choice($.let_expr, $.if_expr, $.match_expr, $.lambda_expr),

        // `&` and `^` bind tighter than a comparison, so `x & 1 == 0` tests
        // a bit. `|` cannot join them: a bar also starts a match arm, so it
        // binds loosest and an arm's body leaves it out.
        ...tier("sequence", ";", "bit_or", "sequence_expr"),
        ...tier("bit_or", "|", "or"),
        ...tier("or", "or", "and"),
        ...tier("and", "and", "equality"),
        ...tier("equality", choice("==", "!="), "relational"),
        ...tier("relational", choice("<", "<=", ">", ">="), "bit_xor"),
        ...tier("bit_xor", "^", "bit_and"),
        ...tier("bit_and", "&", "shift"),
        ...tier("shift", choice("<<", ">>"), "additive"),
        ...tier("additive", choice("+", "-"), "multiplicative"),
        ...tier("multiplicative", choice("*", "/", "%"), "unary"),

        // `&e` puts the value of `e` in a new box.
        _unary_expr: $ => choice($._closed_expr, $.unary_expr),
        unary_expr: $ => seq(
            field("operator", choice("+", "-", "!", "~")),
            field("operand", $._unary_expr),
        ),

        // A match arm's body: no bare bar, since a bar starts the next arm, and
        // no match outside parentheses, since its arms would take the rest.
        _arm_expr: $ => choice(
            $._arm_sequence_expr,
            alias($._arm_sequence_then_open, $.sequence_expr),
            $._arm_open_expr,
        ),

        _arm_sequence_then_open: $ => binary($._arm_sequence_expr, ";", $._arm_open_expr),

        _arm_open_expr: $ => choice(
            alias($._arm_let, $.let_expr),
            alias($._arm_if, $.if_expr),
            alias($._arm_lambda, $.lambda_expr),
        ),

        ...tier("arm_sequence", ";", "or", "sequence_expr"),

        // `let Point { x, y } = p in x + y`: a let binds by a pattern that
        // matches every value of its type.
        let_expr: $ => seq(
            "let",
            field("pattern", $.pattern),
            optional(seq(":", field("type", $.type))),
            "=",
            field("init", $._expr),
            "in",
            field("body", $._expr),
        ),

        _arm_let: $ => seq(
            "let",
            field("pattern", $.pattern),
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
            $.update_expr,
            $.array_expr,
            $.lid_expr,
            $.paren_expr,
            $.conversion_expr,
            $.fmt_expr,
            $.construction_expr,
            $.case_expr,
            $.call_expr,
            $.index_expr,
            $.method_call_expr,
            $.static_method_call_expr,
            $.dot_expr,
            $.deref_expr,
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

        // `| List.Cons { head, tail } in cell ->` takes a Box apart and keeps
        // its block as `cell`, for `fill` to build the next value in.
        match_arm: $ => seq(
            field("pattern", $.pattern),
            optional(seq("in", field("keep", $.lid))),
            "->",
            field("body", $._arm_expr),
        ),

        lambda_param: $ => seq(
            field("name", $.lid),
            optional(seq(":", field("type", $.type))),
        ),

        // A case is always written with its enum: `List.Cons { head, tail }`.
        // A bare name binds.
        pattern: $ => choice(
            $.hole,
            $.lid,
            $.literal_pattern,
            $.case_pattern,
            $.struct_pattern,
            $.record_pattern,
        ),

        literal_pattern: $ => choice(
            seq(optional(field("negative", "-")), field("value", choice($.int_literal, $.float_literal))),
            field("value", choice($.string_literal, "true", "false")),
            seq("(", ")"),
        ),

        // `Color.Rgb { r, g = 0 }` tests the case and the fields it names; a
        // case alone, `Color.Rgb`, matches whatever its fields hold.
        case_pattern: $ => seq(
            field("type", $.tid),
            ".",
            field("case", $.tid),
            optional(seq("{", comma1(field("field", $.field_pattern)), "}")),
        ),

        // `Point { x, y = 0 }`: `x` alone binds the field to its own name.
        struct_pattern: $ => seq(
            field("type", $.tid),
            "{",
            comma(field("field", $.field_pattern)),
            "}",
        ),

        // `{ a, b = 0 }` matches a record's fields.
        record_pattern: $ => seq("{", comma(field("field", $.field_pattern)), "}"),

        field_pattern: $ => seq(
            field("name", $.lid),
            optional(seq("=", field("pattern", $.pattern))),
        ),

        bool_expr: _ => field("value", choice("true", "false")),

        array_expr: $ => seq("[", comma(field("element", $._expr)), "]"),

        record_expr: $ => seq("{", comma($.record_field), "}"),

        // `{ node with left = l }`: the value with fields replaced, stored where
        // it lies, since its one owner hands it over.
        update_expr: $ => seq(
            "{",
            field("value", $._expr),
            "with",
            comma1(field("field", $.record_field)),
            "}",
        ),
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

        // `fmt("first {}, total {}\n", first, total)`: the format's text with
        // each value in place of its `{}`. The format is a literal, so its
        // holes are counted when the program is compiled. `fmt` is reserved,
        // so this is never the call of a closure.
        fmt_expr: $ => seq(
            "fmt",
            "(",
            field("format", $.string_literal),
            repeat(seq(",", field("argument", $._expr))),
            optional(field("trailing_comma", ",")),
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

        // `Color.Red`, or with its fields `Color.Rgb { r = 1, g = 2, b = 3 }`.
        case_expr: $ => seq(
            field("type", $.id_type),
            ".",
            field("case", $.tid),
            optional(seq("{", comma1(field("field", $.record_field)), "}")),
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

        // A static method of a type, `Point.origin()`, or of a builtin one,
        // `Text.try_from_utf8(bytes)`; or a trait's method on a value.
        static_method_call_expr: $ => seq(
            field("receiver", choice($.id_type, $.primitive_type)),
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

        // `p.*` copies the value out of a box. A field, a method or an index
        // reaches through a box without it.
        deref_expr: $ => seq(field("receiver", $._closed_expr), ".", "*"),

        //
        // Type specifiers
        //

        type: $ => choice(
            $.id_type, $.primitive_type, $.record_type, $.fn_type,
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
        // A type by its name, with its arguments. `Arr<Int32, 3>` holds three
        // values and `Span<Int32>` is a view of any count: they are written as
        // any generic type is.
        id_type: $ => seq(
            field("name", $.tid),
            optional(field("arguments", $.type_argument_list)),
        ),

        primitive_type: _ => choice(
            "Int8", "Int16", "Int32", "Int64",
            "UInt8", "UInt16", "UInt32", "UInt64", "USize",
            "Float32", "Float64", "Text", "Bool", "Unit",
        ),

        // A constant known when the program is compiled, where a type
        // argument stands: an array's length, as a number or by the name of
        // a const parameter.
        const: $ => field("value", choice($.int_literal, $.lid)),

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
        // A type parameter and its bounds, `T: Eq + Display`, or a const
        // parameter and its type, `n: USize`: a number the program is
        // compiled for, as a type parameter is a type. Its name is lower
        // case, as a value's is.
        formal: $ => choice(
            seq(
                field("name", $.tid),
                optional(seq(":", sep1(field("bound", $.type), "+"))),
            ),
            seq(field("name", $.lid), ":", field("type", $.type)),
        ),
        type_argument_list: $ => seq(
            "<",
            comma1(field("type", choice($.type, $.const))),
            ">",
        ),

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
 * A binary tier of the expression ladder, as LALRPOP would write the macro
 * `Tier<Op, Tighter>`: `_<name>_expr` is an expression of the tier `tighter`
 * or the operation `_<name>_operation`, shown as a `node`. The operation's
 * left operand is the tier itself, so it is left-associative.
 *
 * @param {string} name
 * @param {RuleOrLiteral} operator
 * @param {string} tighter
 * @param {string} node
 */
function tier(name, operator, tighter, node = "binary_expr") {
    return {
        [`_${name}_expr`]: (/** @type {any} */ $) => choice(
            $[`_${tighter}_expr`],
            alias($[`_${name}_operation`], $[node]),
        ),
        [`_${name}_operation`]: (/** @type {any} */ $) => binary(
            $[`_${name}_expr`],
            operator,
            $[`_${tighter}_expr`],
        ),
    };
}

/**
 * `left operator right`.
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

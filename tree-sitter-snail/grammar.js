/**
 * @file Snail grammar for tree-sitter
 * @author Nikhil Idiculla <nikhil.idiculla@gmail.com>
 * @license MIT
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

const PREC = {
    binding: -3,
    conditional: -2,
    sequence: -1,
    assignment: 0,
    logical_or: 1,
    logical_and: 2,
    bitwise_or: 3,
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

    extras: $ => [/\s/, $.comment],

    word: $ => $.lid,

    // Formers delimit definitions and expressions even without newlines.
    reserved: {
        global: _ => [
            "class", "interface", "extends", "with", "def", "let",
            "if", "then", "else", "in", "mut", "true", "false",
        ],
    },

    supertypes: $ => [
        $.file_def,
        $.member_def,
        $.expr,
        $.primary_expr,
        $.postfix_expr,
        $.type,
        $.primary_type,
        $.postfix_type,
    ],

    rules: {
        source_file: $ => repeat($.file_def),

        //
        // Definitions
        //

        file_def: $ => choice($.class_def, $.interface_def),

        class_def: $ => seq(
            "class",
            field("name", $.tid),
            optional(seq("extends", field("super", $.type))),
            optional(seq("with", field("with_list", $.super_list))),
            "=",
            repeat1(field("body", $.member_def)),
        ),

        interface_def: $ => seq(
            "interface",
            field("name", $.tid),
            optional(seq("extends", field("super", $.super_list))),
            "=",
            repeat1(field("body", $.member_def)),
        ),

        member_def: $ => choice($.method_def, $.let_def),

        method_def: $ => seq(
            "def",
            field("name", $.lid),
            field("params", $.param_list),
            optional(seq("->", field("return_type", $.type))),
            optional(seq("=", field("body", $.expr))),
        ),

        let_def: $ => seq(
            "let",
            field("pattern", $.pattern),
            choice(
                seq(
                    ":",
                    field("type", $.type),
                    optional(seq("=", field("value", $.expr))),
                ),
                seq("=", field("value", $.expr)),
            ),
        ),

        //
        // Expressions
        //

        expr: $ => choice(
            $.postfix_expr,
            $.unary_expr,
            $.binary_expr,
            $.assignment_expr,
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
        ),

        bool_expr: _ => field("value", choice("true", "false")),

        array_expr: $ => seq("[", comma(field("element", $.expr)), "]"),

        record_expr: $ => seq("{", comma($.record_field), "}"),
        record_field: $ => seq(
            field("name", $.lid),
            "=",
            field("value", $.expr),
        ),

        // Patterns nest through explicitly renamed record fields.
        pattern: $ => choice($.id_pattern, $.record_pattern),
        id_pattern: $ => seq(
            optional(field("is_mutable", "mut")),
            field("name", choice($.lid, $.hole)),
        ),
        record_pattern: $ => seq("{", comma($.record_pattern_field), "}"),
        record_pattern_field: $ => choice(
            field("pattern", $.id_pattern),
            seq(field("name", $.lid), "=", field("pattern", $.pattern)),
        ),

        int_expr: $ => field("value", $.int_literal),
        float_expr: $ => field("value", $.float_literal),
        string_expr: $ => field("value", $.string_literal),
        lid_expr: $ => field("name", $.lid),

        // An empty pair of parentheses is the unit expression.
        paren_expr: $ => seq("(", optional(field("value", $.expr)), ")"),

        let_expr: $ => prec.right(PREC.binding, seq(
            field("binding", $.let_def),
            "in",
            field("body", $.expr),
        )),

        if_expr: $ => prec.right(PREC.conditional, seq(
            "if",
            field("condition", $.if_condition),
            "then",
            field("consequence", $.expr),
            "else",
            field("alternative", $.expr),
        )),
        if_condition: $ => choice(
            field("expr_condition", $.expr),
            field("cast_condition", $.downcast_condition),
        ),

        downcast_condition: $ => seq(
            field("name", $.lid),
            ":",
            field("type", $.type),
            "=",
            field("value", $.expr),
        ),

        postfix_expr: $ => choice(
            $.primary_expr, $.uid_call_expr,
            $.function_call_expr,
            $.method_call_expr,
            $.dot_expr,
        ),

        uid_call_expr: $ => prec.left(PREC.postfix, seq(
            field("type", $.tid),
            field("arguments", $.argument_list),
        )),

        function_call_expr: $ => prec.left(PREC.postfix, seq(
            field("function", $.postfix_expr),
            field("arguments", $.argument_list),
        )),

        method_call_expr: $ => prec.left(PREC.postfix + 1, seq(
            field("receiver", choice($.postfix_expr, $.tid)),
            ".",
            field("method", $.lid),
            field("arguments", $.argument_list),
        )),

        dot_expr: $ => prec.left(PREC.postfix, seq(
            field("receiver", choice($.postfix_expr, $.tid)),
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

        assignment_expr: $ => prec.right(PREC.assignment, seq(
            field("left", $.expr),
            field("operator", ":="),
            field("right", $.expr),
        )),

        sequence_expr: $ => prec.left(PREC.sequence, seq(
            field("left", $.expr),
            field("operator", ";"),
            field("right", $.expr),
        )),

        //
        // Type specifiers
        //

        type: $ => choice($.primary_type, $.postfix_type),
        primary_type: $ => choice($.id_type, $.primitive_type, $.record_type),
        record_type: $ => seq("{", comma($.param), "}"),
        id_type: $ => field("name", $.tid),

        primitive_type: _ => choice(
            "int8", "int16", "int32", "int64",
            "uint8", "uint16", "uint32", "uint64",
            "float32", "float64", "string", "bool", "unit",
        ),

        postfix_type: $ => $.array_type,
        array_type: $ => seq("Array", "(", field("element", $.type), ")"),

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

        comment: _ => token(seq("#", /[^\r\n]*/)),

        //
        // Helpers
        //

        param_list: $ => seq("(", comma($.param), ")"),
        param: $ => seq(
            field("pattern", $.pattern),
            ":",
            field("type", $.type),
        ),

        argument_list: $ => seq("(", comma(field("argument", $.expr)), ")"),
        super_list: $ => comma1(field("type", $.type)),
    },
});

/** @param {RuleOrLiteral} rule */
function comma(rule) {
    return optional(comma1(rule));
}

/** @param {RuleOrLiteral} rule */
function comma1(rule) {
    return seq(rule, repeat(seq(",", rule)));
}

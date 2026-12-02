/**
 * @file Snail grammar for tree-sitter
 * @author Nikhil Idiculla <nikhil.idiculla@gmail.com>
 * @license MIT
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

export default grammar({
    name: "snail",

    rules: {
        source_file: $ => repeat($.file_def),

        //
        // Definitions
        //

        file_def: $ => choice(
            $.class_def,
            $.interface_def,
        ),

        class_def: $ => seq(
            "class",
            field("name", $.identifier),
            field("super", optional(seq("extends", $.type))),
            field("with_list", optional(seq("with", $.comma_type_list))),
            field("body", repeat1($.member_def))
        ),

        interface_def: $ => seq(
            "interface",
            field("name", $.identifier),
            // ...
        ),

        member_def: $ => choice(
            $.method_def,
            $.var_def,
        ),

        method_def: $ => seq(
            "def",
            field("name", $.identifier),
            "(",
            field("params", seq(...)), // todo: continue
            ")",
            field("return_type", optional(seq("->", $.type)))
        ),

        var_def: $ => seq("var", field("name", $.identifier)),

        //
        // Expressions
        //

        // TODO

        //
        // Type specifiers
        //

        type: $ => choice(
            field("id_ref", $.identifier),
        ),

        //
        // Terminals
        //

        identifier: $ => /[a-zA-Z_][a-zA-Z0-9_]*/,

        number: $ => /\d+/
    }
});


// Skeleton I want:
// - Source file
// - Definitions...
//   (see above, this is about done)
// - expr
//   - primary_expr: int_expr, float_expr, string_expr, lid_expr, paren_expr, let_expr, if_expr
//   - postfix_expr: uid_call_expr, function_call_expr, method_call_expr, dot_expr
//   - unary_expr
//   - binary_expr
// - type
//   - primary_type: id_type, primitive_type (int, long, float32, float64, byte, short, ubyte, ushort, uint, ulong, string, ...)
//   - postfix_type: array_type (written "Array(T)")
// - terminals
//   ...
// - helpers
//   - param_list
//   - super_list

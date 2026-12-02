/**
 * @file The grammar of Resin. The compiler and the editors share it.
 *
 * Indentation means nothing. A form that begins with a keyword and has no
 * closing one (`let`, `if`, `match`, `handle`, a lambda, a function type,
 * local functions) extends as far to the right as it can, and is an
 * operand of an operator only in parentheses.
 *
 * `def` is a definition at the top level and nothing else. A function
 * written inside something is a `fun`: declared in a `trait` or an
 * `effect`, defined in an `impl` or a `handle`, or local, before `in`.
 *
 * Types are expressions: `Vec(u8)` is a call and `(A, i64)` is a tuple.
 * So there is one expression grammar and no type grammar.
 *
 * A sequence, `a; b; c`, needs no parentheses where a body stands: after
 * the `=` of a `def` or a `fun`, after `in`, in a `match` arm and in a
 * lambda. Anywhere else it is written in parentheses, and that includes
 * a branch of an `if`, so that `if c then a else b; d` runs `d` always.
 */

/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

const PREC = {
  or: 1,
  and: 2,
  not: 3,
  compare: 4,
  add: 5,
  multiply: 6,
  negate: 7,
  method: 8,
  reference: 9,
  postfix: 10,
};

/** `rule, rule, rule` with an optional comma after the last. */
const commas1 = (rule) => seq(rule, repeat(seq(',', rule)), optional(','));
/** The same, or nothing. */
const commas = (rule) => optional(commas1(rule));

module.exports = grammar({
  name: 'resin',

  extras: $ => [/\s/, $.comment],

  word: $ => $.identifier,

  // A keyword is never a name, even where no keyword could stand.
  reserved: {
    global: _ => [
      'export', 'import', 'def', 'struct', 'enum', 'effect', 'trait', 'impl',
      'fun', 'extern', 'for', 'where', 'let', 'in', 'if', 'then', 'else',
      'match', 'with', 'handle', 'var', 'ctl', 'Fn', 'FnOnce', 'and',
      'or', 'not', 'true', 'false',
    ],
  },

  rules: {
    source_file: $ => repeat(choice($.attribute, $._item)),

    _item: $ => choice(
      $.export_declaration,
      $.import_declaration,
      $.definition,
      $.struct_declaration,
      $.enum_declaration,
      $.effect_declaration,
      $.trait_declaration,
      $.impl_declaration,
      $.extern_declaration,
    ),

    // ---- Modules ----

    export_declaration: $ => seq(
      'export', '{', commas(field('name', $.identifier)), '}',
    ),

    import_declaration: $ => seq('import', '{', repeat($.import), '}'),

    // Without a list, an import brings in everything the module exports.
    import: $ => seq(
      field('path', $.module_path),
      optional(field('names', $.import_names)),
    ),

    import_names: $ => seq('{', commas(field('name', $.identifier)), '}'),

    module_path: $ => seq($.identifier, repeat(seq('.', $.identifier))),

    // ---- Declarations ----

    // `[derive(Eq, Repr)]`, written before the declaration it is about.
    attribute: $ => seq(
      '[',
      field('name', $.identifier),
      optional(seq('(', commas(field('argument', $._expression)), ')')),
      ']',
    ),

    // `for (A: Type, E: Effect) where A :? Ord and A :? Convert(B)`. What
    // follows `where` is a condition, as what follows `if` is.
    generics: $ => seq(
      'for',
      field('parameters', $.parameters),
      optional(seq('where', field('condition', $._operand))),
    ),

    parameters: $ => seq('(', commas($.parameter), ')'),

    parameter: $ => seq(
      field('name', $.identifier), ':', field('type', $._expression),
    ),

    // A function, `def f(x: A) E -> B = body`, or a value, `def pi: f64 = 3.14`.
    // It stands at the top level only, so every `def` begins a new item.
    definition: $ => seq(
      optional(field('generics', $.generics)),
      'def',
      field('name', $.identifier),
      choice($._signature, seq(':', field('type', $._expression))),
      '=',
      field('body', $._body),
    ),

    // `(x: A) E -> B`. No row is the empty row.
    _signature: $ => seq(
      field('parameters', $.parameters),
      optional(field('row', $._operand)),
      '->',
      field('result', $._type),
    ),

    struct_declaration: $ => seq(
      'struct',
      field('name', $.identifier),
      optional(field('parameters', $.parameters)),
      '{', commas($.field_declaration), '}',
    ),

    field_declaration: $ => seq(
      field('name', $.identifier), ':', field('type', $._expression),
    ),

    enum_declaration: $ => seq(
      'enum',
      field('name', $.identifier),
      optional(field('parameters', $.parameters)),
      '=',
      optional('|'),
      $.variant,
      repeat(seq('|', $.variant)),
    ),

    variant: $ => seq(
      field('name', $.identifier),
      optional(seq('(', commas(field('payload', $._expression)), ')')),
    ),

    effect_declaration: $ => seq(
      'effect',
      field('name', $.identifier),
      optional(field('parameters', $.parameters)),
      '=',
      repeat($.function_declaration),
    ),

    trait_declaration: $ => seq(
      'trait',
      field('name', $.identifier),
      optional(field('parameters', $.parameters)),
      '=',
      repeat(choice($.function_declaration, $.signature)),
    ),

    // `fun yield(item: T) -> ()`: a function that is declared and not
    // defined, an effect's operation or a trait's function. The `fun` that
    // defines it, in a `handle` or an `impl`, repeats this line and adds a
    // body.
    function_declaration: $ => seq(
      'fun', field('name', $.identifier), $._signature,
    ),

    // `Item: Type`: a trait's member that is not a function.
    signature: $ => seq(
      field('name', $.identifier), ':', field('type', $._expression),
    ),

    impl_declaration: $ => seq(
      optional(field('generics', $.generics)),
      'impl',
      field('trait', $._type),
      'for',
      field('type', $._type),
      '=',
      repeat(choice($.type_member, $.function)),
    ),

    // `Item = i64`
    type_member: $ => seq(
      field('name', $.identifier), '=', field('value', $._expression),
    ),

    // `fun name(x: A) E -> B = body`: a function written inside something.
    // In an `impl` it defines a trait's function, in a `handle` an
    // operation's clause, and before `in` a local function.
    function: $ => seq(
      'fun',
      field('name', $.identifier),
      $._signature,
      '=',
      field('body', $._body),
    ),

    // `extern length(xs: Ref(Vec(T))) -> u64`: a function the runtime has.
    extern_declaration: $ => seq(
      optional(field('generics', $.generics)),
      'extern',
      field('name', $.identifier),
      $._signature,
      optional(seq('=', field('symbol', $._expression))),
    ),

    // ---- Expressions ----

    _expression: $ => choice($._open, $._operand),

    // What stands where a body does: an expression, or several in turn.
    _body: $ => choice($.sequence_expression, $._expression),

    // `a; b; c` evaluates each and is the last. It is read as `a; (b; c)`,
    // and a body takes as much of a sequence as there is: `|x| a; b` is
    // `|x| (a; b)`.
    sequence_expression: $ => prec.right(1, seq(
      field('first', $._expression), ';', field('rest', $._body),
    )),

    // A form with no closing keyword. It ends where its last part ends.
    _open: $ => choice(
      $.let_expression,
      $.local_functions,
      $.if_expression,
      $.match_expression,
      $.handle_expression,
      $.lambda,
      $.function_type,
    ),

    _operand: $ => choice(
      $.binary_expression,
      $.unary_expression,
      $.reference_expression,
      $._postfix,
    ),

    // What a result type may be without parentheses, and the trait and the
    // type in the head of an `impl`.
    _type: $ => choice($.function_type, $._postfix),

    let_expression: $ => prec.right(seq(
      'let',
      field('pattern', $._pattern),
      optional(seq(':', field('type', $._expression))),
      '=',
      field('value', $._expression),
      'in',
      field('body', $._body),
    )),

    // `fun a(...) = ... fun b(...) = ... in body`: one group, in which each
    // may call each.
    local_functions: $ => prec.right(seq(
      repeat1($.function), 'in', field('body', $._body),
    )),

    // An `if` has two branches. One with no `else` is read all the same, so
    // that what follows it is read too, and the compiler refuses it.
    if_expression: $ => prec.right(seq(
      'if', field('condition', $._expression),
      'then', field('consequence', $._expression),
      optional(seq('else', field('alternative', $._expression))),
    )),

    // An arm ends where the next begins, so a `match` in an arm that is not
    // the last is written in parentheses.
    match_expression: $ => prec.right(seq(
      'match', field('value', $._expression), 'with',
      optional('|'),
      $.match_arm,
      repeat(seq('|', $.match_arm)),
    )),

    match_arm: $ => seq(
      field('pattern', $._pattern), '->', field('body', $._body),
    ),

    // The body, then the handler's state if it has one, then one clause for
    // each operation: a `fun` that answers it, or a `ctl` that takes
    // control. A handler has one `var`. More are read, for the compiler to
    // refuse.
    handle_expression: $ => prec.right(seq(
      'handle', field('body', $._expression), 'with',
      repeat($.handler_variable),
      repeat1(choice($.function, $.control_clause)),
    )),

    // `var count: i64 = 0`
    handler_variable: $ => seq(
      'var',
      field('name', $.identifier),
      ':',
      field('type', $._expression),
      '=',
      field('value', $._expression),
    ),

    // `ctl raise(message: String) -> H = body`: a clause whose value is the
    // `handle`'s, where a `fun` clause's goes back to the operation's caller.
    control_clause: $ => seq(
      'ctl',
      field('name', $.identifier),
      $._signature,
      '=',
      field('body', $._body),
    ),

    // `|x| x + 1`, and `|| e` when it takes nothing.
    lambda: $ => prec.right(seq(
      choice('||', seq('|', commas($.lambda_parameter), '|')),
      field('body', $._body),
    )),

    lambda_parameter: $ => seq(
      field('name', $.identifier),
      optional(seq(':', field('type', $._expression))),
    ),

    // `Fn(A) E -> B`. A parameter may be named: `Fn(item: T) -> ()`.
    function_type: $ => prec.right(seq(
      field('kind', choice('Fn', 'FnOnce')),
      '(', commas($.function_type_parameter), ')',
      optional(field('row', $._operand)),
      '->',
      field('result', $._type),
    )),

    // A name and a colon here name the parameter, before anything else is
    // tried: `Fn(item:Vec(u8))` has a parameter `item`.
    function_type_parameter: $ => choice(
      prec(1, seq(
        field('name', $.identifier), ':', field('type', $._expression),
      )),
      field('type', $._expression),
    ),

    binary_expression: $ => {
      /** @type {[number, RuleOrLiteral][]} */
      const table = [
        [PREC.or, 'or'],
        [PREC.and, 'and'],
        // `a :? B` asks whether `a` belongs to `B`: a value to a type, a
        // type to a trait. It is a question, where `a: B` is a statement.
        [PREC.compare, choice('==', '!=', '<', '<=', '>', '>=', ':?')],
        [PREC.add, choice('+', '-')],
        [PREC.multiply, choice('*', '/', '%')],
      ];
      return choice(...table.map(([level, operator]) => prec.left(level, seq(
        field('left', $._operand),
        field('operator', operator),
        field('right', $._operand),
      ))));
    },

    unary_expression: $ => choice(
      prec(PREC.not, seq(field('operator', 'not'), field('operand', $._operand))),
      prec(PREC.negate, seq(field('operator', '-'), field('operand', $._operand))),
    ),

    // `&x` is a reference to the place `x`: a name, a field or an element
    // of one. It is no function: it does not take what it is given. It
    // binds looser than a field or a call, so `&b.position` refers to the
    // field, and tighter than `:`, so `&xs:length()` is `length(&xs)`.
    reference_expression: $ => prec(PREC.reference, seq(
      '&', field('place', $._postfix),
    )),

    _postfix: $ => choice(
      $.call_expression,
      $.dereference_expression,
      $.method_call_expression,
      $.field_expression,
      $.try_expression,
      $.construct_expression,
      $._primary,
    ),

    call_expression: $ => prec(PREC.postfix, seq(
      field('function', $._postfix),
      '(', commas(field('argument', $._expression)), ')',
    )),

    // `xs:append(more)` is `append(xs, more)`: another way to write a call,
    // with what stands before the colon as the first argument. The rule is
    // an expression, a colon, a name and its arguments, and nothing else
    // has that shape. A colon also gives a type to the name before it, and
    // only in a parameter of `Fn(...)` can that name be taken for an
    // expression; there the parameter's name is read first.
    method_call_expression: $ => prec(PREC.method, seq(
      field('receiver', choice($._postfix, $.reference_expression)),
      ':',
      field('method', $.identifier),
      '(', commas(field('argument', $._expression)), ')',
    )),

    // `r.*` is what the reference `r` points at. It follows what it
    // applies to, as a field does, so `at(&xs, i).*` reads left to right.
    dereference_expression: $ => prec(PREC.postfix, seq(
      field('reference', $._postfix), '.*',
    )),

    field_expression: $ => prec(PREC.postfix, seq(
      field('value', $._postfix), '.', field('field', $.identifier),
    )),

    // `e?` gives the `Ok` value, or returns the `Err` from the function.
    try_expression: $ => prec(PREC.postfix, seq(field('value', $._postfix), '?')),

    // `Vec3 { x = 1.0, y = 2.0, z = 3.0 }`
    construct_expression: $ => prec(PREC.postfix, seq(
      field('type', $._postfix), '{', commas($.field_initializer), '}',
    )),

    field_initializer: $ => seq(
      field('name', $.identifier), '=', field('value', $._expression),
    ),

    _primary: $ => choice(
      $.identifier,
      $.integer,
      $.float,
      $.string,
      $.char,
      $.boolean,
      $.unit,
      $.parenthesized_expression,
      $.tuple_expression,
      $.array_expression,
      $.update_expression,
    ),

    unit: _ => seq('(', ')'),

    parenthesized_expression: $ => seq('(', $._body, ')'),

    tuple_expression: $ => seq(
      '(', $._expression, repeat1(seq(',', $._expression)), optional(','), ')',
    ),

    array_expression: $ => seq('[', commas($._expression), ']'),

    // `{ v with x = 1.0 }`
    update_expression: $ => seq(
      '{', field('value', $._expression), 'with', commas1($.field_initializer), '}',
    ),

    // ---- Patterns ----

    _pattern: $ => choice(
      $.wildcard_pattern,
      $.identifier,
      $.literal_pattern,
      $.constructor_pattern,
      $.tuple_pattern,
      $.struct_pattern,
      $.unit,
    ),

    wildcard_pattern: _ => '_',

    literal_pattern: $ => choice(
      seq(optional('-'), choice($.integer, $.float)),
      $.string,
      $.char,
      $.boolean,
    ),

    // A case is always written with its enum: `List.Cons(x, rest)`. A bare
    // name in a pattern binds.
    constructor_pattern: $ => seq(
      field('constructor', $.path),
      optional(seq('(', commas(field('argument', $._pattern)), ')')),
    ),

    path: $ => seq($.identifier, repeat1(seq('.', $.identifier))),

    tuple_pattern: $ => seq(
      '(', $._pattern, repeat1(seq(',', $._pattern)), optional(','), ')',
    ),

    struct_pattern: $ => seq(
      field('type', choice($.identifier, $.path)),
      '{', commas($.field_pattern), '}',
    ),

    // `x = pattern`, or `x` alone to bind the field to its own name.
    field_pattern: $ => seq(
      field('name', $.identifier),
      optional(seq('=', field('pattern', $._pattern))),
    ),

    // ---- Tokens ----

    identifier: _ => /[A-Za-z_][A-Za-z0-9_]*/,

    integer: _ => token(choice(
      /[0-9][0-9_]*/,
      /0x[0-9a-fA-F_]+/,
      /0b[01_]+/,
    )),

    float: _ => token(choice(
      /[0-9][0-9_]*\.[0-9][0-9_]*([eE][+-]?[0-9]+)?/,
      /[0-9][0-9_]*[eE][+-]?[0-9]+/,
    )),

    // Escapes are read by the compiler, which can say which one is wrong.
    string: _ => token(seq('"', repeat(choice(/[^"\\\n]/, /\\[^\n]/)), '"')),

    char: _ => token(seq(
      '\'', choice(/[^'\\\n]/, /\\[^\nxu]/, /\\x[0-9a-fA-F]{2}/, /\\u\{[0-9a-fA-F]+\}/), '\'',
    )),

    boolean: _ => choice('true', 'false'),

    comment: _ => token(seq('#', /.*/)),
  },
});

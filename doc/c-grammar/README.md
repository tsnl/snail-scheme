# The ANSI C grammar for Yacc and Lex

A copy of the C11 grammar for Yacc (`c.y`) and its Lex specification (`c.l`),
kept as a model of how a clean grammar reads: one rule per precedence level,
each named for what it parses, and no precedence declarations.
`tree-sitter-snail/grammar.js` follows its style. Nothing here is built.

## Where it comes from

Jeff Lee published the Yacc grammar and Lex specification in 1985, from a
draft of the ANSI C standard. Tom Stockfisch reposted them to net.sources in
1987. Jutta Degener maintains the version updated to the 2011 ISO C standard,
which is what these files hold. They were copied on 2026-12-02 from the `<pre>`
text of her pages, unchanged:

- `c.y` from https://www.quut.com/c/ANSI-C-grammar-y-2011.html
- `c.l` from https://www.quut.com/c/ANSI-C-grammar-l-2011.html

The same grammar is published as `src/ast/c.yacc` in
[Basilisk](https://basilisk.fr/src/ast/c.yacc). Neither page states a licence.

## Its two conflicts

Bison reports two shift/reduce conflicts, both described on the source page
and both settled by shifting:

- the dangling `else`: in `IF '(' expression ')' statement _ ELSE statement`,
  an `ELSE` belongs to the nearest `IF`;
- `_Atomic`: in `ATOMIC _ '(' type_name ')'`, `_Atomic (` begins an atomic
  type specifier, not a qualifier followed by a parenthesized declarator.

## Design

Write code as Per Vognsen's Bitwise is written ([pervognsen/bitwise](https://github.com/pervognsen/bitwise),
archived at `tsnl/bitwise`). `main-v1` of `tsnl/esker` is a good example of the same style.

-   Minimal comments. A name says what a thing is and does; a comment is for what the code cannot show.
-   Small functions.
-   Detailed names.
-   Minimalist construction: less code is always desirable. Add no layer, option or abstraction before something
    needs it.
-   Give a decision a name once. Write a helper for the pointer type of an architecture; do not repeat the
    conditional where the type is needed.

-   Parse, don't validate. Do not write passes that only check.
    Most checks in a compiler come from what a later step needs, so make the check where that fact is worked out
    for the compilation itself. A type that holds itself has no size: report that where a type's size is computed,
    while walking the tree that uses the type, not in a pass over every declaration beforehand.

-   Write visitors in dependency-injection style: a visit function takes the results of visiting its sub-nodes as
    arguments, and does not visit them itself. Dispatching is more work, and several visitors, each in its own
    class, are then easy to interleave in one walk: a typer and a lowerer, so that lowering type-checks as it goes.

    This is bad:

    ```python
    def visit_if_expr(self, node: ast.IfExpr) -> Type:
        condition = self.visit_expr(node.condition)
        consequence = self.visit_expr(node.consequence)
        alternative = self.visit_expr(node.alternative)
        return solve_if_expr_type(condition, consequence, alternative, node.loc)
    ```

    Instead, do this:

    ```python
    def visit_if_expr(
        self,
        node: ast.IfExpr,
        condition: Type,
        consequence: Type,
        alternative: Type,
    ) -> Type:
        return solve_if_expr_type(condition, consequence, alternative, node.loc)
    ```

## Code Style and Organization

All advice applies to both Python and Snail unless explicitly specified or inapplicable..

-   Always organize source files in "reverse dependency order":
    -   Public API definitions at the top of the file, ideally in its own section "Public API" or something like that.
    -   Then code the public API depends on, layer by layer.

-   Organize code into sections, using three `#` line comment lines to break up sections.

    ```python
    #
    # Public API
    #


    class ThisIsSomeClass:
        pass


    def helper():
        pass


    #
    # ...
    #

    ...
    ```

-   Never use `_` prefix to hide top-level symbols.
    Instead, for each `.py` file, use `__all__` to specify the exported symbols. Same for data members.
    Only private methods should be `_`-prefixed.

-   Check your code for formatting.
    -   If all parameters of a function don't fit on one line, insert a trailing comma and split parameters, one
        per-line.
    -   (Python) Use `make format` to enforce formatting.

-   (Snail) Put an impl's `for<...>` clause on its own line, just before the `impl` line:

    ```snail
    for<T: Named>
    impl T: Shout =
        def shout(self) -> Text = self.greeting()
    ```

-   (Snail) Write a struct on one line when it fits: `struct Vec3f { x: Float32, y: Float32, z: Float32 }`,
    and `struct Marker` with no fields. When it does not fit, put one field per line, commas first:

    ```snail
    struct Vec3f
    { x: Float32
    , y: Float32
    , z: Float32 }
    ```

-   (Python) Target Python 3.14, don't worry about backward compatibility:
    -   Do not write `from __future__ import annotations`
    -   Prefer `type Abc = ...` syntax, `match ...` syntax, etc where appropriate.

-   (Python) For multiline text literals, prefer `textwrap.dedent()` and indenting text contents over breaking
    indentation convention.

    This is bad:

    ```python
    def helper():
        file = parse_text("""hello world
    what's up?
    """)
        print(file)
        ...
    ```

    Instead, do this:

    ```python
    def helper():
        file = parse_text(
            textwrap.dedent(
                """
            hello world

            what's up?
            """
            ).lstrip()
        )
        print(file)
    ```

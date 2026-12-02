; Later patterns win in most editors, so the general ones come first.

(identifier) @variable

((identifier) @type
  (#match? @type "^[A-Z]"))

((identifier) @type.builtin
  (#match? @type.builtin "^(i8|i16|i32|i64|u8|u16|u32|u64|usize|f16|f32|f64|bool|char)$"))

; ---- Definitions ----

(definition name: (identifier) @function)
(definition name: (identifier) @constant
  type: (_))
(function name: (identifier) @function)
(function_declaration name: (identifier) @function)
(signature name: (identifier) @type)
(extern_declaration name: (identifier) @function)
(struct_declaration name: (identifier) @type)
(enum_declaration name: (identifier) @type)
(effect_declaration name: (identifier) @type)
(trait_declaration name: (identifier) @type)
(variant name: (identifier) @constructor)
(field_declaration name: (identifier) @property)
(field_initializer name: (identifier) @property)
(field_pattern name: (identifier) @property)
(field_expression field: (identifier) @property)
(parameter name: (identifier) @variable.parameter)
(lambda_parameter name: (identifier) @variable.parameter)
(handler_variable name: (identifier) @variable)
(attribute name: (identifier) @attribute)
(module_path (identifier) @module)

; ---- Calls ----

(call_expression function: (identifier) @function.call)
(pipe_expression function: (identifier) @function.call)
(pipe_expression function: (path (identifier) @function.call .))
(call_expression function: (field_expression field: (identifier) @function.call))
((call_expression function: (identifier) @constructor)
  (#match? @constructor "^[A-Z]"))
((field_expression field: (identifier) @constructor)
  (#match? @constructor "^[A-Z]"))
(path (identifier) @constructor .)

; ---- Literals ----

(integer) @number
(float) @number.float
(string) @string
(char) @character
(boolean) @boolean
(comment) @comment

; ---- Keywords and punctuation ----

[
  "export" "import" "def" "struct" "enum" "effect" "trait" "impl" "fun"
  "extern" "for" "where" "let" "in" "if" "then" "else" "match" "with"
  "handle" "var" "Fn" "FnOnce"
] @keyword

["and" "or" "not"] @keyword.operator

[
  "+" "-" "*" "/" "%" "==" "!=" "<" "<=" ">" ">=" "=" "->" "?" "|" "||"
  "&" ".*" "|>"
] @operator

["(" ")" "[" "]" "{" "}"] @punctuation.bracket
["," ";" ":" "."] @punctuation.delimiter

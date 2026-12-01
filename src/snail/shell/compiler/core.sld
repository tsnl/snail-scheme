;; The core language shared by every pass after expansion. The expander
;; produces a Program: entity tables keyed by unique names, and an ordered list
;; of top-level items, each a resolved term. The checker answers each item
;; as a typed expression, which every later pass reads; the monomorphizer
;; replaces type arguments with ground types.
(define-library (snail shell compiler core)
  (export
   Type
   T-Con
   T-Fun
   T-Arrow
   T-Row
   empty-row
   label-name
   label-named?
   label-union
   row-types
   T-Var
   T-Rigid
   unchecked
   Constraint
   Scheme
   mono-scheme
   Substitution
   type->string
   types->string
   type-key
   require-type-capacity
   never-type?
   local-name
   bytes-type?
   buffer-type?
   type=?
   types=?
   short-name
   name-owner
   substitute
   substitute-constraint
   builtin-types
   core-keywords
   Evidence
   Ev-Instance
   Ev-Param
   Ev-Hole
   Resolved
   Resolved-Term
   R-Lit
   R-Var
   R-Lambda
   R-App
   R-New
   Initializer
   R-Read
   R-Write
   R-If
   R-Let
   R-Seq
   R-Match
   R-Ann
   R-Under
   Resolved-Clause
   Resolved-Pattern
   RP-Wild
   RP-Var
   RP-Lit
   RP-Con
   Expr
   Term
   Lit
   Var
   Lambda
   App
   If
   Let
   Yield-Let
   After-Call
   Unwind
   Resume-At
   Resume-Routine
   after-body
   Seq
   Match
   Clause
   Pattern
   P-Wild
   P-Var
   P-Lit
   P-Con
   lambda-expr?
   expr-references
   expr-children
   with-children
   holds-yield-point?
   Data-Type
   Case
   Field
   record-case
   Class
   Class-methods-set
   Associated
   applied-associated
   normalize
   match-types
   Instance
   Instance-methods-set
   Instance-associated-set
   Import
   Value
   Defined
   Constructor
   Accessor
   accessor-name
   writer-name
   Replacer
   Writer
   Method
   Primitive
   Foreign
   value-scheme
   Item
   Define
   Entry
   Expose
   item-definitions
   Definition
   Definition-value-set
   Program
   Program-items-set
   Program-data-mode-set
   immutable-program?
   empty-program
   primitive-global
   program-value
   program-type
   program-class
   class-instances
   check-instance-overlap
   program-with-value
   program-with-type
   program-with-class
   program-with-instance
   program-with-library
   program-items
   library-items
   fnv-offset
   fnv-step
   fnv-1a
   type-id
   case-type-id
   threading
   each)
  (import
   (snail core base)
   (snail core table)
   (snail shell compiler read))
  (begin

    ;; ---- Types ----

    ;; An arrow carries the row of effects a call can perform. A row's
    ;; labels are types, `(T-Con name args)`, sorted by name with each name
    ;; once ("Labels" below), and its tail is nothing, a row variable or,
    ;; while checking, a row metavariable. A row erases at runtime. The
    ;; checker uses metavariables only inside a definition.
    (enum Type
      (T-Con
       ((name String)
        (args (List Type))))
      (T-Arrow
       ((params (List Type))
        (result Type)
        (row Type)))
      (T-Row
       ((labels (List Type))
        (tail (Option Type))))
      (T-Var
       ((id I64)))
      (T-Rigid
       ((name String))))

    (define empty-row (→ Type) (T-Row (Nil) (None)))

    (define (T-Fun (params (List Type)) (result Type)) (→ Type) (T-Arrow params result empty-row))

    ;; The type of an expression the checker has not yet seen. The checker
    ;; rebuilds every expression, so no later pass meets it.

    (define unchecked (→ Type) (T-Con "unchecked" (Nil)))

    (record Constraint
      ((class String)
       (types (List Type))))

    ;; A scheme quantifies rigid variables, which stand for types.
    ;; A constraint's evidence is its position among the constraints.
    (record Scheme
      ((vars (List String))
       (constraints (List Constraint))
       (type Type)))

    (define (mono-scheme (type Type)) (→ Scheme)
      (new Scheme (vars (Nil)) (constraints (Nil)) (type type)))

    ;; The names of the core forms, which the expander binds in
    ;; (snail core forms) and (snail shell highlight) colors as keywords.

    (define core-keywords (→ (List String))
      (list "define"
            "lambda"
            "if"
            "begin"
            "let"
            "define-syntax"
            "syntax-rules"
            "quote"
            "declare"
            "new"
            "effect"
            "handle"
            "immutable-data"
            "legacy-mutation"
            "enum"
            "type"
            "typeclass"
            "instance"
            "match"
            "●"
            "set!"
            "ann"
            "extern"
            "primitive"
            "expose"
            "case-id"
            "link-handle"))

    (define builtin-types (→ (List (Pair String I64)))
      (list (Pair "U8" 0)
            (Pair "I32" 0)
            (Pair "I64" 0)
            (Pair "F32" 0)
            (Pair "F64" 0)
            (Pair "Bool" 0)
            (Pair "Char" 0)
            (Pair "Unit" 0)
            (Pair "String" 0)
            (Pair "Array" 1)
            (Pair "Mut-Array" 1)
            (Pair "Ref" 1)
            (Pair "Prompt" 2)
            (Pair "Never" 0)
            (Pair "Fn" 0)))

    ;; Unique names look like `snail.core.base:map`; diagnostics show the source
    ;; name.

    (define (short-name (name String)) (→ String)
      (match (string-index-right name #\:)
        ((Some index) (substring name (+ index 1) (string-length name)))
        ((None) name)))

    ;; A local's source name: its unique name without the `.N` suffix.

    (define (local-name (name String)) (→ String)
      (match (string-index-right name #\.)
        ((Some index) (substring name 0 index))
        ((None) name)))

    ;; The library that defines a global: its name up to the first colon.

    (define (name-owner (name String)) (→ String)
      (match (string-index name #\:)
        ((Some index) (substring name 0 index))
        ((None) "")))

    (define (type->string (type Type)) (→ String)
      (match type
        ((T-Arrow params result row) (arrow->string "Fn" params result row))
        ((T-Con name (Nil)) (short-name name))
        ((T-Con name args) (string-append "(" (short-name name) (types->string args) ")"))
        ((T-Row _ _) (string-append "{" (row->string type) " }"))
        ((T-Var id) (string-append "?" (i64->string id)))
        ((T-Rigid name) name)))

    (define (arrow->string (kind String) (params (List Type)) (result Type) (row Type)) (→ String)
      (string-append "(" kind (types->string params) " → " (type->string result)
                     (row->string row) ")"))

    (define (types->string (types (List Type))) (→ String)
      (string-concatenate (map (lambda (type) (string-append " " (type->string type))) types)))

    (define (row->string (row Type)) (→ String)
      (let* ((parts (row-parts row (Nil))) (labels (● parts first)) (tail (● parts second)))
        (match tail
          ((None) (if (null? labels) "" (string-append " !" (types->string labels))))
          ((Some tail) (string-append " !" (types->string labels) " " (type->string tail))))))

    ;; The labels of a row, following nested tails, and its final tail.

    (define (row-parts (row Type) (labels (List Type))) (→ (Pair (List Type) (Option Type)))
      (match row
        ((T-Row more (Some tail)) (row-parts tail (label-union labels more)))
        ((T-Row more (None)) (new Pair (first (label-union labels more)) (second (None))))
        (_ (new Pair (first labels) (second (Some row))))))

    ;; The type with no values: an operation that answers it is never
    ;; resumed, so performing it only unwinds.

    (define (never-type? (type Type)) (→ Bool)
      (match type
        ((T-Con "Never" (Nil)) #t)
        (_ #f)))

    (define (string-type? (type Type)) (→ Bool)
      (match type
        ((T-Con "String" (Nil)) #t)
        (_ #f)))

    (define (bytes-type? (type Type)) (→ Bool)
      (match type
        ((T-Con "Array" (Cons (T-Con "U8" (Nil)) (Nil))) #t)
        (_ #f)))

    (define (buffer-type? (type Type)) (→ Bool)
      (or (string-type? type) (bytes-type? type)))

    ;; A unique text for a ground type, with full names; it names
    ;; specializations and Wasm types.

    ;; Specialization can grow types indefinitely under polymorphic recursion.
    ;; Bound expanded syntax before serializing a key. Count occurrences, not
    ;; shared object identities: Pair<T,T> writes T twice. This is a compiler
    ;; capacity limit, not a test for whether a recursive type is regular.
    (define (require-type-capacity (type Type)) (→ Unit)
      (when (< (type-capacity-left type 4096) 0)
        (panic "type expansion exceeds the compiler limit of 4096 type nodes")))

    (define (type-capacity-left (type Type) (remaining I64)) (→ I64)
      (if (<= remaining 0) -1
          (match type
            ((T-Con _ args) (types-capacity-left args (- remaining 1)))
            ((T-Row labels tail) (types-capacity-left (row-types labels tail) (- remaining 1)))
            ((T-Arrow params result row)
             (types-capacity-left (Cons row (Cons result params)) (- remaining 1)))
            (_ (- remaining 1)))))

    (define (types-capacity-left (types (List Type)) (remaining I64)) (→ I64)
      (if (< remaining 0) -1
          (match types
            ((Nil) remaining)
            ((Cons type rest)
             (types-capacity-left rest (type-capacity-left type remaining))))))

    (define (type-key (type Type)) (→ String)
      (match type
        ((T-Con name (Nil)) name)
        ((T-Con name args) (string-append name "<" (string-join (map type-key args) ",") ">"))
        ((T-Row labels tail)
         (string-append "{"
                        (string-join (map type-key labels) ",")
                        (match tail ((Some t) (string-append "|" (type-key t))) (_ ""))
                        "}"))
        ((T-Arrow params result row)
         (string-append "fn<" (string-join (map type-key params) ",") "->" (type-key result) ">"))
        ((T-Rigid name) name)
        ((T-Var id) (string-append "?" (i64->string id)))))

    ;; Structural equality of types without bound metavariables.

    (define (type=? (a Type) (b Type)) (→ Bool)
      (match a
        ((T-Con name args)
         (match b
           ((T-Con other others) (and (= name other) (types=? args others)))
           (_ #f)))
        ((T-Row labels tail)
         (match b
           ((T-Row others rest) (and (types=? labels others) (same-row-tail? tail rest)))
           (_ #f)))
        ((T-Arrow params result row)
         (match b
           ((T-Arrow others other-result other-row)
            (and (types=? params others) (type=? result other-result) (type=? row other-row)))
           (_ #f)))
        ((T-Var id)
         (match b
           ((T-Var other) (= id other))
           (_ #f)))
        ((T-Rigid name)
         (match b
           ((T-Rigid other) (= name other))
           (_ #f)))))

    (define (same-row-tail? (a (Option Type)) (b (Option Type))) (→ Bool)
      (match (Pair a b)
        ((Pair (None) (None)) #t)
        ((Pair (Some x) (Some y)) (type=? x y))
        (_ #f)))

    (define (types=? (as (List Type)) (bs (List Type))) (→ Bool)
      (and (= (length as) (length bs))
           (every? (lambda (pair) (type=? (● pair first) (● pair second))) (zip as bs))))

    ;; ---- Labels ----

    ;; A row's labels are sorted by name, each name once, so equal rows
    ;; print and compare alike: a label already there keeps its place, and
    ;; the checker unifies the arguments of two labels of one name.
    ;; `IO` implies `Mut`, so a row that holds `IO` never lists `Mut`.

    (define (label-name (label Type)) (→ String)
      (match label
        ((T-Con name _) name)
        (_ (panic "internal error: a label is a type constructor"))))

    ;; A row's labels or a row variable; only a label has a name.

    (define (label-named? (atom Type) (name String)) (→ Bool)
      (match atom
        ((T-Con other _) (= other name))
        (_ #f)))

    (define (label-insert (label Type) (labels (List Type))) (→ (List Type))
      (match labels
        ((Nil) (list label))
        ((Cons first rest)
         (cond ((= (label-name label) (label-name first)) labels)
               ((< (label-name label) (label-name first)) (Cons label labels))
               (else (Cons first (label-insert label rest)))))))

    (define (label-union (a (List Type)) (b (List Type))) (→ (List Type))
      (let ((labels (fold-left (lambda (labels label) (label-insert label labels)) a b)))
        (if (any? (lambda (label) (label-named? label "IO")) labels)
            (filter (lambda (label) (not (label-named? label "Mut"))) labels)
            labels)))

    ;; The types a row is made of: its labels, then its tail.

    (define (row-types (labels (List Type)) (tail (Option Type))) (→ (List Type))
      (match tail
        ((Some type) (append labels (list type)))
        ((None) labels)))

    ;; A row whose tail is itself a row is that row's labels and tail too.

    (define (flat-row (labels (List Type)) (tail (Option Type))) (→ Type)
      (match tail
        ((Some (T-Row more rest)) (flat-row (label-union labels more) rest))
        (_ (T-Row (label-union (Nil) labels) tail))))

    ;; ---- Substitution ----

    (type Substitution (List (Pair String Type)))

    ;; Replaces rigid variables by the types a substitution gives them.

    (define (substitute (substitution Substitution) (type Type)) (→ Type)
      (match type
        ((T-Rigid name)
         (match (assoc-ref substitution name)
           ((Some replacement) replacement)
           ((None) type)))
        ((T-Con name args) (T-Con name (map (lambda (arg) (substitute substitution arg)) args)))
        ((T-Row labels tail)
         (flat-row (map (lambda (label) (substitute substitution label)) labels)
                   (match tail
                     ((Some tail) (Some (substitute substitution tail)))
                     ((None) (None)))))
        ((T-Arrow params result row)
         (T-Arrow (map (lambda (param) (substitute substitution param)) params)
                  (substitute substitution result) (substitute substitution row)))
        (_ type)))

    (define (substitute-constraint (substitution Substitution) (constraint Constraint))
      (→ Constraint)
      (new Constraint (class (● constraint class))
           (types (map (lambda (type) (substitute substitution type))
                       (● constraint types)))))

    ;; ---- Class evidence ----

    ;; Evidence says which instance satisfies a constraint: an instance applied
    ;; to type arguments and the evidence for its requirements, or the
    ;; enclosing definition's own requirement at `index`. Holes exist only
    ;; while checking.
    (enum Evidence
      (Ev-Instance
       ((instance String)
        (types (List Type))
        (subs (List Evidence))))
      (Ev-Param
       ((index I64)))
      (Ev-Hole
       ((id I64))))

    ;; ---- Resolved terms ----

    ;; What the expander makes of an expression: its form, every name in it
    ;; resolved to a unique one, and where it was written. Locals are
    ;; `x.12`, globals `library:name`. Nothing is typed yet, and only the
    ;; checker reads one: it answers the typed expression below.
    (record Resolved
      ((term Resolved-Term)
       (loc Loc)))

    (enum Resolved-Term
      (R-Lit
       ((value Datum)))
      (R-Var
       ((name String)))
      (R-Lambda
       ((params (List String))
        (body Resolved)))
      (R-App
       ((callee Resolved)
        (args (List Resolved))))
      ;; Named construction. Initializers are in written order; their slots
      ;; form a complete permutation.
      (R-New
       ((callee Resolved)
        (fields (List Initializer))))
      ;; A nominal field selection, and a write of the field it selects.
      (R-Read
       ((record Resolved)
        (label String)))
      (R-Write
       ((record Resolved)
        (label String)
        (value Resolved)))
      (R-If
       ((test Resolved)
        (then Resolved)
        (otherwise Resolved)))
      (R-Let
       ((name String)
        (value Resolved)
        (body Resolved)))
      (R-Seq
       ((first Resolved)
        (rest Resolved)))
      (R-Match
       ((scrutinee Resolved)
        (clauses (List Resolved-Clause))))
      ;; The body may perform `label` besides what its context may, as
      ;; the body of a `with-prompt` that handles it does.
      (R-Under
       ((label Type)
        (body Resolved)))
      (R-Ann
       ((expr Resolved)
        (type Type))))

    (record Initializer
      ((slot I64)
       (name String)
       (value Resolved)))

    (record Resolved-Clause
      ((pattern Resolved-Pattern)
       (body Resolved)))

    (enum Resolved-Pattern
      (RP-Wild)
      (RP-Var
       ((name String)))
      (RP-Lit
       ((value Datum)))
      (RP-Con
       ((constructor String)
        (args (List Resolved-Pattern)))))

    ;; ---- Expressions ----

    ;; What the checker makes of a resolved term, and every later pass
    ;; reads: each expression with its type. Named construction, field
    ;; selections and annotations are gone, each made the call or the
    ;; binding it stands for, so no later pass has a case for one.
    (record Expr
      ((term Term)
       (type Type)
       (loc Loc)))

    ;; A variable records the type arguments and class evidence of its
    ;; instantiation.
    (enum Term
      (Lit
       ((value Datum)))
      (Var
       ((name String)
        (types (List Type))
        (evidence (List Evidence))))
      (Lambda
       ((params (List String))
        (body Expr)))
      (App
       ((callee Expr)
        (args (List Expr))))
      (If
       ((test Expr)
        (then Expr)
        (otherwise Expr)))
      (Let
       ((name String)
        (value Expr)
        (body Expr)))
      ;; Preparation marks bindings whose value can yield.
      (Yield-Let
       ((name String)
        (value Expr)
        (after After-Call)))
      (Seq
       ((first Expr)
        (rest Expr)))
      (Match
       ((scrutinee Expr)
        (clauses (List Clause)))))

    ;; A call that only unwinds has an ordinary body on success. A resumable
    ;; call also needs an entry to that body with its live locals restored.
    (enum After-Call
      (Unwind ((body Expr)))
      (Resume-At ((routine Resume-Routine))))

    (record Resume-Routine
      ((argument Type)
       (captures (List (Pair String Type)))
       (body Expr)))

    (define (after-body (after After-Call)) (→ Expr)
      (match after
        ((Unwind body) body)
        ((Resume-At routine) (● routine body))))

    (record Clause
      ((pattern Pattern)
       (body Expr)))

    (enum Pattern
      (P-Wild
       ((type Type)))
      (P-Var
       ((name String)
        (type Type)))
      (P-Lit
       ((value Datum)
        (type Type)))
      (P-Con
       ((constructor String)
        (args (List Pattern))
        (type Type))))

    (define (lambda-expr? (expr Expr)) (→ Bool)
      (match (● expr term)
        ((Lambda _ _) #t)
        (_ #f)))

    ;; Immediate structural children, in source order, including lambda
    ;; bodies. This describes the IR shape, not when an expression runs.

    (define (expr-children (expr Expr)) (→ (List Expr))
      (match (● expr term)
        ((Lit _) (Nil))
        ((Var _ _ _) (Nil))
        ((Lambda _ body) (list body))
        ((App callee args) (Cons callee args))
        ((If test then otherwise) (list test then otherwise))
        ((Let _ value body) (list value body))
        ((Yield-Let _ value after) (list value (after-body after)))
        ((Seq first rest) (list first rest))
        ((Match scrutinee clauses)
         (Cons scrutinee (map (lambda (record) (● record body)) clauses)))))

    ;; The same term over other children, given in the order
    ;; `expr-children` lists them. A pass that rebuilds every term writes
    ;; the cases it treats specially and leaves the rest to this.

    (define (with-children (term Term) (children (List Expr))) (→ Term)
      (match term
        ((Lit _) term)
        ((Var _ _ _) term)
        ((Lambda params _) (Lambda params (list-ref children 0)))
        ((App _ _) (App (list-ref children 0) (list-tail children 1)))
        ((If _ _ _) (If (list-ref children 0) (list-ref children 1) (list-ref children 2)))
        ((Let name _ _) (Let name (list-ref children 0) (list-ref children 1)))
        ((Yield-Let name _ after)
         (Yield-Let name (list-ref children 0) (after-with-body after (list-ref children 1))))
        ((Seq _ _) (Seq (list-ref children 0) (list-ref children 1)))
        ((Match _ clauses)
         (Match (list-ref children 0)
                (map (lambda (pair)
                       (new Clause (pattern (● (● pair first) pattern)) (body (● pair second))))
                     (zip clauses (list-tail children 1)))))))

    (define (after-with-body (after After-Call) (body Expr)) (→ After-Call)
      (match after
        ((Unwind _) (Unwind body))
        ((Resume-At routine) (Resume-At (Resume-Routine-body-set routine body)))))

    ;; Whether a yield inside `expr` can leave it: it holds a binding that
    ;; preparation marked. A lambda's body runs as a function of its own.

    (define (holds-yield-point? (expr Expr)) (→ Bool)
      (match (● expr term)
        ((Lambda _ _) #f)
        ((Yield-Let _ _ _) #t)
        (_ (any? holds-yield-point? (expr-children expr)))))

    ;; Every name an expression refers to, once each, in order of first
    ;; occurrence. Locals are included, since names are unique.

    (define (expr-references (expr Expr)) (→ (List String))
      (reverse
       (● (collect-references (Pair (empty-table) (Nil)) expr) second)))

    ;; Adds the names not yet seen to the found list, newest first, and to
    ;; the seen table.

    (define (collect-references (found (Pair (Table Bool) (List String))) (expr Expr))
      (→ (Pair (Table Bool) (List String)))
      (match (● expr term)
        ((Var name _ _)
         (match found
           ((Pair seen names)
            (if (table-contains? seen name)
                found
                (Pair (table-set seen name #t) (Cons name names))))))
        (_ (fold-left collect-references found (expr-children expr)))))

    ;; ---- Declared entities ----

    ;; Every data type is an enum: a name, its parameters and its cases.
    (record Data-Type
      ((name String)
       (params (List String))
       (cases (List Case))))

    (record Case
      ((name String)
       (type String)
       (tag I64)
       (fields (List Field))))

    ;; A mutable field is a place: it is read and written in the record
    ;; that holds it, so a record with one has identity.
    (record Field
      ((name String)
       (type Type)))

    ;; A record is a type whose one case has its own name, as the `record`
    ;; macro of (snail core base) writes it. The name is then the type's
    ;; and its constructor's at once, so whoever can name the type can
    ;; build one, and its fields are selected by label. Any other case is
    ;; built and opened only by whoever can name the case, which is how a
    ;; library keeps what a handle holds to itself.

    (define (record-case (data Data-Type)) (→ (Option Case))
      (match (● data cases)
        ((Cons case (Nil)) (if (= (● case name) (● data name)) (Some case) (None)))
        (_ (None))))

    ;; Method schemes quantify the class parameters first and require the
    ;; class itself as their first constraint. Every parameter is a type,
    ;; and an instance is chosen by matching all of them.
    (record Class
      ((name String)
       (params (List String))
       (methods (List String))
       (associated (List String))))

    ;; One-way matching of an instance head; only its own variables bind.

    (define (match-types (vars (List String))
                         (patterns (List Type))
                         (types (List Type))
                         (bindings Substitution))
      (→ (Option Substitution))
      (if (= (length patterns) (length types))
          (fold-left (lambda (result pair)
                       (match result
                         ((Some bindings)
                          (match-type vars (● pair first) (● pair second) bindings))
                         ((None) (None))))
                     (Some bindings) (zip patterns types))
          (None)))

    (define (match-type (vars (List String)) (pattern Type) (type Type) (bindings Substitution))
      (→ (Option Substitution))
      (match pattern
        ((T-Rigid name)
         (if (member? name vars)
             (match (assoc-ref bindings name)
               ((None) (Some (Cons (Pair name type) bindings)))
               ((Some bound) (if (type=? bound type) (Some bindings) (None))))
             (if (type=? pattern type) (Some bindings) (None))))
        ((T-Con name args)
         (match type
           ((T-Con other others)
            (if (= name other) (match-types vars args others bindings) (None)))
           (_ (None))))
        ;; Labels are sorted by name, so rows of the same labels match
        ;; label by label, and then tail by tail.
        ((T-Row labels tail)
         (match type
           ((T-Row others rest)
            (match-types vars (row-types labels tail) (row-types others rest) bindings))
           (_ (None))))
        ((T-Arrow params result row)
         (match type
           ((T-Arrow others other-result other-row)
            (match-types vars
                         (Cons row (Cons result params))
                         (Cons other-row (Cons other-result others))
                         bindings))
           (_ (None))))
        (_ (None))))

    ;; Each method maps to the top-level definition that implements it,
    ;; and each of the class's associated types to the type it is here.
    (record Instance
      ((name String)
       (class String)
       (vars (List String))
       (types (List Type))
       (requires (List Constraint))
       (methods (List (Pair String String)))
       (associated (List Associated))))

    ;; What an instance makes of one associated type: a type over the
    ;; instance's variables and the associated type's own parameters.
    (record Associated
      ((name String)
       (params (List String))
       (type Type)))

    ;; ---- Associated types ----

    ;; An associated type is a function of types that each instance of its
    ;; class defines: applied to the class's parameters, and then any of
    ;; its own, it is the type the instance those choose gives it. It is
    ;; written and kept as an application of its name, `(Listener-Of T)`,
    ;; a `T-Con` like any other, which is equal only to itself until its
    ;; arguments choose an instance. So nothing that compares, substitutes
    ;; or names types treats one specially; the checker asks what one is
    ;; where a type's head matters, and specialization where its arguments
    ;; become concrete.

    ;; The instance's type for `name` applied to `args`, when its head
    ;; matches the class's share of them.

    (define (instance-associated (instance Instance) (name String) (args (List Type)))
      (→ (Option Type))
      (let ((count (length (● instance types))))
        (match (find (lambda (associated) (= (● associated name) name)) (● instance associated))
          ((None) (None))
          ((Some associated)
           (match (match-types (● instance vars) (● instance types) (take args count) (Nil))
             ((None) (None))
             ((Some bindings)
              (Some (substitute (append (zip (● associated params) (list-drop args count))
                                        bindings)
                                (● associated type)))))))))

    ;; What `(name arg ...)` is, when `name` is an associated type and an
    ;; instance of its class matches. Instances do not overlap, so the first
    ;; that matches is the only one.

    (define (applied-associated (program Program) (name String) (args (List Type)))
      (→ (Option Type))
      (match (table-ref (● program associated) name)
        ((None) (None))
        ((Some class)
         (let try ((instances (class-instances program class)))
           (match instances
             ((Nil) (None))
             ((Cons instance rest)
              (match (instance-associated instance name args)
                ((Some type) (Some type))
                ((None) (try rest)))))))))

    ;; A type with each associated type its arguments decide replaced by
    ;; what it is. A program without associated types is left as it is.

    (define (normalize (program Program) (type Type)) (→ Type)
      (if (● program plain) type (normalized program type)))

    (define (normalized (program Program) (type Type)) (→ Type)
      (match type
        ((T-Con name args)
         (let ((args (map (lambda (arg) (normalized program arg)) args)))
           (match (applied-associated program name args)
             ((Some reduced) (normalized program reduced))
             ((None) (T-Con name args)))))
        ((T-Arrow params result row)
         (T-Arrow (map (lambda (param) (normalized program param)) params)
                  (normalized program result) row))
        (_ type)))

    (record Import
      ((module String)
       (symbol String)))

    ;; The names of the accessor that reads a record's field and the writer
    ;; that writes it. A field path resolves to them; the `%` keeps a
    ;; program from naming either.

    (define (accessor-name (case Case) (index I64)) (→ String)
      (string-append "%get:" (● case name) "-" (● (list-ref (● case fields) index) name)))

    (define (writer-name (case Case) (index I64)) (→ String)
      (string-append "%set:" (● case name) "-" (● (list-ref (● case fields) index) name)))

    ;; What a unique value name denotes, each with its scheme. A definition
    ;; states its type where it is written, so its scheme is its
    ;; signature's; nothing is inferred for a top-level name. Every
    ;; definition is a function. An instance method has its class method's
    ;; scheme; a program never names one directly. A record's fields
    ;; are read through accessors, written through writers and replaced
    ;; through replacers, which alone have a source name; an enum's fields
    ;; are read by match.
    (enum Value
      (Defined
        ((scheme Scheme)))
      (Constructor
       ((case Case)
        (scheme Scheme)))
      (Accessor
       ((case Case)
        (index I64)
        (scheme Scheme)))
      (Writer
       ((case Case)
        (index I64)
        (scheme Scheme)))
      (Replacer
       ((case Case)
        (index I64)
        (scheme Scheme)))
      (Method
       ((class String)
        (scheme Scheme)))
      ;; `instruction` is the one Wasm instruction that is the whole
      ;; operation, when there is one.
      (Primitive
       ((scheme Scheme)
        (instruction (Option String))))
      (Foreign
       ((import Import)
        (scheme Scheme))))

    (define (value-scheme (value Value)) (→ Scheme)
      (match value
        ((Defined scheme) scheme)
        ((Constructor _ scheme) scheme)
        ((Accessor _ _ scheme) scheme)
        ((Writer _ _ scheme) scheme)
        ((Replacer _ _ scheme) scheme)
        ((Method _ scheme) scheme)
        ((Primitive scheme _) scheme)
        ((Foreign _ scheme) scheme)))

    ;; Definitions contain functions. Entry names the root program's
    ;; optional main, and `start`, what the host calls: main itself, or the
    ;; wrapper that calls it with its target's capabilities. Libraries have no
    ;; startup phase. An exposed function is exported under `symbol`
    ;; through a host adapter.
    ;; An item holds an expression of the kind its pass has: a resolved
    ;; term out of the expander, a typed expression out of the checker.
    (enum (Item E)
      (Define
        ((name String)
         (value E)))
      (Entry
       ((name String)
        (start String)
        (loc Loc)))
      (Expose
       ((name String)
        (symbol String)
        (loc Loc))))

    ;; A definition taken out of its item: what the checker infers or
    ;; checks, and what specialization and preparation hand on, which hold
    ;; nothing else.

    (record Definition
      ((name String)
       (value Expr)))

    ;; The value of each definition among `items`, by name.

    (define (item-definitions (items (List (Item Expr)))) (→ (Table Expr))
      (fold-left (lambda (table item)
                   (match item
                     ((Define name value) (table-set table name value))
                     (_ table)))
                 (empty-table) items))

    ;; ---- Programs ----

    ;; A program is a value: the expander threads it through expansion,
    ;; handing each addition the newest, and the later passes only read it.
    ;; Items are kept newest first. `libraries` names each library, newest
    ;; first, with the number of items it added; the program's own body
    ;; counts as a library named `main`. A library's items join the program
    ;; as one run, after those of every library loaded before it, so the
    ;; program's items divide into one run per library.
    (record Program
      ((values (Table Value))
       (types (Table Data-Type))
       (classes (Table Class))
       (instances (Table (List Instance)))
       (associated (Table String))
       (plain Bool)
       (data-mode (Option Bool))
       (items (List (Item Resolved)))
       (libraries (List (Pair String I64)))))

    (define empty-program (→ Program)
      (new Program
        (values (empty-table))
        (types (table-set (empty-table)
                          "Never"
                          (new Data-Type (name "Never") (params (Nil)) (cases (Nil)))))
        (classes (empty-table))
        (instances (empty-table))
        (associated (empty-table))
        (plain #t)
        (data-mode (None))
        (items (Nil))
        (libraries (Nil))))

    ;; The absence of a declaration selects immutable program data.
    (define (immutable-program? (program Program)) (→ Bool)
      (match (● program data-mode) ((Some immutable) immutable) ((None) #t)))

    (define (program-value (program Program) (name String)) (→ (Option Value))
      (table-ref (● program values) name))

    ;; Types and classes are looked up by names the expander resolved, so
    ;; each lookup succeeds.

    (define (program-type (program Program) (name String)) (→ Data-Type)
      (match (table-ref (● program types) name)
        ((Some data) data)
        ((None) (panic (string-append "internal error: no type " name)))))

    (define (program-class (program Program) (name String)) (→ Class)
      (match (table-ref (● program classes) name)
        ((Some class) class)
        ((None) (panic (string-append "internal error: no class " name)))))

    (define (class-instances (program Program) (class String)) (→ (List Instance))
      (match (table-ref (● program instances) class)
        ((Some instances) instances)
        ((None) (Nil))))

    (define (check-instance-overlap (instance Instance) (others (List Instance)) (loc Loc))
      (→ Unit) (! Compiler-Stop)
      (for-each (lambda (other)
                  (when (and (not (= (● instance name) (● other name)))
                             (heads-overlap? (● instance types) (● other types)))
                    (compile-error loc "this instance overlaps another instance of the class")))
                others))

    (define (heads-overlap? (as (List Type)) (bs (List Type))) (→ Bool)
      (and (= (length as) (length bs))
           (every? (lambda (pair) (head-overlaps? (● pair first) (● pair second)))
                   (zip as bs))))

    (define (head-overlaps? (a Type) (b Type)) (→ Bool)
      (match a
        ((T-Con name args)
         (match b
           ((T-Con other others) (and (= name other) (heads-overlap? args others)))
           ((T-Rigid _) #t)
           (_ #f)))
        (_ #t)))

    ;; Each addition is a larger program, sharing everything else with the
    ;; one it was given.

    (define (program-with-value (program Program) (name String) (value Value)) (→ Program)
      (Program-values-set program (table-set (● program values) name value)))

    (define (program-with-type (program Program) (data Data-Type)) (→ Program)
      (Program-types-set program (table-set (● program types) (● data name) data)))

    ;; A class's associated types are found by name, each with its class.

    (define (program-with-class (program Program) (class Class)) (→ Program)
      (let ((program (Program-classes-set program
                                          (table-set (● program classes) (● class name) class))))
        (if (null? (● class associated))
            program
            (Program-plain-set
             (Program-associated-set program
                                     (fold-left (lambda (found name)
                                                  (table-set found name (● class name)))
                                                (● program associated)
                                                (● class associated)))
             #f))))

    (define (program-with-instance (program Program) (instance Instance)) (→ Program)
      (let ((class (● instance class)))
        (Program-instances-set program (table-set (● program instances) class
                                                  (append (class-instances program class)
                                                          (list instance))))))

    (define (program-items (program Program)) (→ (List (Item Resolved)))
      (reverse (● program items)))

    ;; A library's run joins the program whole: its items, newest first,
    ;; become the program's newest, and the count it records is theirs. A
    ;; library loaded while another expands joins first, so it can never be
    ;; counted in the other's run.

    (define (program-with-library (program Program) (name String) (items (List (Item Resolved))))
      (→ Program)
      (Program-libraries-set (Program-items-set program (append items (● program items)))
                             (Cons (Pair name (length items))
                                   (● program libraries))))

    ;; Divides items in program order, such as the program's own, into each
    ;; library's run.

    (define (library-items (program Program) (items (List (Item Resolved))))
      (→ (List (Pair String (List (Item Resolved)))))
      (let loop ((libraries (reverse (● program libraries))) (items items) (out (Nil)))
        (match libraries
          ((Cons (Pair name count) rest)
           (loop rest
                 (list-tail items count)
                 (Cons (Pair name (take items count)) out)))
          ((Nil) (reverse out)))))

    ;; ---- Wire identities ----

    ;; FNV-1a, as an unsigned 32-bit value: starting from `fnv-offset`,
    ;; `fnv-step` mixes in each byte in turn. The product stays below 2^56,
    ;; so it never overflows I64.

    (define fnv-offset (→ I64) 2166136261)

    (define (fnv-step (hash I64) (code I64)) (→ I64)
      (i64-and (* (i64-xor hash code) 16777619) 4294967295))

    ;; FNV-1a over the text's UTF-8.

    (define (fnv-1a (text String)) (→ I64)
      (array-fold (lambda (hash byte) (fnv-step hash (i32->i64 (u8->i32 byte))))
                  fnv-offset
                  (string->utf8 text)))

    ;; A TypeId is a hash as a signed 32-bit value, which Wasm's i32 holds.

    (define (type-id (text String)) (→ I64)
      (let ((hash (fnv-1a text)))
        (if (>= hash 2147483648) (- hash 4294967296) hash)))

    ;; A case's TypeId hashes its declaring library, type, name and fields.
    ;; Field types contribute their own schemas, cut at recursive
    ;; references, so the identity changes exactly when the encoded shape
    ;; can change.

    (define (case-type-id (program Program) (case Case)) (→ I64)
      (type-id (case-schema program case (Nil))))

    (define (case-schema (program Program) (case Case) (visiting (List String))) (→ String)
      (let* ((data (program-type program (● case type)))
             (visiting (Cons (● data name) visiting)))
        (string-append (● case name) "("
                       (string-concatenate
                        (map (lambda (field)
                               (string-append (● field name)
                                              ":"
                                              (type-schema program
                                                           (● field type)
                                                           (● data params)
                                                           visiting)
                                              ";"))
                             (● case fields)))
                       ")")))

    ;; A type parameter is written by its position, so renaming it keeps the
    ;; identity.

    (define (type-schema (program Program)
                         (type Type)
                         (params (List String))
                         (visiting (List String)))
      (→ String)
      (match type
        ((T-Rigid name)
         (match (list-index (lambda (param) (= param name)) params)
           ((Some index) (string-append "#" (i64->string (+ index 1))))
           ((None) "#?")))
        ((T-Con name args)
         (string-append name "<"
                        (string-concatenate (map (lambda (arg)
                                                   (string-append
                                                    (type-schema program arg params visiting)
                                                    ","))
                                                 args))
                        ">"
                        (if (or (member? name visiting)
                                (not (table-contains? (● program types) name)))
                            ""
                            (string-concatenate
                             (map (lambda (case) (case-schema program case visiting))
                                  (● (program-type program name) cases))))))
        ((T-Arrow arguments result _)
         (string-append "Fn("
                        (string-join (map (lambda (argument)
                                            (type-schema program argument params visiting))
                                          arguments) ",")
                        "→" (type-schema program result params visiting) ")"))
        (_ (panic "internal error: unresolved type in a schema"))))

    ;; ---- Threading pass state ----

    ;; A sequence of steps that each take a pass's state and hand it back,
    ;; written as `let*` is. `(name (step argument ...))` is for a step that
    ;; returns its value paired with the new state, and binds the value;
    ;; `(then (step argument ...))` is for a step that hands back the state
    ;; alone. Every step is a call, with the state passed as its first
    ;; argument, and the state is named by an identifier: each step rebinds
    ;; that name, so the body and every later step see the newest one and
    ;; nothing can read a state a step has moved past. `then` is this form's
    ;; keyword wherever the name is unbound, as `else` is `cond`'s, so a step
    ;; cannot bind a value under that name.
    (define-syntax threading
      (syntax-rules (then)
        ((_ state () body ...) (begin body ...))
        ((_ state ((then (f argument ...)) step ...) body ...)
         (let ((state (f state argument ...))) (threading state (step ...) body ...)))
        ((_ state ((name (f argument ...)) step ...) body ...)
         (match (f state argument ...)
           ((Pair name state) (threading state (step ...) body ...))))))

    ;; `step` over each item in order, threading the state and collecting
    ;; the values, so a sequence of steps is itself one step.

    (define (each (state S) (step (Fn S A → (Pair B S) ! E)) (items (List A)))
      (→ (Pair (List B) S)) (! E)
      (∀ (S A B E))
      (let ((done (fold-left (lambda (done item)
                               (match (step (● done second) item)
                                 ((Pair value state)
                                  (Pair (Cons value (● done first)) state))))
                             (Pair (Nil) state) items)))
        (Pair (reverse (● done first)) (● done second))))

    ;; ---- Primitives ----

    ;; Operations the backend implements directly. (snail core primitive)
    ;; declares each with its type, and the program holds its value under
    ;; `prim:NAME`, the name the checker, mono and the backend know it by.
    ;; Its owner is `prim`, which no library may be named, rather than the
    ;; library that declares it.

    (define (primitive-global (name String)) (→ String)
      (string-append "prim:" name))

    )

  ;; ---- Tests ----

  (cond-expand
   (snail-tests
    (export test-core)
    (import
     (snail stage0 testing))
    (begin
      (define test-core
        (lambda () (expect (short-name "snail.core.base:map") "map")

                (test-type-identities)
                (test-references)
                (test-rows)))

      ;; A case's identity changes with its fields' names and types, even
      ;; when every Wasm layout stays the same.
      (define (identity-fixture (label String) (field Type)) (→ (Pair Program Case))
        (let ((case (new Case (name "test:Payload") (type "test:Payload") (tag 0)
                         (fields (list (new Field (name label) (type field)))))))
          (Pair (program-with-type empty-program
                                   (new Data-Type (name "test:Payload") (params (Nil))
                                        (cases (list case)))) case)))

      (define (identity (fixture (Pair Program Case))) (→ I64)
        (case-type-id (● fixture first) (● fixture second)))

      (define (test-type-identities) (→ Unit)
        (let ((i64 (T-Con "I64" (Nil))))
          (expect (= (identity (identity-fixture "before" i64))
                     (identity (identity-fixture "after" i64)))
                  #f)
          (expect (= (identity (identity-fixture "call" (T-Fun (Nil) i64)))
                     (identity (identity-fixture "call" (T-Fun (list i64) i64))))
                  #f)))

      ;; A row variable substituted by a row joins it into one sorted row, and
      ;; a type variable in a label's arguments matches like any other.
      (define (test-rows) (→ Unit)
        (let* ((ask (T-Con "Ask" (Nil)))
               (io (T-Con "IO" (Nil)))
               (i64 (T-Con "I64" (Nil)))
               (yield (lambda (type) (T-Row (list (T-Con "Yield" (list type))) (None))))
               (pattern (T-Arrow (Nil) i64 (yield (T-Rigid "T")))))
          (expect (type->string (substitute (list (Pair "E" (T-Row (list ask) (None))))
                                            (T-Row (list io) (Some (T-Rigid "E")))))
                  "{ ! Ask IO }")
          (expect (match (match-types (list "T")
                                      (list pattern)
                                      (list (T-Arrow (Nil) i64 (yield i64)))
                                      (Nil))
                    ((Some bindings) (type->string (substitute bindings (T-Rigid "T"))))
                    ((None) "no match"))
                  "I64")))

      ;; Structural traversal enters lambda bodies, preserving first
      ;; occurrence while deduplicating.
      (define test-references
        (lambda () (let* ((at (new Loc (file "references") (line 1) (column 1)))
                          (wrap (lambda (term) (new Expr (term term) (type unchecked) (loc at))))
                          (read (lambda (name) (wrap (Var name (Nil) (Nil)))))
                          (body (wrap (App (read "later") (list (read "first") (read "last")))))
                          (handler (wrap (Lambda (list "unused") (read "first"))))
                          (expr (wrap (Seq handler body))))
                     (expect (expr-references expr) (list "first" "later" "last")))))))
   (else)))

;; Type checking with typeclass evidence. Every top-level definition
;; states its type, so each is checked alone against it, and inference
;; only fills in what a body leaves unwritten: its locals, its lambdas and
;; the types its calls take. Each expression is rebuilt with its type; each
;; variable records the type arguments and the evidence of its
;; instantiation, so later passes never repeat inference or instance
;; selection.
(define-library (snail shell compiler check)
  (export
   Typed
   check-program)
  (import
   (snail core base)
   (snail core table)
   (snail shell compiler read)
   (snail shell compiler core))
  (begin

    ;; ---- Checker state ----

    ;; Scope holds the names and class requirements visible at this point.
    ;; Learning holds the substitutions and obligations accumulated so far.
    ;; `waiting` holds the field selections whose receiver's type is not
    ;; yet known, newest first.
    (record Checker
      ((program Program)
       (locals (Table Type))
       (givens (List Constraint))
       (resolving (List Constraint))
       (counter I64)
       (solution Solution)
       (wanted (List Wanted))
       (waiting (List Projection))))

    ;; A sub-check that ran under its own scope, resumed in the caller's:
    ;; everything it learned stays, every scoped field is the caller's again.
    ;; One place names which fields are which, so a sub-check cannot leak the
    ;; scope it ran under.

    (define (resumed (outer Checker) (inner Checker)) (→ Checker)
      (new Checker (program (● outer program))
           (locals (● outer locals))
           (givens (● outer givens))
           (resolving (● outer resolving))
           (counter (● inner counter))
           (solution (● inner solution))
           (wanted (● inner wanted))
           (waiting (● inner waiting))))

    ;; What checking has learned: each metavariable's identity to the type it
    ;; stands for, each evidence hole's to its evidence, and each field
    ;; selection's to the field it selects. A `Type` and an
    ;; `Expr` are plain data, so reading one means reading it through a
    ;; solution. `check-definition` allocates one, refines it, and zonks it
    ;; away before returning, so neither it nor a metavariable outlives the
    ;; definition.
    (record Solution
      ((types (Table Type))
       (evidence (Table Evidence))
       (projections (Table Slot))))

    ;; The field a selection resolved to: one of a record case's fields,
    ;; with the record type's arguments, and the field's type under them.

    (record Slot
      ((case Case)
       (index I64)
       (args (List Type))
       (type Type)))

    (define empty-solution
      (→ Solution)
      (new Solution (types (empty-table)) (evidence (empty-table)) (projections (empty-table))))

    ;; Identities are dense small integers from one counter, so a key is just
    ;; its decimal text.

    (define (identity-key (id I64)) (→ String)
      (i64->string id))

    (define (solved-type (solution Solution) (id I64)) (→ (Option Type))
      (table-ref (● solution types) (identity-key id)))

    (define (solved-evidence (solution Solution) (id I64)) (→ (Option Evidence))
      (table-ref (● solution evidence) (identity-key id)))

    ;; A field selection waits for its receiver's nominal type; its result
    ;; participates in inference.
    (record Projection
      ((record Expr)
       (label String)
       (result Type)
       (hole I64)
       (loc Loc)))

    ;; An obligation. A class constraint keeps the givens in scope where it
    ;; arose.
    (enum Wanted
      (Want-Class ((constraint Constraint)
                   (hole I64)
                   (givens (List Constraint))
                   (loc Loc)))
      (Want-Literal
       ((value Datum)
        (type Type)
        (loc Loc))))

    ;; The checker's output: the program and its items, typed, in program
    ;; order.
    (record Typed
      ((program Program)
       (items (List Item))))

    (define (solution (ck Checker)) (→ Solution)
      (● ck solution))

    (define (bind-solved (ck Checker) (meta Type) (type Type)) (→ Checker)
      (match meta
        ((T-Var id) (Checker-solution-set ck
                                          (Solution-types-set (solution ck)
                                                              (table-set (● (solution ck) types)
                                                                         (identity-key id)
                                                                         type))))
        (_ (panic "internal error: expected T-Var"))))

    (define (fresh-identity (ck Checker)) (→ (Pair I64 Checker))
      (let ((id (+ (● ck counter) 1)))
        (new Pair (first id) (second (Checker-counter-set ck id)))))

    ;; ---- Metavariables and unification ----

    (define (fresh-meta (ck Checker)) (→ (Pair Type Checker))
      (threading ck ((id (fresh-identity)))
                 (new Pair (first (T-Var id)) (second ck))))

    (define (meta? (type Type)) (→ Bool)
      (match type
        ((T-Var _) #t)
        (_ #f)))

    (define (same-meta? (a Type) (b Type)) (→ Bool)
      (match a
        ((T-Var id) (match b ((T-Var other) (= id other)) (_ #f)))
        (_ #f)))

    ;; The type a metavariable stands for, following a chain of bindings.
    ;; `bind?` always binds a pruned type, so a chain is short.

    (define (prune (solution Solution) (type Type)) (→ Type)
      (match type
        ((T-Var id)
         (match (solved-type solution id)
           ((Some bound) (prune solution bound))
           ((None) type)))
        (_ type)))

    (define (unify (ck Checker) (expected Type) (actual Type) (loc Loc)) (→ Checker)
      (threading ck ((agreed (unify? expected actual)))
                 (if agreed ck (type-mismatch ck expected actual loc))))

    (define (type-mismatch (ck Checker) (expected Type) (actual Type) (loc Loc))
      (→ T) (∀ (T))
      (compile-error loc
                     (string-append "type mismatch: expected "
                                    (type->string (resolve-type (solution ck) expected))
                                    ", found "
                                    (type->string (resolve-type (solution ck) actual)))))

    ;; Unification both answers and learns, so it hands back both. A failed
    ;; attempt may still have bound metavariables along the way; the caller
    ;; reports the mismatch and goes no further, so nothing reads them.

    (define (unify? (ck Checker) (a Type) (b Type)) (→ (Pair Bool Checker))
      (let ((a (prune (solution ck) a)) (b (prune (solution ck) b)))
        (cond ((same-meta? a b) (new Pair (first #t) (second ck)))
              ((meta? a) (bind? ck a b))
              ((meta? b) (bind? ck b a))
              (else (unify-structure? ck a b)))))

    (define (unify-all? (ck Checker) (as (List Type)) (bs (List Type))) (→ (Pair Bool Checker))
      (if (= (length as) (length bs))
          (fold-left (lambda (done pair)
                       (if (● done first)
                           (unify? (● done second) (● pair first) (● pair second))
                           done))
                     (new Pair (first #t) (second ck)) (zip as bs))
          (new Pair (first #f) (second ck))))

    (define (unify-structure? (ck Checker) (a Type) (b Type)) (→ (Pair Bool Checker))
      (match a
        ((T-Con name args)
         (match b
           ((T-Con other others)
            (if (string=? name other)
                (unify-all? ck args others)
                (new Pair (first #f) (second ck))))
           (_ (new Pair (first #f) (second ck)))))
        ((T-Fun params result)
         (match b
           ((T-Fun others other-result)
            (unify-function? ck params result others other-result))
           (_ (new Pair (first #f) (second ck)))))
        ((T-Rigid name)
         (match b
           ((T-Rigid other) (new Pair (first (string=? name other)) (second ck)))
           (_ (new Pair (first #f) (second ck)))))
        (_ (new Pair (first #f) (second ck)))))

    ;; Parameters, then the result, stopping at the first disagreement.

    (define (unify-function? (ck Checker)
                             (params (List Type))
                             (result Type)
                             (others (List Type))
                             (other-result Type))
      (→ (Pair Bool Checker))
      (threading ck ((parameters (unify-all? params others)))
                 (if (not parameters)
                     (new Pair (first #f) (second ck))
                     (unify? ck result other-result))))

    (define (bind? (ck Checker) (meta Type) (type Type)) (→ (Pair Bool Checker))
      (if (occurs? (solution ck) meta type)
          (new Pair (first #f) (second ck))
          (new Pair (first #t) (second (bind-solved ck meta type)))))

    (define (occurs? (solution Solution) (meta Type) (type Type)) (→ Bool)
      (let ((type (prune solution type)))
        (match type
          ((T-Var _) (same-meta? type meta))
          ((T-Con _ args) (any? (lambda (arg) (occurs? solution meta arg)) args))
          ((T-Fun params result)
           (or (any? (lambda (param) (occurs? solution meta param)) params)
               (occurs? solution meta result)))
          (_ #f))))

    ;; ---- Instantiation ----

    (define (want (ck Checker) (wanted Wanted)) (→ Checker)
      (Checker-wanted-set ck (Cons wanted (● ck wanted))))

    (define (want-class (ck Checker) (constraint Constraint) (loc Loc)) (→ (Pair Evidence Checker))
      (threading ck ((hole (fresh-identity))
                     (then
                      (want (Want-Class constraint hole (● ck givens) loc))))
                 (new Pair (first (Ev-Hole hole)) (second ck))))

    ;; A use of a variable: its type, the types its quantified variables
    ;; took, and the evidence for its constraints.
    (record Instantiated
      ((type Type)
       (types (List Type))
       (evidence (List Evidence))))

    ;; Fresh metavariables for the quantified variables, and a hole for each
    ;; constraint.

    (define (instantiate (ck Checker) (scheme Scheme) (loc Loc)) (→ (Pair Instantiated Checker))
      (threading ck ((metas (fresh-bindings (● scheme vars)))
                     (evidence (each (lambda (ck constraint)
                                       (want-class ck (substitute-constraint metas constraint) loc))
                                     (● scheme constraints))))
                 (new Pair
                   (first (new Instantiated
                            (type (substitute metas (● scheme type)))
                            (types (map (lambda (record) (● record second)) metas))
                            (evidence evidence)))
                   (second ck))))

    ;; A fresh metavariable per quantified variable, in order.

    (define (fresh-bindings (ck Checker) (vars (List String))) (→ (Pair Substitution Checker))
      (each ck
            (lambda (ck var)
              (threading ck ((meta (fresh-meta)))
                         (new Pair (first (new Pair (first var) (second meta))) (second ck))))
            vars))

    (define (global-scheme (program Program) (name String)) (→ (Option Scheme))
      (match (program-value program name)
        ((Some value) (Some (value-scheme value)))
        ((None) (None))))

    ;; Names are unique, so a local's type is in scope exactly where its
    ;; binding form passes the extended checker.

    (define (bind-local (ck Checker) (name String) (type Type)) (→ Checker)
      (Checker-locals-set ck (table-set (● ck locals) name type)))

    (define (bind-locals (ck Checker) (names (List String)) (types (List Type))) (→ Checker)
      (fold-left (lambda (ck pair) (bind-local ck (● pair first) (● pair second)))
                 ck
                 (zip names types)))

    (define (variable-type (ck Checker) (name String) (loc Loc))
      (→ (Pair Instantiated Checker))
      (match (table-ref (● ck locals) name)
        ((Some local)
         (new Pair
           (first (new Instantiated (type local) (types (Nil)) (evidence (Nil))))
           (second ck)))
        ((None)
         (match (global-scheme (● ck program) name)
           ((Some scheme) (instantiate ck scheme loc))
           ((None) (compile-error loc (string-append "internal error: no type for " name)))))))

    ;; ---- Expressions ----

    (define (literal-type (ck Checker) (value Datum) (loc Loc)) (→ (Pair Type Checker))
      (match value
        ((D-Bool _) (new Pair (first (T-Con "Bool" (Nil))) (second ck)))
        ((D-Char _) (new Pair (first (T-Con "Char" (Nil))) (second ck)))
        ((D-String _) (new Pair (first (T-Con "String" (Nil))) (second ck)))
        ((D-Bytes _) (new Pair (first (T-Con "Array" (list (T-Con "U8" (Nil))))) (second ck)))
        ((D-Unit) (new Pair (first (T-Con "Unit" (Nil))) (second ck)))
        ((D-Constants element _)
         (new Pair
           (first (T-Con "Constant-Array" (list (T-Con element (Nil)))))
           (second ck)))
        (_ (threading ck ((type (fresh-meta))
                          (then (want (Want-Literal value type loc))))
                      (new Pair (first type) (second ck))))))

    (define (infer (ck Checker) (expr Expr)) (→ (Pair Expr Checker))
      (let ((loc (● expr loc)))
        (match (● expr term)
          ((Lit value)
           (threading ck ((type (literal-type value loc)))
                      (new Pair
                        (first (new Expr (term (Lit value)) (type type) (loc loc)))
                        (second ck))))
          ((Var name _ _)
           (threading ck ((use (variable-type name loc)))
                      (new Pair (first (new Expr (term (Var name (● use types) (● use evidence)))
                                            (type (● use type))
                                            (loc loc)))
                           (second ck))))
          ((Lambda params body) (infer-lambda ck params body loc))
          ((App callee args) (infer-app ck callee args loc (None)))
          ((New callee fields) (infer-new ck callee fields loc (None)))
          ((Field-Read record label _) (infer-field-read ck record label loc))
          ((Field-Write record label value _) (infer-field-write ck record label value loc))
          ;; `then` is `threading`'s own keyword, so the branches are named
          ;; for what they are rather than by their field names.
          ((If test consequent alternative)
           (threading ck ((test (infer test))
                          (consequent (infer consequent))
                          (alternative (infer alternative))
                          (then (unify (T-Con "Bool" (Nil)) (● test type) (● test loc)))
                          (then (unify (● consequent type)
                                       (● alternative type)
                                       (● alternative loc))))
                      (new Pair
                        (first (new Expr
                                 (term (If test consequent alternative))
                                 (type (● consequent type))
                                 (loc loc)))
                        (second ck))))
          ((Yield-Let _ _ _) (panic "internal error: yield point before preparation"))
          ((Let name value body) (infer-let ck name value body loc))
          ((Seq first rest)
           (threading ck ((first (infer first))
                          (rest (infer rest)))
                      (new Pair
                        (first (new Expr (term (Seq first rest)) (type (● rest type)) (loc loc)))
                        (second ck))))
          ((Match scrutinee clauses) (infer-match ck scrutinee clauses loc))
          ((Ann inner type)
           (threading ck ((inner (check-value inner type))
                          (then (unify type (● inner type) loc)))
                      (new Pair (first inner) (second ck)))))))

    (define (infer-lambda (ck Checker)
                          (params (List String))
                          (body Expr)
                          (loc Loc))
      (→ (Pair Expr Checker))
      (threading ck ((types (each (lambda (ck param) (fresh-meta ck)) params))
                     (body (within (lambda (inner)
                                     (infer (bind-locals inner params types) body)))))
                 (new Pair
                   (first (new Expr
                            (term (Lambda params body))
                            (type (T-Fun types (● body type)))
                            (loc loc)))
                   (second ck))))

    ;; A sub-check that may change the scope, resumed in this checker's:
    ;; everything it learns flows back, and only its scope is discarded.

    (define (within (ck Checker) (check (Fn Checker → (Pair A Checker))))
      (→ (Pair A Checker))
      (∀ (A))
      (match (check ck)
        ((Pair value done) (new Pair (first value) (second (resumed ck done))))))

    ;; Checks an expression against a known type: a lambda's parameters and
    ;; result come from the type; anything else is inferred.

    (define (check-value (ck Checker) (expr Expr) (type Type))
      (→ (Pair Expr Checker))
      (match (new Pair (first (● expr term)) (second (prune (solution ck) type)))
        ((Pair (New callee fields) _)
         (infer-new ck callee fields (● expr loc) (Some type)))
        ((Pair (App callee args) _)
         (infer-app ck callee args (● expr loc) (Some type)))
        ((Pair (If test consequent alternative) _)
         (threading ck ((test (check-result test (T-Con "Bool" (Nil))))
                        (consequent (check-result consequent type))
                        (alternative (check-result alternative type)))
                    (new Pair
                      (first (new Expr
                               (term (If test consequent alternative))
                               (type type)
                               (loc (● expr loc))))
                      (second ck))))
        ((Pair (Let name value body) _)
         (threading ck ((local (local-placeholder value))
                        (value (infer-let-value name local value))
                        (then (unify local (● value type) (● value loc)))
                        (body (within (lambda (inner)
                                        (check-result (bind-local inner name local)
                                                      body
                                                      type)))))
                    (new Pair
                      (first (new Expr (term (Let name value body)) (type type) (loc (● expr loc))))
                      (second ck))))
        ((Pair (Seq first rest) _)
         (threading ck ((first (infer first)) (rest (check-result rest type)))
                    (new Pair
                      (first (new Expr (term (Seq first rest)) (type type) (loc (● expr loc))))
                      (second ck))))
        ((Pair (Match scrutinee clauses) _)
         (infer-match-at ck scrutinee clauses type (● expr loc)))
        ((Pair (Lambda params body) (T-Fun param-types result))
         (if (= (length params) (length param-types))
             (check-lambda ck expr params body type param-types result)
             (infer ck expr)))
        (_ (infer ck expr))))

    ;; Infer with the expected type, which the resulting type then meets.

    (define (check-result (ck Checker) (expr Expr) (type Type))
      (→ (Pair Expr Checker))
      (threading ck ((expr (check-value expr type))
                     (then (unify type (● expr type) (● expr loc))))
                 (new Pair (first expr) (second ck))))

    ;; A lambda checked against its type, which gives its parameters' types
    ;; and its body's.

    (define (check-lambda (ck Checker) (expr Expr) (params (List String))
                          (body Expr) (type Type) (param-types (List Type))
                          (result Type))
      (→ (Pair Expr Checker))
      (threading ck ((body (within (lambda (inner)
                                     (check-result (bind-locals inner params param-types)
                                                   body
                                                   result)))))
                 (new Pair
                   (first (new Expr (term (Lambda params body)) (type type) (loc (● expr loc))))
                   (second ck))))

    (define (infer-app (ck Checker)
                       (callee Expr)
                       (args (List Expr))
                       (loc Loc)
                       (expected (Option Type)))
      (→ (Pair Expr Checker))
      (threading ck ((callee (infer callee))
                     (then (result-context callee expected loc))
                     (args (infer-arguments callee args))
                     (result (fresh-meta))
                     (then (unify-call (● callee type) args result loc))
                     (then (improve-types)))
                 (new Pair
                   (first (new Expr (term (App callee args)) (type result) (loc loc)))
                   (second ck))))

    ;; Check each initializer with its declared field type, including the
    ;; expected record's generic arguments. Only evaluation order is novel;
    ;; the checked result uses the existing constructor.
    (define (infer-new (ck Checker) (callee Expr) (fields (List Initializer))
                       (loc Loc) (expected (Option Type)))
      (→ (Pair Expr Checker))
      (threading ck ((callee (infer callee)) (then (result-context callee expected loc)))
                 (match (● callee type)
                   ((T-Fun params result)
                    (threading ck ((fields (each (lambda (ck field)
                                                   (check-initializer ck field params))
                                                 fields))
                                   (then (improve-types)))
                               (new Pair (first (lower-new callee fields result loc)) (second ck))))
                   (_ (panic "internal error: record constructor is not a function")))))

    (define (check-initializer (ck Checker) (field Initializer) (params (List Type)))
      (→ (Pair Initializer Checker))
      (threading ck ((value (check-result (● field value) (list-ref params (● field slot)))))
                 (new Pair
                   (first
                    (new Initializer (slot (● field slot)) (name (● field name)) (value value)))
                   (second ck))))

    ;; Ordinary calls already evaluate arguments once, from left to right.
    ;; Bind only when placement order differs from that evaluation order.
    (define (lower-new (callee Expr) (fields (List Initializer)) (type Type) (loc Loc)) (→ Expr)
      (if (every? (lambda (pair) (= (● pair first) (● (● pair second) slot)))
                  (zip (iota (length fields)) fields))
          (new Expr
            (term (App callee (map (lambda (field) (● field value)) fields)))
            (type type)
            (loc loc))
          (let* ((ordered (list-sort (lambda (a b) (< (● a slot) (● b slot))) fields))
                 (args (map (lambda (field) (new Expr (term (Var (● field name) (Nil) (Nil)))
                                                 (type (● (● field value) type))
                                                 (loc (● (● field value) loc))))
                            ordered)))
            (fold-right (lambda (field body)
                          (new Expr
                            (term (Let (● field name) (● field value) body))
                            (type type)
                            (loc loc)))
                        (new Expr (term (App callee args)) (type type) (loc loc)) fields))))

    ;; A call checked against the type its callee builds meets it before
    ;; its arguments are checked, so what is expected reaches them, and the
    ;; callbacks of producers such as map.

    (define (result-context (ck Checker) (callee Expr) (expected (Option Type)) (loc Loc))
      (→ Checker)
      (match (new Pair (first (prune (solution ck) (● callee type))) (second expected))
        ((Pair (T-Fun _ (T-Con result args)) (Some type))
         (match (prune (solution ck) type)
           ((T-Con target _) (if (string=? target result)
                                 (unify ck type (T-Con result args) loc) ck))
           (_ ck)))
        (_ ck)))

    (define (infer-arguments (ck Checker) (callee Expr) (args (List Expr)))
      (→ (Pair (List Expr) Checker))
      (match (prune (solution ck) (● callee type))
        ((T-Fun params _)
         (if (= (length params) (length args))
             (each ck (lambda (ck pair) (check-result ck (● pair second) (● pair first)))
                   (zip params args))
             (each ck (lambda (ck arg) (infer ck arg)) args)))
        (_ (each ck (lambda (ck arg) (infer ck arg)) args))))

    ;; Arguments are compared one by one, so a mismatch names its argument,
    ;; and each meets its parameter's type.

    (define (unify-call (ck Checker)
                        (callee-type Type)
                        (args (List Expr))
                        (result Type)
                        (loc Loc))
      (→ Checker)
      (match (prune (solution ck) callee-type)
        ((T-Fun params callee-result)
         (unless (= (length params) (length args))
           (compile-error loc
                          (string-append "expected "
                                         (i64->string (length params))
                                         " arguments, found "
                                         (i64->string (length args)))))
         (threading ck ((then (unify-arguments params args)))
                    (unify ck callee-result result loc)))
        ((T-Var _)
         (unify ck callee-type (T-Fun (map (lambda (arg) (● arg type)) args) result) loc))
        (other (compile-error loc (string-append "not a function: " (type->string other))))))

    (define (unify-arguments (ck Checker) (params (List Type)) (args (List Expr)))
      (→ Checker)
      (fold-left (lambda (ck pair)
                   (unify ck (● pair first) (● (● pair second) type) (● (● pair second) loc)))
                 ck (zip params args)))

    ;; A function's own name is visible in its body, with a monomorphic type.

    (define (infer-let (ck Checker) (name String) (value Expr) (body Expr) (loc Loc))
      (→ (Pair Expr Checker))
      (threading ck ((type (local-placeholder value))
                     (value (infer-let-value name type value))
                     (then (unify type (● value type) (● value loc)))
                     (body (within (lambda (inner) (infer (bind-local inner name type) body)))))
                 (new Pair
                   (first (new Expr (term (Let name value body)) (type (● body type)) (loc loc)))
                   (second ck))))

    ;; Reserve a lambda's identity before checking recursive references.
    ;; Captures are resolved in the outer scope, never including itself.

    (define (local-placeholder (ck Checker) (value Expr)) (→ (Pair Type Checker))
      (match (● value term)
        ((Ann inner type)
         (if (local-function? inner) (new Pair (first type) (second ck)) (fresh-meta ck)))
        ((Lambda params _)
         (threading ck ((types (each (lambda (ck param) (fresh-meta ck)) params))
                        (result (fresh-meta)))
                    (new Pair (first (T-Fun types result)) (second ck))))
        (_ (fresh-meta ck))))

    ;; A `let`'s own name is visible in its value only when the value is a
    ;; lambda, so a recursive local function can call itself.

    (define (infer-let-value (ck Checker) (name String) (type Type) (value Expr))
      (→ (Pair Expr Checker))
      (if (local-function? value)
          (within ck (lambda (inner) (check-value (bind-local inner name type) value type)))
          (infer ck value)))

    ;; Typed define headers wrap the lambda in an annotation. They retain
    ;; the same recursive scope as an unannotated local function.
    (define (local-function? (value Expr)) (→ Bool)
      (match (● value term)
        ((Ann inner _) (local-function? inner))
        (_ (lambda-expr? value))))

    (define (infer-match (ck Checker) (scrutinee Expr) (clauses (List Clause)) (loc Loc))
      (→ (Pair Expr Checker))
      (threading ck ((result (fresh-meta)))
                 (infer-match-at ck scrutinee clauses result loc)))

    (define (infer-match-at (ck Checker)
                            (scrutinee Expr)
                            (clauses (List Clause))
                            (result Type)
                            (loc Loc))
      (→ (Pair Expr Checker))
      (threading ck ((scrutinee (infer scrutinee))
                     (clauses (each (lambda (ck clause)
                                      (infer-clause ck clause (● scrutinee type) result))
                                    clauses)))
                 (if (null? clauses)
                     (check-empty-match ck (● scrutinee type) loc)
                     (check-coverage ck (map (lambda (record) (● record pattern)) clauses) loc))
                 (new Pair
                   (first (new Expr (term (Match scrutinee clauses)) (type result) (loc loc)))
                   (second ck))))

    ;; A match with no clauses is exhaustive only on a type with no cases,
    ;; which has no value to reach it with.

    (define (check-empty-match (ck Checker) (type Type) (loc Loc)) (→ Unit)
      (unless (match (resolve-type (solution ck) type)
                ((T-Con name _)
                 (match (table-ref (● (● ck program) types) name)
                   ((Some data) (null? (● data cases)))
                   ((None) #f)))
                (_ #f))
        (compile-error loc
                       "a match needs at least one clause, unless its value's type has no cases")))

    ;; One clause: its pattern binds for its body alone, and every body has
    ;; the match's result type.

    (define (infer-clause (ck Checker)
                          (clause Clause)
                          (scrutinee-type Type)
                          (result Type)
                          )
      (→ (Pair Clause Checker))
      (let ((body-loc (● (● clause body) loc)))
        (within ck
                (lambda (ck)
                  (threading ck
                             ((pattern (check-pattern (● clause pattern) scrutinee-type body-loc))
                              (body (check-result (● clause body) result)))
                             (new Pair
                               (first (new Clause (pattern pattern) (body body)))
                               (second ck)))))))

    ;; ---- Patterns ----

    ;; A pattern's typed form. The checker it hands back has learned the
    ;; pattern's types and binds its variables, for the clause body; names
    ;; are unique, so a constructor's fields bind into one scope in turn.

    (define (check-pattern (ck Checker) (pattern Pattern) (type Type) (loc Loc))
      (→ (Pair Pattern Checker))
      (match pattern
        ((P-Wild _) (new Pair (first (P-Wild type)) (second ck)))
        ((P-Var name _) (new Pair (first (P-Var name type)) (second (bind-local ck name type))))
        ((P-Lit value _)
         (threading ck ((literal (literal-type value loc))
                        (then (unify type literal loc)))
                    (new Pair (first (P-Lit value type)) (second ck))))
        ((P-Con constructor args _)
         (match (program-value (● ck program) constructor)
           ((Some (Constructor _ scheme))
            (threading ck ((use (instantiate scheme loc)))
                       (match (● use type)
                         ((T-Fun fields result)
                          (unless (= (length fields) (length args))
                            (compile-error loc
                                           (string-append (short-name constructor)
                                                          " has "
                                                          (i64->string (length fields))
                                                          " fields")))
                          (threading ck ((then (unify type result loc))
                                         (args (each (lambda (ck pair)
                                                       (check-pattern ck
                                                                      (● pair first)
                                                                      (● pair second)
                                                                      loc))
                                                     (zip args fields))))
                                     (new Pair (first (P-Con constructor args type)) (second ck))))
                         (_ (panic "internal error: a constructor is a function")))))
           (_
            (compile-error loc (string-append "not a constructor: " (short-name constructor))))))))

    ;; ---- Coverage ----

    ;; Maranget's usefulness test. A clause is redundant if it is not useful
    ;; after the clauses before it; a match is exhaustive if a wildcard is not
    ;; useful after all of them.

    (define (check-coverage (ck Checker) (patterns (List Pattern)) (loc Loc)) (→ Unit)
      (let loop ((rows (Nil)) (patterns patterns))
        (match patterns
          ((Cons pattern rest)
           (unless (useful? ck (reverse rows) (list pattern))
             (compile-error loc "unreachable match clause"))
           (loop (Cons (list pattern) rows) rest))
          ((Nil) (unit))))
      (when (useful? ck (map (lambda (pattern) (list pattern)) patterns) (list (P-Wild unchecked)))
        (compile-error loc "match is not exhaustive")))

    ;; A pattern's head is a constructor and its arity, or a literal, which
    ;; is a constructor without fields. Wildcards and variables have none.
    (enum Head
      (H-Con
       ((name String)
        (arity I64)))
      (H-Lit
       ((value Datum))))

    (define (head-of (pattern Pattern)) (→ (Option Head))
      (match pattern
        ((P-Con constructor args _) (Some (H-Con constructor (length args))))
        ((P-Lit value _) (Some (H-Lit value)))
        (_ (None))))

    (define (head=? (a Head) (b Head)) (→ Bool)
      (match a
        ((H-Con name _) (match b ((H-Con other _) (string=? name other)) (_ #f)))
        ((H-Lit value) (match b ((H-Lit other) (datum=? value other)) (_ #f)))))

    (define (head-arity (head Head)) (→ I64)
      (match head
        ((H-Con _ arity) arity)
        ((H-Lit _) 0)))

    (define (pattern-args (pattern Pattern)) (→ (List Pattern))
      (match pattern
        ((P-Con _ args _) args)
        (_ (Nil))))

    (define (wildcards (count I64)) (→ (List Pattern))
      (map (lambda (index) (P-Wild unchecked)) (iota count)))

    (define (specialize-rows (rows (List (List Pattern))) (head Head)) (→ (List (List Pattern)))
      (concatenate
       (map (lambda (row)
              (match row
                ((Cons first rest)
                 (match (head-of first)
                   ((None) (list (append (wildcards (head-arity head)) rest)))
                   ((Some other)
                    (if (head=? other head) (list (append (pattern-args first) rest)) (Nil)))))
                ((Nil) (Nil))))
            rows)))

    (define (default-rows (rows (List (List Pattern)))) (→ (List (List Pattern)))
      (concatenate
       (map (lambda (row)
              (match row
                ((Cons first rest) (match (head-of first) ((None) (list rest)) ((Some _) (Nil))))
                ((Nil) (Nil))))
            rows)))

    (define (row-heads (rows (List (List Pattern)))) (→ (List Head))
      (concatenate
       (map (lambda (row)
              (match row
                ((Cons first _) (match (head-of first) ((Some head) (list head)) ((None) (Nil))))
                ((Nil) (Nil))))
            rows)))

    (define (useful? (ck Checker) (rows (List (List Pattern))) (array (List Pattern))) (→ Bool)
      (match array
        ((Nil) (null? rows))
        ((Cons first rest)
         (match (head-of first)
           ((Some head) (useful? ck (specialize-rows rows head) (append (pattern-args first) rest)))
           ((None)
            (match (complete-signature ck (delete-duplicates head=? (row-heads rows)))
              ((Some all)
               (any? (lambda (head)
                       (useful? ck
                                (specialize-rows rows head)
                                (append (wildcards (head-arity head)) rest)))
                     all))
              ((None) (useful? ck (default-rows rows) rest))))))))

    ;; All heads of the matched type, if `seen` includes every one of them.

    (define (complete-signature (ck Checker) (seen (List Head))) (→ (Option (List Head)))
      (let ((all (match seen
                   ((Cons (H-Lit (D-Bool _)) _) (list (H-Lit (D-Bool #t)) (H-Lit (D-Bool #f))))
                   ((Cons (H-Con constructor _) _) (constructor-heads ck constructor))
                   (_ (Nil)))))
        (if (and (not (null? all))
                 (every? (lambda (head) (any? (lambda (other) (head=? head other)) seen)) all))
            (Some all)
            (None))))

    (define (constructor-heads (ck Checker) (constructor String)) (→ (List Head))
      (match (program-value (● ck program) constructor)
        ((Some (Constructor case _))
         (map (lambda (case) (H-Con (● case name) (length (● case fields))))
              (● (program-type (● ck program) (● case type)) cases)))
        (_ (Nil))))

    ;; ---- Nominal field selections ----

    (define (infer-field-read (ck Checker) (record Expr) (label String) (loc Loc))
      (→ (Pair Expr Checker))
      (threading ck ((record (infer record))
                     (projection (select-field record label loc)))
                 (new Pair
                   (first (new Expr
                            (term (Field-Read record label (Some (● projection hole))))
                            (type (● projection result))
                            (loc loc)))
                   (second ck))))

    ;; A write checks its value against the field's type.

    (define (infer-field-write (ck Checker)
                               (record Expr)
                               (label String)
                               (value Expr)
                               (loc Loc))
      (→ (Pair Expr Checker))
      (threading ck ((record (infer record))
                     (projection (select-field record label loc))
                     (value (check-result value (● projection result))))
                 (new Pair
                   (first (new Expr
                            (term (Field-Write record label value (Some (● projection hole))))
                            (type (T-Con "Unit" (Nil)))
                            (loc loc)))
                   (second ck))))

    (define (select-field (ck Checker) (record Expr) (label String) (loc Loc))
      (→ (Pair Projection Checker))
      (threading ck ((result (fresh-meta))
                     (hole (fresh-identity)))
                 (let ((projection (new Projection
                                     (record record)
                                     (label label)
                                     (result result)
                                     (hole hole)
                                     (loc loc))))
                   (new Pair
                     (first projection)
                     (second (improve-types (wait-for-field ck projection)))))))

    ;; Until its receiver's type is known, a selection waits; once it reads
    ;; its field, it is ordinary inference and keeps nothing.

    (define (wait-for-field (ck Checker) (projection Projection)) (→ Checker)
      (Checker-waiting-set ck (Cons projection (● ck waiting))))

    ;; A selection whose receiver's type is now known reads its field;
    ;; one whose is not waits again.

    (define (improve-projection (ck Checker) (projection Projection)) (→ Checker)
      (match (resolve-projection ck (● projection record) (● projection label) (● projection loc))
        ((None) (wait-for-field ck projection))
        ((Some slot)
         (threading ck ((then (unify (● projection result) (● slot type) (● projection loc))))
                    (with-projection ck (● projection hole) slot)))))

    (define (with-projection (ck Checker) (hole I64) (slot Slot)) (→ Checker)
      (Checker-solution-set ck
                            (Solution-projections-set (solution ck)
                                                      (table-set (● (solution ck) projections)
                                                                 (identity-key hole)
                                                                 slot))))

    (define (unresolved-field (projection Projection)) (→ Unit)
      (compile-error (● projection loc)
                     (string-append "field " (● projection label)
                                    " requires a known record type; annotate the receiver")))

    ;; Each label selects one stored field of the current nominal object.
    (define (resolve-projection (ck Checker) (record Expr) (label String) (loc Loc))
      (→ (Option Slot))
      (let ((owner (resolve-type (solution ck) (● record type))))
        (match owner
          ((T-Var _) (None))
          ((T-Con _ _) (projection-slot ck owner label loc))
          (_ (compile-error loc (string-append "field " label
                                               " requires a known record type, found "
                                               (type->string owner)))))))

    (define (projection-slot (ck Checker) (owner Type) (label String) (loc Loc))
      (→ (Option Slot))
      (match owner
        ((T-Con name args)
         (match (table-ref (● (● ck program) types) name)
           ((Some data)
            (let ((case (match (record-case data)
                          ((Some case) case)
                          ((None)
                           (compile-error loc
                                          "field selection requires a record; match an enum's cases")))))
              (match (list-index (lambda (field) (string=? label (● field name))) (● case fields))
                ((Some index)
                 (Some (new Slot
                         (case case)
                         (index index)
                         (args args)
                         (type (substitute (zip (● data params) args)
                                           (● (list-ref (● case fields) index) type))))))
                ((None)
                 (compile-error loc (string-append (type->string owner) " has no field " label))))))
           ((None)
            (compile-error loc (string-append (type->string owner) " has no field " label)))))
        (_ (panic "internal error: a slot has a nominal owner"))))

    ;; ---- Solving ----

    ;; Runs once for a definition, after its body is checked: literals whose
    ;; type nothing determined default to F64 or I64, every literal is
    ;; range-checked, and every class constraint is solved with the givens
    ;; it arose under. Field types are improved before and after literal
    ;; defaulting.

    (define (solve-wanted (ck Checker)) (→ Checker)
      (let ((wanted (reverse (● ck wanted))))
        (threading ck ((then (improve-types))
                       (then (default-literals wanted #t))
                       (then (default-literals wanted #f))
                       (then (improve-types)))
                   (for-each unresolved-field (reverse (● ck waiting)))
                   (for-each (lambda (want)
                               (match want
                                 ((Want-Literal value type loc) (check-literal ck value type loc))
                                 (_ (unit))))
                             wanted)
                   (fold-left solve-wanted-class ck wanted))))

    (define (solve-wanted-class (ck Checker) (want Wanted)) (→ Checker)
      (match want
        ((Want-Class constraint hole givens loc)
         (resumed ck (solve-class ck constraint hole givens loc)))
        (_ ck)))

    (define (default-literals (ck Checker) (wanted (List Wanted)) (float? Bool))
      (→ Checker)
      (fold-left (lambda (ck want) (default-literal ck want float?)) ck wanted))

    (define (default-literal (ck Checker) (want Wanted) (float? Bool)) (→ Checker)
      (match want
        ((Want-Literal value type loc)
         (if (and (float-literal? value float?) (meta? (prune (solution ck) type)))
             (unify ck (T-Con (if float? "F64" "I64") (Nil)) type loc)
             ck))
        (_ ck)))

    (define (float-literal? (value Datum) (float? Bool)) (→ Bool)
      (match value
        ((D-Float _) float?)
        (_ (not float?))))

    (define (check-literal (ck Checker) (value Datum) (type Type) (loc Loc)) (→ Unit)
      (match (prune (solution ck) type)
        ((T-Con name (Nil))
         (unless (literal-fits? value name)
           (compile-error loc
                          (string-append "the literal "
                                         (datum->string value)
                                         " does not fit "
                                         name))))
        (other (compile-error loc
                              (string-append "a numeric literal cannot have type "
                                             (type->string other))))))

    (define (literal-fits? (value Datum) (type String)) (→ Bool)
      (match value
        ((D-Int n)
         (case type
           (("U8") (and (<= 0 n) (<= n 255)))
           (("I32") (and (<= -2147483648 n) (<= n 2147483647)))
           (("I64" "F32" "F64") #t)
           (else #f)))
        ((D-Float _) (or (string=? type "F32") (string=? type "F64")))
        (_ #f)))

    (define (solve-class (ck Checker)
                         (constraint Constraint)
                         (hole I64)
                         (givens (List Constraint))
                         (loc Loc))
      (→ Checker)
      (match (find-evidence ck constraint givens loc)
        ((Some (Pair evidence ck)) (with-evidence ck hole evidence))
        ((None) (compile-error loc (ambiguous-constraint ck constraint)))))

    (define (with-evidence (ck Checker) (hole I64) (evidence Evidence)) (→ Checker)
      (Checker-solution-set ck
                            (Solution-evidence-set (solution ck)
                                                   (table-set (● (solution ck) evidence)
                                                              (identity-key hole)
                                                              evidence))))

    (define (ambiguous-constraint (ck Checker) (constraint Constraint)) (→ String)
      (string-append "ambiguous constraint "
                     (constraint->string (● constraint class)
                                         (map (lambda (type) (resolve-type (solution ck) type))
                                              (● constraint types)))
                     "; add a signature or an annotation"))

    ;; Field selections improve together: each result a selection
    ;; establishes can determine another selection's receiver, so the
    ;; waiting ones are retried, oldest first, until a round solves none.

    (define (improve-types (ck Checker)) (→ Checker)
      (let* ((waiting (● ck waiting))
             (ck (fold-left improve-projection (Checker-waiting-set ck (Nil)) (reverse waiting))))
        (if (= (length (● ck waiting)) (length waiting)) ck (improve-types ck))))

    ;; Evidence from the enclosing definition's requirements, or from the
    ;; unique instance whose head matches. None while the types are ambiguous.

    (define (find-evidence (ck Checker) (constraint Constraint) (givens (List Constraint))
                           (loc Loc))
      (→ (Option (Pair Evidence Checker)))
      (let ((types (map (lambda (type) (resolve-type (solution ck) type)) (● constraint types))))
        (if (any? (lambda (type) (has-meta? (solution ck) type)) types) (None)
            (match (given-evidence (● constraint class) types givens)
              ((Some evidence) (Some (new Pair (first evidence) (second ck))))
              ((None) (Some (instance-evidence ck (● constraint class) types givens loc)))))))

    (define (given-evidence (class String) (types (List Type)) (givens (List Constraint)))
      (→ (Option Evidence))
      (match (list-index (lambda (given)
                           (and (string=? class (● given class))
                                (types=? types (● given types))))
                         givens)
        ((Some index) (Some (Ev-Param index)))
        ((None) (None))))

    ;; An instance's requirements are solved where its head matched. A goal
    ;; met again while it is being solved, or a chain of 128, would not end.

    (define (instance-evidence (ck Checker)
                               (class String)
                               (types (List Type))
                               (givens (List Constraint))
                               (loc Loc))
      (→ (Pair Evidence Checker))
      (match (matching-instance ck class types loc)
        ((Pair instance bindings)
         (match (each (enter-instance ck (new Constraint (class class) (types types)) loc)
                      (lambda (ck requirement)
                        (requirement-evidence ck
                                              (substitute-constraint bindings requirement)
                                              givens
                                              loc))
                      (● instance requires))
           ((Pair subs inner)
            (new Pair
              (first (Ev-Instance (● instance name) (applied-types instance bindings) subs))
              (second (Checker-resolving-set inner (● ck resolving)))))))))

    (define (enter-instance (ck Checker) (goal Constraint) (loc Loc)) (→ Checker)
      (when (or (>= (length (● ck resolving)) 128)
                (any? (lambda (other)
                        (and (string=? (● goal class) (● other class))
                             (types=? (● goal types) (● other types))))
                      (● ck resolving)))
        (compile-error loc "instance requirements do not terminate"))
      (Checker-resolving-set ck (Cons goal (● ck resolving))))

    ;; The instance whose head matches a constraint's types, and what that
    ;; binds its variables to. No two instances of a class match the same
    ;; types.

    (define (matching-instance (ck Checker) (class String) (types (List Type)) (loc Loc))
      (→ (Pair Instance Substitution))
      (let loop ((instances (class-instances (● ck program) class)))
        (match instances
          ((Nil)
           (compile-error loc (string-append "no instance for " (constraint->string class types))))
          ((Cons instance rest)
           (match (match-types (● instance vars) (● instance types) types (Nil))
             ((Some bindings) (new Pair (first instance) (second bindings)))
             ((None) (loop rest)))))))

    ;; The types the head's match gave the instance's variables, in order.

    (define (applied-types (instance Instance) (bindings Substitution)) (→ (List Type))
      (map (lambda (var)
             (match (assoc-ref bindings var)
               ((Some type) type)
               ((None) (T-Con "Unit" (Nil)))))
           (● instance vars)))

    (define (requirement-evidence (ck Checker)
                                  (requirement Constraint)
                                  (givens (List Constraint))
                                  (loc Loc))
      (→ (Pair Evidence Checker))
      (match (find-evidence ck requirement givens loc)
        ((Some found) found)
        ((None) (compile-error loc (ambiguous-requirement requirement)))))

    (define (ambiguous-requirement (requirement Constraint)) (→ String)
      (string-append "ambiguous requirement "
                     (constraint->string (● requirement class)
                                         (● requirement types))))

    (define (constraint->string (class String) (types (List Type))) (→ String)
      (type->string (T-Con class types)))

    (define (has-meta? (solution Solution) (type Type)) (→ Bool)
      (match (prune solution type)
        ((T-Var _) #t)
        ((T-Con _ args) (any? (lambda (arg) (has-meta? solution arg)) args))
        ((T-Fun params result)
         (or (any? (lambda (param) (has-meta? solution param)) params) (has-meta? solution result)))
        (_ #f)))

    ;; ---- Zonking ----

    ;; Replaces solved metavariables and keeps unsolved ones.

    (define (resolve-type (solution Solution) (type Type)) (→ Type)
      (let ((type (prune solution type)))
        (match type
          ((T-Con name args) (T-Con name (map (lambda (arg) (resolve-type solution arg)) args)))
          ((T-Fun params result)
           (T-Fun (map (lambda (param) (resolve-type solution param)) params)
                  (resolve-type solution result)))
          (_ type))))

    ;; Replaces solved metavariables. An unsolved type defaults to Unit;
    ;; nothing observable depends on it.

    (define (zonk (solution Solution) (type Type)) (→ Type)
      (let ((type (prune solution type)))
        (match type
          ((T-Var _) (T-Con "Unit" (Nil)))
          ((T-Con name args) (T-Con name (map (lambda (arg) (zonk solution arg)) args)))
          ((T-Fun params result)
           (T-Fun (map (lambda (param) (zonk solution param)) params)
                  (zonk solution result)))
          (_ type))))

    (define (zonk-evidence (solution Solution) (evidence Evidence)) (→ Evidence)
      (match evidence
        ((Ev-Hole hole)
         (match (solved-evidence solution hole)
           ((Some solved) (zonk-evidence solution solved))
           ((None) (panic "internal error: unsolved evidence"))))
        ((Ev-Instance instance types subs)
         (Ev-Instance instance (map (lambda (type) (zonk solution type)) types)
                      (map (lambda (sub) (zonk-evidence solution sub)) subs)))
        (_ evidence)))

    (define (selected-slot (solution Solution) (hole (Option I64))) (→ Slot)
      (match hole
        ((Some hole)
         (match (table-ref (● solution projections) (identity-key hole))
           ((Some slot) slot)
           ((None) (panic "internal error: unsolved field selection"))))
        ((None) (panic "internal error: unchecked field selection"))))

    ;; A selection reads its field with the field's accessor; a write, given
    ;; the value it writes, writes it with the field's writer.

    (define (field-call (solution Solution)
                        (slot Slot)
                        (record Expr)
                        (written (Option Expr))
                        (loc Loc))
      (→ Term)
      (let* ((record (zonk-expr solution record))
             (field (zonk solution (● slot type)))
             (args (map (lambda (type) (zonk solution type)) (● slot args)))
             (callee (lambda (name type)
                       (new Expr (term (Var (name (● slot case) (● slot index)) args (Nil)))
                            (type type)
                            (loc loc)))))
        (match written
          ((None) (App (callee accessor-name (T-Fun (list (● record type)) field))
                       (list record)))
          ((Some value)
           (App (callee writer-name (T-Fun (list (● record type) field) (T-Con "Unit" (Nil))))
                (list record (zonk-expr solution value)))))))

    (define (zonk-expr (solution Solution) (expr Expr)) (→ Expr)
      (new Expr (term (match (● expr term)
                        ((Lit value) (Lit value))
                        ((Var name types evidence)
                         (Var name
                              (map (lambda (type) (zonk solution type)) types)
                              (map (lambda (e) (zonk-evidence solution e)) evidence)))
                        ((Lambda params body) (Lambda params (zonk-expr solution body)))
                        ((App callee args)
                         (App (zonk-expr solution callee)
                              (map (lambda (arg) (zonk-expr solution arg)) args)))
                        ((Field-Read record _ hole)
                         (field-call solution
                                     (selected-slot solution hole)
                                     record
                                     (None)
                                     (● expr loc)))
                        ((Field-Write record _ value hole)
                         (field-call solution
                                     (selected-slot solution hole)
                                     record
                                     (Some value)
                                     (● expr loc)))
                        ((New _ _) (panic "internal error: unchecked construction"))
                        ((If test then otherwise)
                         (If (zonk-expr solution test)
                             (zonk-expr solution then)
                             (zonk-expr solution otherwise)))
                        ((Yield-Let _ _ _) (panic "internal error: yield point before preparation"))
                        ((Let name value body)
                         (Let name (zonk-expr solution value) (zonk-expr solution body)))
                        ((Seq first rest)
                         (Seq (zonk-expr solution first) (zonk-expr solution rest)))
                        ((Match scrutinee clauses)
                         (Match (zonk-expr solution scrutinee)
                                (map (lambda (clause)
                                       (new Clause
                                         (pattern (zonk-pattern solution (● clause pattern)))
                                         (body (zonk-expr solution (● clause body)))))
                                     clauses)))
                        ((Ann inner type) (Ann (zonk-expr solution inner) (zonk solution type)))))
           (type (zonk solution (● expr type))) (loc (● expr loc))))

    (define (zonk-pattern (solution Solution) (pattern Pattern)) (→ Pattern)
      (match pattern
        ((P-Wild type) (P-Wild (zonk solution type)))
        ((P-Var name type) (P-Var name (zonk solution type)))
        ((P-Lit value type) (P-Lit value (zonk solution type)))
        ((P-Con constructor args type)
         (P-Con constructor
                (map (lambda (arg) (zonk-pattern solution arg)) args)
                (zonk solution type)))))

    ;; ---- Definitions ----

    ;; A definition is checked against the type it states: its variables are
    ;; rigid and its constraints are given, so a mismatch is reported where
    ;; it occurs. Its obligations are then solved and its types zonked, and
    ;; nothing of the checker is left for the next definition.

    (define (check-definition (program Program) (name String) (value Expr)) (→ Expr)
      (match (global-scheme program name)
        ((Some scheme)
         (let ((ck (with-givens (new-checker program) scheme)))
           (threading ck ((then (want-closed-requirements scheme (● value loc)))
                          (checked (check-result value (● scheme type)))
                          (then (solve-wanted)))
                      (let ((typed (zonk-expr (solution ck) checked)))
                        (fail-if-found (dropped-results (Nil) typed))
                        typed))))
        ((None) (panic (string-append "internal error: no scheme for " name)))))

    (define (new-checker (program Program)) (→ Checker)
      (new Checker (program program)
           (locals (empty-table))
           (givens (Nil))
           (resolving (Nil))
           (counter 0)
           (solution empty-solution)
           (wanted (Nil))
           (waiting (Nil))))

    ;; A generic definition is given its own requirements; one that
    ;; quantifies nothing must meet them like any other obligation.

    (define (with-givens (ck Checker) (scheme Scheme)) (→ Checker)
      (Checker-givens-set ck (if (null? (● scheme vars)) (Nil) (● scheme constraints))))

    (define (want-closed-requirements (ck Checker) (scheme Scheme) (loc Loc)) (→ Checker)
      (if (null? (● scheme vars))
          (fold-left (lambda (ck constraint) (● (want-class ck constraint loc) second))
                     ck
                     (● scheme constraints))
          ck))

    ;; What the host calls is `start`, which runs main as the first task of
    ;; the host's scheduler. Main's parameters are capabilities its target
    ;; provides, which `start` supplies; a main that is its own start has
    ;; no target to ask.

    (define (check-entry (program Program) (name String) (start String) (loc Loc)) (→ Unit)
      (match (global-scheme program name)
        ((Some (Scheme (Nil) (Nil) (T-Fun params (T-Con "Unit" (Nil)))))
         (when (and (string=? name start) (not (null? params)))
           (compile-error loc "main asks for capabilities, and this build has no target")))
        ;; A target's `finish` takes what a main of this kind answers.
        ((Some (Scheme (Nil)
                       (Nil)
                       (T-Fun _ (T-Con "snail.core.base:Result" (Cons (T-Con "Unit" (Nil)) _)))))
         (when (string=? name start)
           (compile-error loc "main answers a Result, and this build has no target")))
        ((Some (Scheme (Nil) (Nil) _))
         (compile-error loc "main must be a function returning Unit or a Result of Unit"))
        (_ (compile-error loc "main must be a monomorphic function returning Unit"))))

    ;; The host may retain values, holding managed references opaquely. The
    ;; trusted host respects `snail-scheme` types. What is exposed is a
    ;; definition's code: a foreign function or a constructor has none.

    (define (check-exposed (program Program) (name String) (loc Loc)) (→ Unit)
      (match (program-value program name)
        ((Some (Defined (Scheme (Nil) (Nil) (T-Fun _ _)))) (unit))
        ((Some (Defined _))
         (compile-error loc "an exposed function must be a monomorphic function"))
        (_ (compile-error loc "an exposed function must be defined"))))

    ;; ---- Programs ----

    ;; Each item is checked on its own, and one that fails stops nothing
    ;; else: a definition's users need only its stated type. So one compile
    ;; reports what every item found, in program order, and a program with
    ;; none is typed.

    (define (check-program (program Program)) (→ Typed)
      (let ((checked (map (lambda (item) (recovering (lambda () (check-item program item))))
                          (program-items program))))
        (fail-if-found (concatenate (map item-diagnostics checked)))
        (new Typed (program program) (items (map checked-item checked)))))

    (define (check-item (program Program) (item Item)) (→ Item)
      (match item
        ((Define name value) (Define name (check-definition program name value)))
        ((Expose name _ loc)
         (check-exposed program name loc)
         item)
        ((Entry name start loc)
         (check-entry program name start loc)
         item)))

    (define (item-diagnostics (checked (Result Item Diagnostics))) (→ (List Source-Diagnostic))
      (match checked
        ((Ok _) (Nil))
        ((Err found) (diagnostics->list found))))

    (define (checked-item (checked (Result Item Diagnostics))) (→ Item)
      (match checked
        ((Ok item) item)
        ((Err _) (panic "internal error: a failed item outlived its diagnostics"))))

    ;; ---- Dropped results ----

    ;; A Result is an answer its caller must look at, so a body may not
    ;; drop one: a sequence's expression before its last may not be a
    ;; Result. Its types are final here, after zonking, and every drop in
    ;; a definition is reported together.

    (define (dropped-results (found (List Source-Diagnostic)) (expr Expr))
      (→ (List Source-Diagnostic))
      (fold-left dropped-results
                 (match (● expr term)
                   ((Seq first _)
                    (match (● first type)
                      ((T-Con "snail.core.base:Result" _)
                       (append found
                               (list (new Source-Diagnostic
                                       (loc (● first loc))
                                       (message
                                        "a Result is dropped: match it, bind it in result-let*, or ignore it")))))
                      (_ found)))
                   (_ found))
                 (expr-children expr)))

    )

  ;; ---- Tests ----

  (cond-expand
   (snail-tests
    (export test-check)
    (import
     (snail stage0 testing))
    (begin
      ;; Function types unify parameter by parameter and then by result,
      ;; and a metavariable never unifies with a type that mentions it.
      ;; Whole programs exercise the rest, in tests/programs.
      (define test-check
        (lambda ()
          (let* ((i64 (T-Con "I64" (Nil)))
                 (made (fresh-meta (new-checker empty-program)))
                 (meta (● made first))
                 (ck (● made second))
                 (unified (unify? ck (T-Fun (list meta) i64) (T-Fun (list i64) i64))))
            (expect (● unified first) #t)
            (expect (type->string (resolve-type (solution (● unified second)) meta)) "I64")
            (expect (● (unify? ck (T-Fun (list i64) i64) (T-Fun (list i64 i64) i64)) first) #f)
            (expect (● (unify? ck meta (T-Fun (list meta) i64)) first) #f))))))
   (else)))

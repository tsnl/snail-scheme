;; Type checking with typeclass evidence. Every top-level definition
;; states its type, so each is checked alone against it, and inference
;; only fills in what a body leaves unwritten: its locals, its lambdas and
;; the types its calls take, and the rows of effects they perform, which
;; are solved by inclusion ("Effect rows"). Each expression is rebuilt with
;; its type; each variable records the type arguments and the evidence of
;; its instantiation, so later passes never repeat inference or instance
;; selection.
(define-library (snail shell compiler check)
  (export
   Typed
   check-program
   check-data-writes)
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
    ;; yet known, newest first. `bounds` holds what inclusion has learned
    ;; of each row metavariable in `row-metas`, and `refused` each
    ;; inclusion that failed ("Effect rows"). `ambient` is the row the
    ;; expression being checked may perform.
    (record Checker
      ((program Program)
       (locals (Table Type))
       (givens (List Constraint))
       (resolving (List Constraint))
       (counter I64)
       (solution Solution)
       (wanted (List Wanted))
       (waiting (List Projection))
       (postponed (List (Pair Type Type)))
       (bounds (Int-Table Bound))
       (row-metas (List I64))
       (refused (List Refusal))
       (ambient Type)
       (origin Loc)))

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
           (waiting (● inner waiting))
           (postponed (● inner postponed))
           (bounds (● inner bounds))
           (row-metas (● inner row-metas))
           (refused (● inner refused))
           (ambient (● outer ambient))
           (origin (● outer origin))))

    ;; What checking has learned: each metavariable's identity to the type it
    ;; stands for, each evidence hole's to its evidence, and each field
    ;; selection's to the field it selects. A `Type` and an
    ;; `Expr` are plain data, so reading one means reading it through a
    ;; solution. `check-definition` allocates one, refines it, and zonks it
    ;; away before returning, so neither it nor a metavariable outlives the
    ;; definition.
    (record Solution
      ((types (Int-Table Type))
       (evidence (Int-Table Evidence))
       (projections (Int-Table Slot))))

    ;; The field a selection resolved to: one of a record case's fields,
    ;; with the record type's arguments, and the field's type under them.

    (record Slot
      ((case Case)
       (index I64)
       (args (List Type))
       (type Type)))

    (define empty-solution
      (→ Solution)
      (new Solution
        (types (empty-int-table))
        (evidence (empty-int-table))
        (projections (empty-int-table))))

    ;; Identities are small integers from one counter, and are the keys.

    (define (solved-type (solution Solution) (id I64)) (→ (Option Type))
      (int-table-ref (● solution types) id))

    (define (solved-evidence (solution Solution) (id I64)) (→ (Option Evidence))
      (int-table-ref (● solution evidence) id))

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
       (items (List (Item Expr)))))

    (define (solution (ck Checker)) (→ Solution)
      (● ck solution))

    (define (bind-solved (ck Checker) (meta Type) (type Type)) (→ Checker)
      (match meta
        ((T-Var id) (Checker-solution-set ck
                                          (Solution-types-set (solution ck)
                                                              (int-table-set (● (solution ck) types)
                                                                             id
                                                                             type))))
        (_ (panic "internal error: expected T-Var"))))

    (define (fresh-identity (ck Checker)) (→ (Pair I64 Checker))
      (let ((id (+ (● ck counter) 1)))
        (Pair id (Checker-counter-set ck id))))

    ;; ---- Metavariables and unification ----

    (define (fresh-meta (ck Checker)) (→ (Pair Type Checker))
      (threading ck ((id (fresh-identity)))
                 (Pair (T-Var id) ck)))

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

    (define (unify (ck Checker) (expected Type) (actual Type) (loc Loc))
      (→ Checker)
      (! Compiler-Stop)
      (threading ck ((agreed (unify? expected actual loc)))
                 (if agreed ck (type-mismatch ck expected actual loc))))

    (define (type-mismatch (ck Checker) (expected Type) (actual Type) (loc Loc))
      (→ T) (! Compiler-Stop) (∀ (T))
      (compile-error loc
                     (string-append "type mismatch: expected "
                                    (type->string (known-type ck expected))
                                    ", found "
                                    (type->string (known-type ck actual)))))

    ;; A type as far as it is known, for a person: its metavariables
    ;; solved and its associated types decided.

    (define (known-type (ck Checker) (type Type)) (→ Type)
      (normalize (● ck program) (resolve-type (solution ck) type)))

    ;; Unification both answers and learns, so it hands back both. A failed
    ;; attempt may still have bound metavariables along the way; the caller
    ;; reports the mismatch and goes no further, so nothing reads them.
    ;; Rows unify by inclusion, which records its refusals for the end of
    ;; the definition, under `loc`.

    (define (unify? (ck Checker) (a Type) (b Type) (loc Loc)) (→ (Pair Bool Checker))
      (let ((a (head ck a)) (b (head ck b)))
        (cond ((same-meta? a b) (Pair #t ck))
              ((meta? a) (bind? ck a b))
              ((meta? b) (bind? ck b a))
              ((postpone? ck a b)
               (Pair #t (Checker-postponed-set ck (Cons (Pair a b) (● ck postponed)))))
              (else (unify-structure? ck a b loc)))))

    ;; A function value can be used by a caller that allows more effects:
    ;; its row is included in the expected one. Its arguments flow into the
    ;; value and its result flows out. Where the expected type is not yet
    ;; known, the value makes it a function type with a row of its own, so
    ;; a later value that fits it may perform more. Other type constructors
    ;; keep invariant unification.
    (define (fits (ck Checker) (expected Type) (actual Type) (loc Loc))
      (→ Checker)
      (! Compiler-Stop)
      ;; Blame the complete value at this use even when variance finds a
      ;; mismatch in a nested parameter. This preserves both function types.
      (define (settled (tried (Pair Bool Checker))) (→ Checker) (! Compiler-Stop)
        (if (● tried first) (● tried second) (type-mismatch ck expected actual loc)))
      (define (walk (ck Checker) (want Type) (have Type)) (→ Checker) (! Compiler-Stop)
        (match (Pair (head ck want) (head ck have))
          ((Pair (T-Arrow params result row) (T-Arrow others other-result other-row))
           (unless (= (length params) (length others)) (type-mismatch ck expected actual loc))
           (let ((ck (fold-left (lambda (ck p) (walk ck (● p second) (● p first)))
                                ck (zip params others))))
             (include (walk ck result other-result) other-row row loc)))
          ((Pair (T-Var id) (T-Arrow others other-result other-row))
           (settled (widen ck (T-Var id) others other-result other-row loc)))
          (_ (settled (unify? ck want have loc)))))
      (walk ck expected actual))

    ;; A function value that fits a type not yet known makes it the value's
    ;; function type, with a row of its own that includes the value's.

    (define (widen (ck Checker) (meta Type) (params (List Type)) (result Type) (row Type)
                   (loc Loc))
      (→ (Pair Bool Checker))
      (threading ck ((wider (fresh-row loc))
                     (bound (bind? meta (T-Arrow params result wider))))
                 (Pair bound (include ck row wider loc))))

    ;; ---- Associated types ----

    ;; The head of a type as far as it is known: what a metavariable
    ;; stands for, and what an associated type is once its arguments choose
    ;; an instance (core.sld, "Associated types").

    (define (head (ck Checker) (type Type)) (→ Type)
      (let ((type (prune (solution ck) type)))
        (match type
          ((T-Con name args)
           (if (associated? ck name)
               (match (applied-associated (● ck program)
                                          name
                                          (map (lambda (arg) (resolve-type (solution ck) arg))
                                               args))
                 ((Some reduced) (head ck reduced))
                 ((None) type))
               type))
          (_ type))))

    (define (associated? (ck Checker) (name String)) (→ Bool)
      (and (not (● (● ck program) plain)) (table-contains? (● (● ck program) associated) name)))

    ;; An associated type no instance decides yet, because a metavariable
    ;; stands where one would choose it. Over a function's own type
    ;; variables it is a type of its own, compared like any other.

    (define (undecided? (ck Checker) (type Type)) (→ Bool)
      (match type
        ((T-Con name args)
         (and (associated? ck name) (any? (lambda (arg) (has-meta? (solution ck) arg)) args)))
        (_ #f)))

    ;; An equation with an undecided side waits, unless both sides are
    ;; already the same type: what its metavariables turn out to be decides
    ;; it (improve-types).

    (define (postpone? (ck Checker) (a Type) (b Type)) (→ Bool)
      (and (or (undecided? ck a) (undecided? ck b))
           (not (type=? (resolve-type (solution ck) a) (resolve-type (solution ck) b)))))

    (define (retry-equation (ck Checker) (equation (Pair Type Type)))
      (→ Checker)
      (! Compiler-Stop)
      (unify ck (● equation first) (● equation second) (● ck origin)))

    (define (unresolved-equation (ck Checker) (equation (Pair Type Type)))
      (→ Unit)
      (! Compiler-Stop)
      (let ((undecided (if (undecided? ck (● equation first))
                           (● equation first)
                           (● equation second))))
        (compile-error (● ck origin)
                       (string-append "cannot decide "
                                      (type->string (resolve-type (solution ck) undecided))
                                      ": nothing says which instance its arguments choose"))))

    (define (unify-all? (ck Checker) (as (List Type)) (bs (List Type)) (loc Loc))
      (→ (Pair Bool Checker))
      (if (= (length as) (length bs))
          (fold-left (lambda (done pair)
                       (if (● done first)
                           (unify? (● done second) (● pair first) (● pair second) loc)
                           done))
                     (Pair #t ck) (zip as bs))
          (Pair #f ck)))

    (define (unify-structure? (ck Checker) (a Type) (b Type) (loc Loc)) (→ (Pair Bool Checker))
      (match a
        ((T-Con name args)
         (match b
           ((T-Con other others)
            (if (= name other)
                (unify-all? ck args others loc)
                (Pair #f ck)))
           (_ (Pair #f ck))))
        ((T-Row _ _) (match b ((T-Row _ _) (Pair #t (unify-rows ck a b loc))) (_ (Pair #f ck))))
        ((T-Arrow params result row)
         (match b
           ((T-Arrow others other-result other-row)
            (threading ck ((ok (unify-function? params result others other-result loc)))
                       (Pair ok (if ok (unify-rows ck row other-row loc) ck))))
           (_ (Pair #f ck))))
        ((T-Rigid name)
         (match b
           ((T-Rigid other) (Pair (= name other) ck))
           (_ (Pair #f ck))))
        (_ (Pair #f ck))))

    ;; Parameters, then the result, stopping at the first disagreement.

    (define (unify-function? (ck Checker)
                             (params (List Type))
                             (result Type)
                             (others (List Type))
                             (other-result Type)
                             (loc Loc))
      (→ (Pair Bool Checker))
      (threading ck ((parameters (unify-all? params others loc)))
                 (if (not parameters)
                     (Pair #f ck)
                     (unify? ck result other-result loc))))

    (define (bind? (ck Checker) (meta Type) (type Type)) (→ (Pair Bool Checker))
      (if (occurs? (solution ck) meta type)
          (Pair #f ck)
          (Pair #t (bind-solved ck meta type))))

    (define (occurs? (solution Solution) (meta Type) (type Type)) (→ Bool)
      (let ((type (prune solution type)))
        (match type
          ((T-Var _) (same-meta? type meta))
          ((T-Con _ args) (any? (lambda (arg) (occurs? solution meta arg)) args))
          ((T-Row labels tail)
           (any? (lambda (part) (occurs? solution meta part)) (row-types labels tail)))
          ((T-Arrow params result row)
           (or (any? (lambda (param) (occurs? solution meta param)) params)
               (occurs? solution meta result) (occurs? solution meta row)))
          (_ #f))))

    ;; ---- Effect rows ----

    ;; A row is a set of atoms: its labels, `(T-Con name args)`, and at
    ;; most one row variable. A call's row is included in the row around
    ;; it, and a function value's in the row of the type it fits. Inclusion
    ;; never binds a row metavariable while a definition is checked: it
    ;; keeps each one's bound, the atoms it must hold and the rows it must
    ;; be included in. An atom a metavariable gains moves on at once to
    ;; each of those rows, so once the definition is checked each bound is
    ;; the least that satisfies every inclusion, whatever order they came
    ;; in, and is the metavariable's solution ("Row solutions").

    (record Bound
      ((holds (List Type))
       (within (List Inclusion))
       (loc Loc)))

    ;; A row a metavariable must be included in, and where that was
    ;; required.

    (record Inclusion
      ((row Type)
       (loc Loc)))

    ;; An inclusion that failed: `source` holds what `target` does not
    ;; allow. It is reported once every row is solved, which says all that
    ;; `source` holds.

    (record Refusal
      ((source Type)
       (target Type)
       (loc Loc)))

    ;; A row as far as it is solved: its labels, and a tail that is
    ;; nothing, a row variable or a row metavariable.

    (record Row-Parts
      ((labels (List Type))
       (tail (Option Type))))

    (define (row-parts (solution Solution) (row Type)) (→ Row-Parts)
      (let ((row (prune solution row)))
        (match row
          ((T-Row labels (None)) (new Row-Parts (labels labels) (tail (None))))
          ((T-Row labels (Some tail))
           (let ((rest (row-parts solution tail)))
             (new Row-Parts (labels (label-union labels (● rest labels))) (tail (● rest tail)))))
          (_ (new Row-Parts (labels (Nil)) (tail (Some row)))))))

    ;; A row metavariable, made where `loc` needs a row that nothing bounds
    ;; yet; and a row of nothing but one.

    (define (fresh-row-meta (ck Checker) (loc Loc)) (→ (Pair Type Checker))
      (threading ck ((id (fresh-identity)))
                 (Pair (T-Var id)
                       (with-bound ck id (new Bound (holds (Nil)) (within (Nil)) (loc loc))))))

    (define (fresh-row (ck Checker) (loc Loc)) (→ (Pair Type Checker))
      (threading ck ((meta (fresh-row-meta loc)))
                 (Pair (meta-row meta) ck)))

    (define (meta-row (meta Type)) (→ Type)
      (T-Row (Nil) (Some meta)))

    (define (bound-of (ck Checker) (id I64)) (→ Bound)
      (match (int-table-ref (● ck bounds) id)
        ((Some bound) bound)
        ((None) (new Bound (holds (Nil)) (within (Nil)) (loc (● ck origin))))))

    ;; Each metavariable with a bound is solved, so its first bound also
    ;; lists it.

    (define (with-bound (ck Checker) (id I64) (bound Bound)) (→ Checker)
      (let ((ck (match (int-table-ref (● ck bounds) id)
                  ((Some _) ck)
                  ((None) (Checker-row-metas-set ck (Cons id (● ck row-metas)))))))
        (Checker-bounds-set ck (int-table-set (● ck bounds) id bound))))

    ;; `row ⊆ allowed`: `allowed` holds each label of `row`, and its row
    ;; variable. A metavariable tail is included in `allowed` from now on.

    (define (include (ck Checker) (row Type) (allowed Type) (loc Loc)) (→ Checker)
      (let* ((parts (row-parts (solution ck) row))
             (ck (fold-left (lambda (ck label) (add-atom ck label row allowed loc))
                            ck
                            (● parts labels))))
        (match (● parts tail)
          ((None) ck)
          ((Some (T-Var id)) (include-meta ck id allowed loc))
          ((Some variable) (add-atom ck variable row allowed loc)))))

    ;; What the metavariable holds moves to `allowed` now, and what it
    ;; gains later moves then. A row that ends in it holds it already.

    (define (include-meta (ck Checker) (id I64) (allowed Type) (loc Loc)) (→ Checker)
      (if (ends-in? ck allowed id)
          ck
          (let* ((bound (bound-of ck id))
                 (within (Cons (new Inclusion (row allowed) (loc loc)) (● bound within))))
            (fold-left (lambda (ck atom) (add-atom ck atom (meta-row (T-Var id)) allowed loc))
                       (with-bound ck id (Bound-within-set bound within))
                       (● bound holds)))))

    (define (ends-in? (ck Checker) (row Type) (id I64)) (→ Bool)
      (match (● (row-parts (solution ck) row) tail)
        ((Some (T-Var other)) (= id other))
        (_ #f)))

    ;; One atom into `target`: a label of its name there already is the
    ;; same label, its row variable is itself, and `Mut` is in a row that
    ;; holds `IO`. Anything else goes to the target's metavariable; a
    ;; closed row, or one that ends in another row variable, refuses it.

    (define (add-atom (ck Checker) (atom Type) (source Type) (target Type) (loc Loc))
      (→ Checker)
      (let ((parts (row-parts (solution ck) target))
            (refusal (new Refusal (source source) (target target) (loc loc))))
        (match (find (lambda (held) (same-atom? atom held))
                     (row-types (● parts labels) (● parts tail)))
          ((Some held) (agree ck atom held refusal))
          ((None)
           (if (implied? atom (● parts labels))
               ck
               (match (● parts tail)
                 ((Some (T-Var id)) (add-to-meta ck id atom refusal))
                 (_ (refuse ck refusal))))))))

    ;; Two labels of one name, or one row variable twice.

    (define (same-atom? (a Type) (b Type)) (→ Bool)
      (match (Pair a b)
        ((Pair (T-Con name _) (T-Con other _)) (= name other))
        ((Pair (T-Rigid name) (T-Rigid other)) (= name other))
        (_ #f)))

    (define (label? (atom Type)) (→ Bool)
      (match atom
        ((T-Con _ _) #t)
        (_ #f)))

    ;; `IO` implies `Mut`.

    (define (implied? (atom Type) (atoms (List Type))) (→ Bool)
      (and (label-named? atom "Mut") (any? (lambda (held) (label-named? held "IO")) atoms)))

    ;; Labels of one name are one label, so their arguments unify, or the
    ;; row refuses the second. A failed attempt learns nothing.

    (define (agree (ck Checker) (atom Type) (held Type) (refusal Refusal)) (→ Checker)
      (match (Pair atom held)
        ((Pair (T-Con _ args) (T-Con _ others))
         (let ((agreed (unify-all? ck args others (● refusal loc))))
           (if (● agreed first) (● agreed second) (refuse ck refusal))))
        (_ ck)))

    (define (refuse (ck Checker) (refusal Refusal)) (→ Checker)
      (Checker-refused-set ck (Cons refusal (● ck refused))))

    ;; A metavariable that gains an atom passes it on to each row it is
    ;; included in. One it holds already, it has passed on.

    (define (add-to-meta (ck Checker) (id I64) (atom Type) (refusal Refusal)) (→ Checker)
      (let ((bound (bound-of ck id)))
        (match (find (lambda (held) (same-atom? atom held)) (● bound holds))
          ((Some held) (agree ck atom held refusal))
          ((None)
           (if (implied? atom (● bound holds))
               ck
               (fold-left (lambda (ck inclusion)
                            (add-atom ck
                                      atom
                                      (meta-row (T-Var id))
                                      (● inclusion row)
                                      (● inclusion loc)))
                          (with-bound ck id (Bound-holds-set bound (Cons atom (● bound holds))))
                          (● bound within)))))))

    ;; Rows that must be equal, as those of function types in an invariant
    ;; position must, are each included in the other.

    (define (unify-rows (ck Checker) (a Type) (b Type) (loc Loc)) (→ Checker)
      (include (include ck a b loc) b a loc))

    ;; A row as far as it is solved, each label's arguments by `resolve`. A
    ;; metavariable tail still unsolved holds nothing, which is what
    ;; `solve-rows` would make it.

    (define (zonk-row (solution Solution) (row Type) (resolve (Fn Solution Type → Type))) (→ Type)
      (let ((parts (row-parts solution row)))
        (T-Row (map (lambda (label) (resolve solution label)) (● parts labels))
               (match (● parts tail)
                 ((Some (T-Var _)) (None))
                 (tail tail)))))

    ;; ---- Instantiation ----

    (define (want (ck Checker) (wanted Wanted)) (→ Checker)
      (Checker-wanted-set ck (Cons wanted (● ck wanted))))

    (define (want-class (ck Checker) (constraint Constraint) (loc Loc)) (→ (Pair Evidence Checker))
      (threading ck ((hole (fresh-identity))
                     (then
                      (want (Want-Class constraint hole (● ck givens) loc))))
                 (Pair (Ev-Hole hole) ck)))

    ;; A use of a variable: its type, the types its quantified variables
    ;; took, and the evidence for its constraints.
    (record Instantiated
      ((type Type)
       (types (List Type))
       (evidence (List Evidence))))

    ;; Fresh metavariables for the quantified variables, and a hole for each
    ;; constraint.

    (define (instantiate (ck Checker) (scheme Scheme) (loc Loc))
      (→ (Pair Instantiated Checker))
      (! Compiler-Stop)
      (threading ck ((metas (fresh-bindings (● scheme vars) (row-variables (● scheme type)) loc))
                     (evidence (each (lambda (ck constraint)
                                       (want-class ck (substitute-constraint metas constraint) loc))
                                     (● scheme constraints))))
                 (Pair (new Instantiated
                         (type (substitute metas (● scheme type)))
                         (types (map (lambda (record) (● record second)) metas))
                         (evidence evidence)) ck)))

    ;; A fresh metavariable per quantified variable, in order; a row
    ;; variable's is a row metavariable, made at the use.

    (define (fresh-bindings (ck Checker) (vars (List String)) (rows (List String)) (loc Loc))
      (→ (Pair Substitution Checker))
      (each ck
            (lambda (ck var)
              (match (if (member? var rows) (fresh-row-meta ck loc) (fresh-meta ck))
                ((Pair meta ck) (Pair (Pair var meta) ck))))
            vars))

    ;; The variables that end a row of `type`: the row variables of a
    ;; scheme, whose other variables stand for types.

    (define (row-variables (type Type)) (→ (List String))
      (match type
        ((T-Con _ args) (concatenate (map row-variables args)))
        ((T-Arrow params result row)
         (concatenate (map row-variables (Cons row (Cons result params)))))
        ((T-Row labels (Some (T-Rigid name))) (Cons name (concatenate (map row-variables labels))))
        ((T-Row labels _) (concatenate (map row-variables labels)))
        (_ (Nil))))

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
      (→ (Pair Instantiated Checker)) (! Compiler-Stop)
      (match (table-ref (● ck locals) name)
        ((Some local)
         (Pair (new Instantiated (type local) (types (Nil)) (evidence (Nil))) ck))
        ((None)
         (match (global-scheme (● ck program) name)
           ((Some scheme) (instantiate ck scheme loc))
           ((None) (compile-error loc (string-append "internal error: no type for " name)))))))

    ;; ---- Expressions ----

    (define (literal-type (ck Checker) (value Datum) (loc Loc)) (→ (Pair Type Checker))
      (match value
        ((D-Bool _) (Pair (T-Con "Bool" (Nil)) ck))
        ((D-Char _) (Pair (T-Con "Char" (Nil)) ck))
        ((D-String _) (Pair (T-Con "String" (Nil)) ck))
        ((D-Bytes _) (Pair (T-Con "Array" (list (T-Con "U8" (Nil)))) ck))
        ((D-Unit) (Pair (T-Con "Unit" (Nil)) ck))
        (_ (threading ck ((type (fresh-meta))
                          (then (want (Want-Literal value type loc))))
                      (Pair type ck)))))

    ;; The typed expression of a resolved term, and what checking it taught.

    (define (infer (ck Checker) (expr Resolved)) (→ (Pair Expr Checker)) (! Compiler-Stop)
      (let ((loc (● expr loc)))
        (match (● expr term)
          ((R-Lit value)
           (threading ck ((type (literal-type value loc)))
                      (Pair (new Expr (term (Lit value)) (type type) (loc loc)) ck)))
          ((R-Var name)
           (threading ck ((use (variable-type name loc)))
                      (Pair (new Expr (term (Var name (● use types) (● use evidence)))
                                 (type (● use type))
                                 (loc loc)) ck)))
          ((R-Lambda params body) (infer-lambda ck params body loc))
          ((R-App callee args) (infer-app ck callee args loc (None)))
          ((R-New callee fields) (infer-new ck callee fields loc (None)))
          ((R-Read record label) (infer-field-read ck record label loc))
          ((R-Write record label value) (infer-field-write ck record label value loc))
          ;; `then` is `threading`'s own keyword, so the branches are named
          ;; for what they are rather than by their field names.
          ((R-If test consequent alternative)
           (threading ck ((test (infer test))
                          (consequent (infer consequent))
                          (alternative (infer alternative))
                          (then (unify (T-Con "Bool" (Nil)) (● test type) (● test loc)))
                          (then (unify (● consequent type)
                                       (● alternative type)
                                       (● alternative loc))))
                      (Pair (new Expr
                              (term (If test consequent alternative))
                              (type (● consequent type))
                              (loc loc)) ck)))
          ((R-Let name value body) (infer-let ck name value body loc))
          ((R-Seq first rest)
           (threading ck ((first (infer first))
                          (rest (infer rest)))
                      (Pair (new Expr (term (Seq first rest)) (type (● rest type)) (loc loc)) ck)))
          ((R-Match scrutinee clauses) (infer-match ck scrutinee clauses loc))
          ;; An annotation is what its expression is checked against, and is
          ;; then that expression.
          ((R-Implementation params result value)
           (check-result ck value (T-Arrow params result (● ck ambient))))
          ((R-Under effect inner)
           (within ck (lambda (outer)
                        (infer
                         (Checker-ambient-set outer
                                              (T-Row (list (T-Con effect (Nil)))
                                                     (Some (● outer ambient))))
                         inner))))
          ((R-Ann inner type)
           (threading ck ((inner (check-value inner type))
                          (then (fits type (● inner type) loc)))
                      (Pair inner ck))))))

    (define (infer-lambda (ck Checker)
                          (params (List String))
                          (body Resolved)
                          (loc Loc))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((types (each (lambda (ck param) (fresh-meta ck)) params))
                     (row (fresh-row loc))
                     (body (within (lambda (inner)
                                     (infer
                                      (bind-locals (Checker-ambient-set inner row) params types)
                                      body)))))
                 (Pair (new Expr
                         (term (Lambda params body))
                         (type (T-Arrow types (● body type) row))
                         (loc loc)) ck)))

    ;; A sub-check that may change the scope, resumed in this checker's:
    ;; everything it learns flows back, and only its scope is discarded.

    (define (within (ck Checker) (check (Fn Checker → (Pair A Checker) ! E)))
      (→ (Pair A Checker)) (! E)
      (∀ (A E))
      (match (check ck)
        ((Pair value done) (Pair value (resumed ck done)))))

    ;; Checks an expression against a known type: a lambda's parameters and
    ;; result come from the type; anything else is inferred.

    (define (check-value (ck Checker) (expr Resolved) (type Type))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (match (Pair (● expr term) (head ck type))
        ((Pair (R-New callee fields) _)
         (infer-new ck callee fields (● expr loc) (Some type)))
        ((Pair (R-App callee args) _)
         (infer-app ck callee args (● expr loc) (Some type)))
        ((Pair (R-If test consequent alternative) _)
         (threading ck ((test (check-result test (T-Con "Bool" (Nil))))
                        (consequent (check-result consequent type))
                        (alternative (check-result alternative type)))
                    (Pair (new Expr
                            (term (If test consequent alternative))
                            (type type)
                            (loc (● expr loc))) ck)))
        ((Pair (R-Let name value body) _)
         (threading ck ((local (local-placeholder value))
                        (value (infer-let-value name local value))
                        (then (unify local (● value type) (● value loc)))
                        (body (within (lambda (inner)
                                        (check-result (bind-local inner name local)
                                                      body
                                                      type)))))
                    (Pair (new Expr (term (Let name value body)) (type type) (loc (● expr loc)))
                          ck)))
        ((Pair (R-Seq first rest) _)
         (threading ck ((first (infer first)) (rest (check-result rest type)))
                    (Pair (new Expr (term (Seq first rest)) (type type) (loc (● expr loc))) ck)))
        ((Pair (R-Match scrutinee clauses) _)
         (infer-match-at ck scrutinee clauses type (● expr loc)))
        ((Pair (R-Lambda params body) (T-Arrow param-types result row))
         (if (= (length params) (length param-types))
             (within ck
                     (lambda (inner)
                       (check-lambda (Checker-ambient-set inner row)
                                     expr
                                     params
                                     body
                                     type
                                     param-types
                                     result)))
             (infer ck expr)))
        (_ (infer ck expr))))

    ;; Infer with the expected type, which the resulting type then meets.

    (define (check-result (ck Checker) (expr Resolved) (type Type))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((expr (check-value expr type))
                     (then (fits type (● expr type) (● expr loc))))
                 (Pair expr ck)))

    ;; A lambda checked against its type, which gives its parameters' types
    ;; and its body's.

    (define (check-lambda (ck Checker) (expr Resolved) (params (List String))
                          (body Resolved) (type Type) (param-types (List Type))
                          (result Type))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((body (within (lambda (inner)
                                     (check-result (bind-locals inner params param-types)
                                                   body
                                                   result)))))
                 (Pair (new Expr (term (Lambda params body)) (type type) (loc (● expr loc))) ck)))

    (define (infer-app (ck Checker)
                       (callee Resolved)
                       (args (List Resolved))
                       (loc Loc)
                       (expected (Option Type)))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((callee (infer callee))
                     (then (result-context callee expected loc))
                     (args (infer-arguments callee args))
                     (result (fresh-meta))
                     (then (unify-call (● callee type) args result loc))
                     (then (improve-types)))
                 (Pair (new Expr (term (App callee args)) (type result) (loc loc)) ck)))

    ;; Check each initializer with its declared field type, including the
    ;; expected record's generic arguments. Only evaluation order is novel;
    ;; the checked result uses the existing constructor.
    (define (infer-new (ck Checker) (callee Resolved) (fields (List Initializer))
                       (loc Loc) (expected (Option Type)))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((callee (infer callee)) (then (result-context callee expected loc)))
                 (match (● callee type)
                   ((T-Arrow params result _)
                    (threading ck ((fields (each (lambda (ck field)
                                                   (check-initializer ck field params))
                                                 fields))
                                   (then (improve-types)))
                               (Pair (lower-new callee fields result loc) ck)))
                   (_ (panic "internal error: record constructor is not a function")))))

    ;; An initializer whose value is checked.
    (record Initialized
      ((slot I64)
       (name String)
       (value Expr)))

    (define (check-initializer (ck Checker) (field Initializer) (params (List Type)))
      (→ (Pair Initialized Checker)) (! Compiler-Stop)
      (threading ck ((value (check-result (● field value) (list-ref params (● field slot)))))
                 (Pair (new Initialized (slot (● field slot)) (name (● field name)) (value value))
                       ck)))

    ;; Ordinary calls already evaluate arguments once, from left to right.
    ;; Bind only when placement order differs from that evaluation order.
    (define (lower-new (callee Expr) (fields (List Initialized)) (type Type) (loc Loc)) (→ Expr)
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
      (→ Checker) (! Compiler-Stop)
      (match (Pair (head ck (● callee type)) expected)
        ((Pair (T-Arrow _ (T-Con result args) _) (Some type))
         (match (head ck type)
           ((T-Con target _) (if (= target result)
                                 (unify ck type (T-Con result args) loc) ck))
           (_ ck)))
        (_ ck)))

    (define (infer-arguments (ck Checker) (callee Expr) (args (List Resolved)))
      (→ (Pair (List Expr) Checker)) (! Compiler-Stop)
      (match (head ck (● callee type))
        ((T-Arrow params _ _)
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
      (→ Checker) (! Compiler-Stop)
      (match (head ck callee-type)
        ((T-Arrow params callee-result row)
         (unless (= (length params) (length args))
           (compile-error loc
                          (string-append "expected "
                                         (i64->string (length params))
                                         " arguments, found "
                                         (i64->string (length args)))))
         (threading ck
                    ((then (include row (● ck ambient) loc)) (then (unify-arguments params args)))
                    (unify ck callee-result result loc)))
        ((T-Var _)
         (threading ck ((row (fresh-row loc)) (then (include row (● ck ambient) loc)))
                    (unify ck
                           callee-type
                           (T-Arrow (map (lambda (arg) (● arg type)) args) result row)
                           loc)))
        (other (compile-error loc (string-append "not a function: " (type->string other))))))

    (define (unify-arguments (ck Checker) (params (List Type)) (args (List Expr)))
      (→ Checker) (! Compiler-Stop)
      (fold-left (lambda (ck pair)
                   (fits ck (● pair first) (● (● pair second) type) (● (● pair second) loc)))
                 ck (zip params args)))

    ;; A function's own name is visible in its body, with a monomorphic type.

    (define (infer-let (ck Checker) (name String) (value Resolved) (body Resolved) (loc Loc))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((type (local-placeholder value))
                     (value (infer-let-value name type value))
                     (then (unify type (● value type) (● value loc)))
                     (body (within (lambda (inner) (infer (bind-local inner name type) body)))))
                 (Pair (new Expr (term (Let name value body)) (type (● body type)) (loc loc)) ck)))

    ;; Reserve a lambda's identity before checking recursive references.
    ;; Captures are resolved in the outer scope, never including itself.

    (define (local-placeholder (ck Checker) (value Resolved))
      (→ (Pair Type Checker))
      (! Compiler-Stop)
      (match (● value term)
        ((R-Ann inner type)
         (if (local-function? inner) (Pair type ck) (fresh-meta ck)))
        ((R-Lambda params _)
         (threading ck ((types (each (lambda (ck param) (fresh-meta ck)) params))
                        (result (fresh-meta)) (row (fresh-row (● value loc))))
                    (Pair (T-Arrow types result row) ck)))
        (_ (fresh-meta ck))))

    ;; A `let`'s own name is visible in its value only when the value is a
    ;; lambda, so a recursive local function can call itself.

    (define (infer-let-value (ck Checker) (name String) (type Type) (value Resolved))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (if (local-function? value)
          (within ck (lambda (inner) (check-value (bind-local inner name type) value type)))
          (infer ck value)))

    ;; Typed define headers wrap the lambda in an annotation. They retain
    ;; the same recursive scope as an unannotated local function.
    (define (local-function? (value Resolved)) (→ Bool)
      (match (● value term)
        ((R-Ann inner _) (local-function? inner))
        ((R-Lambda _ _) #t)
        (_ #f)))

    (define (infer-match (ck Checker)
                         (scrutinee Resolved)
                         (clauses (List Resolved-Clause))
                         (loc Loc))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((result (fresh-meta)))
                 (infer-match-at ck scrutinee clauses result loc)))

    (define (infer-match-at (ck Checker)
                            (scrutinee Resolved)
                            (clauses (List Resolved-Clause))
                            (result Type)
                            (loc Loc))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((scrutinee (infer scrutinee))
                     (clauses (each (lambda (ck clause)
                                      (infer-clause ck clause (● scrutinee type) result))
                                    clauses)))
                 (if (null? clauses)
                     (check-empty-match ck (● scrutinee type) loc)
                     (check-coverage ck (map (lambda (record) (● record pattern)) clauses) loc))
                 (Pair (new Expr (term (Match scrutinee clauses)) (type result) (loc loc)) ck)))

    ;; A match with no clauses is exhaustive only on a type with no cases,
    ;; which has no value to reach it with.

    (define (check-empty-match (ck Checker) (type Type) (loc Loc))
      (→ Unit)
      (! Compiler-Stop)
      (unless (match (head ck type)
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
                          (clause Resolved-Clause)
                          (scrutinee-type Type)
                          (result Type))
      (→ (Pair Clause Checker)) (! Compiler-Stop)
      (let ((body-loc (● (● clause body) loc)))
        (within ck
                (lambda (ck)
                  (threading ck
                             ((pattern (check-pattern (● clause pattern) scrutinee-type body-loc))
                              (body (check-result (● clause body) result)))
                             (Pair (new Clause (pattern pattern) (body body)) ck))))))

    ;; ---- Patterns ----

    ;; A pattern's typed form. The checker it hands back has learned the
    ;; pattern's types and binds its variables, for the clause body; names
    ;; are unique, so a constructor's fields bind into one scope in turn.

    (define (check-pattern (ck Checker) (pattern Resolved-Pattern) (type Type) (loc Loc))
      (→ (Pair Pattern Checker)) (! Compiler-Stop)
      (match pattern
        ((RP-Wild) (Pair (P-Wild type) ck))
        ((RP-Var name) (Pair (P-Var name type) (bind-local ck name type)))
        ((RP-Lit value)
         (threading ck ((literal (literal-type value loc))
                        (then (unify type literal loc)))
                    (Pair (P-Lit value type) ck)))
        ((RP-Con constructor args)
         (match (program-value (● ck program) constructor)
           ((Some (Constructor _ scheme))
            (threading ck ((use (instantiate scheme loc)))
                       (match (● use type)
                         ((T-Arrow fields result _)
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
                                     (Pair (P-Con constructor args type) ck)))
                         (_ (panic "internal error: a constructor is a function")))))
           (_
            (compile-error loc (string-append "not a constructor: " (short-name constructor))))))))

    ;; ---- Coverage ----

    ;; Maranget's usefulness test. A clause is redundant if it is not useful
    ;; after the clauses before it; a match is exhaustive if a wildcard is not
    ;; useful after all of them.

    (define (check-coverage (ck Checker) (patterns (List Pattern)) (loc Loc))
      (→ Unit)
      (! Compiler-Stop)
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
        ((H-Con name _) (match b ((H-Con other _) (= name other)) (_ #f)))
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

    ;; A selection is written, until its receiver's type is known, as a call
    ;; of `%field`, a name no program can write, which carries the hole the
    ;; selected field is recorded under. Its type says which call it is: of
    ;; one argument, it reads the field; of two, it writes it. Zonking names
    ;; the field's accessor or writer there, so no selection outlives
    ;; checking.

    (define (pending-field (hole I64) (type Type) (loc Loc)) (→ Expr)
      (new Expr (term (Var "%field" (Nil) (list (Ev-Hole hole)))) (type type) (loc loc)))

    (define (infer-field-read (ck Checker) (record Resolved) (label String) (loc Loc))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((record (infer record))
                     (projection (select-field record label loc)))
                 (let* ((field (● projection result))
                        (reader
                         (pending-field (● projection hole)
                                        (T-Fun (list (● record type)) field)
                                        loc)))
                   (Pair (new Expr (term (App reader (list record))) (type field) (loc loc)) ck))))

    ;; A write checks its value against the field's type.

    (define (infer-field-write (ck Checker)
                               (record Resolved)
                               (label String)
                               (value Resolved)
                               (loc Loc))
      (→ (Pair Expr Checker)) (! Compiler-Stop)
      (threading ck ((record (infer record))
                     (projection (select-field record label loc))
                     (value (check-result value (● projection result))))
                 (let* ((unit (T-Con "Unit" (Nil)))
                        (writer (pending-field (● projection hole)
                                               (T-Fun (list (● record type) (● projection result))
                                                      unit)
                                               loc)))
                   (Pair (new Expr (term (App writer (list record value))) (type unit) (loc loc))
                         ck))))

    (define (select-field (ck Checker) (record Expr) (label String) (loc Loc))
      (→ (Pair Projection Checker)) (! Compiler-Stop)
      (threading ck ((result (fresh-meta))
                     (hole (fresh-identity)))
                 (let ((projection (new Projection
                                     (record record)
                                     (label label)
                                     (result result)
                                     (hole hole)
                                     (loc loc))))
                   (Pair projection (improve-types (wait-for-field ck projection))))))

    ;; Until its receiver's type is known, a selection waits; once it reads
    ;; its field, it is ordinary inference and keeps nothing.

    (define (wait-for-field (ck Checker) (projection Projection)) (→ Checker)
      (Checker-waiting-set ck (Cons projection (● ck waiting))))

    ;; A selection whose receiver's type is now known reads its field;
    ;; one whose is not waits again.

    (define (improve-projection (ck Checker) (projection Projection))
      (→ Checker)
      (! Compiler-Stop)
      (match (resolve-projection ck (● projection record) (● projection label) (● projection loc))
        ((None) (wait-for-field ck projection))
        ((Some slot)
         (threading ck ((then (unify (● projection result) (● slot type) (● projection loc))))
                    (with-projection ck (● projection hole) slot)))))

    (define (with-projection (ck Checker) (hole I64) (slot Slot)) (→ Checker)
      (Checker-solution-set ck
                            (Solution-projections-set (solution ck)
                                                      (int-table-set (● (solution ck) projections)
                                                                     hole
                                                                     slot))))

    (define (unresolved-field (projection Projection)) (→ Unit) (! Compiler-Stop)
      (compile-error (● projection loc)
                     (string-append "field " (● projection label)
                                    " requires a known record type; annotate the receiver")))

    ;; Each label selects one stored field of the current nominal object.
    (define (resolve-projection (ck Checker) (record Expr) (label String) (loc Loc))
      (→ (Option Slot)) (! Compiler-Stop)
      (let ((owner (resolve-type (solution ck) (head ck (● record type)))))
        (match owner
          ((T-Var _) (None))
          ((T-Con _ _) (if (undecided? ck owner) (None) (projection-slot ck owner label loc)))
          (_ (compile-error loc (string-append "field " label
                                               " requires a known record type, found "
                                               (type->string owner)))))))

    (define (projection-slot (ck Checker) (owner Type) (label String) (loc Loc))
      (→ (Option Slot)) (! Compiler-Stop)
      (match owner
        ((T-Con name args)
         (match (table-ref (● (● ck program) types) name)
           ((Some data)
            (let ((case (match (record-case data)
                          ((Some case) case)
                          ((None)
                           (compile-error loc
                                          "field selection requires a record; match an enum's cases")))))
              (match (list-index (lambda (field) (= label (● field name))) (● case fields))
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
    ;; defaulting. Rows are solved after defaulting and before classes, so
    ;; a constraint sees each function type's row.

    (define (solve-wanted (ck Checker)) (→ Checker) (! Compiler-Stop)
      (let ((wanted (reverse (● ck wanted))))
        (threading ck ((then (improve-types))
                       (then (default-literals wanted #t))
                       (then (default-literals wanted #f))
                       (then (improve-types)))
                   (for-each unresolved-field (reverse (● ck waiting)))
                   (for-each (lambda (equation) (unresolved-equation ck equation))
                             (reverse (● ck postponed)))
                   (let ((ck (solve-rows ck)))
                     (for-each (lambda (want)
                                 (match want
                                   ((Want-Literal value type loc) (check-literal ck value type loc))
                                   (_ (unit))))
                               wanted)
                     (fold-left solve-wanted-class ck wanted)))))

    (define (solve-wanted-class (ck Checker) (want Wanted)) (→ Checker) (! Compiler-Stop)
      (match want
        ((Want-Class constraint hole givens loc)
         (resumed ck (solve-class ck constraint hole givens loc)))
        (_ ck)))

    (define (default-literals (ck Checker) (wanted (List Wanted)) (float? Bool))
      (→ Checker) (! Compiler-Stop)
      (fold-left (lambda (ck want) (default-literal ck want float?)) ck wanted))

    (define (default-literal (ck Checker) (want Wanted) (float? Bool))
      (→ Checker)
      (! Compiler-Stop)
      (match want
        ((Want-Literal value type loc)
         (if (and (float-literal? value float?) (meta? (head ck type)))
             (unify ck (T-Con (if float? "F64" "I64") (Nil)) type loc)
             ck))
        (_ ck)))

    (define (float-literal? (value Datum) (float? Bool)) (→ Bool)
      (match value
        ((D-Float _) float?)
        (_ (not float?))))

    (define (check-literal (ck Checker) (value Datum) (type Type) (loc Loc))
      (→ Unit)
      (! Compiler-Stop)
      (match (head ck type)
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
        ((D-Float _) (or (= type "F32") (= type "F64")))
        (_ #f)))

    (define (solve-class (ck Checker)
                         (constraint Constraint)
                         (hole I64)
                         (givens (List Constraint))
                         (loc Loc))
      (→ Checker) (! Compiler-Stop)
      (match (find-evidence ck constraint givens loc)
        ((Some (Pair evidence ck)) (with-evidence ck hole evidence))
        ((None) (compile-error loc (ambiguous-constraint ck constraint)))))

    (define (with-evidence (ck Checker) (hole I64) (evidence Evidence)) (→ Checker)
      (Checker-solution-set ck
                            (Solution-evidence-set (solution ck)
                                                   (int-table-set (● (solution ck) evidence)
                                                                  hole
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

    (define (improve-types (ck Checker)) (→ Checker) (! Compiler-Stop)
      (let* ((waiting (● ck waiting)) (postponed (● ck postponed))
             (ck (fold-left improve-projection (Checker-waiting-set ck (Nil)) (reverse waiting)))
             (ck (fold-left retry-equation (Checker-postponed-set ck (Nil)) (reverse postponed))))
        (if (and (= (length (● ck waiting)) (length waiting))
                 (= (length (● ck postponed)) (length postponed)))
            ck
            (improve-types ck))))

    ;; Evidence from the enclosing definition's requirements, or from the
    ;; unique instance whose head matches. None while the types are ambiguous.

    (define (find-evidence (ck Checker) (constraint Constraint) (givens (List Constraint))
                           (loc Loc))
      (→ (Option (Pair Evidence Checker))) (! Compiler-Stop)
      (let ((types (map (lambda (type)
                          (normalize (● ck program) (resolve-type (solution ck) type)))
                        (● constraint types))))
        (if (any? (lambda (type) (has-meta? (solution ck) type)) types) (None)
            (match (given-evidence (● constraint class) types givens)
              ((Some evidence) (Some (Pair evidence ck)))
              ((None) (Some (instance-evidence ck (● constraint class) types givens loc)))))))

    (define (given-evidence (class String) (types (List Type)) (givens (List Constraint)))
      (→ (Option Evidence))
      (match (list-index (lambda (given)
                           (and (= class (● given class))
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
      (→ (Pair Evidence Checker)) (! Compiler-Stop)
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
            (Pair (Ev-Instance (● instance name) (applied-types instance bindings) subs)
                  (Checker-resolving-set inner (● ck resolving))))))))

    (define (enter-instance (ck Checker) (goal Constraint) (loc Loc))
      (→ Checker)
      (! Compiler-Stop)
      (when (or (>= (length (● ck resolving)) 128)
                (any? (lambda (other)
                        (and (= (● goal class) (● other class))
                             (types=? (● goal types) (● other types))))
                      (● ck resolving)))
        (compile-error loc "instance requirements do not terminate"))
      (Checker-resolving-set ck (Cons goal (● ck resolving))))

    ;; The instance whose head matches a constraint's types, and what that
    ;; binds its variables to. No two instances of a class match the same
    ;; types.

    (define (matching-instance (ck Checker) (class String) (types (List Type)) (loc Loc))
      (→ (Pair Instance Substitution)) (! Compiler-Stop)
      (let loop ((instances (class-instances (● ck program) class)))
        (match instances
          ((Nil)
           (compile-error loc (string-append "no instance for " (constraint->string class types))))
          ((Cons instance rest)
           (match (match-types (● instance vars) (● instance types) types (Nil))
             ((Some bindings) (Pair instance bindings))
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
      (→ (Pair Evidence Checker)) (! Compiler-Stop)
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
        ((T-Row labels tail)
         (any? (lambda (part) (has-meta? solution part)) (row-types labels tail)))
        ((T-Arrow params result row)
         (or (any? (lambda (param) (has-meta? solution param)) params)
             (has-meta? solution result)
             (has-meta? solution row)))
        (_ #f)))

    ;; ---- Row solutions ----

    ;; Once a definition is checked, each row metavariable is its bound:
    ;; its labels, sorted, and its row variable as the tail. Then each
    ;; refusal is reported with all that its row holds and its target does
    ;; not allow, which only now is known, in source order.

    (define (solve-rows (ck Checker)) (→ Checker) (! Compiler-Stop)
      (let ((ck (with-row-solutions ck)))
        (fail-if-found (row-diagnostics ck))
        ck))

    (define (with-row-solutions (ck Checker)) (→ Checker)
      (fold-left (lambda (ck id) (bind-solved ck (T-Var id) (row-solution (bound-of ck id))))
                 ck
                 (● ck row-metas)))

    (define (row-solution (bound Bound)) (→ Type)
      (T-Row (label-union (Nil) (filter label? (● bound holds)))
             (match (held-variables bound)
               ((Cons name _) (Some (T-Rigid name)))
               ((Nil) (None)))))

    (define (held-variables (bound Bound)) (→ (List String))
      (list-sort < (map type->string (filter (lambda (atom) (not (label? atom))) (● bound holds)))))

    ;; What the solved rows refuse, each place once, in source order.

    (define (row-diagnostics (ck Checker)) (→ (List Source-Diagnostic))
      (delete-duplicates (lambda (a b)
                           (and (loc=? (● a loc) (● b loc)) (= (● a message) (● b message))))
                         (list-sort (lambda (a b) (loc<? (● a loc) (● b loc)))
                                    (append (refusal-diagnostics ck) (variable-diagnostics ck)))))

    ;; A row has one tail, so a bound that holds two row variables is no
    ;; row; one row variable for both is what a signature can say.

    (define (variable-diagnostics (ck Checker)) (→ (List Source-Diagnostic))
      (concatenate (map (lambda (id) (two-variables (bound-of ck id))) (● ck row-metas))))

    (define (two-variables (bound Bound)) (→ (List Source-Diagnostic))
      (let ((names (held-variables bound)))
        (if (< (length names) 2)
            (Nil)
            (list (new Source-Diagnostic
                    (loc (● bound loc))
                    (message (string-append "a row holds one row variable, and this needs "
                                            (string-join names " and ")
                                            ": write one row variable for both")))))))

    ;; A refusal names the atoms its row holds that its target does not
    ;; allow. Refusals at one place are one.

    (define (refusal-diagnostics (ck Checker)) (→ (List Source-Diagnostic))
      (map (lambda (refused)
             (new Source-Diagnostic
               (loc (● refused first))
               (message (string-append "this performs effects its context does not allow:"
                                       (types->string (printed-atoms (● refused second)))))))
           (fold-left (lambda (found refusal)
                        (with-refused found (● refusal loc) (disallowed ck refusal)))
                      (Nil)
                      (● ck refused))))

    (define (with-refused (found (List (Pair Loc (List Type)))) (loc Loc) (atoms (List Type)))
      (→ (List (Pair Loc (List Type))))
      (match found
        ((Nil) (list (Pair loc atoms)))
        ((Cons (Pair at held) rest)
         (if (loc=? at loc)
             (Cons (Pair at (append held atoms)) rest)
             (Cons (Pair at held) (with-refused rest loc atoms))))))

    (define (disallowed (ck Checker) (refusal Refusal)) (→ (List Type))
      (let ((allowed (solved-atoms ck (● refusal target))))
        (filter (lambda (atom)
                  (not (or (any? (lambda (held) (type=? held atom)) allowed)
                           (implied? atom allowed))))
                (solved-atoms ck (● refusal source)))))

    (define (solved-atoms (ck Checker) (row Type)) (→ (List Type))
      (let ((parts (row-parts (solution ck) row)))
        (map (lambda (atom) (resolve-type (solution ck) atom))
             (row-types (● parts labels) (● parts tail)))))

    ;; Labels sorted, each once, then row variables.

    (define (printed-atoms (atoms (List Type))) (→ (List Type))
      (append (label-union (Nil) (filter label? atoms))
              (delete-duplicates type=? (filter (lambda (atom) (not (label? atom))) atoms))))

    (define (loc<? (a Loc) (b Loc)) (→ Bool)
      (cond ((not (= (● a file) (● b file))) (< (● a file) (● b file)))
            ((not (= (● a line) (● b line))) (< (● a line) (● b line)))
            (else (< (● a column) (● b column)))))

    (define (loc=? (a Loc) (b Loc)) (→ Bool)
      (and (not (loc<? a b)) (not (loc<? b a))))

    ;; ---- Zonking ----

    ;; Replaces solved metavariables and keeps unsolved ones.

    (define (resolve-type (solution Solution) (type Type)) (→ Type)
      (let ((type (prune solution type)))
        (match type
          ((T-Con name args) (T-Con name (map (lambda (arg) (resolve-type solution arg)) args)))
          ((T-Row _ _) (zonk-row solution type resolve-type))
          ((T-Arrow params result row)
           (T-Arrow (map (lambda (param) (resolve-type solution param)) params)
                    (resolve-type solution result) (resolve-type solution row)))
          (_ type))))

    ;; Replaces solved metavariables. An unsolved type defaults to Unit;
    ;; nothing observable depends on it.

    (define (zonk (solution Solution) (type Type)) (→ Type)
      (let ((type (prune solution type)))
        (match type
          ((T-Var _) (T-Con "Unit" (Nil)))
          ((T-Con name args) (T-Con name (map (lambda (arg) (zonk solution arg)) args)))
          ((T-Row _ _) (zonk-row solution type zonk))
          ((T-Arrow params result row)
           (T-Arrow (map (lambda (param) (zonk solution param)) params)
                    (zonk solution result) (zonk-row solution row zonk)))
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

    (define (selected-slot (solution Solution) (hole I64)) (→ Slot)
      (match (int-table-ref (● solution projections) hole)
        ((Some slot) slot)
        ((None) (panic "internal error: unsolved field selection"))))

    ;; What a pending selection was a call of: the accessor that reads its
    ;; field, or the writer that writes it, at the record type's arguments.

    (define (selected-field (solution Solution) (hole I64) (type Type)) (→ Term)
      (let ((slot (selected-slot solution hole)))
        (Var ((match type
                ((T-Arrow (Cons _ (Nil)) _ _) accessor-name)
                (_ writer-name))
              (● slot case)
              (● slot index))
             (map (lambda (type) (zonk solution type)) (● slot args))
             (Nil))))

    (define (zonk-expr (solution Solution) (expr Expr)) (→ Expr)
      (new Expr (term (match (● expr term)
                        ((Var "%field" _ (Cons (Ev-Hole hole) (Nil)))
                         (selected-field solution hole (● expr type)))
                        ((Var name types evidence)
                         (Var name
                              (map (lambda (type) (zonk solution type)) types)
                              (map (lambda (e) (zonk-evidence solution e)) evidence)))
                        ((Match scrutinee clauses)
                         (Match (zonk-expr solution scrutinee)
                                (map (lambda (clause)
                                       (new Clause
                                         (pattern (zonk-pattern solution (● clause pattern)))
                                         (body (zonk-expr solution (● clause body)))))
                                     clauses)))
                        (term (with-children term
                                             (map (lambda (child) (zonk-expr solution child))
                                                  (expr-children expr))))))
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

    (define (check-definition (program Program) (name String) (value Resolved))
      (→ Expr)
      (! Compiler-Stop)
      (match (global-scheme program name)
        ((Some scheme)
         (let ((ck (Checker-origin-set (with-givens (new-checker program) scheme) (● value loc))))
           (threading ck ((then (want-closed-requirements scheme (● value loc)))
                          (checked (check-result value (● scheme type)))
                          (then (solve-wanted)))
                      (let ((typed (zonk-expr (solution ck) checked)))
                        (fail-if-found (dropped-results (Nil) typed))
                        (when (and (immutable-program? program) (string-prefix? "main:" name))
                          (check-data-writes program name typed))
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
           (waiting (Nil))
           (postponed (Nil))
           (bounds (empty-int-table))
           (row-metas (Nil))
           (refused (Nil))
           (ambient empty-row)
           (origin (new Loc (file "") (line 0) (column 0)))))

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

    ;; The host supplies I/O services and drives the scheduler. Each other
    ;; effect must have a handler before a call crosses a host entry.
    (define (host-allows (row Type) (loc Loc)) (→ Unit) (! Compiler-Stop)
      (let* ((parts (row-parts empty-solution row))
             (missing (row-types (filter (lambda (label)
                                           (not (member? (label-name label)
                                                         (list "IO" "Mut" "Suspend"))))
                                         (● parts labels))
                                 (● parts tail))))
        (unless (null? missing)
          (compile-error loc
                         (string-append "unhandled effects at host entry:"
                                        (types->string missing))))))

    ;; What the host calls is `start`, which runs main as the first task of
    ;; the host's scheduler. Main's parameters are capabilities its target
    ;; provides, which `start` supplies; a main that is its own start has
    ;; no target to ask.

    (define (check-entry (program Program) (name String) (start String) (loc Loc))
      (→ Unit)
      (! Compiler-Stop)
      (match (global-scheme program name)
        ((Some (Scheme (Nil) (Nil) (T-Arrow params (T-Con "Unit" (Nil)) row)))
         (host-allows row loc)
         (when (and (= name start) (not (null? params)))
           (compile-error loc "main asks for capabilities, and this build has no target")))
        ;; A target's `finish` takes what a main of this kind answers.
        ((Some (Scheme (Nil)
                       (Nil)
                       (T-Arrow _
                                (T-Con "snail.core.base:Result" (Cons (T-Con "Unit" (Nil)) _))
                                row)))
         (host-allows row loc)
         (when (= name start)
           (compile-error loc "main answers a Result, and this build has no target")))
        ((Some (Scheme (Nil) (Nil) _))
         (compile-error loc "main must be a function returning Unit or a Result of Unit"))
        (_ (compile-error loc "main must be a monomorphic function returning Unit"))))

    ;; The host may retain values, holding managed references opaquely. The
    ;; trusted host respects `snail-scheme` types. What is exposed is a
    ;; definition's code: a foreign function or a constructor has none.

    (define (check-exposed (program Program) (name String) (loc Loc))
      (→ Unit)
      (! Compiler-Stop)
      (match (program-value program name)
        ((Some (Defined (Scheme (Nil) (Nil) (T-Arrow _ _ row)))) (host-allows row loc))
        ((Some (Defined _))
         (compile-error loc "an exposed function must be a monomorphic function"))
        (_ (compile-error loc "an exposed function must be defined"))))

    ;; ---- Programs ----

    ;; Each item is checked on its own, and one that fails stops nothing
    ;; else: a definition's users need only its stated type. So one compile
    ;; reports what every item found, in program order, and a program with
    ;; none is typed.

    (define (check-program (program Program)) (→ Typed) (! Compiler-Stop Suspend)
      (let ((checked (map (lambda (item) (recovering (lambda () (check-item program item))))
                          (program-items program))))
        (fail-if-found (concatenate (map item-diagnostics checked)))
        (new Typed (program program) (items (map checked-item checked)))))

    (define (check-item (program Program) (item (Item Resolved)))
      (→ (Item Expr))
      (! Compiler-Stop)
      (match item
        ((Define name value) (Define name (check-definition program name value)))
        ((Expose name symbol loc)
         (check-exposed program name loc)
         (Expose name symbol loc))
        ((Entry name start loc)
         (check-entry program name start loc)
         (Entry name start loc))))

    (define (item-diagnostics (checked (Result (Item Expr) Diagnostics)))
      (→ (List Source-Diagnostic))
      (match checked
        ((Ok _) (Nil))
        ((Err found) (diagnostics->list found))))

    (define (checked-item (checked (Result (Item Expr) Diagnostics))) (→ (Item Expr))
      (match checked
        ((Ok item) item)
        ((Err _) (panic "internal error: a failed item outlived its diagnostics"))))

    ;; ---- Immutable programs ----

    ;; Check source writes before introducing any private backend stores.
    ;; An imported callback or method is a definition here too. Checking a
    ;; primitive as a value also catches a renamed or first-class writer.
    (define (check-data-writes (program Program) (owner String) (expr Expr))
      (→ Unit)
      (! Compiler-Stop)
      (match (● expr term)
        ((Var name _ _)
         (cond ((or (= name "prim:array-set!") (= name "prim:array-copy!"))
                (compile-error (● expr loc) (string-append "immutable data: " owner
                                                           " uses a destructive array operation")))
               ((string-prefix? "%set:" name)
                (match (program-value program name)
                  ((Some (Writer case _ _))
                   (unless (runtime-state? owner (● case type))
                     (compile-error (● expr loc) (string-append "immutable data: " owner
                                                                " writes " (● case type)))))
                  (_ (panic "internal error: expected a field writer"))))
               (else (unit))))
        (_ (for-each (lambda (child) (check-data-writes program owner child))
                     (expr-children expr)))))

    ;; The runtime owns the state of its ports, schedulers and streams. A
    ;; writer can touch only a record belonging to its own runtime library.
    ;; The program updates ordinary records and arrays by replacement.
    (define (runtime-state? (owner String) (type String)) (→ Bool)
      (and (member? type (list "snail.core.task:Queues" "snail.core.task:Task-Identity"
                               "snail.core.io:Input-Position" "snail.core.io:Output-Chunks"
                               "snail.core.io:Read-Buffer"
                               "snail.runtime.channel:Pipe" "snail.runtime.channel:Position"))
           (match (string-index type #\:)
             ((Some end) (string-prefix? (substring type 0 (+ end 1)) owner))
             ((None) #f))))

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
      ;; Rows are solved by inclusion; whole programs exercise the rest, in
      ;; tests/programs.
      (define test-check
        (lambda ()
          (test-unification)
          (test-inclusion)
          (test-inclusion-order)
          (test-label-arguments)
          (test-io-implies-mut)
          (test-row-variables)
          (test-widening)))

      (define here (→ Loc) (new Loc (file "test") (line 1) (column 1)))

      (define (test-unification) (→ Unit)
        (let* ((i64 (T-Con "I64" (Nil)))
               (made (fresh-meta (new-checker empty-program)))
               (meta (● made first))
               (ck (● made second))
               (unified (unify? ck (T-Fun (list meta) i64) (T-Fun (list i64) i64) here)))
          (expect (● unified first) #t)
          (expect (type->string (resolve-type (solution (● unified second)) meta)) "I64")
          (expect (● (unify? ck (T-Fun (list i64) i64) (T-Fun (list i64 i64) i64) here) first) #f)
          (expect (● (unify? ck meta (T-Fun (list meta) i64) here) first) #f)))

      ;; A checker with `count` open rows, each of a metavariable of its own.

      (define (open-rows (count I64)) (→ (Pair (List Type) Checker))
        (each (new-checker empty-program) (lambda (ck index) (fresh-row ck here)) (iota count)))

      (define (closed (names (List String))) (→ Type)
        (T-Row (label-union (Nil) (map (lambda (name) (T-Con name (Nil))) names)) (None)))

      (define (includes (ck Checker) (inclusions (List (Pair Type Type)))) (→ Checker)
        (fold-left (lambda (ck pair) (include ck (● pair first) (● pair second) here))
                   ck
                   inclusions))

      ;; What a row is once the rows are solved, as a person reads it.

      (define (shown (ck Checker) (row Type)) (→ String)
        (types->string (solved-atoms (with-row-solutions ck) row)))

      (define (messages (ck Checker)) (→ (List String))
        (map (lambda (found) (● found message)) (row-diagnostics (with-row-solutions ck))))

      ;; An atom a metavariable gains moves to each row it is included in,
      ;; whichever came first; a closed row refuses what it does not hold,
      ;; and the refusal names all of the row's labels it does not allow.

      (define (test-inclusion) (→ Unit)
        (match (open-rows 1)
          ((Pair (Cons a (Nil)) ck)
           (let ((ck (includes ck (list (Pair a (closed (list "IO")))
                                        (Pair (closed (list "IO")) a)
                                        (Pair (closed (list "Ask" "Tell")) a)))))
             (expect (shown ck a) " Ask IO Tell")
             (expect (messages ck)
                     (list "this performs effects its context does not allow: Ask Tell"))))
          (_ (panic "one row"))))

      ;; The same inclusions in either order solve every row alike.

      (define (test-inclusion-order) (→ Unit)
        (match (open-rows 4)
          ((Pair (Cons a (Cons b (Cons c (Cons d (Nil))))) ck)
           (let ((inclusions (list (Pair a b)
                                   (Pair (closed (list "Ask")) a)
                                   (Pair b c)
                                   (Pair (T-Row (Nil) (Some (T-Rigid "E"))) b)
                                   (Pair c (T-Row (list (T-Con "Ask" (Nil)) (T-Con "IO" (Nil)))
                                                  (Some d))))))
             (for-each (lambda (ck)
                         (expect (map (lambda (row) (shown ck row)) (list a b c d))
                                 (list " Ask" " Ask E" " Ask E" " E"))
                         (expect (messages ck) (Nil)))
                       (list (includes ck inclusions) (includes ck (reverse inclusions))))))
          (_ (panic "four rows"))))

      ;; Labels of one name are one label: an inclusion unifies their
      ;; arguments, and refuses arguments that differ.

      (define (test-label-arguments) (→ Unit)
        (match (open-rows 1)
          ((Pair (Cons a (Nil)) ck)
           (match (fresh-meta ck)
             ((Pair t ck)
              (let* ((yield (lambda (type) (T-Con "Yield" (list type))))
                     (i64 (T-Con "I64" (Nil)))
                     (inclusions (list (Pair (T-Row (list (yield t)) (None)) a)
                                       (Pair a (T-Row (list (yield i64)) (None)))))
                     (refused (includes ck (list (Pair (T-Row (list (yield (T-Con "String" (Nil))))
                                                              (None))
                                                       (T-Row (list (yield i64)) (None)))))))
                (for-each (lambda (ck)
                            (expect (type->string (resolve-type (solution ck) t)) "I64")
                            (expect (shown ck a) " (Yield I64)"))
                          (list (includes ck inclusions) (includes ck (reverse inclusions))))
                (expect (messages refused)
                        (list
                         "this performs effects its context does not allow: (Yield String)"))))))
          (_ (panic "one row"))))

      ;; `IO` implies `Mut`: a row that holds `IO` allows `Mut` and lists
      ;; only `IO`.

      (define (test-io-implies-mut) (→ Unit)
        (match (open-rows 1)
          ((Pair (Cons a (Nil)) ck)
           (expect (messages (includes ck (list (Pair (closed (list "Mut")) (closed (list "IO"))))))
                   (Nil))
           (expect (messages (includes ck (list (Pair (closed (list "IO")) (closed (list "Mut"))))))
                   (list "this performs effects its context does not allow: IO"))
           (expect
            (shown (includes ck (list (Pair (closed (list "Mut")) a) (Pair (closed (list "IO")) a)))
                   a)
            " IO")
           (expect (types->string (label-union (Nil) (list (T-Con "Mut" (Nil)) (T-Con "IO" (Nil)))))
                   " IO"))
          (_ (panic "one row"))))

      ;; A row ends in one row variable: a row that holds two has no
      ;; solution, and one with another variable refuses it. Rows that
      ;; must be equal include each other.

      (define (test-row-variables) (→ Unit)
        (match (open-rows 2)
          ((Pair (Cons a (Cons b (Nil))) ck)
           (let ((rigid (lambda (name) (T-Row (Nil) (Some (T-Rigid name))))))
             (expect (messages (includes ck (list (Pair (rigid "E") a) (Pair (rigid "F") a))))
                     (list
                      "a row holds one row variable, and this needs E and F: write one row variable for both"))
             (expect (messages (includes ck (list (Pair (rigid "E") (rigid "F")))))
                     (list "this performs effects its context does not allow: E"))
             (let ((ck (includes (unify-rows ck a (T-Row (list (T-Con "IO" (Nil))) (Some b)) here)
                                 (list (Pair (closed (list "Ask")) b)))))
               (expect (shown ck a) " Ask IO")
               (expect (shown ck b) " Ask"))))
          (_ (panic "two rows"))))

      ;; A function value that fits a type not yet known gives it a row of
      ;; its own, so a later value that performs more fits it too.

      (define (test-widening) (→ Unit)
        (match (fresh-meta (new-checker empty-program))
          ((Pair t ck)
           (let* ((unit (T-Con "Unit" (Nil)))
                  (ck (fits ck t (T-Arrow (Nil) unit (closed (list "Ask"))) here))
                  (ck (fits ck t (T-Arrow (Nil) unit (closed (list "IO"))) here)))
             (expect (type->string (resolve-type (solution (with-row-solutions ck)) t))
                     "(Fn → Unit ! Ask IO)")))))))
   (else)))

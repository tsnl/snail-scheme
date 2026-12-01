;; Preparation makes concrete definitions from checked source, and marks in
;; them each call a suspension may return through.
;;
;; From a program's entry and exposures, each definition reached is copied
;; once for each set of types it is used at ("Specialization state" to
;; "Roots"), and each copy's name is reserved before its body is visited,
;; so recursion ends. Emission receives the copies' types as fixed
;; declarations.
;;
;; A suspension unwinds as a yield: `suspend` or `abort` records it and
;; returns, and each call between it and its `with-prompt` returns after
;; it, so nothing
;; may run after a call that may yield before the backend has tested for
;; the yield. No type says which calls those are, so the pass finds out
;; ("Suspensions"): what each definition's call may suspend to, what a
;; call through each of a definition's parameters may, and what a call of
;; any other function value of each type may. A call that may yield
;; stays where it is when its value flows straight out of a function or a
;; let's value; anywhere else, a let names it, with the rest of the
;; expression as the let's body, and names first each operand that runs
;; before it, so those still run first. The backend tests for a yield after
;; each marked binding. Preparation outlines its resume routine with a typed
;; parameter and the locals it needs after the call.
(define-library (snail shell compiler prepare)
  (export
   Prepared
   Declarations
   prepare-program)
  (import
   (snail core base)
   (snail core table)
   (snail shell compiler read)
   (snail shell compiler core)
   (snail shell compiler check))
  (begin

    ;; ---- Prepared code ----

    ;; Fixed declarations and concrete function bodies consumed by emission,
    ;; with what each call may suspend to.
    (record Prepared
      ((declarations Declarations)
       (quiet Bool)
       (definitions (List Definition))
       (entry (Option String))
       (exposed (List (Item Expr)))))

    ;; The whole reachable graph is specialized before any body is read, so
    ;; the suspensions are those of a closed graph. Lowering then rewrites
    ;; each body on its own. The program's entry and exposures name copies.

    (define (prepare-program (typed Typed)) (→ Prepared) (! Compiler-Stop)
      (let* ((items (● typed items))
             (specialized (specialize typed items))
             (definitions (● specialized definitions))
             (suspensions (program-suspensions (● specialized declarations) definitions)))
        (when (immutable-program? (● typed program))
          (for-each (lambda (d)
                      (check-data-writes (● typed program) (● d name) (● d value)))
                    definitions))
        (new Prepared
          (declarations (● specialized declarations))
          (quiet (● suspensions quiet))
          (definitions (map (lambda (definition) (control-definition suspensions definition))
                            definitions))
          (entry (match (find (lambda (item) (match item ((Entry _ _ _) #t) (_ #f))) items)
                   ((Some (Entry _ start _)) (Some start))
                   (_ (None))))
          (exposed (filter (lambda (item) (match item ((Expose _ _ _) #t) (_ #f))) items)))))

    ;; ---- Specialization state ----

    ;; The checked program copies are made from, with its instances and
    ;; its definitions' bodies by name.
    (record Source
      ((typed Typed)
       (instances (Table Instance))
       (definitions (Table Expr))))

    (define (checked-source (typed Typed)) (→ Source)
      (let ((instances (fold-left (lambda (table instance)
                                    (table-set table (● instance name) instance))
                                  (empty-table)
                                  (concatenate
                                   (table-values (● (● typed program) instances))))))
        (new Source
          (typed typed)
          (instances instances)
          (definitions (item-definitions (● typed items))))))

    ;; A frozen view of executable definitions: each specialized name's
    ;; type. It holds no source bodies or pending requests, so an emitter
    ;; cannot specialize.
    (record Declarations
      ((program Program)
       (types (Table Type))))

    ;; What specialization answers: the copies, in the order they were
    ;; made, and their declarations.
    (record Specialized
      ((definitions (List Definition))
       (declarations Declarations)))

    ;; `types` holds every reserved name's type, and `worklist` the copies
    ;; still to make, the newest first, at most 65536 in all.
    (record State
      ((input Source)
       (types (Table Type))
       (remaining I64)
       (worklist (List Recipe))))

    ;; A copy to make: `source` at `types`, with `evidence` for its
    ;; requirements, named `name`.
    (record Recipe
      ((name String)
       (source String)
       (types (List Type))
       (evidence (List Evidence))))

    ;; The types and evidence that replace a definition's quantified variables
    ;; and requirements while it is copied.
    (record Instantiation
      ((vars Substitution)
       (evidence (List Evidence))
       (program Program)))

    (define (specialization-program (state State)) (→ Program)
      (● (● (● state input) typed) program))

    (define (definition (state State) (name String)) (→ Expr)
      (match (table-ref (● (● state input) definitions) name)
        ((Some value) value)
        ((None) (panic (string-append "internal error: no definition " name)))))

    (define (scheme-of (state State) (name String)) (→ Scheme)
      (match (program-value (specialization-program state) name)
        ((Some value) (value-scheme value))
        ((None) (panic (string-append "internal error: no scheme for " name)))))

    ;; ---- Requests ----

    ;; The specialized name, queueing the copy the first time. Under coherent
    ;; instances the types determine the evidence.

    (define (request (state State) (name String) (types (List Type)) (evidence (List Evidence)))
      (→ (Pair String State))
      (let ((spec (if (null? types)
                      name
                      (string-append name "<" (string-join (map spec-key types) ",") ">"))))
        (Pair spec (if (table-contains? (● state types) spec)
                       state
                       (reserve state
                                (new Recipe (name spec) (source name) (types types)
                                     (evidence evidence)))))))

    ;; Reserving a name is what adds its copy to the worklist.

    (define (reserve (state State) (recipe Recipe)) (→ State)
      (when (= (● state remaining) 0)
        (panic "compilation exceeds the limit of 65536 specialized definitions"))
      (let ((type
             (ground (instantiation state recipe) (● (definition state (● recipe source)) type))))
        (new State (input (● state input))
             (types (table-set (● state types) (● recipe name) type))
             (remaining (- (● state remaining) 1))
             (worklist (Cons recipe (● state worklist))))))

    (define (requested (state State) (name String)) (→ State)
      (● (request state name (Nil) (Nil)) second))

    (define (instantiation (state State) (recipe Recipe)) (→ Instantiation)
      (new Instantiation (vars (zip (● (scheme-of state (● recipe source)) vars) (● recipe types)))
           (evidence (● recipe evidence))
           (program (specialization-program state))))

    ;; Copies are made one at a time from the worklist. A copy reserves the
    ;; names it calls; it never copies them itself, so each recipe is made
    ;; exactly once.

    (define (complete (state State)) (→ (Pair (List Definition) State)) (! Compiler-Stop)
      (let loop ((state state) (items (Nil)))
        (match (● state worklist)
          ((Cons recipe rest)
           (threading state ((then (State-worklist-set rest))
                             (value (copy-expr (instantiation state recipe)
                                               (definition state (● recipe source)))))
                      (loop state
                            (Cons (new Definition (name (● recipe name)) (value value)) items))))
          ((Nil) (Pair (reverse items) state)))))

    ;; ---- Copying ----

    ;; A copy is of ground types: its definition's, with the copy's types
    ;; for its variables.

    ;; A copy's types are concrete, so each associated type in them is what
    ;; its instance says (core.sld, "Associated types").

    (define (ground (inst Instantiation) (type Type)) (→ Type)
      (normalize (● inst program) (substitute (● inst vars) type)))

    ;; A specialization's name keys its types, as `type-key` does.

    (define (spec-key (type Type)) (→ String)
      (require-type-capacity type)
      (type-key type))

    (define (ground-evidence (inst Instantiation) (evidence Evidence)) (→ Evidence)
      (match evidence
        ((Ev-Param index) (list-ref (● inst evidence) index))
        ((Ev-Instance instance types subs)
         (Ev-Instance instance
                      (map (lambda (type) (ground inst type)) types)
                      (map (lambda (sub) (ground-evidence inst sub)) subs)))
        ((Ev-Hole _) (panic "internal error: unsolved evidence"))))

    (define (copy-expr (state State) (inst Instantiation) (expr Expr))
      (→ (Pair Expr State))
      (! Compiler-Stop)
      (threading state ((copied (copy-term inst expr)))
                 (Pair
                  (new Expr (term copied) (type (ground inst (● expr type))) (loc (● expr loc)))
                  state)))

    ;; A copy requests the specializations it references, so the copies of
    ;; sibling terms are steps in the order they are written. A reference
    ;; and a match's patterns hold types; every other term is its children.

    (define (copy-term (state State) (inst Instantiation) (expr Expr))
      (→ (Pair Term State))
      (! Compiler-Stop)
      (match (● expr term)
        ((Var name types evidence)
         (reference state
                    name
                    (map (lambda (type) (ground inst type)) types)
                    (map (lambda (evidence) (ground-evidence inst evidence)) evidence)))
        ((Match scrutinee clauses)
         (threading state ((scrutinee (copy-expr inst scrutinee))
                           (clauses (each (lambda (state clause) (copy-clause state inst clause))
                                          clauses)))
                    (Pair (Match scrutinee clauses) state)))
        (term
         (threading state
                    ((children (each (lambda (state child) (copy-expr state inst child))
                                     (expr-children expr))))
                    (Pair (with-children term children) state)))))

    (define (copy-clause (state State) (inst Instantiation) (clause Clause))
      (→ (Pair Clause State))
      (! Compiler-Stop)
      (threading state ((body (copy-expr inst (● clause body))))
                 (Pair (new Clause (pattern (copy-pattern inst (● clause pattern))) (body body))
                       state)))

    (define (copy-pattern (inst Instantiation) (pattern Pattern)) (→ Pattern)
      (match pattern
        ((P-Wild type) (P-Wild (ground inst type)))
        ((P-Var name type) (P-Var name (ground inst type)))
        ((P-Lit value type) (P-Lit value (ground inst type)))
        ((P-Con constructor args type)
         (P-Con constructor (map (lambda (arg) (copy-pattern inst arg)) args) (ground inst type)))))

    ;; ---- References ----

    ;; Locals and builtin operations keep their names. A definition becomes
    ;; its specialization; a method becomes its instance's implementation.

    (define (reference (state State)
                       (name String)
                       (types (List Type))
                       (evidence (List Evidence)))
      (→ (Pair Term State))
      (match (program-value (specialization-program state) name)
        ((Some (Defined _)) (definition-reference state name types evidence))
        ((Some (Method class _))
         (match evidence
           ((Cons (Ev-Instance instance instance-types subs) rest)
            (let ((class-arity
                   (length (● (program-class (specialization-program state) class) params))))
              (definition-reference state
                (instance-method state instance name)
                (append instance-types (list-drop types class-arity))
                (append subs rest))))
           (_ (panic "internal error: a method needs instance evidence"))))
        ;; A builtin keeps its name: nothing else is reached through it.
        (_ (Pair (Var name (Nil) (Nil)) state))))

    (define (instance-method (state State) (instance String) (method String)) (→ String)
      (match (table-ref (● (● state input) instances) instance)
        ((Some found)
         (match (assoc-ref (● found methods) method)
           ((Some global) global)
           ((None) (panic "internal error: missing instance method"))))
        ((None) (panic "internal error: unknown instance"))))

    ;; A definition is referred to by the name of its copy at these types.

    (define (definition-reference (state State) (name String)
              (types (List Type)) (evidence (List Evidence)))
      (→ (Pair Term State))
      (threading state ((spec (request name types evidence)))
                 (Pair (Var spec (Nil) (Nil)) state)))

    ;; ---- Roots ----

    ;; A program keeps only the definitions reached from an entry or an
    ;; exposure. Its declarations keep no syntax items.

    (define (specialize (typed Typed) (roots (List (Item Expr))))
      (→ Specialized)
      (! Compiler-Stop)
      (let* ((input (checked-source typed))
             (program (● typed program))
             (start (new State (input input) (types (empty-table))
                         (remaining 65536) (worklist (Nil)))))
        (match (complete (fold-left request-root start roots))
          ((Pair definitions state)
           (new Specialized
             (definitions definitions)
             (declarations (new Declarations
                             (program (Program-items-set program (Nil)))
                             (types (● state types)))))))))

    (define (request-root (state State) (item (Item Expr))) (→ State)
      (match item
        ((Expose name _ _) (requested state name))
        ((Entry _ start _) (requested state start))
        ((Define _ _) state)))

    ;; ---- Reach ----

    ;; How far a suspension may go, as the analysis knows it, least first:
    ;; nowhere; to a handler that never resumes it, as `abort` says, so
    ;; that the frames it passes only unwind; or to one that may, as
    ;; `suspend` says, so that each is saved. An operation that answers
    ;; Never is lowered onto `abort` and any other onto `suspend`
    ;; ((snail shell compiler expand), "Algebraic effects"), so the choice
    ;; is the operation's, whatever else its effect declares. The analysis
    ;; tells no two prompts apart, so a `with-prompt` catches nothing in
    ;; it: what a body suspends to, its callers do too. Naming the prompts
    ;; a program keeps at top level changed no decision in any program but
    ;; those written to test prompts (#1022).
    (enum Reach
      (Quiet)
      (Unwinds)
      (Resumes))

    ;; How far a call of a suspending primitive goes.

    (define (primitive-reach (name String)) (→ Reach)
      (if (= name "prim:abort") (Unwinds) (Resumes)))

    (define (suspending? (name String)) (→ Bool)
      (member? name (list "prim:suspend" "prim:abort")))

    (define (reach-rank (reach Reach)) (→ I64)
      (match reach
        ((Quiet) 0)
        ((Unwinds) 1)
        ((Resumes) 2)))

    ;; The further of two.

    (define (further (a Reach) (b Reach)) (→ Reach)
      (if (< (reach-rank a) (reach-rank b)) b a))

    (define (quiet? (reach Reach)) (→ Bool)
      (= (reach-rank reach) 0))

    ;; What the flows read a program through: its declarations, each
    ;; function definition's parameters, and the locals a let binds to a
    ;; lambda. A flow read for one definition's own
    ;; suspensions names the definition, `summarizing`, and the parameters
    ;; it leaves to the callers, `summarized` (Parameters).
    (record Known
      ((declarations Declarations)
       (parameters (Table (List String)))
       (bound (Table Bool))
       (locals (Table Bool))
       (summarizing String)
       (summarized (List String))))

    (define (known-program (declarations Declarations) (definitions (List Definition))) (→ Known)
      (let ((parameters (fold-left (lambda (found definition)
                                     (table-set found (● definition name)
                                                (definition-parameters (● definition value))))
                                   (empty-table)
                                   definitions)))
        (new Known
          (declarations declarations)
          (parameters parameters)
          (bound (names-table (concatenate (table-values parameters))))
          (locals (names-table (concatenate (map (lambda (definition)
                                                   (map (lambda (local) (● local first))
                                                        (bound-lambdas (● definition value))))
                                                 definitions))))
          (summarizing "")
          (summarized (Nil)))))

    (define (names-table (names (List String))) (→ (Table Bool))
      (fold-left (lambda (found name) (table-set found name #t)) (empty-table) names))

    (define (definition-parameters (value Expr)) (→ (List String))
      (match (● value term)
        ((Lambda params _) params)
        (_ (Nil))))

    ;; ---- Flows ----

    ;; Whose suspensions a call's are: a definition's; those of any function
    ;; value of a type; of any function given for a parameter; or of a local
    ;; a let binds to a lambda, read for any caller, or in a definition's
    ;; own suspensions (Parameters). The copies specialization makes share a
    ;; parameter's and a local's name, and the type tells them apart. A type
    ;; is held as its key, which the solver would otherwise print again at
    ;; every question.
    (enum Callee
      (Named
       ((name String)))
      (Any-Of
       ((type String)))
      (Given
       ((parameter String)
        (type String)))
      (Local
       ((name String)
        (type String)))
      (Local-In
       ((definition String)
        (name String))))

    (define (any-of (type Type)) (→ Callee)
      (Any-Of (type-key type)))

    (define (given (parameter String) (type Type)) (→ Callee)
      (Given parameter (type-key type)))

    ;; What running some code may suspend to, before the program's
    ;; suspensions are known: a reach it has itself, and what the calls it
    ;; makes may.
    (enum Flow
      (To
       ((reach Reach)))
      (Calling
       ((callee Callee)))
      (Either
       ((flows (List Flow)))))

    (define nowhere (→ Flow) (To (Quiet)))

    (define (nowhere? (flow Flow)) (→ Bool)
      (match flow
        ((To reach) (quiet? reach))
        (_ #f)))

    (define (either (flows (List Flow))) (→ Flow)
      (match (filter (lambda (flow) (not (nowhere? flow))) flows)
        ((Nil) nowhere)
        ((Cons flow (Nil)) flow)
        (several (Either several))))

    ;; What evaluating `expr` may suspend to. Making a closure suspends
    ;; nothing; its body does when it is called.

    (define (flow (known Known) (expr Expr)) (→ Flow)
      (match (● expr term)
        ((Lambda _ _) nowhere)
        ((App callee args)
         (either (Cons (application-flow known callee args)
                       (map (lambda (part) (flow known part)) (Cons callee args)))))
        (_ (either (map (lambda (child) (flow known child)) (expr-children expr))))))

    ;; What the call itself may suspend to, its operands aside. `suspend`
    ;; and `abort` go to their prompt, and no other primitive calls
    ;; anything.

    (define (application-flow (known Known) (callee Expr) (args (List Expr)))
      (→ Flow)
      (match (● callee term)
        ((Var "prim:with-prompt" _ _) (delimited-flow known args))
        ((Var name _ _)
         (cond ((suspending? name) (To (primitive-reach name)))
               ((table-contains? (● known declarations types) name) (called-flow known name args))
               ((primitive? known name) nowhere)
               (else (procedure-flow known callee))))
        (_ (procedure-flow known callee))))

    (define (primitive? (known Known) (name String)) (→ Bool)
      (match (program-value (● known declarations program) name)
        ((Some (Primitive _ _)) #t)
        (_ #f)))

    ;; A `with-prompt` runs its body, and its handler once the body has
    ;; unwound to it. Which of the body's suspensions are to its own prompt
    ;; the analysis cannot say (Labels), so it leaves them all.

    (define (delimited-flow (known Known) (args (List Expr))) (→ Flow)
      (either (list (procedure-flow known (list-ref args 1))
                    (procedure-flow known (list-ref args 2)))))

    ;; What calling a procedure may suspend to: what a lambda's body may, a
    ;; definition's, a parameter's, and otherwise those of any function
    ;; value of its type.

    (define (procedure-flow (known Known) (procedure Expr)) (→ Flow)
      (match (● procedure term)
        ((Lambda _ body) (flow known body))
        ((Var name _ _) (named-flow known name (● procedure type)))
        (_ (Calling (any-of (● procedure type))))))

    (define (named-flow (known Known) (name String) (type Type)) (→ Flow)
      (if (table-contains? (● known declarations types) name)
          (called-elsewhere known name)
          (match (program-value (● known declarations program) name)
            ((Some (Primitive _ _)) (primitive-flow name type))
            ((Some _) nowhere)
            ((None) (local-flow known name type)))))

    ;; A primitive used as a value is called who knows where. `suspend` and
    ;; `abort` go to a prompt; any other may call the procedures it is
    ;; given.

    (define (primitive-flow (name String) (type Type)) (→ Flow)
      (match type
        ((T-Arrow params _ _)
         (if (suspending? name)
             (To (primitive-reach name))
             (either (map (lambda (param) (Calling (any-of param)))
                          (filter function-type? params)))))
        (_ nowhere)))

    (define (function-type? (type Type)) (→ Bool)
      (match type
        ((T-Arrow _ _ _) #t)
        (_ #f)))

    ;; ---- Parameters ----

    ;; A definition's own suspensions leave out its calls of the functions
    ;; it is given, since what those do depends on who gives them: each
    ;; call of it adds what the functions it is given may do. So `for-each`
    ;; given a function that waits waits, and given one that does not, does
    ;; not. A call through a parameter in its body, which runs for every
    ;; caller, may do what any function given for it may: a key of its own,
    ;; `apply parameter NAME TYPE`. The copies specialization makes share a
    ;; parameter's name, and its type tells them apart. A definition read
    ;; as a value is given who knows what.

    (define (called-flow (known Known) (name String) (args (List Expr))) (→ Flow)
      (either (Cons (Calling (Named name))
                    (map (lambda (arg) (procedure-flow known arg))
                         (filter (lambda (arg) (function-type? (● arg type))) args)))))

    (define (called-elsewhere (known Known) (name String)) (→ Flow)
      (either (Cons (Calling (Named name))
                    (map (lambda (parameter)
                           (Calling (given (● parameter first) (● parameter second))))
                         (function-parameters known name)))))

    (define (definition-parameters-of (known Known) (name String)) (→ (List String))
      (match (table-ref (● known parameters) name)
        ((Some parameters) parameters)
        ((None) (Nil))))

    ;; A definition's parameters of function type, each with its type.
    (define (function-parameters (known Known) (name String)) (→ (List (Pair String Type)))
      (match (table-ref (● known declarations types) name)
        ((Some (T-Arrow types _ _))
         (filter (lambda (parameter) (function-type? (● parameter second)))
                 (zip (definition-parameters-of known name) types)))
        (_ (Nil))))

    (define (local-flow (known Known) (name String) (type Type)) (→ Flow)
      (cond ((member? name (● known summarized)) nowhere)
            ((table-contains? (● known locals) name) (Calling (local-callee known name type)))
            ((table-contains? (● known bound) name) (Calling (given name type)))
            (else (Calling (any-of type)))))

    ;; A local a let binds to a lambda is that lambda wherever it is
    ;; called, since nothing assigns a local: a call of it does what its
    ;; body does, read as the call is, for a definition's own suspensions
    ;; or for any caller.

    (define (local-callee (known Known) (name String) (type Type)) (→ Callee)
      (if (= (● known summarizing) "")
          (Local name (type-key type))
          (Local-In (● known summarizing) name)))

    (define (bound-lambdas (expr Expr)) (→ (List (Pair String Expr)))
      (let ((inside (lambda (parts) (concatenate (map bound-lambdas parts)))))
        (match (● expr term)
          ((Let name value body)
           (match (bound-lambda value)
             ((Some bound)
              (Cons (Pair name bound) (inside (list value body))))
             ((None) (inside (list value body)))))
          (_ (inside (expr-children expr))))))

    (define (bound-lambda (value Expr)) (→ (Option Expr))
      (match (● value term)
        ((Lambda _ _) (Some value))
        (_ (None))))

    ;; ---- Suspensions ----

    ;; How far a call of each callee may go, by its key. `quiet` says the
    ;; program never suspends at all, so no question reads a body.
    (record Suspensions
      ((known Known)
       (reached (Table Reach))
       (quiet Bool)))

    ;; A callee's place in the solver's tables.

    (define (callee-key (callee Callee)) (→ String)
      (match callee
        ((Named name) (string-append "call " name))
        ((Any-Of type) (string-append "apply " type))
        ((Given parameter type) (string-append "given " parameter " " type))
        ((Local name type) (string-append "local " name " " type))
        ((Local-In definition name) (string-append "in " definition " " name))))

    ;; One contribution to a callee's suspensions.
    (record Equation
      ((target Callee)
       (flow Flow)))

    (define (program-suspensions (declarations Declarations) (definitions (List Definition)))
      (→ Suspensions)
      (let* ((known (known-program declarations definitions))
             (reached (solve (concatenate (map (lambda (definition)
                                                 (definition-equations known definition))
                                               definitions)))))
        (new Suspensions
          (known known)
          (reached reached)
          (quiet (every? quiet? (table-values reached))))))

    ;; A definition's call suspends what its body does, but for its calls
    ;; of the functions it is given, which each call counts (Parameters).
    ;; A top-level value's is its initializer's, which runs on the first
    ;; read.

    (define (definition-equations (known Known) (definition Definition))
      (→ (List Equation))
      (let* ((body (definition-body (● definition value)))
             (locals (bound-lambdas body))
             (own (Known-summarized-set (Known-summarizing-set known (● definition name))
                                        (definition-parameters (● definition value)))))
        (Cons (new Equation (target (Named (● definition name))) (flow (flow own body)))
              (append (local-equations own locals)
                      (append (local-equations known locals) (value-equations known body))))))

    (define (local-equations (known Known) (locals (List (Pair String Expr)))) (→ (List Equation))
      (map (lambda (local)
             (let ((value (● local second)))
               (new Equation
                 (target (local-callee known (● local first) (● value type)))
                 (flow (procedure-flow known value)))))
           locals))

    (define (definition-body (value Expr)) (→ Expr)
      (match (● value term)
        ((Lambda _ body) body)
        ((App (Expr (Var "prim:cached-thunk" _ _) _ _) (Cons thunk (Nil))) (definition-body thunk))
        (_ (panic "internal error: a definition is a function"))))

    ;; The function values `expr` makes, each a contribution to its type's
    ;; suspensions: a lambda's body, a definition or primitive read as a
    ;; value, and the `resume` a `with-prompt` hands its handler.

    (define (value-equations (known Known) (expr Expr)) (→ (List Equation))
      (let ((inside (lambda (parts)
                      (concatenate (map (lambda (part) (value-equations known part))
                                        parts)))))
        (match (● expr term)
          ((Lambda _ body)
           (Cons (typed-equation (● expr type) (flow known body)) (inside (list body))))
          ((Var name _ _) (read-equations known name (● expr type)))
          ((App callee args)
           (append (resume-equations known expr callee args)
                   (append (given-equations known callee args)
                           (inside (if (names-callee? callee) args (Cons callee args))))))
          (_ (inside (expr-children expr))))))

    (define (given-equations (known Known) (callee Expr) (args (List Expr))) (→ (List Equation))
      (match (● callee term)
        ((Var name _ _) (if (table-contains? (● known parameters) name)
                            (argument-equations known name args)
                            (Nil)))
        (_ (Nil))))

    (define (typed-equation (type Type) (flow Flow)) (→ Equation)
      (new Equation (target (any-of type)) (flow flow)))

    (define (names-callee? (callee Expr)) (→ Bool)
      (match (● callee term)
        ((Var _ _ _) #t)
        (_ #f)))

    ;; A local is a value some other expression made, so reading one adds
    ;; nothing. A definition or a primitive read as a value is called who
    ;; knows where, as a function of its type.

    (define (read-equations (known Known) (name String) (type Type))
      (→ (List Equation))
      (let ((found (named-flow known name type)))
        (if (or (local? known name) (not (function-type? type)) (nowhere? found))
            (Nil)
            (Cons (typed-equation type found)
                  (append (resume-read-equations name type found) (escape-equations known name))))))

    (define (local? (known Known) (name String)) (→ Bool)
      (and (not (table-contains? (● known declarations types) name))
           (match (program-value (● known declarations program) name)
             ((Some _) #f)
             ((None) #t))))

    ;; `with-prompt` read as a value hands its handler a `resume` all the
    ;; same, which suspends what that `with-prompt` may.

    (define (resume-read-equations (name String) (type Type) (flow Flow)) (→ (List Equation))
      (if (= name "prim:with-prompt")
          (match type
            ((T-Arrow (Cons (T-Con "Prompt" (Cons _ (Cons answer (Nil)))) _) result _)
             (list (typed-equation (T-Fun (list answer) result) flow)))
            (_ (panic "internal error: with-prompt takes a prompt")))
          (Nil)))

    ;; `resume` runs the rest of the body under its `with-prompt` again, so
    ;; calling it suspends what the `with-prompt` itself may.

    (define (resume-equations (known Known)
                              (expr Expr)
                              (callee Expr)
                              (args (List Expr)))
      (→ (List Equation))
      (match (● callee term)
        ((Var "prim:with-prompt" _ _)
         (match (● (list-ref args 0) type)
           ((T-Con "Prompt" (Cons _ (Cons answer (Nil))))
            (list (typed-equation (T-Fun (list answer) (● expr type))
                                  (delimited-flow known args))))
           (_ (panic "internal error: a prompt has the Prompt type"))))
        (_ (Nil))))

    ;; What each call gives a definition, each function argument a
    ;; contribution to its parameter's key, and, for a definition read as
    ;; a value, any function of each parameter's type.

    (define (argument-equations (known Known) (name String) (args (List Expr))) (→ (List Equation))
      (concatenate
       (map (lambda (entry)
              (let ((arg (● entry second)))
                (if (function-type? (● arg type))
                    (list
                     (parameter-equation (● entry first) (● arg type) (procedure-flow known arg)))
                    (Nil))))
            (zip (definition-parameters-of known name) args))))

    (define (parameter-equation (parameter String) (type Type) (flow Flow)) (→ Equation)
      (new Equation (target (given parameter type)) (flow flow)))

    (define (escape-equations (known Known) (name String)) (→ (List Equation))
      (map (lambda (parameter)
             (let ((type (● parameter second)))
               (parameter-equation (● parameter first) type (Calling (any-of type)))))
           (function-parameters known name)))

    ;; ---- Solving ----

    ;; The least suspensions that satisfy every equation. An equation is
    ;; taken up again only when a callee its flow reads has gone further,
    ;; which each does at most twice.

    (define (solve (equations (List Equation))) (→ (Table Reach))
      (let ((indexed (list->array equations)))
        (settle indexed
                (dependents equations)
                (empty-table)
                (iota (array-length indexed)))))

    (define (settle (equations (Array Equation))
                    (readers (Table (List I64)))
                    (reached (Table Reach))
                    (pending (List I64)))
      (→ (Table Reach))
      (match pending
        ((Nil) reached)
        ((Cons index rest)
         (let* ((equation (array-ref equations index))
                (target (● equation target))
                (before (reached-at reached target))
                (after (further before (flow-reach reached (● equation flow)))))
           (if (= (reach-rank after) (reach-rank before))
               (settle equations readers reached rest)
               (settle equations
                       readers
                       (table-set reached (callee-key target) after)
                       (append (readers-of readers (callee-key target)) rest)))))))

    (define (reached-at (reached (Table Reach)) (callee Callee)) (→ Reach)
      (match (table-ref reached (callee-key callee))
        ((Some reach) reach)
        ((None) (Quiet))))

    (define (readers-of (readers (Table (List I64))) (key String)) (→ (List I64))
      (match (table-ref readers key)
        ((Some indices) indices)
        ((None) (Nil))))

    ;; The equations whose flows read each callee, by their indices.

    (define (dependents (equations (List Equation))) (→ (Table (List I64)))
      (fold-left (lambda (readers entry)
                   (fold-left (lambda (readers callee)
                                (let ((key (callee-key callee)))
                                  (table-set readers key
                                             (Cons (● entry first) (readers-of readers key)))))
                              readers
                              (flow-callees (● (● entry second) flow))))
                 (empty-table)
                 (zip (iota (length equations)) equations)))

    (define (flow-callees (flow Flow)) (→ (List Callee))
      (match flow
        ((To _) (Nil))
        ((Calling callee) (list callee))
        ((Either flows) (concatenate (map flow-callees flows)))))

    (define (flow-reach (reached (Table Reach)) (flow Flow)) (→ Reach)
      (match flow
        ((To reach) reach)
        ((Calling callee) (reached-at reached callee))
        ((Either flows)
         (fold-left (lambda (reach part) (further reach (flow-reach reached part)))
                    (Quiet)
                    flows))))

    ;; ---- Yields ----

    ;; How far evaluating `expr` may yield.

    (define (yields (suspensions Suspensions) (expr Expr)) (→ Reach)
      (if (● suspensions quiet)
          (Quiet)
          (flow-reach (● suspensions reached) (flow (● suspensions known) expr))))

    ;; Whether no call anywhere in `expr`, lambda bodies included, may yield.

    (define (yield-free? (suspensions Suspensions) (expr Expr)) (→ Bool)
      (or (● suspensions quiet)
          (and (match (● expr term)
                 ((App callee args)
                  (quiet? (flow-reach (● suspensions reached)
                                      (application-flow (● suspensions known) callee args))))
                 (_ #t))
               (every? (lambda (child) (yield-free? suspensions child)) (expr-children expr)))))

    ;; ---- Resume routines ----

    ;; The locals read on resumption, in order of first use. Resolved binders
    ;; are unique, so a name bound inside this body can be skipped everywhere
    ;; in it. A recursive lambda also binds its name inside its initializer.
    (record Captures
      ((seen (Table Bool))
       (locals (List (Pair String Type)))))

    (define (skip-local (found Captures) (name String)) (→ Captures)
      (Captures-seen-set found (table-set (● found seen) name #t)))

    (define (read-local (found Captures) (name String) (type Type)) (→ Captures)
      (if (table-contains? (● found seen) name)
          found
          (new Captures (seen (table-set (● found seen) name #t))
               (locals (Cons (Pair name type) (● found locals))))))

    (define (skip-pattern (found Captures) (pattern Pattern)) (→ Captures)
      (match pattern
        ((P-Var name _) (skip-local found name))
        ((P-Con _ fields _) (fold-left skip-pattern found fields))
        (_ found)))

    ;; A following resume routine has already computed its inputs. Reading
    ;; those and the call's operands accounts for the rest of that path.
    (define (capture-reads (known Known) (found Captures) (expr Expr)) (→ Captures)
      (let ((read (lambda (found child) (capture-reads known found child))))
        (match (● expr term)
          ((Var name _ _) (if (local? known name) (read-local found name (● expr type)) found))
          ((Lambda params body) (read (fold-left skip-local found params) body))
          ((Let name value body) (read (read (skip-local found name) value) body))
          ((Yield-Let name value after)
           (let ((found (read (skip-local found name) value)))
             (match after
               ((Unwind body) (read found body))
               ((Resume-At routine)
                (fold-left
                 (lambda (found input) (read-local found (● input first) (● input second)))
                 found (● routine captures))))))
          ((Match test clauses)
           (fold-left (lambda (found clause)
                        (read (skip-pattern found (● clause pattern)) (● clause body)))
                      (read found test) clauses))
          (_ (fold-left read found (expr-children expr))))))

    (define (resume-routine (known Known) (name String) (argument Type) (body Expr))
      (→ Resume-Routine)
      (let* ((found (new Captures (seen (table-set (empty-table) name #t)) (locals (Nil))))
             (inputs (capture-reads known found body)))
        (new Resume-Routine
          (argument argument)
          (captures (reverse (● inputs locals)))
          (body body))))

    (define (binding (suspensions Suspensions) (name String) (value Expr) (body Expr)) (→ Term)
      (match (yields suspensions value)
        ((Quiet) (Let name value body))
        ((Unwinds) (Yield-Let name value (Unwind body)))
        ((Resumes)
         (Yield-Let name value
                    (Resume-At (resume-routine (● suspensions known) name (● value type) body))))))

    ;; ---- A-normal form ----

    ;; Source locals end in `.digits` and globals contain a colon, so these
    ;; names are the pass's own.

    (define (temporary-name (count I64)) (→ String)
      (string-append "%control." (i64->string count) "%"))

    (define (temporary (name String) (value Expr)) (→ Expr)
      (new Expr (term (Var name (Nil) (Nil))) (type (● value type)) (loc (● value loc))))

    (define (bind (suspensions Suspensions) (name String) (value Expr) (body Expr)) (→ Expr)
      (new Expr
        (term (binding suspensions name value body))
        (type (● body type))
        (loc (● value loc))))

    ;; `expr` with each call that may yield, and each operand that runs
    ;; before one, named by a let, except where its value flows out of
    ;; `expr`: through a branch, a let's body, the rest of a sequence, a
    ;; clause body or an annotation. A let's value and a lambda's body are
    ;; each a place values flow out of as well.

    (define (normal (count I64) (suspensions Suspensions) (expr Expr)) (→ (Pair Expr I64))
      (let ((rebuild
             (lambda (term) (new Expr (term term) (type (● expr type)) (loc (● expr loc))))))
        (match (● expr term)
          ((Lambda params body)
           (threading count ((body (normal suspensions body)))
                      (Pair (rebuild (Lambda params body)) count)))
          ((App callee args) (normal-call count suspensions expr callee args))
          ((If test consequent alternative)
           (threading count ((test (normal suspensions test))
                             (consequent (normal suspensions consequent))
                             (alternative (normal suspensions alternative)))
                      (named count
                             suspensions
                             test
                             (lambda (test) (rebuild (If test consequent alternative))))))
          ((Let name value body)
           (threading count ((value (normal suspensions value))
                             (body (normal suspensions body)))
                      (Pair (rebuild (binding suspensions name value body)) count)))
          ((Seq first rest)
           (threading count ((first (normal suspensions first))
                             (rest (normal suspensions rest)))
                      (sequence count suspensions expr first rest)))
          ((Match scrutinee clauses)
           (threading count ((scrutinee (normal suspensions scrutinee))
                             (clauses (normal-clauses suspensions clauses)))
                      (named count
                             suspensions
                             scrutinee
                             (lambda (scrutinee) (rebuild (Match scrutinee clauses))))))
          (_ (Pair expr count)))))

    (define (normal-all (count I64) (suspensions Suspensions) (exprs (List Expr)))
      (→ (Pair (List Expr) I64))
      (match exprs
        ((Cons expr rest)
         (threading count ((expr (normal suspensions expr))
                           (rest (normal-all suspensions rest)))
                    (Pair (Cons expr rest) count)))
        ((Nil) (Pair (Nil) count))))

    (define (normal-clauses (count I64) (suspensions Suspensions) (clauses (List Clause)))
      (→ (Pair (List Clause) I64))
      (match clauses
        ((Cons clause rest)
         (threading count ((body (normal suspensions (● clause body)))
                           (rest (normal-clauses suspensions rest)))
                    (Pair (Cons (new Clause (pattern (● clause pattern)) (body body)) rest) count)))
        ((Nil) (Pair (Nil) count))))

    ;; `make` applied to `operand`, or, when the operand may yield, to a
    ;; temporary that a let binds to it first.

    (define (named (count I64) (suspensions Suspensions) (operand Expr) (make (Fn Expr → Expr)))
      (→ (Pair Expr I64))
      (if (quiet? (yields suspensions operand))
          (Pair (make operand) count)
          (let ((name (temporary-name count)))
            (Pair (bind suspensions name operand (make (temporary name operand))) (+ count 1)))))

    ;; A sequence whose first part may yield binds it, so the let tests it.

    (define (sequence (count I64) (suspensions Suspensions) (expr Expr) (first Expr) (rest Expr))
      (→ (Pair Expr I64))
      (if (quiet? (yields suspensions first))
          (Pair (new Expr (term (Seq first rest)) (type (● expr type)) (loc (● expr loc))) count)
          (Pair (bind suspensions (temporary-name count) first rest) (+ count 1))))

    (define (normal-call (count I64)
                         (suspensions Suspensions)
                         (expr Expr)
                         (callee Expr)
                         (args (List Expr)))
      (→ (Pair Expr I64))
      (threading count ((operands (normal-all suspensions (Cons callee args)))
                        (bound (bind-operands suspensions operands)))
                 (match (● bound operands)
                   ((Cons callee args)
                    (Pair (wrap-lets suspensions bound (applied expr callee args)) count))
                   ((Nil) (panic "internal error: a call without a callee")))))

    (define (applied (expr Expr) (callee Expr) (args (List Expr))) (→ Expr)
      (new Expr (term (App callee args)) (type (● expr type)) (loc (● expr loc))))

    ;; ---- Operands ----

    ;; Operands in evaluation order, after the lets that must run before
    ;; them. Each operand before the last that may yield is named, so it
    ;; still runs before that one, unless evaluating it has no effect; the
    ;; last that may yield is named, so the let tests it.
    (record Bound
      ((lets (List (Pair String Expr)))
       (operands (List Expr))))

    (define (wrap-lets (suspensions Suspensions) (bound Bound) (body Expr)) (→ Expr)
      (fold-right (lambda (entry body) (bind suspensions (● entry first) (● entry second) body))
                  body
                  (● bound lets)))

    (define (bind-operands (count I64) (suspensions Suspensions) (operands (List Expr)))
      (→ (Pair Bound I64))
      (let ((final (fold-left (lambda (final entry)
                                (if (quiet? (yields suspensions (● entry second)))
                                    final
                                    (● entry first)))
                              -1 (zip (iota (length operands)) operands))))
        (bind-from count final 0 operands)))

    (define (bind-from (count I64) (final I64) (index I64) (operands (List Expr)))
      (→ (Pair Bound I64))
      (match operands
        ((Cons operand rest)
         (if (and (<= index final) (or (= index final) (not (inert? operand))))
             (let ((name (temporary-name count)) (next (+ count 1)))
               (threading next ((bound (bind-from final (+ index 1) rest)))
                          (Pair (new Bound
                                  (lets
                                   (Cons (Pair name operand)
                                         (● bound lets)))
                                  (operands (Cons (temporary name operand) (● bound operands))))
                                next)))
             (threading count ((bound (bind-from final (+ index 1) rest)))
                        (Pair (new Bound
                                (lets (● bound lets))
                                (operands (Cons operand (● bound operands)))) count))))
        ((Nil) (Pair (new Bound (lets (Nil)) (operands (Nil))) count))))

    (define (inert? (expr Expr)) (→ Bool)
      (match (● expr term)
        ((Lit _) #t)
        ((Var _ _ _) #t)
        ((Lambda _ _) #t)
        (_ #f)))

    ;; ---- Lowering ----

    ;; Each function numbers its own temporaries from zero.

    (define (control-definition (suspensions Suspensions) (definition Definition)) (→ Definition)
      (Definition-value-set definition
        (● (control-expr 0 suspensions (● definition value)) first)))

    (define (control-expr (count I64) (suspensions Suspensions) (expr Expr)) (→ (Pair Expr I64))
      (if (yield-free? suspensions expr)
          (Pair expr count)
          (normal count suspensions expr)))

    )

  ;; ---- Tests ----

  (cond-expand
   (snail-tests
    (export test-prepare)
    (import
     (only (chezscheme) eq?)
     (snail stage0 testing))
    (begin
      ;; A name is what `type-key` gives.
      (define test-specialize
        (lambda () (let ((function (T-Fun (list (T-Con "I64" (Nil))) (T-Con "I64" (Nil)))))
                     (expect (spec-key function) (type-key function))
                     (expect (spec-key (T-Con "List" (list function)))
                             (type-key (T-Con "List" (list function)))))))

      (define test-prepare
        (lambda ()
          (define i64 (T-Con "I64" (Nil)))

          (define bool (T-Con "Bool" (Nil)))

          (define unit-type (T-Con "Unit" (Nil)))

          (define never (T-Con "Never" (Nil)))

          (define loc (new Loc (file "control") (line 1) (column 1)))

          (define expr (lambda (term type) (new Expr (term term) (type type) (loc loc))))

          (define local (lambda (name type) (expr (Var name (Nil) (Nil)) type)))

          (define number (lambda (n) (expr (Lit (D-Int n)) i64)))

          (define function-result
            (lambda (type) (match type ((T-Arrow _ result _) result) (_ i64))))

          (define call
            (lambda (callee args) (expr (App callee args) (function-result (● callee type)))))

          (define thunk
            (lambda (body) (expr (Lambda (Nil) body) (T-Fun (Nil) (● body type)))))

          ;; `t:f` and `t:predicate` suspend, to a prompt something resumes;
          ;; `t:g` and `t:add` never do.
          (define f (local "t:f" (T-Fun (list i64) i64)))

          (define g (local "t:g" (T-Fun (list i64) i64)))

          (define predicate (local "t:predicate" (T-Fun (list) bool)))

          (define add (local "t:add" (T-Fun (list i64 i64) i64)))

          ;; Prompts top-level values hold, and reads of them: what suspends
          ;; to `stopping` aborts, as an operation that answers Never does.
          (define stopping-type (T-Con "Prompt" (list i64 never)))

          (define pausing-type (T-Con "Prompt" (list i64 unit-type)))

          (define stopping (call (local "t:stopping" (T-Fun (Nil) stopping-type)) (Nil)))

          (define pausing (call (local "t:pausing" (T-Fun (Nil) pausing-type)) (Nil)))

          (define suspending
            (lambda (primitive prompt)
              (call (local primitive
                           (T-Fun (list (● prompt type) i64)
                                  (match (● prompt type)
                                    ((T-Con _ (Cons _ (Cons answer (Nil)))) answer))))
                    (list prompt (number 1)))))

          (define suspend (lambda (prompt) (suspending "prim:suspend" prompt)))

          (define abort (lambda (prompt) (suspending "prim:abort" prompt)))

          (define with-prompt
            (lambda (prompt body handler)
              (expr (App (local "prim:with-prompt" (T-Fun (Nil) i64))
                         (list prompt body handler))
                    i64)))

          (define declarations
            (new Declarations
              (program (fold-left (lambda (program name)
                                    (program-with-value program
                                                        name
                                                        (Primitive (mono-scheme (T-Fun (Nil) i64))
                                                                   (None))))
                                  empty-program
                                  (list "prim:suspend" "prim:abort" "prim:with-prompt")))
              (types (fold-left (lambda (types entry)
                                  (table-set types (● entry first) (● (● entry second) type)))
                                (table-set (table-set (empty-table)
                                                      "t:stopping"
                                                      (T-Fun (Nil) stopping-type))
                                           "t:pausing"
                                           (T-Fun (Nil) pausing-type))
                                (list (Pair "t:f" f)
                                      (Pair "t:g" g)
                                      (Pair "t:predicate" predicate)
                                      (Pair "t:add" add))))))

          (define suspensions
            (new Suspensions
              (known (new Known
                       (declarations declarations)
                       (parameters (empty-table))
                       (bound (empty-table))
                       (locals (empty-table))
                       (summarizing "")
                       (summarized (Nil))))
              (reached (table-set (table-set (empty-table) "call t:f" (Resumes))
                                  "call t:predicate"
                                  (Resumes)))
              (quiet #f)))

          (define normalized (lambda (expr) (shape (● (normal 0 suspensions expr) first))))

          (define shape
            (lambda (expr) (match (● expr term)
                             ((Lit (D-Int n)) (i64->string n))
                             ((Var name _ _) (short-name name))
                             ((Lambda params body) (string-append "(lambda " (shape body) ")"))
                             ((App callee args)
                              (string-append "("
                                             (string-join (map shape (Cons callee args)) " ")
                                             ")"))
                             ((If test then otherwise)
                              (string-append "(if "
                                             (shape test)
                                             " "
                                             (shape then)
                                             " "
                                             (shape otherwise)
                                             ")"))
                             ((Let name value body)
                              (string-append "(let " name " " (shape value) " " (shape body) ")"))
                             ((Yield-Let name value after)
                              (string-append "(yield "
                                             name
                                             " "
                                             (shape value)
                                             " "
                                             (shape (after-body after))
                                             ")"))
                             ((Seq first rest)
                              (string-append "(begin " (shape first) " " (shape rest) ")"))
                             (_ "?"))))

          (define reach-name
            (lambda (reach)
              (match reach
                ((Quiet) "quiet")
                ((Unwinds) "unwinds")
                ((Resumes) "resumes"))))

          (define goes (lambda (expr) (reach-name (yields suspensions expr))))

          ;; A call yields what its callee does, a closure nothing until it
          ;; is called, and a suspension as far as its primitive says.
          (define test-yields
            (lambda () (expect (goes (call g (list (number 1)))) "quiet")
                    (expect (goes (call add (list (number 1) (call f (list (number 2))))))
                            "resumes")
                    (expect (goes (thunk (call f (list (number 1))))) "quiet")
                    (expect (goes (abort stopping)) "unwinds")
                    (expect (goes (suspend pausing)) "resumes")
                    (expect (goes (suspend (local "prompt.1" pausing-type))) "resumes")))

          ;; A `with-prompt` leaves its body's suspensions, to its own prompt
          ;; or another, and adds what its handler suspends.
          (define test-delimited
            (lambda ()
              (let ((handler (expr (Lambda (list "value.1" "resume.1") (number 0))
                                   (T-Fun (list i64 (T-Fun (list never) i64))
                                          i64))))
                (expect (goes (with-prompt stopping (thunk (abort stopping)) handler))
                        "unwinds")
                (expect (goes (with-prompt stopping (thunk (suspend pausing)) handler))
                        "resumes")
                (expect (goes (with-prompt stopping (thunk (number 1)) handler)) "quiet")
                (expect
                 (goes (with-prompt stopping
                                    (thunk (abort stopping))
                                    (expr (Lambda (list "value.1" "resume.1") (suspend pausing))
                                          (● handler type))))
                 "resumes"))))

          ;; Of two reaches the further decides, and only one something may
          ;; resume saves frames.
          (define test-further
            (lambda () (expect (reach-name (further (Unwinds) (Quiet))) "unwinds")
                    (expect (reach-name (further (Unwinds) (Resumes))) "resumes")
                    (expect (reach-name (further (Quiet) (Quiet))) "quiet")))

          ;; Suspensions reach every caller, through recursion, through a
          ;; function value of the suspending lambda's type, and through a
          ;; `with-prompt`. A call of a definition adds what the functions
          ;; it gives it may do; its own leaves them out.
          (define test-solved
            (lambda ()
              (let* ((definition
                       (lambda (name params body)
                         (new Definition
                           (name name)
                           (value (expr (Lambda params body)
                                        (T-Fun (map (lambda (param) i64) params)
                                               (● body type)))))))
                     (callback (T-Fun (Nil) i64))
                     (handler (expr (Lambda (list "value.1" "resume.1") (number 0))
                                    (T-Fun (list i64 (T-Fun (list unit-type) i64))
                                           i64)))
                     ;; A top-level value that holds a prompt.
                     (prompt-value
                      (lambda (name type)
                        (new Definition
                          (name name)
                          (value (call (local "prim:cached-thunk"
                                              (T-Fun (list (T-Fun (Nil) type)) (T-Fun (Nil) type)))
                                       (list (thunk (call (local "prim:make-prompt"
                                                                 (T-Fun (Nil) type))
                                                          (Nil)))))))))
                     (definitions
                       (list (prompt-value "t:pausing" pausing-type)
                             (prompt-value "t:stopping" stopping-type)
                             (definition "t:leaf" (Nil) (suspend pausing))
                             (definition "t:even" (Nil) (call (local "t:odd" callback) (Nil)))
                             (definition "t:odd"
                               (Nil)
                               (expr (Seq (call (local "t:leaf" callback) (Nil))
                                          (call (local "t:even" callback) (Nil)))
                                     i64))
                             (definition "t:maker"
                               (Nil)
                               (thunk (expr (Seq (abort stopping) (number 1)) i64)))
                             (definition "t:applies"
                               (list "action.1")
                               (call (local "action.1" callback) (Nil)))
                             (definition "t:gives"
                               (Nil)
                               (call (local "t:applies" (T-Fun (list callback) i64))
                                     (list (thunk (expr (Seq (suspend pausing) (number 1)) i64)))))
                             (definition "t:gives-nothing"
                               (Nil)
                               (call (local "t:applies" (T-Fun (list callback) i64))
                                     (list (thunk (number 1)))))
                             (definition "t:delimited"
                               (Nil)
                               (with-prompt pausing
                                            (thunk (call (local "t:even" callback) (Nil)))
                                            handler))
                             (definition "t:quiet" (Nil) (number 1))))
                     (types (fold-left (lambda (types definition)
                                         (table-set types
                                                    (● definition name)
                                                    (● (● definition value) type)))
                                       (● declarations types)
                                       definitions))
                     (solved (program-suspensions (new Declarations
                                                    (program (● declarations program))
                                                    (types types))
                                                  definitions))
                     (reaches
                      (lambda (callee) (reach-name (reached-at (● solved reached) callee)))))
                (expect (reaches (Named "t:leaf")) "resumes")
                (expect (reaches (Named "t:even")) "resumes")
                (expect (reaches (Named "t:odd")) "resumes")
                (expect (reaches (Named "t:maker")) "quiet")
                (expect (reaches (Named "t:applies")) "quiet")
                (expect (reaches (Named "t:gives")) "resumes")
                (expect (reaches (Named "t:gives-nothing")) "quiet")
                (expect (reaches (given "action.1" callback)) "resumes")
                (expect (reaches (Named "t:delimited")) "resumes")
                (expect (reaches (Named "t:quiet")) "quiet")
                (expect (● solved quiet) #f))))

          (define test-operands
            (lambda ()
              (expect
               (normalized (call add (list (call g (list (number 1))) (call f (list (number 2))))))
               "(let %control.0% (g 1) (yield %control.1% (f 2) (add %control.0% %control.1%)))")
              (expect (normalized (call add (list (number 1) (call f (list (number 2))))))
                      "(yield %control.0% (f 2) (add 1 %control.0%))")
              (expect
               (normalized (call add (list (call f (list (number 1))) (call g (list (number 2))))))
               "(yield %control.0% (f 1) (add %control.0% (g 2)))")
              (expect (normalized (call g (list (call f (list (call f (list (number 1))))))))
                      "(yield %control.1% (yield %control.0% (f 1) (f %control.0%)) (g %control.1%))")))

          (define test-flow
            (lambda () (expect (normalized (call f (list (call g (list (number 1)))))) "(f (g 1))")
                    (expect (normalized
                             (expr (If (call predicate (Nil)) (call f (list (number 1))) (number 2))
                                   i64))
                            "(yield %control.0% (predicate) (if %control.0% (f 1) 2))")
                    (expect (normalized (expr (Seq (call f (list (number 1))) (number 2)) i64))
                            "(yield %control.0% (f 1) 2)")
                    (expect
                     (normalized
                      (expr (Let "x.1" (call f (list (number 1))) (call g (list (local "x.1" i64))))
                            i64))
                     "(yield x.1 (f 1) (g x.1))")
                    (expect
                     (normalized
                      (expr (Lambda (list "x.1") (call g (list (call f (list (number 1))))))
                            (● g type)))
                     "(lambda (yield %control.0% (f 1) (g %control.0%)))")))

          (define test-unchanged
            (lambda ()
              (let ((pure (call add (list (call g (list (number 1))) (call g (list (number 2)))))))
                (expect (eq? (● (control-expr 0 suspensions pure) first) pure) #t))))

          (define test-holds
            (lambda ()
              (let ((inner (bind suspensions "x.1" (call f (list (number 1)))
                                 (call g (list (local "x.1" i64))))))
                (expect (holds-yield-point? inner) #t)
                (expect (holds-yield-point? (expr (If (local "c.1" bool) inner (number 2)) i64))
                        #t)
                (expect (holds-yield-point? (call f (list (number 1)))) #f)
                (expect (holds-yield-point? (expr (Lambda (list "y.1") inner) (● g type))) #f))))

          (test-specialize)
          (test-yields)
          (test-delimited)
          (test-further)
          (test-solved)
          (test-operands)
          (test-flow)
          (test-unchanged)
          (test-holds)))))
   (else)))

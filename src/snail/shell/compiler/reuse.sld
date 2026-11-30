;; Static reuse on WasmGC. A named loop starts one accumulator with a new
;; allocation. If the loop never exposes that allocation, the next iteration
;; may overwrite it after computing the replacement. No reference count is
;; available or needed. All other updates keep their persistent semantics.
(define-library (snail shell compiler reuse)
  (export reuse-loop)
  (import
   (snail core base)
   (snail shell compiler core))
  (begin

    ;; ---- Private loop parameters ----

    (enum Storage (Flat-Array) (Struct-Slots ((constructor Case))))
    (record Slot
      ((program Program)
       (loop String)
       (name String)
       (index I64)
       (storage Storage)))

    (define (variable? (expr Expr) (name String)) (→ Bool)
      (match (● expr term) ((Var n _ _) (= n name)) (_ #f)))

    (define (fresh-storage (program Program) (initial Expr)) (→ (Option Storage))
      (match (● initial term)
        ((App f _) (match (● f term)
                     ((Var "prim:make-array" _ _) (Some (Flat-Array)))
                     ((Var "prim:array-copy" _ _) (Some (Flat-Array)))
                     ((Var n _ _) (fresh-record program n))
                     (_ (None))))
        (_ (None))))

    (define (fresh-record (program Program) (name String)) (→ (Option Storage))
      (match (program-value program name)
        ((Some (Constructor c _))
         (match (record-case (program-type program (● c type)))
           ((Some case) (if (null? (● case fields)) (None) (Some (Struct-Slots case))))
           (_ (None))))
        (_ (None))))

    ;; The loop must have exactly one entry. Passing its closure to another
    ;; caller would let that caller supply an already shared accumulator.
    (define (reuse-loop (program Program) (name String) (fn Expr) (entry Expr)) (→ Expr)
      (match (Pair (● fn term) (● entry term))
        ((Pair (Lambda params body) (App f args))
         (if (and (variable? f name) (= (length params) (length args))
                  (not (any? (lambda (x) (member? name (expr-references x))) args)))
             (term-at fn (Lambda params (fold-left
                                         (lambda (body p)
                                           (reuse-parameter program name params p body))
                                         body (zip (iota (length args)) args))))
             fn))
        (_ fn)))

    (define (reuse-parameter (program Program) (name String) (params (List String))
                             (p (Pair I64 Expr)) (body Expr)) (→ Expr)
                             (match (fresh-storage program (● p second))
                               ((Some storage)
                                (let* ((i (● p first))
                                       (slot (new Slot
                                               (program program)
                                               (loop name)
                                               (name (list-ref params i))
                                               (index i) (storage storage))))
                                  (if (private-use? slot body #t) (reuse-steps slot body "") body)))
                               (_ body)))

    (define (term-at (expr Expr) (term Term)) (→ Expr)
      (new Expr (term term) (type (● expr type)) (loc (● expr loc))))

    ;; ---- The alias proof ----

    ;; Every use outside the returning tail reads a field, element or length.
    ;; A closure or suspended frame could retain its locals across a write.
    ;; A bare accumulator may leave as the loop's final result.
    (define (private-use? (s Slot) (e Expr) (tail Bool)) (→ Bool)
      (define (read (x Expr)) (→ Bool) (private-use? s x #f))
      (define (next (x Expr)) (→ Bool) (private-use? s x tail))
      (match (● e term)
        ((Var n _ _) (and (not (= n (● s loop))) (or tail (not (= n (● s name))))))
        ((Lambda _ _) (let ((refs (expr-references e)))
                        (and (not (member? (● s name) refs)) (not (member? (● s loop) refs)))))
        ((Yield-Let _ _ _) #f)
        ((If test yes no) (and (read test) (next yes) (next no)))
        ((Let _ value body) (and (read value) (next body)))
        ((Seq first rest) (and (read first) (next rest)))
        ((Match value clauses)
         (and (read value) (every? (lambda (c) (next (● c body))) clauses)))
        ((App callee args)
         (cond ((variable? callee (● s loop)) (and tail (private-step? s args)))
               ((reads-slot? s callee args) (every? read (list-drop args 1)))
               (else (and (read callee) (every? read args)))))
        ((Lit _) #t)))

    (define (reads-slot? (s Slot) (f Expr) (args (List Expr))) (→ Bool)
      (and (not (null? args)) (variable? (list-ref args 0) (● s name))
           (match (● f term)
             ((Var n _ _) (or (= n "prim:array-ref") (= n "prim:array-length")
                              (match (program-value (● s program) n)
                                ((Some (Accessor _ _ _)) #t) (_ #f))))
             (_ #f))))

    ;; Later operands run after the update. Refuse reuse if any still needs
    ;; the old value. Preceding operands will be bound before the first store.
    (define (private-step? (s Slot) (args (List Expr))) (→ Bool)
      (let* ((i (● s index)) (update (list-ref args i)) (later (list-drop args (+ i 1))))
        (and (every? (lambda (x) (private-use? s x #f)) (append (take args i) later))
             (or (variable? update (● s name))
                 (and (not (any? (lambda (x) (member? (● s name) (expr-references x))) later))
                      (match (● update term)
                        ((App f fields) (private-update? s f fields)) (_ #f)))))))

    (define (private-update? (s Slot) (f Expr) (fields (List Expr))) (→ Bool)
      (define (read (x Expr)) (→ Bool) (private-use? s x #f))
      (match (● s storage)
        ((Flat-Array)
         (and (or (variable? f "prim:array-set") (variable? f "prim:array-replace-range"))
              (variable? (list-ref fields 0) (● s name))
              ;; Wasm array.copy preserves the source bytes of an overlapping
              ;; move. Reading this same private array as the source is safe.
              (if (and (variable? f "prim:array-replace-range")
                       (variable? (list-ref fields 2) (● s name)))
                  (and (read (list-ref fields 1)) (every? read (list-drop fields 3)))
                  (every? read (list-drop fields 1)))))
        ((Struct-Slots c) (and (variable? f (● c name)) (every? read fields)))))

    ;; ---- Rewriting the proven calls ----

    (define (reuse-steps (s Slot) (e Expr) (path String)) (→ Expr)
      (define (next (x Expr) (arm String)) (→ Expr) (reuse-steps s x (string-append path arm)))
      (match (● e term)
        ((If test yes no) (term-at e (If test (next yes "y") (next no "n"))))
        ((Let n value body) (term-at e (Let n value (next body ""))))
        ((Seq first rest) (term-at e (Seq first (next rest ""))))
        ((Match value clauses)
         (term-at e (Match value (map-indexed
                                  (lambda (i c) (new Clause (pattern (● c pattern))
                                                     (body (next (● c body)
                                                                 (string-append "."
                                                                                (i64->string i)
                                                                                ".")))))
                                  clauses))))
        ((App f args) (if (and (variable? f (● s loop))
                               (not (variable? (list-ref args (● s index)) (● s name))))
                          (reuse-step s e f args path) e))
        (_ e)))

    (define (ref-at (e Expr) (n String)) (→ Expr) (term-at e (Var n (Nil) (Nil))))

    (define (temporaries (prefix String) (values (List Expr))) (→ (List Expr))
      (map-indexed (lambda (i value) (ref-at value (string-append prefix (i64->string i) "%")))
                   values))

    (define (bind-values (names (List Expr)) (values (List Expr)) (body Expr)) (→ Expr)
      (fold-right (lambda (p rest)
                    (match (● (● p first) term)
                      ((Var n _ _) (term-at rest (Let n (● p second) rest)))
                      (_ (panic "internal error: expected a temporary"))))
                  body (zip names values)))

    (define (store-before (name String) (args (List Expr)) (body Expr)) (→ Expr)
      (let* ((unit-type (T-Con "Unit" (Nil))) (loc (● body loc))
             (f (new Expr (term (Var name (Nil) (Nil)))
                     (type (T-Fun (map (lambda (a) (● a type)) args) unit-type)) (loc loc)))
             (write (new Expr (term (App f args)) (type unit-type) (loc loc))))
        (term-at body (Seq write body))))

    ;; Bind the preceding arguments once in source order. For records, bind
    ;; every new field before writing any: two fields may exchange values.
    (define (reuse-step (s Slot) (e Expr) (f Expr) (args (List Expr)) (path String)) (→ Expr)
      (let* ((i (● s index)) (update (list-ref args i)) (old (ref-at update (● s name)))
             (prefix (string-append "%reuse." (● s name) "." path "."))
             (before (take args i)) (bound (temporaries (string-append prefix "arg") before))
             (call (term-at e (App f (append bound (Cons old (list-drop args (+ i 1))))))))
        (match (● update term)
          ((App update-fn fields)
           (bind-values bound before
                        (match (● s storage)
                          ((Flat-Array) (store-before (if (variable? update-fn "prim:array-set")
                                                          "prim:array-set!" "prim:array-copy!")
                                                      fields
                                                      call))
                          ((Struct-Slots c)
                           (let ((values (temporaries (string-append prefix "field") fields)))
                             (bind-values values fields
                                          (fold-right (lambda (p body)
                                                        (store-before (writer-name c (● p first))
                                                                      (list old (● p second)) body))
                                                      call
                                                      (zip (iota (length values)) values))))))))
          (_ (panic "internal error: expected a loop update")))))))

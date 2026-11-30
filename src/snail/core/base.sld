;; The standard prelude: core forms, derived syntax, numeric classes, text,
;; collections and mutable heap objects.
(define-library (snail core base)
  (export
   ●
   define
   lambda
   if
   begin
   let
   define-syntax
   syntax-rules
   quote
   declare
   record
   new
   enum
   effect
   handle
   type
   IO Suspend
   typeclass
   instance
   match
   ann
   extern
   expose
   U8 I32 I64 F32 F64 Bool Char Unit String Array Bytes Fn
   Prompt make-prompt with-prompt suspend
   u8->i32 i32->u8
   let* cond case when unless and or result-let* result-for-each
   not unit panic ignore ok-or-panic
   Num + - * negate abs
   Eq = derive-eq Ord < <= > >= min max
   Integral quotient remainder modulo
   Fractional / sqrt floor ceiling round truncate
   i32->i64 i64->i32 i64->f64 f64->i64 i32->f64 f64->i32 f32->f64 f64->f32 i64->f32 f32->i64
   i32->f32 f32->i32
   f32->bits bits->f32 f64->bits bits->f64
   i64->string string->i64 f64->string
   Repr repr derive-repr
   Option Some None Result Ok Err Pair Never absurd
   List
   Cons
   Nil
   list
   null?
   length
   reverse
   append
   map
   map-indexed
   for-each
   filter
   fold-left
   fold-right
   list-ref list-tail any? every? find member? iota concatenate
   delete-duplicates take list-drop list-sort last list-index assoc-ref zip
   i32-and i32-or i32-xor i32-shift-left i32-shift-right i32-shift-right/logical
   i64-and i64-or i64-xor i64-shift-left i64-shift-right i64-shift-right/logical
   char->integer
   integer->char
   char->i32
   i32->char
   char-whitespace?
   char-numeric?
   char-alphabetic?
   digit-value
   string string-length string-byte string-append substring make-string
   string->list list->string string-join string-concatenate string-generate string-index
   string-index-right string-search string-prefix? string-suffix?
   string->utf8 utf8->string Utf8-Error
   string->utf32-array utf32-array->string
   array-length
   array-ref
   make-array
   array-generate
   array-set
   array-append
   array-concatenate
   subarray
   array-map array-for-each array-fold array->list list->array
   array array-set! array-copy array-copy!
   set!)
  (import
   (snail core forms)
   (snail core primitive)
   (rename (only (snail core primitive) string-append) (string-append append-two-strings)))
  (begin

    ;; ---- Derived syntax ----

    ;; A record is an enum of one case named after it, so its name is its
    ;; type's and its constructor's at once: it is built by position,
    ;; `(Point 1 2)`, or by label, `(new Point (x 1) (y 2))`, and its fields
    ;; are read and written by label, `(● point x)`. What follows the fields,
    ;; a `(deriving Class ...)` clause, is the enum's.
    (define-syntax record
      (syntax-rules ()
        ((_ (name parameter ...) fields clause ...)
         (enum (name parameter ...) (name fields) clause ...))
        ((_ name fields clause ...)
         (enum name (name fields) clause ...))))

    ;; `(deriving Eq)` on a record or an enum is a use of this macro, in the
    ;; form the expander's "Deriving" section describes: two values are
    ;; equal when they are the same case and their fields are equal, in
    ;; order.
    (define-syntax derive-eq
      (syntax-rules ()
        ((_ (name param ...) (case text (field label label-text type) ...))
         (instance (Eq (name param ...))
           (⊨ (Eq param) ...)
           (define =
             (lambda (left right)
               (match left
                 ((case field ...) (equal-case right case (field ...) () ())))))))
        ((_ (name param ...) (case text (field label label-text type) ...) ...)
         (instance (Eq (name param ...))
           (⊨ (Eq param) ...)
           (define =
             (lambda (left right)
               (match left
                 ((case field ...) (equal-case right case (field ...) () ((_ #f)))) ...)))))))

    ;; Pairs each field of the left value's case with a name of its own for
    ;; the right's, one field a step, since each step's `other` is a new
    ;; name. With every field paired, it matches the right value against
    ;; the case: `otherwise` is the clause for another case, which a type
    ;; of one case has none of.
    (define-syntax equal-case
      (syntax-rules ()
        ((_ right case () ((field other) ...) (otherwise ...))
         (match right
           ((case other ...) (and (= field other) ...))
           otherwise ...))
        ((_ right case (field more ...) (pair ...) otherwise)
         (equal-case right case (more ...) (pair ... (field other)) otherwise))))

    ;; `(array item ...)` is an array of its items, as `(list item ...)` is
    ;; a list of them, and `(array)` is the empty one.
    (define-syntax array
      (syntax-rules ()
        ((_) (empty-array))
        ((_ item ...) (list->array (list item ...)))))

    (define-syntax let*
      (syntax-rules ()
        ((_ () body ...) (begin body ...))
        ((_ ((name value) binding ...) body ...)
         (let ((name value)) (let* (binding ...) body ...)))))

    ;; `(result-let* ((name value) ...) body ...)` binds each value's `Ok`
    ;; in turn and answers the first `Err`; the body answers a Result of
    ;; its own. A binding named `_` keeps nothing, as for a write.
    (define-syntax result-let*
      (syntax-rules ()
        ((_ () body ...) (begin body ...))
        ((_ ((name value) binding ...) body ...)
         (match value
           ((Ok name) (result-let* (binding ...) body ...))
           ((Err problem) (Err problem))))))

    (define-syntax cond
      (syntax-rules (else)
        ((_ (else body ...)) (begin body ...))
        ((_ (test body ...) clause ...) (if test (begin body ...) (cond clause ...)))))

    ;; `case` compares with `=`; its last clause must be `else`.
    (define-syntax case
      (syntax-rules (else)
        ((_ key clause ...) (let ((value key)) (case-clauses value clause ...)))))

    (define-syntax case-clauses
      (syntax-rules (else)
        ((_ value (else body ...)) (begin body ...))
        ((_ value ((datum ...) body ...) clause ...)
         (if (or (= value datum) ...) (begin body ...) (case-clauses value clause ...)))))

    ;; The body's last expression is a Unit, and stays in tail position, so
    ;; a loop written with `when` runs in constant space.
    (define-syntax when
      (syntax-rules ()
        ((_ test body ...) (if test (begin body ...) (unit)))))

    (define-syntax unless
      (syntax-rules ()
        ((_ test body ...) (if test (unit) (begin body ...)))))

    (define-syntax and
      (syntax-rules ()
        ((_) #t)
        ((_ test) test)
        ((_ test rest ...) (if test (and rest ...) #f))))

    (define-syntax or
      (syntax-rules ()
        ((_) #f)
        ((_ test) test)
        ((_ test rest ...) (if test #t (or rest ...)))))

    ;; `string-append` takes any number of strings.
    (define-syntax string-append
      (syntax-rules ()
        ((_) "")
        ((_ text) text)
        ((_ text rest ...) (append-two-strings text (string-append rest ...)))))

    ;; `(string char ...)` builds a string from characters.
    (define-syntax string
      (syntax-rules ()
        ((_ char ...) (list->string (list char ...)))))

    (define (not (value Bool)) (→ Bool)
      (if value #f #t))

    ;; ---- Ignoring ----

    ;; A body may not drop a Result unseen. `(ignore value)` drops one on
    ;; purpose, as a cleanup whose failure changes nothing.

    (define (ignore (value T)) (→ Unit) (∀ (T))
      (unit))

    ;; The value of a Result the program cannot go on without: an `Err`
    ;; fails the program, saying what went wrong.
    (define (ok-or-panic (result (Result T E))) (→ T)
      (∀ (T E))
      (⊨ (Repr E))
      (match result
        ((Ok value) value)
        ((Err error) (panic (repr error)))))

    ;; ---- Numbers ----

    (typeclass (Num T)
      (declare (+ (left T) (right T)) (→ T))
      (declare (- (left T) (right T)) (→ T))
      (declare (* (left T) (right T)) (→ T))
      (declare (negate (value T)) (→ T)))

    ;; Equality is a class of its own: a type may be compared for equality
    ;; without having an order, as a record that derives `Eq` is.
    (typeclass (Eq T)
      (declare (= (left T) (right T)) (→ Bool)))

    (typeclass (Ord T)
      (declare (< (left T) (right T)) (→ Bool))
      (declare (<= (left T) (right T)) (→ Bool))
      (declare (> (left T) (right T)) (→ Bool))
      (declare (>= (left T) (right T)) (→ Bool)))

    (typeclass (Integral T)
      (declare (quotient (numerator T) (denominator T)) (→ T))
      (declare (remainder (numerator T) (denominator T)) (→ T))
      (declare (modulo (numerator T) (denominator T)) (→ T)))

    (typeclass (Fractional T)
      (declare (/ (left T) (right T)) (→ T))
      (declare (sqrt (value T)) (→ T))
      (declare (floor (value T)) (→ T))
      (declare (ceiling (value T)) (→ T))
      (declare (round (value T)) (→ T))
      (declare (truncate (value T)) (→ T)))

    (instance (Num U8)
      (define (+ (a U8) (b U8)) (→ U8)
        (i32->u8 (i32-add (u8->i32 a) (u8->i32 b))))
      (define (- (a U8) (b U8)) (→ U8)
        (i32->u8 (i32-sub (u8->i32 a) (u8->i32 b))))
      (define (* (a U8) (b U8)) (→ U8)
        (i32->u8 (i32-mul (u8->i32 a) (u8->i32 b))))
      (define (negate (a U8)) (→ U8)
        (i32->u8 (i32-sub 0 (u8->i32 a)))))

    (instance (Eq U8)
      (define (= (a U8) (b U8)) (→ Bool)
        (i32-eq (u8->i32 a) (u8->i32 b))))

    (instance (Ord U8)
      (define (< (a U8) (b U8)) (→ Bool)
        (i32-lt (u8->i32 a) (u8->i32 b)))
      (define (<= (a U8) (b U8)) (→ Bool)
        (i32-le (u8->i32 a) (u8->i32 b)))
      (define (> (a U8) (b U8)) (→ Bool)
        (i32-gt (u8->i32 a) (u8->i32 b)))
      (define (>= (a U8) (b U8)) (→ Bool)
        (i32-ge (u8->i32 a) (u8->i32 b))))

    (instance (Num I32)
      (define (+ (left I32) (right I32)) (→ I32)
        (i32-add left right))
      (define (- (left I32) (right I32)) (→ I32)
        (i32-sub left right))
      (define (* (left I32) (right I32)) (→ I32)
        (i32-mul left right))
      (define (negate (x I32)) (→ I32)
        (i32-sub 0 x)))

    (instance (Num I64)
      (define (+ (left I64) (right I64)) (→ I64)
        (i64-add left right))
      (define (- (left I64) (right I64)) (→ I64)
        (i64-sub left right))
      (define (* (left I64) (right I64)) (→ I64)
        (i64-mul left right))
      (define (negate (x I64)) (→ I64)
        (i64-sub 0 x)))

    (instance (Num F32)
      (define (+ (left F32) (right F32)) (→ F32)
        (f32-add left right))
      (define (- (left F32) (right F32)) (→ F32)
        (f32-sub left right))
      (define (* (left F32) (right F32)) (→ F32)
        (f32-mul left right))
      (define (negate (value F32)) (→ F32)
        (f32-negate value)))

    (instance (Num F64)
      (define (+ (left F64) (right F64)) (→ F64)
        (f64-add left right))
      (define (- (left F64) (right F64)) (→ F64)
        (f64-sub left right))
      (define (* (left F64) (right F64)) (→ F64)
        (f64-mul left right))
      (define (negate (value F64)) (→ F64)
        (f64-negate value)))

    (instance (Eq I32)
      (define (= (left I32) (right I32)) (→ Bool)
        (i32-eq left right)))

    (instance (Ord I32)
      (define (< (left I32) (right I32)) (→ Bool)
        (i32-lt left right))
      (define (<= (left I32) (right I32)) (→ Bool)
        (i32-le left right))
      (define (> (left I32) (right I32)) (→ Bool)
        (i32-gt left right))
      (define (>= (left I32) (right I32)) (→ Bool)
        (i32-ge left right)))

    (instance (Eq I64)
      (define (= (left I64) (right I64)) (→ Bool)
        (i64-eq left right)))

    (instance (Ord I64)
      (define (< (left I64) (right I64)) (→ Bool)
        (i64-lt left right))
      (define (<= (left I64) (right I64)) (→ Bool)
        (i64-le left right))
      (define (> (left I64) (right I64)) (→ Bool)
        (i64-gt left right))
      (define (>= (left I64) (right I64)) (→ Bool)
        (i64-ge left right)))

    (instance (Eq F32)
      (define (= (left F32) (right F32)) (→ Bool)
        (f32-eq left right)))

    (instance (Ord F32)
      (define (< (left F32) (right F32)) (→ Bool)
        (f32-lt left right))
      (define (<= (left F32) (right F32)) (→ Bool)
        (f32-le left right))
      (define (> (left F32) (right F32)) (→ Bool)
        (f32-gt left right))
      (define (>= (left F32) (right F32)) (→ Bool)
        (f32-ge left right)))

    (instance (Eq F64)
      (define (= (left F64) (right F64)) (→ Bool)
        (f64-eq left right)))

    (instance (Ord F64)
      (define (< (left F64) (right F64)) (→ Bool)
        (f64-lt left right))
      (define (<= (left F64) (right F64)) (→ Bool)
        (f64-le left right))
      (define (> (left F64) (right F64)) (→ Bool)
        (f64-gt left right))
      (define (>= (left F64) (right F64)) (→ Bool)
        (f64-ge left right)))

    (instance (Eq Char)
      (define (= (a Char) (b Char)) (→ Bool)
        (i32-eq (char->i32 a) (char->i32 b))))

    (instance (Ord Char)
      (define (< (a Char) (b Char)) (→ Bool)
        (i32-lt (char->i32 a) (char->i32 b)))
      (define (<= (a Char) (b Char)) (→ Bool)
        (i32-le (char->i32 a) (char->i32 b)))
      (define (> (a Char) (b Char)) (→ Bool)
        (i32-gt (char->i32 a) (char->i32 b)))
      (define (>= (a Char) (b Char)) (→ Bool)
        (i32-ge (char->i32 a) (char->i32 b))))

    (instance (Eq Bool)
      (define (= (a Bool) (b Bool)) (→ Bool)
        (i32-eq (bool->i32 a) (bool->i32 b))))

    (instance (Ord Bool)
      (define (< (a Bool) (b Bool)) (→ Bool)
        (i32-lt (bool->i32 a) (bool->i32 b)))
      (define (<= (a Bool) (b Bool)) (→ Bool)
        (i32-le (bool->i32 a) (bool->i32 b)))
      (define (> (a Bool) (b Bool)) (→ Bool)
        (i32-gt (bool->i32 a) (bool->i32 b)))
      (define (>= (a Bool) (b Bool)) (→ Bool)
        (i32-ge (bool->i32 a) (bool->i32 b))))

    (instance (Eq Unit)
      (define (= (left Unit) (right Unit)) (→ Bool)
        #t))

    (instance (Eq String)
      (define (= (left String) (right String)) (→ Bool)
        (string=? left right)))

    (instance (Ord String)
      (define (< (a String) (b String)) (→ Bool)
        (i32-lt (string-compare a b) 0))
      (define (<= (a String) (b String)) (→ Bool)
        (i32-le (string-compare a b) 0))
      (define (> (a String) (b String)) (→ Bool)
        (i32-gt (string-compare a b) 0))
      (define (>= (a String) (b String)) (→ Bool)
        (i32-ge (string-compare a b) 0)))

    (instance (Integral I32)
      (define (quotient (left I32) (right I32)) (→ I32)
        (i32-quotient left right))
      (define (remainder (left I32) (right I32)) (→ I32)
        (i32-remainder left right))
      (define (modulo (a I32) (b I32)) (→ I32)
        (let ((r (i32-remainder a b)))
          (if (and (not (i32-eq r 0)) (not (= (i32-lt r 0) (i32-lt b 0))))
              (i32-add r b)
              r))))

    (instance (Integral I64)
      (define (quotient (left I64) (right I64)) (→ I64)
        (i64-quotient left right))
      (define (remainder (left I64) (right I64)) (→ I64)
        (i64-remainder left right))
      (define (modulo (a I64) (b I64)) (→ I64)
        (let ((r (i64-remainder a b)))
          (if (and (not (i64-eq r 0)) (not (= (i64-lt r 0) (i64-lt b 0))))
              (i64-add r b)
              r))))

    (instance (Fractional F32)
      (define (/ (left F32) (right F32)) (→ F32)
        (f32-div left right))
      (define (sqrt (value F32)) (→ F32)
        (f32-sqrt value))
      (define (floor (value F32)) (→ F32)
        (f32-floor value))
      (define (ceiling (value F32)) (→ F32)
        (f32-ceiling value))
      (define (round (value F32)) (→ F32)
        (f32-round value))
      (define (truncate (value F32)) (→ F32)
        (f32-truncate value)))

    (instance (Fractional F64)
      (define (/ (left F64) (right F64)) (→ F64)
        (f64-div left right))
      (define (sqrt (value F64)) (→ F64)
        (f64-sqrt value))
      (define (floor (value F64)) (→ F64)
        (f64-floor value))
      (define (ceiling (value F64)) (→ F64)
        (f64-ceiling value))
      (define (round (value F64)) (→ F64)
        (f64-round value))
      (define (truncate (value F64)) (→ F64)
        (f64-truncate value)))

    (define (abs (x T))
      (→ T)
      (∀ (T))
      (⊨ (Num T) (Ord T))
      (if (< x (- x x)) (negate x) x))

    (define (min (a T) (b T))
      (→ T)
      (∀ (T))
      (⊨ (Ord T))
      (if (< b a) b a))

    (define (max (a T) (b T))
      (→ T)
      (∀ (T))
      (⊨ (Ord T))
      (if (< a b) b a))

    ;; Bytes are packed one per array slot.
    (type Bytes (Array U8))

    ;; ---- Common data ----

    (enum (Option T)
      (Some ((value T)))
      (None)
      (deriving Eq))

    (enum (Result T E)
      (Ok ((value T)))
      (Err ((error E)))
      (deriving Eq))

    (record (Pair A B)
      ((first A)
       (second B))
      (deriving Eq))

    ;; The type with no values. A prompt that resumes with Never is never
    ;; resumed, so suspending to it never returns, and `absurd` lets the
    ;; code after such a suspension have any type: a match on a value of a
    ;; type with no cases needs no clauses.
    (enum Never)

    (define (absurd (never Never)) (→ A) (∀ (A))
      (match never))

    ;; ---- Lists ----

    (enum (List T)
      (Nil)
      (Cons ((head T) (tail (List T))))
      (deriving Eq))

    (define-syntax list
      (syntax-rules ()
        ((_) (Nil))
        ((_ item rest ...) (Cons item (list rest ...)))))

    (define (null? (items (List T)))
      (→ Bool)
      (∀ (T))
      (match items
        ((Nil) #t)
        ((Cons _ _) #f)))

    (define (length (items (List T)))
      (→ I64)
      (∀ (T))
      (fold-left (lambda (count item) (+ count 1)) 0 items))

    (define (reverse (items (List T))) (→ (List T)) (∀ (T))
      (fold-left (lambda (reversed item) (Cons item reversed)) (Nil) items))

    (define (append (front (List T)) (back (List T))) (→ (List T)) (∀ (T))
      (fold-right Cons back front))

    (define (concatenate (lists (List (List T)))) (→ (List T)) (∀ (T))
      (fold-right append (Nil) lists))

    (define (map (f (Fn A → B ! Eff)) (items (List A)))
      (→ (List B))
      (∀ (A B Eff)) (! Eff)
      (reverse (fold-left (lambda (mapped item) (Cons (f item) mapped)) (Nil) items)))

    (define (map-indexed (f (Fn I64 A → B ! Eff)) (items (List A)))
      (→ (List B))
      (∀ (A B Eff)) (! Eff)
      (let loop ((items items) (index 0) (mapped (Nil)))
        (match items
          ((Nil) (reverse mapped))
          ((Cons item rest) (loop rest (+ index 1) (Cons (f index item) mapped))))))

    (define (for-each (f (Fn A → Unit ! Eff)) (items (List A)))
      (→ Unit)
      (∀ (A Eff)) (! Eff)
      (match items
        ((Nil) (unit))
        ((Cons item rest) (f item) (for-each f rest))))

    ;; `f` on each item in turn, until one answers an `Err`, which is the
    ;; answer.

    (define (result-for-each (f (Fn A → (Result Unit E) ! Eff)) (items (List A)))
      (→ (Result Unit E))
      (∀ (A E Eff)) (! Eff)
      (match items
        ((Nil) (Ok (unit)))
        ((Cons item rest) (result-let* ((_ (f item))) (result-for-each f rest)))))

    (define (filter (keep? (Fn A → Bool ! Eff)) (items (List A)))
      (→ (List A))
      (∀ (A Eff)) (! Eff)
      (reverse
       (fold-left (lambda (kept item) (if (keep? item) (Cons item kept) kept)) (Nil) items)))

    (define (fold-left (f (Fn B A → B ! Eff)) (initial B) (items (List A)))
      (→ B)
      (∀ (A B Eff)) (! Eff)
      (match items
        ((Nil) initial)
        ((Cons item rest) (fold-left f (f initial item) rest))))

    (define (fold-right (f (Fn A B → B ! Eff)) (initial B) (items (List A)))
      (→ B)
      (∀ (A B Eff)) (! Eff)
      (fold-left (lambda (result item) (f item result)) initial (reverse items)))

    (define (list-tail (items (List T)) (index I64))
      (→ (List T))
      (∀ (T))
      (if (= index 0)
          items
          (match items
            ((Cons _ rest) (list-tail rest (- index 1)))
            ((Nil) (panic "list-tail: index out of range")))))

    (define (list-ref (items (List T)) (index I64))
      (→ T)
      (∀ (T))
      (match (list-tail items index)
        ((Cons item _) item)
        ((Nil) (panic "list-ref: index out of range"))))

    (define (any? (test (Fn A → Bool ! Eff)) (items (List A)))
      (→ Bool)
      (∀ (A Eff)) (! Eff)
      (match items
        ((Nil) #f)
        ((Cons item rest) (if (test item) #t (any? test rest)))))

    (define (every? (test (Fn A → Bool ! Eff)) (items (List A)))
      (→ Bool)
      (∀ (A Eff)) (! Eff)
      (match items
        ((Nil) #t)
        ((Cons item rest) (if (test item) (every? test rest) #f))))

    (define (find (test (Fn A → Bool ! Eff)) (items (List A)))
      (→ (Option A))
      (∀ (A Eff)) (! Eff)
      (match items
        ((Nil) (None))
        ((Cons item rest) (if (test item) (Some item) (find test rest)))))

    (define (member? (value A) (items (List A)))
      (→ Bool)
      (∀ (A))
      (⊨ (Eq A))
      (any? (lambda (item) (= item value)) items))

    ;; Keeps the first of each group of equal items.

    (define (delete-duplicates (same? (Fn A A → Bool ! Eff)) (items (List A)))
      (→ (List A))
      (∀ (A Eff)) (! Eff)
      (reverse (fold-left (lambda (kept item)
                            (if (any? (lambda (other) (same? other item)) kept)
                                kept
                                (Cons item kept)))
                          (Nil) items)))

    (define (take (items (List T)) (count I64))
      (→ (List T))
      (∀ (T))
      (let loop ((items items) (count count) (taken (Nil)))
        (match items
          ((Cons item rest)
           (if (= count 0) (reverse taken) (loop rest (- count 1) (Cons item taken))))
          ((Nil) (reverse taken)))))

    (define (list-drop (items (List T)) (count I64))
      (→ (List T))
      (∀ (T))
      (if (= count 0)
          items
          (match items
            ((Cons _ rest) (list-drop rest (- count 1)))
            ((Nil) (Nil)))))

    ;; A stable merge sort: contiguous halves keep their order, and the
    ;; merge takes the left item first when neither precedes the other.

    (define (list-sort (before? (Fn T T → Bool ! Eff)) (items (List T)))
      (→ (List T))
      (∀ (T Eff)) (! Eff)
      (let ((half (quotient (length items) 2)))
        (if (= half 0)
            items
            (merge-sorted before?
                          (list-sort before? (take items half))
                          (list-sort before? (list-drop items half))))))

    (define (merge-sorted (before? (Fn T T → Bool ! Eff)) (left (List T)) (right (List T)))
      (→ (List T)) (∀ (T Eff)) (! Eff)
      ;; The merge is linear in the list length, but uses constant stack.
      ;; Equal elements come from the left run first, preserving stability.
      (let loop ((left left) (right right) (reversed (Nil)))
        (match (Pair left right)
          ((Pair (Nil) _) (fold-left (lambda (rest item) (Cons item rest)) right reversed))
          ((Pair _ (Nil)) (fold-left (lambda (rest item) (Cons item rest)) left reversed))
          ((Pair (Cons a rest-a) (Cons b rest-b))
           (if (before? b a) (loop left rest-b (Cons b reversed))
               (loop rest-a right (Cons a reversed)))))))

    (define (last (items (List T)))
      (→ (Option T))
      (∀ (T))
      (match items
        ((Nil) (None))
        ((Cons item (Nil)) (Some item))
        ((Cons _ rest) (last rest))))

    (define (list-index (test (Fn A → Bool ! Eff)) (items (List A)))
      (→ (Option I64))
      (∀ (A Eff)) (! Eff)
      (let loop ((items items) (index 0))
        (match items
          ((Nil) (None))
          ((Cons item rest) (if (test item) (Some index) (loop rest (+ index 1)))))))

    ;; The value paired with the first occurrence of `key`.

    (define (assoc-ref (entries (List (Pair K V))) (key K))
      (→ (Option V))
      (∀ (K V))
      (⊨ (Eq K))
      (match entries
        ((Nil) (None))
        ((Cons entry rest)
         (if (= (● entry first) key) (Some (● entry second)) (assoc-ref rest key)))))

    ;; Pairs the items of two lists, stopping at the end of the shorter.

    (define (zip (as (List A)) (bs (List B)))
      (→ (List (Pair A B)))
      (∀ (A B))
      (let loop ((as as) (bs bs) (pairs (Nil)))
        (match as
          ((Nil) (reverse pairs))
          ((Cons a more-as)
           (match bs
             ((Nil) (reverse pairs))
             ((Cons b more-bs)
              (loop more-as more-bs (Cons (Pair a b) pairs))))))))

    (define (iota (count I64)) (→ (List I64))
      (let loop ((index (- count 1)) (items (Nil)))
        (if (< index 0) items (loop (- index 1) (Cons index items)))))

    ;; ---- Arrays ----

    ;; An array of `count` elements, each what `f` answers for its index,
    ;; asked in order. It is written here, in the language, so `f` may do
    ;; whatever a function may: suspend, and be resumed.

    (define (array-generate (count I64) (f (Fn I64 → A ! Eff))) (→ (Array A))
      (∀ (A Eff)) (! Eff)
      (if (<= count 0)
          (if (= count 0) (array) (panic "an array has no negative length"))
          (let ((items (make-array count (f 0))))
            (let fill ((index 1))
              (when (< index count)
                (array-set! items index (f index))
                (fill (+ index 1))))
            items)))

    (define (array-map (f (Fn A → B ! Eff)) (items (Array A)))
      (→ (Array B))
      (∀ (A B Eff)) (! Eff)
      (array-generate (array-length items) (lambda (index) (f (array-ref items index)))))

    (define (array-for-each (f (Fn A → Unit ! Eff)) (items (Array A)))
      (→ Unit)
      (∀ (A Eff)) (! Eff)
      (let loop ((index 0))
        (when (< index (array-length items))
          (f (array-ref items index))
          (loop (+ index 1)))))

    (define (array-fold (f (Fn B A → B ! Eff)) (initial B) (items (Array A)))
      (→ B)
      (∀ (A B Eff)) (! Eff)
      (let loop ((index 0) (result initial))
        (if (< index (array-length items))
            (loop (+ index 1) (f result (array-ref items index)))
            result)))

    (define (array->list (items (Array T)))
      (→ (List T))
      (∀ (T))
      (let loop ((index (- (array-length items) 1)) (result (Nil)))
        (if (< index 0) result (loop (- index 1) (Cons (array-ref items index) result)))))

    ;; Local cursors give generation a sequential input without exposing
    ;; mutable storage outside these conversions.
    (record (List-Cursor A)
      ((remaining (List A))))

    (define (list->array (items (List T)))
      (→ (Array T))
      (∀ (T))
      (let ((cursor (new List-Cursor (remaining items))))
        (array-generate (length items)
                        (lambda (index)
                          (match (● cursor remaining)
                            ((Cons first rest)
                             (set! (● cursor remaining) rest)
                             first)
                            ((Nil)
                             (panic
                              "list->array: too few items")))))))

    (record (Array-Cursor A)
      ((arrays (List (Array A)))
       (offset I64)))

    (define (array-concatenate (arrays (List (Array T))))
      (→ (Array T))
      (∀ (T))
      (let ((cursor (new Array-Cursor (arrays arrays) (offset 0))))
        (array-generate
         (fold-left
          (lambda (total items) (+ total (array-length items)))
          0
          arrays)
         (lambda (index)
           (let next ()
             (match (● cursor arrays)
               ((Cons items rest)
                (let ((offset (● cursor offset)))
                  (if (< offset (array-length items))
                      (begin
                        (set! (● cursor offset) (+ offset 1))
                        (array-ref items offset))
                      (begin
                        (set! (● cursor arrays) rest)
                        (set! (● cursor offset) 0)
                        (next)))))
               ((Nil)
                (panic "array-concatenate: too few elements"))))))))

    ;; ---- Characters ----

    (define (char->integer (char Char)) (→ I64)
      (i32->i64 (char->i32 char)))

    (define (integer->char (code I64)) (→ Char)
      (i32->char (i64->i32 code)))

    (define (char-whitespace? (char Char)) (→ Bool)
      (or (= char #\space) (= char #\tab) (= char #\newline) (= char #\return)))

    (define (char-numeric? (char Char)) (→ Bool)
      (and (<= #\0 char) (<= char #\9)))

    (define (char-alphabetic? (char Char)) (→ Bool)
      (or (and (<= #\a char) (<= char #\z)) (and (<= #\A char) (<= char #\Z))))

    (define (digit-value (char Char)) (→ I64)
      (- (char->integer char) 48))

    ;; ---- Text ----

    ;; A String is the UTF-8 of its scalars (snail core primitive): its
    ;; length and offsets count bytes, and `substring` takes offsets that
    ;; begin scalars. A program that reads a text's scalars converts it
    ;; explicitly, to an array or a list of them.

    (define (string->list (text String)) (→ (List Char))
      (array->list (string->utf32-array text)))

    (define (list->string (chars (List Char))) (→ String)
      (utf32-array->string (list->array chars)))

    ;; A text of `count` scalars.

    (define (make-string (count I64) (char Char)) (→ String)
      (utf32-array->string (make-array count char)))

    (define (string-generate (count I64) (f (Fn I64 → Char ! Eff))) (→ String) (! Eff) (∀ (Eff))
      (utf32-array->string (array-generate count f)))

    ;; Copies each string's bytes once into one array of the total length,
    ;; local to this call. Texts joined at their ends stay UTF-8.

    (define (string-concatenate (texts (List String))) (→ String)
      (let ((bytes
             (make-array (fold-left (lambda (total text) (+ total (string-length text))) 0 texts)
                         (i32->u8 0))))
        (fold-left (lambda (offset text)
                     (array-copy! bytes offset (string->utf8 text) 0 (string-length text))
                     (+ offset (string-length text)))
                   0 texts)
        (trusted-utf8->string bytes)))

    (define (string-join (texts (List String)) (separator String)) (→ String)
      (match texts
        ((Nil) "")
        ((Cons first rest)
         (string-concatenate (Cons first
                                   (fold-right
                                    (lambda (text joined) (Cons separator (Cons text joined)))
                                    (Nil)
                                    rest))))))

    ;; Whether `part` is in the text at byte `at`, read in place. A
    ;; well-formed part can match only where a scalar begins, since no lead
    ;; byte is a continuation.

    (define (text-at? (text String) (at I64) (part String)) (→ Bool)
      (and (>= at 0)
           (<= (+ at (string-length part)) (string-length text))
           (let loop ((i 0))
             (cond ((= i (string-length part)) #t)
                   ((= (string-byte text (+ at i)) (string-byte part i)) (loop (+ i 1)))
                   (else #f)))))

    ;; The offset of the first `part` in the text at or after `from`.

    (define (string-search (text String) (part String) (from I64)) (→ (Option I64))
      (let loop ((at from))
        (cond ((> (+ at (string-length part)) (string-length text)) (None))
              ((text-at? text at part) (Some at))
              (else (loop (+ at 1))))))

    ;; The offset of the first `char` in the text.

    (define (string-index (text String) (char Char)) (→ (Option I64))
      (string-search text (make-string 1 char) 0))

    ;; The offset of the last `char` in the text.

    (define (string-index-right (text String) (char Char)) (→ (Option I64))
      (let ((part (make-string 1 char)))
        (let loop ((at (- (string-length text) (string-length part))))
          (cond ((< at 0) (None))
                ((text-at? text at part) (Some at))
                (else (loop (- at 1)))))))

    (define (string-prefix? (prefix String) (text String)) (→ Bool)
      (text-at? text 0 prefix))

    (define (string-suffix? (suffix String) (text String)) (→ Bool)
      (text-at? text (- (string-length text) (string-length suffix)) suffix))

    ;; ---- UTF-8 ----

    ;; Decoding is strict, as a fatal `TextDecoder` is: the first
    ;; ill-formed sequence fails the whole decode, nothing is replaced,
    ;; and a byte order mark stays text. A Utf8-Error is the offset of the
    ;; first byte of the first ill-formed sequence: its lead, or the stray
    ;; continuation or invalid byte that stands alone.
    (record Utf8-Error
      ((offset I64)))

    ;; What a lead byte says of its sequence: the sequence's length in
    ;; bytes, the range its second byte must fall in, and the bits the lead
    ;; contributes to the scalar.
    (record Lead
      ((width I64)
       (low I32)
       (high I32)
       (bits I32)))

    ;; Table 3-7 of the Unicode Standard, the well-formed sequences. Each
    ;; continuation is 80..BF, except that the second byte's range narrows
    ;; after four leads: E0 and F0 would otherwise begin overlong forms, ED
    ;; a surrogate, and F4 a code beyond U+10FFFF. C0, C1 and F5..FF begin
    ;; nothing, and neither does a continuation.

    (define (lead (byte I32)) (→ (Option Lead))
      (cond ((< byte 128) (Some (new Lead (width 1) (low 0) (high 0) (bits byte))))
            ((< byte 194) (None))
            ((< byte 224) (Some (new Lead (width 2) (low 128) (high 191) (bits (i32-and byte 31)))))
            ((= byte 224) (Some (new Lead (width 3) (low 160) (high 191) (bits 0))))
            ((= byte 237) (Some (new Lead (width 3) (low 128) (high 159) (bits 13))))
            ((< byte 240) (Some (new Lead (width 3) (low 128) (high 191) (bits (i32-and byte 15)))))
            ((= byte 240) (Some (new Lead (width 4) (low 144) (high 191) (bits 0))))
            ((< byte 244) (Some (new Lead (width 4) (low 128) (high 191) (bits (i32-and byte 7)))))
            ((= byte 244) (Some (new Lead (width 4) (low 128) (high 143) (bits 4))))
            (else (None))))

    ;; The byte at `index`, if the bytes reach that far and it is in the
    ;; range from `low` to `high`.

    (define (continuation (bytes Bytes) (index I64) (low I32) (high I32)) (→ (Option I32))
      (if (< index (array-length bytes))
          (let ((byte (u8->i32 (array-ref bytes index))))
            (if (and (<= low byte) (<= byte high)) (Some byte) (None)))
          (None)))

    ;; The scalar whose sequence starts at `index`, and the index after it,
    ;; or None if the sequence is ill-formed or the bytes end inside it.
    ;; Each continuation adds its low six bits.

    (define (sequence-at (bytes Bytes) (index I64)) (→ (Option (Pair Char I64)))
      (match (lead (u8->i32 (array-ref bytes index)))
        ((None) (None))
        ((Some lead)
         (let loop ((next 1) (code (● lead bits)))
           (if (= next (● lead width))
               (Some (Pair (i32->char code) (+ index next)))
               (match (continuation bytes
                                    (+ index next)
                                    (if (= next 1) (● lead low) 128)
                                    (if (= next 1) (● lead high) 191))
                 ((None) (None))
                 ((Some byte)
                  (loop (+ next 1) (i32-or (i32-shift-left code 6) (i32-and byte 63))))))))))

    ;; The text the bytes are the UTF-8 of, once each sequence is checked.

    (define (utf8->string (bytes Bytes)) (→ (Result String Utf8-Error))
      (let loop ((index 0))
        (cond ((= index (array-length bytes)) (Ok (trusted-utf8->string bytes)))
              ((< (u8->i32 (array-ref bytes index)) 128) (loop (+ index 1)))
              (else (match (sequence-at bytes index)
                      ((None) (Err (new Utf8-Error (offset index))))
                      ((Some decoded) (loop (● decoded second))))))))

    ;; A text's scalars: one for each byte that is not a continuation, so
    ;; one array of that length, local to this call, holds them all. The
    ;; text is well formed, so a lead's high bits give its sequence's
    ;; width, and each continuation adds its low six bits.

    (define (string->utf32-array (text String)) (→ (Array Char))
      (let ((chars (make-array (scalar-count text) #\space)))
        (let loop ((at 0) (count 0))
          (if (= at (string-length text))
              chars
              (let* ((lead (u8->i32 (string-byte text at)))
                     (width (cond ((< lead 128) 1) ((< lead 224) 2) ((< lead 240) 3) (else 4))))
                (array-set! chars count (scalar-at text at lead width))
                (loop (+ at width) (+ count 1)))))))

    (define (scalar-count (text String)) (→ I64)
      (let loop ((at 0) (count 0))
        (cond ((= at (string-length text)) count)
              ((= (i32-and (u8->i32 (string-byte text at)) 192) 128) (loop (+ at 1) count))
              (else (loop (+ at 1) (+ count 1))))))

    (define (scalar-at (text String) (at I64) (lead I32) (width I64)) (→ Char)
      (let loop ((next 1)
                 (code (i32-and lead (case width ((1) 127) ((2) 31) ((3) 15) (else 7)))))
        (if (= next width)
            (i32->char code)
            (loop (+ next 1)
                  (i32-or (i32-shift-left code 6)
                          (i32-and (u8->i32 (string-byte text (+ at next))) 63))))))

    ;; A Char that is not a Unicode scalar, a surrogate or a code beyond
    ;; U+10FFFF, can come only from `i32->char`. It encodes as U+FFFD, as
    ;; `TextEncoder` encodes a lone surrogate, so the output is always UTF-8.

    (define (scalar (char Char)) (→ I32)
      (let ((code (char->i32 char)))
        (if (or (< code 0) (> code 1114111) (and (>= code 55296) (<= code 57343))) 65533 code)))

    (define (encoded-width (code I32)) (→ I64)
      (cond ((< code 128) 1)
            ((< code 2048) 2)
            ((< code 65536) 3)
            (else 4)))

    ;; The high bits of a lead byte, which give its sequence's width:
    ;; 0xxxxxxx, 110xxxxx, 1110xxxx or 11110xxx.

    (define (lead-marker (width I64)) (→ I32)
      (case width
        ((1) 0)
        ((2) 192)
        ((3) 224)
        (else 240)))

    ;; Byte `position` of a scalar's encoding. The lead carries the scalar's
    ;; highest bits after its marker; each continuation, 10xxxxxx, carries
    ;; the next six.

    (define (encoded-byte (code I32) (width I64) (position I64)) (→ U8)
      (let ((bits (i32-shift-right/logical code (i64->i32 (* 6 (- (- width 1) position))))))
        (i32->u8
         (if (= position 0) (i32-or (lead-marker width) bits) (i32-or 128 (i32-and bits 63))))))

    ;; The scalars are measured first, so the bytes fill one array of the
    ;; exact length, local to this call.

    (define (utf32-array->string (chars (Array Char))) (→ String)
      (let ((bytes
             (make-array (array-fold (lambda (total char) (+ total (encoded-width (scalar char))))
                                     0
                                     chars)
                         (i32->u8 0))))
        (let loop ((index 0) (offset 0))
          (if (= index (array-length chars))
              (trusted-utf8->string bytes)
              (let* ((code (scalar (array-ref chars index)))
                     (width (encoded-width code)))
                (if (= width 1)
                    (array-set! bytes offset (i32->u8 code))
                    (let place ((position 0))
                      (when (< position width)
                        (array-set! bytes (+ offset position) (encoded-byte code width position))
                        (place (+ position 1)))))
                (loop (+ index 1) (+ offset width)))))))

    ;; ---- Numbers as text ----

    (define (i64->string (n I64)) (→ String)
      (cond ((= n 0) "0")
            ((< n 0) (if (= n -9223372036854775808)
                         "-9223372036854775808"
                         (string-append "-" (i64->string (negate n)))))
            (else (let loop ((n n) (digits (Nil)))
                    (if (= n 0)
                        (list->string digits)
                        (loop (quotient n 10)
                              (Cons (integer->char (+ 48 (remainder n 10))) digits)))))))

    ;; An optionally signed decimal integer, or None if the text is not one
    ;; or does not fit in 64 bits. Digits accumulate negatively, since the
    ;; most negative value has no positive counterpart.

    (define (string->i64 (text String)) (→ (Option I64))
      (let* ((chars (string->utf32-array text))
             (length (array-length chars))
             (negative (and (> length 0) (= (array-ref chars 0) #\-)))
             (start (if (and (> length 0) (or negative (= (array-ref chars 0) #\+))) 1 0)))
        (if (= start length)
            (None)
            (let loop ((index start) (value 0))
              (cond ((= index length)
                     (if negative
                         (Some value)
                         (if (= value -9223372036854775808) (None) (Some (negate value)))))
                    ((not (char-numeric? (array-ref chars index))) (None))
                    ((< value -922337203685477580) (None))
                    ((> (- (* value 10) (digit-value (array-ref chars index))) (* value 10)) (None))
                    (else
                     (loop (+ index 1) (- (* value 10) (digit-value (array-ref chars index))))))))))

    ;; ---- Printing reals ----

    ;; A double prints as the shortest decimal that reads back as it, and
    ;; the nearest such when several are as short, laid out as Rust's `{:?}`
    ;; lays it out: positionally from 1e-4 up to 1e16, with at least one
    ;; fractional digit, and in scientific notation otherwise, its exponent
    ;; signed so the text reads the same in every host ("1e+22", "5e-324").

    (define (f64->string (value F64)) (→ String)
      (cond ((not (= value value)) "+nan.0")
            ((= value (/ 1.0 0.0)) "+inf.0")
            ((= value (/ -1.0 0.0)) "-inf.0")
            (else (string-append (if (< (f64->bits value) 0) "-" "")
                                 (magnitude-text (bits->f64 (i64-and (f64->bits value)
                                                                     9223372036854775807)))))))

    (define (magnitude-text (value F64)) (→ String)
      (cond ((= value 0.0) "0.0")
            ((or (< value 1e-4) (>= value 1e16)) (scientific (shortest-digits value)))
            (else (positional (shortest-digits value)))))

    ;; 0.d1 d2 ... dn × 10^exponent, d1 nonzero.
    (record Decimal
      ((digits String)
       (exponent I64)))

    (define (positional (decimal Decimal)) (→ String)
      (let* ((digits (● decimal digits))
             (n (string-length digits))
             (k (● decimal exponent)))
        (cond ((<= k 0) (string-append "0." (make-string (negate k) #\0) digits))
              ((< k n) (string-append (substring digits 0 k) "." (substring digits k n)))
              (else (string-append digits (make-string (- k n) #\0) ".0")))))

    (define (scientific (decimal Decimal)) (→ String)
      (let* ((digits (● decimal digits))
             (n (string-length digits))
             (power (- (● decimal exponent) 1)))
        (string-append (substring digits 0 1)
                       (if (> n 1) (string-append "." (substring digits 1 n)) "")
                       (if (< power 0) "e-" "e+")
                       (i64->string (abs power)))))

    ;; ---- Printing reals: the shortest digits ----

    ;; The double is mant × 2^exp, and its rounding interval reaches minus
    ;; below and plus above in the same units: half the gaps to its
    ;; neighbours, the lower half as large for a power of two. The ends
    ;; round to the double itself when its mantissa is even.
    (record Decoded
      ((mant I64)
       (minus I64)
       (plus I64)
       (exp I64)
       (inclusive Bool)))

    (define (decode-real (value F64)) (→ Decoded)
      (let* ((bits (f64->bits value))
             (biased (i64-and (i64-shift-right bits 52) 2047))
             (fraction (i64-and bits 4503599627370495))
             (mant (if (= biased 0) (i64-shift-left fraction 1) (i64-or fraction 4503599627370496)))
             (even (= (i64-and mant 1) 0))
             (exp (- biased 1075)))
        (cond ((= biased 0) (new Decoded (mant mant) (minus 1) (plus 1) (exp exp) (inclusive even)))
              ((= fraction 0)
               (new Decoded
                 (mant (i64-shift-left mant 2))
                 (minus 1)
                 (plus 2)
                 (exp (- exp 2))
                 (inclusive even)))
              (else
               (new Decoded
                 (mant (i64-shift-left mant 1))
                 (minus 1)
                 (plus 1)
                 (exp (- exp 1))
                 (inclusive even))))))

    ;; Steele and White's free-format digits, as Dragon4 and Rust's flt2dec
    ;; produce them: with mant, minus and plus scaled so the first digit is
    ;; mant / scale, each step emits a digit and stops once the digits so
    ;; far, or one more than the last, fall inside the interval. Exact
    ;; arithmetic on big naturals keeps every step a decision, not a guess.
    (record Bounds
      ((mant (List I64))
       (minus (List I64))
       (plus (List I64))
       (scale (List I64))))

    (define (shortest-digits (value F64)) (→ Decimal)
      (let* ((decoded (decode-real value))
             (k (estimate-exponent (+ (● decoded mant) (● decoded plus)) (● decoded exp)))
             (rounding (if (● decoded inclusive) 1 0))
             (bounds (scaled-bounds decoded k)))
        (if (< (big-compare (● bounds scale) (big-add (● bounds mant) (● bounds plus) 0)) rounding)
            (next-digit bounds rounding (+ k 1) (Nil))
            (next-digit (bounds-times-ten bounds) rounding k (Nil)))))

    ;; About log10 of mant × 2^exp, rounded down, and at most one too small:
    ;; 1292913986 / 2^32 is just under log10 2.
    (define (estimate-exponent (mant I64) (exp I64)) (→ I64)
      (i64-shift-right (* (+ (bit-length (- mant 1)) exp) 1292913986) 32))

    (define (bit-length (n I64)) (→ I64)
      (if (= n 0) 0 (+ 1 (bit-length (i64-shift-right/logical n 1)))))

    ;; mant, minus and plus over scale, as naturals, divided by 10^k.
    (define (scaled-bounds (decoded Decoded) (k I64)) (→ Bounds)
      (let* ((exp (● decoded exp))
             (natural (lambda (n) (big-shift (big n) (max exp 0))))
             (bounds (new Bounds
                       (mant (natural (● decoded mant)))
                       (minus (natural (● decoded minus)))
                       (plus (natural (● decoded plus)))
                       (scale (big-shift (big 1) (max (negate exp) 0))))))
        (if (>= k 0)
            (Bounds-scale-set bounds (big-times-ten-to (● bounds scale) k))
            (new Bounds
              (mant (big-times-ten-to (● bounds mant) (negate k)))
              (minus (big-times-ten-to (● bounds minus) (negate k)))
              (plus (big-times-ten-to (● bounds plus) (negate k)))
              (scale (● bounds scale))))))

    (define (bounds-times-ten (bounds Bounds)) (→ Bounds)
      (new Bounds
        (mant (big-times-small (● bounds mant) 10 0))
        (minus (big-times-small (● bounds minus) 10 0))
        (plus (big-times-small (● bounds plus) 10 0))
        (scale (● bounds scale))))

    ;; `digits` so far, the last first. Rounding down leaves the digits
    ;; inside the interval when mant is below minus; rounding up does when
    ;; scale − mant is below plus. When both do, the nearer wins, a tie
    ;; rounding up.
    (define (next-digit (bounds Bounds) (rounding I64) (k I64) (digits (List I64))) (→ Decimal)
      (let* ((step (divide-digit (● bounds mant) (● bounds scale)))
             (mant (● step rest))
             (digits (Cons (● step digit) digits))
             (down (< (big-compare mant (● bounds minus)) rounding))
             (up (< (big-compare (● bounds scale) (big-add mant (● bounds plus) 0)) rounding)))
        (cond ((and up (or (not down) (>= (big-compare (big-shift mant 1) (● bounds scale)) 0)))
               (decimal-of (round-up-digits digits) k (+ (length digits) 1)))
              ((or down up) (decimal-of digits k (length digits)))
              (else
               (next-digit (bounds-times-ten (Bounds-mant-set bounds mant)) rounding k digits)))))

    ;; One more than the digits, the last first: a carry past the first
    ;; digit makes them 1 and zeros, one longer.
    (define (round-up-digits (digits (List I64))) (→ (List I64))
      (match digits
        ((Nil) (list 1))
        ((Cons digit rest)
         (if (= digit 9) (Cons 0 (round-up-digits rest)) (Cons (+ digit 1) rest)))))

    ;; Digits that grew past `count` carried into a new first digit.
    (define (decimal-of (digits (List I64)) (k I64) (count I64)) (→ Decimal)
      (new Decimal
        (digits (list->string (map (lambda (digit) (integer->char (+ digit 48))) (reverse digits))))
        (exponent (if (> (length digits) count) (+ k 1) k))))

    ;; The digit mant / scale, below 10, and the remainder, by subtracting
    ;; 8, 4, 2 and 1 times scale where they fit.
    (record Quotient
      ((digit I64)
       (rest (List I64))))

    (define (divide-digit (mant (List I64)) (scale (List I64))) (→ Quotient)
      (fold-left (lambda (division bit)
                   (let ((part (big-shift scale bit)))
                     (if (>= (big-compare (● division rest) part) 0)
                         (new Quotient
                           (digit (+ (● division digit) (i64-shift-left 1 bit)))
                           (rest (big-sub (● division rest) part 0)))
                         division)))
                 (new Quotient (digit 0) (rest mant))
                 (list 3 2 1 0)))

    ;; ---- Printing reals: big naturals ----

    ;; A natural as base-2^32 limbs, the least significant first, with no
    ;; zero limb on top: zero has none. Every limb is an I64 below 2^32, so
    ;; a limb times a factor below 2^31, plus a carry, fits in an I64.

    (define (big (n I64)) (→ (List I64))
      (if (= n 0) (Nil) (Cons (i64-and n 4294967295) (big (i64-shift-right/logical n 32)))))

    (define (big-add (a (List I64)) (b (List I64)) (carry I64)) (→ (List I64))
      (match a
        ((Nil) (if (= carry 0) b (big-add b (big carry) 0)))
        ((Cons x a-rest)
         (match b
           ((Nil) (big-add b a carry))
           ((Cons y b-rest)
            (let ((sum (+ (+ x y) carry)))
              (Cons (i64-and sum 4294967295) (big-add a-rest b-rest (i64-shift-right sum 32)))))))))

    ;; a − b, for a >= b.
    (define (big-sub (a (List I64)) (b (List I64)) (borrow I64)) (→ (List I64))
      (match a
        ((Nil) (Nil))
        ((Cons x a-rest)
         (let* ((y (match b ((Nil) 0) ((Cons y _) y)))
                (difference (- (- x y) borrow))
                (rest (big-sub a-rest
                               (match b ((Nil) (Nil)) ((Cons _ b-rest) b-rest))
                               (if (< difference 0) 1 0)))
                (limb (if (< difference 0) (+ difference 4294967296) difference)))
           (if (and (= limb 0) (null? rest)) (Nil) (Cons limb rest))))))

    (define (big-times-small (a (List I64)) (factor I64) (carry I64)) (→ (List I64))
      (match a
        ((Nil) (big carry))
        ((Cons x rest)
         (let ((product (+ (* x factor) carry)))
           (Cons (i64-and product 4294967295)
                 (big-times-small rest factor (i64-shift-right product 32)))))))

    (define (big-times-ten-to (a (List I64)) (k I64)) (→ (List I64))
      (if (>= k 9)
          (big-times-ten-to (big-times-small a 1000000000 0) (- k 9))
          (big-times-small a (fold-left (lambda (power _) (* power 10)) 1 (iota k)) 0)))

    ;; a × 2^bits: whole limbs of zeros below, then a shift within a limb.
    (define (big-shift (a (List I64)) (bits I64)) (→ (List I64))
      (if (null? a)
          a
          (append (map (lambda (_) 0) (iota (quotient bits 32)))
                  (big-times-small a (i64-shift-left 1 (modulo bits 32)) 0))))

    ;; -1, 0 or 1 as a is below, equal to or above b.
    (define (big-compare (a (List I64)) (b (List I64))) (→ I64)
      (let ((count-a (length a))
            (count-b (length b)))
        (cond ((< count-a count-b) -1)
              ((> count-a count-b) 1)
              (else (compare-limbs (reverse a) (reverse b))))))

    (define (compare-limbs (a (List I64)) (b (List I64))) (→ I64)
      (match a
        ((Nil) 0)
        ((Cons x a-rest)
         (match b
           ((Nil) 0)
           ((Cons y b-rest)
            (cond ((< x y) -1) ((> x y) 1) (else (compare-limbs a-rest b-rest))))))))

    ;; ---- Representing values ----

    ;; Representations are pure. Containers preserve their elements' notation,
    ;; including quotes and escapes.
    (typeclass (Repr T)
      (declare (repr (value T)) (→ String)))

    ;; `(deriving Repr)` on a record or an enum is a use of this macro, in
    ;; the form the expander's "Deriving" section describes. A type of one
    ;; case, as a record is, is written as its construction by label, and
    ;; a case among several as its call.

    (define-syntax derive-repr
      (syntax-rules ()
        ((_ (name param ...) (case text (field label label-text type) ...))
         (instance (Repr (name param ...))
           (⊨ (Repr param) ...)
           (define repr
             (lambda (value)
               (match value
                 ((case field ...)
                  (string-concatenate
                   (list "(new "
                         text
                         (string-append " (" label-text " " (repr field) ")") ...
                         ")"))))))))
        ((_ (name param ...) (case text (field label label-text type) ...) ...)
         (instance (Repr (name param ...))
           (⊨ (Repr param) ...)
           (define repr
             (lambda (value)
               (match value
                 ((case field ...)
                  (string-concatenate
                   (list "(" text (string-append " " (repr field)) ... ")"))) ...)))))))

    (instance (Repr I64)
      (define (repr (value I64)) (→ String)
        (i64->string value)))

    (instance (Repr I32)
      (define (repr (value I32)) (→ String)
        (i64->string (i32->i64 value))))

    (instance (Repr U8)
      (define (repr (value U8)) (→ String)
        (i64->string (i32->i64 (u8->i32 value)))))

    (instance (Repr F64)
      (define (repr (value F64)) (→ String)
        (f64->string value)))

    (instance (Repr F32)
      (define (repr (value F32)) (→ String)
        (f64->string (f32->f64 value))))

    (instance (Repr Bool)
      (define (repr (value Bool)) (→ String)
        (if value "#t" "#f")))

    (instance (Repr Unit)
      (define (repr (value Unit)) (→ String)
        "()"))

    (instance (Repr Char)
      (define (repr (char Char)) (→ String)

        (cond ((= char #\space) "#\\space")
              ((= char #\newline) "#\\newline")
              ((= char #\tab) "#\\tab")
              (else (string-append "#\\" (make-string 1 char))))))

    (instance (Repr String)
      (define (repr (text String)) (→ String)

        (string-append "\""
                       (string-concatenate (map repr-escape (string->list text)))
                       "\"")))

    (define (repr-escape (char Char)) (→ String)
      (cond ((= char #\") "\\\"")
            ((= char #\\) "\\\\")
            ((= char #\newline) "\\n")
            ((= char #\return) "\\r")
            ((= char #\tab) "\\t")
            (else (make-string 1 char))))

    (instance (Repr (List T))
      (⊨ (Repr T))
      (define (repr (items (List T))) (→ String)

        (string-append "(" (string-join (map repr items) " ") ")")))

    (instance (Repr (Array T))
      (⊨ (Repr T))
      (define (repr (items (Array T))) (→ String)

        (string-append "#(" (string-join (map repr (array->list items)) " ") ")")))

    (instance (Repr (Option T))
      (⊨ (Repr T))
      (define (repr (value (Option T))) (→ String)

        (match value
          ((Some item) (string-append "(Some " (repr item) ")"))
          ((None) "(None)"))))

    (instance (Repr (Result T E))
      (⊨ (Repr T) (Repr E))
      (define (repr (value (Result T E))) (→ String)

        (match value
          ((Ok item) (string-append "(Ok " (repr item) ")"))
          ((Err error) (string-append "(Err " (repr error) ")")))))

    (instance (Repr (Pair A B))
      (⊨ (Repr A) (Repr B))
      (define (repr (value (Pair A B))) (→ String)

        (match value
          ((Pair first second)
           (string-append "(Pair " (repr first) " " (repr second) ")")))))

    ))

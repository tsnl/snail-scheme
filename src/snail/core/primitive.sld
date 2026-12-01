;; The operations the backend implements directly, each declared with its
;; type. `(primitive name type)` is accepted only here: as `extern` declares
;; a foreign function, it declares an operation the compiler supplies, and
;; binds `name` to the global `prim:name`, the name the checker, mono and the
;; backend know it by. An operation that is one WebAssembly instruction
;; names it, `(primitive name type "instruction")`, and the backend emits
;; that instruction over its operands; the backend writes out the others. Other libraries import the names they build on, as
;; (snail core base) does. The library has no module of its own, since
;; nothing it declares has a body.
;;
;; A generic type quantifies its variables in the order they first occur.
;; The writers of mutable cells change what they are given, and every
;; operation on a cell but its length performs `Mut`. `array-set!` and
;; `array-copy!` write an `Array` in place, which only a program that
;; declares `(legacy-mutation)` and the reuse pass do. No other operation
;; changes anything, though some can trap.
(define-library (snail core primitive)
  (export
   unit panic
   make-prompt with-prompt suspend
   i32-add i32-sub i32-mul i32-quotient i32-remainder i32-and i32-or i32-xor
   i32-shift-left i32-shift-right i32-shift-right/logical i32-eq i32-lt i32-le i32-gt i32-ge
   i64-add i64-sub i64-mul i64-quotient i64-remainder i64-and i64-or i64-xor
   i64-shift-left i64-shift-right i64-shift-right/logical i64-eq i64-lt i64-le i64-gt i64-ge
   f32-add f32-sub f32-mul f32-div f32-min f32-max f32-eq f32-lt f32-le f32-gt f32-ge
   f32-sqrt f32-abs f32-negate f32-floor f32-ceiling f32-truncate f32-round
   f64-add f64-sub f64-mul f64-div f64-min f64-max f64-eq f64-lt f64-le f64-gt f64-ge
   f64-sqrt f64-abs f64-negate f64-floor f64-ceiling f64-truncate f64-round
   i32->i64
   i64->i32
   i64->f64
   f64->i64
   i32->f64
   f64->i32
   i32->f32
   f32->i32
   i64->f32
   f32->i64
   f32->f64
   f64->f32
   f32->bits bits->f32 f64->bits bits->f64 bool->i32 i32->bool u8->i32 i32->u8 char->i32 i32->char
   string-length
   string-byte
   string-append
   substring
   string=?
   string-compare
   string->utf8
   trusted-utf8->string
   array-length array-ref array-append subarray make-array array-set array-replace-range
   empty-array array-set! array-copy array-copy!
   make-ref ref-get ref-set!
   make-mut-array mut-array-length mut-array-ref mut-array-set! mut-array-copy!
   array->mut-array mut-array->array)
  (import
   (snail core forms))
  (begin

    ;; ---- Control ----

    (primitive unit (Fn → Unit))
    (primitive panic (∀ (A) (Fn String → A)))

    ;; ---- Top-level values ----

    ;; A top-level value is its thunk's result, which its module keeps: the
    ;; expander wraps the initializer of `(define name value)` in this, and
    ;; a read of `name` calls it. No program names it, so it is not
    ;; exported. The thunk takes nothing and performs nothing, so an
    ;; initializer holds no capability and the value it caches is the only
    ;; one it could have computed.
    (primitive cached-thunk (∀ (A) (Fn (Fn → A) → (Fn → A))))

    ;; ---- Prompts ----

    ;; The one way a computation stops short of its result, which `effect`
    ;; and `handle` are lowered onto, and which (snail core task) uses
    ;; directly until its tasks are an effect too. `(suspend prompt value)`
    ;; stops the body of the nearest `with-prompt` of that prompt around
    ;; it, and hands `value` to that call's handler, with `resume`, the
    ;; rest of the body: `(resume answer)` goes on from the suspension,
    ;; whose value is `answer`, to the body's end, and answers the body's
    ;; value. The handler's value is the value of the `with-prompt`, as the
    ;; body's is when nothing suspends.
    ;;
    ;; - The handler runs outside its `with-prompt`: a suspension it makes
    ;;   goes to the next one out.
    ;; - `resume` is an ordinary function, which may be kept and called
    ;;   later, once: a second call panics. Resumed, the body is under the
    ;;   same `with-prompt` again, so its next suspension reaches the same
    ;;   handler.
    ;; - Suspending to a prompt with no `with-prompt` around it panics.
    ;;
    ;; A prompt is a value like any other: one made at the top level is
    ;; every caller's, and one made in a function is its own.
    (primitive make-prompt (∀ (S R) (Fn → (Prompt S R))))
    (primitive with-prompt
               (∀ (S R A E)
                  (Fn (Prompt S R) (Fn → A ! E) (Fn S (Fn R → A ! E) → A ! E) → A ! E)))
    (primitive suspend (∀ (S R) (Fn (Prompt S R) S → R ! Suspend)))

    ;; `(abort prompt value)` suspends as `suspend` does, but says that
    ;; nothing will resume it: the frames between it and its `with-prompt`
    ;; only unwind, none is saved, and the `resume` its handler receives
    ;; panics if called. An operation that answers Never is lowered onto
    ;; it, so an exception costs what unwinding costs. No program names
    ;; it, so it is not exported.
    (primitive abort (∀ (S R A) (Fn (Prompt S R) S → A ! Suspend)))

    ;; ---- Integers ----

    (primitive i32-add (Fn I32 I32 → I32) "i32.add")
    (primitive i32-sub (Fn I32 I32 → I32) "i32.sub")
    (primitive i32-mul (Fn I32 I32 → I32) "i32.mul")
    (primitive i32-quotient (Fn I32 I32 → I32) "i32.div_s")
    (primitive i32-remainder (Fn I32 I32 → I32) "i32.rem_s")
    (primitive i32-and (Fn I32 I32 → I32) "i32.and")
    (primitive i32-or (Fn I32 I32 → I32) "i32.or")
    (primitive i32-xor (Fn I32 I32 → I32) "i32.xor")
    (primitive i32-shift-left (Fn I32 I32 → I32) "i32.shl")
    (primitive i32-shift-right (Fn I32 I32 → I32) "i32.shr_s")
    (primitive i32-shift-right/logical (Fn I32 I32 → I32) "i32.shr_u")
    (primitive i32-eq (Fn I32 I32 → Bool) "i32.eq")
    (primitive i32-lt (Fn I32 I32 → Bool) "i32.lt_s")
    (primitive i32-le (Fn I32 I32 → Bool) "i32.le_s")
    (primitive i32-gt (Fn I32 I32 → Bool) "i32.gt_s")
    (primitive i32-ge (Fn I32 I32 → Bool) "i32.ge_s")
    (primitive i64-add (Fn I64 I64 → I64) "i64.add")
    (primitive i64-sub (Fn I64 I64 → I64) "i64.sub")
    (primitive i64-mul (Fn I64 I64 → I64) "i64.mul")
    (primitive i64-quotient (Fn I64 I64 → I64) "i64.div_s")
    (primitive i64-remainder (Fn I64 I64 → I64) "i64.rem_s")
    (primitive i64-and (Fn I64 I64 → I64) "i64.and")
    (primitive i64-or (Fn I64 I64 → I64) "i64.or")
    (primitive i64-xor (Fn I64 I64 → I64) "i64.xor")
    (primitive i64-shift-left (Fn I64 I64 → I64) "i64.shl")
    (primitive i64-shift-right (Fn I64 I64 → I64) "i64.shr_s")
    (primitive i64-shift-right/logical (Fn I64 I64 → I64) "i64.shr_u")
    (primitive i64-eq (Fn I64 I64 → Bool) "i64.eq")
    (primitive i64-lt (Fn I64 I64 → Bool) "i64.lt_s")
    (primitive i64-le (Fn I64 I64 → Bool) "i64.le_s")
    (primitive i64-gt (Fn I64 I64 → Bool) "i64.gt_s")
    (primitive i64-ge (Fn I64 I64 → Bool) "i64.ge_s")

    ;; ---- Floats ----

    (primitive f32-add (Fn F32 F32 → F32) "f32.add")
    (primitive f32-sub (Fn F32 F32 → F32) "f32.sub")
    (primitive f32-mul (Fn F32 F32 → F32) "f32.mul")
    (primitive f32-div (Fn F32 F32 → F32) "f32.div")
    (primitive f32-min (Fn F32 F32 → F32) "f32.min")
    (primitive f32-max (Fn F32 F32 → F32) "f32.max")
    (primitive f32-eq (Fn F32 F32 → Bool) "f32.eq")
    (primitive f32-lt (Fn F32 F32 → Bool) "f32.lt")
    (primitive f32-le (Fn F32 F32 → Bool) "f32.le")
    (primitive f32-gt (Fn F32 F32 → Bool) "f32.gt")
    (primitive f32-ge (Fn F32 F32 → Bool) "f32.ge")
    (primitive f32-sqrt (Fn F32 → F32) "f32.sqrt")
    (primitive f32-abs (Fn F32 → F32) "f32.abs")
    (primitive f32-negate (Fn F32 → F32) "f32.neg")
    (primitive f32-floor (Fn F32 → F32) "f32.floor")
    (primitive f32-ceiling (Fn F32 → F32) "f32.ceil")
    (primitive f32-truncate (Fn F32 → F32) "f32.trunc")
    (primitive f32-round (Fn F32 → F32) "f32.nearest")
    (primitive f64-add (Fn F64 F64 → F64) "f64.add")
    (primitive f64-sub (Fn F64 F64 → F64) "f64.sub")
    (primitive f64-mul (Fn F64 F64 → F64) "f64.mul")
    (primitive f64-div (Fn F64 F64 → F64) "f64.div")
    (primitive f64-min (Fn F64 F64 → F64) "f64.min")
    (primitive f64-max (Fn F64 F64 → F64) "f64.max")
    (primitive f64-eq (Fn F64 F64 → Bool) "f64.eq")
    (primitive f64-lt (Fn F64 F64 → Bool) "f64.lt")
    (primitive f64-le (Fn F64 F64 → Bool) "f64.le")
    (primitive f64-gt (Fn F64 F64 → Bool) "f64.gt")
    (primitive f64-ge (Fn F64 F64 → Bool) "f64.ge")
    (primitive f64-sqrt (Fn F64 → F64) "f64.sqrt")
    (primitive f64-abs (Fn F64 → F64) "f64.abs")
    (primitive f64-negate (Fn F64 → F64) "f64.neg")
    (primitive f64-floor (Fn F64 → F64) "f64.floor")
    (primitive f64-ceiling (Fn F64 → F64) "f64.ceil")
    (primitive f64-truncate (Fn F64 → F64) "f64.trunc")
    (primitive f64-round (Fn F64 → F64) "f64.nearest")

    ;; ---- Conversions ----

    (primitive i32->i64 (Fn I32 → I64) "i64.extend_i32_s")
    (primitive i64->i32 (Fn I64 → I32) "i32.wrap_i64")
    (primitive i64->f64 (Fn I64 → F64) "f64.convert_i64_s")
    (primitive f64->i64 (Fn F64 → I64) "i64.trunc_sat_f64_s")
    (primitive i32->f64 (Fn I32 → F64) "f64.convert_i32_s")
    (primitive f64->i32 (Fn F64 → I32) "i32.trunc_sat_f64_s")
    (primitive i32->f32 (Fn I32 → F32) "f32.convert_i32_s")
    (primitive f32->i32 (Fn F32 → I32) "i32.trunc_sat_f32_s")
    (primitive i64->f32 (Fn I64 → F32) "f32.convert_i64_s")
    (primitive f32->i64 (Fn F32 → I64) "i64.trunc_sat_f32_s")
    (primitive f32->f64 (Fn F32 → F64) "f64.promote_f32")
    (primitive f64->f32 (Fn F64 → F32) "f32.demote_f64")
    (primitive f32->bits (Fn F32 → I32) "i32.reinterpret_f32")
    (primitive bits->f32 (Fn I32 → F32) "f32.reinterpret_i32")
    (primitive f64->bits (Fn F64 → I64) "i64.reinterpret_f64")
    (primitive bits->f64 (Fn I64 → F64) "f64.reinterpret_i64")
    (primitive bool->i32 (Fn Bool → I32))
    (primitive i32->bool (Fn I32 → Bool))
    (primitive u8->i32 (Fn U8 → I32))
    (primitive i32->u8 (Fn I32 → U8))
    (primitive char->i32 (Fn Char → I32))
    (primitive i32->char (Fn I32 → Char))

    ;; ---- Text ----

    ;; A String is the UTF-8 encoding of its scalars, and every construction
    ;; keeps it well formed. Its length and offsets count bytes; `substring`
    ;; traps unless both its offsets begin scalars. Comparing bytes compares
    ;; scalars, since UTF-8 keeps their order. `string-byte` reads one byte
    ;; of the encoding, not a scalar. The conversions copy.
    ;; `trusted-utf8->string` is the one that does not check: its caller
    ;; proves the bytes are UTF-8, as (snail core base) does when it decodes
    ;; or encodes them.
    (primitive string-length (Fn String → I64))
    (primitive string-byte (Fn String I64 → U8))
    (primitive string-append (Fn String String → String))
    (primitive substring (Fn String I64 I64 → String))
    (primitive string=? (Fn String String → Bool))
    (primitive string-compare (Fn String String → I32))
    (primitive string->utf8 (Fn String → (Array U8)))
    (primitive trusted-utf8->string (Fn (Array U8) → String))

    ;; ---- Arrays ----

    ;; An array shares its mutable slots. (snail core base)'s `array`
    ;; writes one out by its items.
    (primitive empty-array (∀ (A) (Fn → (Array A))))
    (primitive array-length (∀ (A) (Fn (Array A) → I64)))
    (primitive array-ref (∀ (A) (Fn (Array A) I64 → A)))
    (primitive array-append (∀ (A) (Fn (Array A) (Array A) → (Array A))))
    (primitive subarray (∀ (A) (Fn (Array A) I64 I64 → (Array A))))
    (primitive make-array (∀ (A) (Fn I64 A → (Array A))))
    (primitive array-set (∀ (A) (Fn (Array A) I64 A → (Array A))))

    (primitive array-replace-range (∀ (A) (Fn (Array A) I64 (Array A) I64 I64 → (Array A))))

    (primitive array-set! (∀ (A) (Fn (Array A) I64 A → Unit)))
    (primitive array-copy (∀ (A) (Fn (Array A) → (Array A))))
    (primitive array-copy! (∀ (A) (Fn (Array A) I64 (Array A) I64 I64 → Unit)))

    ;; ---- Mutable cells ----

    ;; A `Ref` is one mutable slot, and a `Mut-Array` a fixed count of
    ;; them, laid out as an `Array` of the same items is. Each is made
    ;; fresh: nothing else holds a new cell, and the conversions copy, so
    ;; a write through a cell shows only through that cell's aliases.
    ;; Indices are checked at full width, as an array's are, and
    ;; `mut-array-copy!` copies correctly between overlapping ranges.
    (primitive make-ref (∀ (A) (Fn A → (Ref A) ! Mut)))
    (primitive ref-get (∀ (A) (Fn (Ref A) → A ! Mut)))
    (primitive ref-set! (∀ (A) (Fn (Ref A) A → Unit ! Mut)))
    (primitive make-mut-array (∀ (A) (Fn I64 A → (Mut-Array A) ! Mut)))
    (primitive mut-array-length (∀ (A) (Fn (Mut-Array A) → I64)))
    (primitive mut-array-ref (∀ (A) (Fn (Mut-Array A) I64 → A ! Mut)))
    (primitive mut-array-set! (∀ (A) (Fn (Mut-Array A) I64 A → Unit ! Mut)))
    (primitive mut-array-copy! (∀ (A) (Fn (Mut-Array A) I64 (Mut-Array A) I64 I64 → Unit ! Mut)))
    (primitive array->mut-array (∀ (A) (Fn (Array A) → (Mut-Array A) ! Mut)))
    (primitive mut-array->array (∀ (A) (Fn (Mut-Array A) → (Array A) ! Mut)))))


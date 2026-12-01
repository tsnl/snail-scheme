;; Wire values: types that implement Serialize and Deserialize. A record or
;; enum value is written as its case's TypeId followed by its fields, so a
;; reader detects data written for a different schema. `deriving` makes
;; both instances from a declaration, through the macros defined here.
(define-library (snail shell wire)
  (export
   Serialize
   encode
   Deserialize
   decode
   Encoder
   Decoder
   Invalid-Wire
   serialize
   deserialize
   read-wire
   derive-serialize
   derive-deserialize)
  (import
   (only (snail core forms) case-id)
   (snail core base)
   (except (snail core primitive) string-append))
  (begin

    ;; ---- Readers and writers ----

    ;; An encoder is the reversed prefix already written. A reader returns
    ;; the decoded value and the first unused position in the same bytes.
    (type Encoder (List U8))
    (record Decoder
      ((bytes Bytes)
       (position I64)))

    (effect Invalid-Wire ((invalid-wire (Fn String → Never))))

    (typeclass (Serialize T)
      (declare (encode (value T) (encoder Encoder)) (→ Encoder)))

    (typeclass (Deserialize T)
      (declare (decode (decoder Decoder)) (→ (Pair T Decoder)) (! Invalid-Wire)))

    (define (bad-wire (why String)) (→ A) (! Invalid-Wire) (∀ (A))
      (absurd (invalid-wire why)))

    (define (serialize (value T)) (→ Bytes) (∀ (T)) (⊨ (Serialize T))
      (list->array (reverse (encode value (Nil)))))

    (define (wire-value (bytes Bytes) (read (Fn Decoder → (Pair T Decoder) ! Invalid-Wire)))
      (→ T) (! Invalid-Wire) (∀ (T))
      (match (read (new Decoder (bytes bytes) (position 0)))
        ((Pair value rest)
         (if (= (● rest position) (array-length bytes)) value
             (bad-wire "wire data has trailing bytes")))))

    (define (read-wire (bytes Bytes) (read (Fn Decoder → (Pair T Decoder) ! Invalid-Wire)))
      (→ (Result T String)) (! Suspend) (∀ (T))
      (call/cc (lambda (exit)
                 (resume exit (handle Invalid-Wire
                                      ((invalid-wire (lambda (why) (resume exit (Err why)))))
                                      (Ok (wire-value bytes read)))))))

    (define (deserialize (bytes Bytes)) (→ T) (∀ (T)) (⊨ (Deserialize T))
      (handle Invalid-Wire ((invalid-wire (lambda (why) (panic why))))
              (wire-value bytes decode)))

    (define (byte-at (bytes Bytes) (at I64)) (→ U8) (! Invalid-Wire)
      (if (>= at (array-length bytes)) (bad-wire "wire data ended early")
          (array-ref bytes at)))

    (define (decode-byte (decoder Decoder)) (→ (Pair U8 Decoder)) (! Invalid-Wire)
      (let ((at (● decoder position)))
        (Pair (byte-at (● decoder bytes) at) (Decoder-position-set decoder (+ at 1)))))

    ;; ---- Variable-length integers ----

    ;; Seven bits per byte, least significant first. The reader advances a
    ;; scalar index and constructs one cursor when the number is complete.
    (define (encode-unsigned (encoder Encoder) (value I64)) (→ Encoder)
      (let ((low (i64->i32 (i64-and value 127))) (rest (i64-shift-right/logical value 7)))
        (if (= rest 0) (Cons (i32->u8 low) encoder)
            (encode-unsigned (Cons (i32->u8 (i32-or low 128)) encoder) rest))))

    (define (decode-unsigned (decoder Decoder)) (→ (Pair I64 Decoder)) (! Invalid-Wire)
      (let ((bytes (● decoder bytes)))
        (let loop ((at (● decoder position)) (shift 0) (value 0))
          (let* ((byte (i32->i64 (u8->i32 (byte-at bytes at))))
                 (value (i64-or value (i64-shift-left (i64-and byte 127) shift))))
            (if (= (i64-and byte 128) 0)
                (Pair value (Decoder-position-set decoder (+ at 1)))
                (loop (+ at 1) (+ shift 7) value))))))

    (define (encode-signed (encoder Encoder) (value I64)) (→ Encoder)
      (encode-unsigned encoder (i64-xor (i64-shift-left value 1) (i64-shift-right value 63))))

    (define (convert (f (Fn A → B)) (decoded (Pair A Decoder))) (→ (Pair B Decoder)) (∀ (A B))
      (match decoded ((Pair value rest) (Pair (f value) rest))))

    (define (decode-signed (decoder Decoder)) (→ (Pair I64 Decoder)) (! Invalid-Wire)
      (convert (lambda (n) (i64-xor (i64-shift-right/logical n 1) (negate (i64-and n 1))))
               (decode-unsigned decoder)))

    ;; ---- Derived instances ----

    ;; Each field consumes exactly its own input and passes the remainder to
    ;; the next field. The schema id still precedes the first field.
    (define-syntax encode-fields
      (syntax-rules ()
        ((_ encoder) encoder)
        ((_ encoder field more ...) (encode-fields (encode field encoder) more ...))))

    (define-syntax decode-fields
      (syntax-rules ()
        ((_ decoder () value) (Pair value decoder))
        ((_ decoder (field more ...) value)
         (match (decode decoder)
           ((Pair field rest) (decode-fields rest (more ...) value))))))

    (define-syntax derive-serialize
      (syntax-rules ()
        ((_ (name param ...) (case text (field label label-text type) ...) ...)
         (instance (Serialize (name param ...))
           (⊨ (Serialize param) ...)
           (define encode
             (lambda (value encoder)
               (match value
                 ((case field ...)
                  (encode-fields (encode-signed encoder (i32->i64 (case-id case))) field ...))
                 ...)))))))

    (define-syntax derive-deserialize
      (syntax-rules ()
        ((_ (name param ...) (case text (field label label-text type) ...) ...)
         (instance (Deserialize (name param ...))
           (⊨ (Deserialize param) ...)
           (define decode
             (lambda (decoder)
               (match (decode-signed decoder)
                 ((Pair id rest)
                  (cond ((= (i64->i32 id) (case-id case))
                         (decode-fields rest (field ...) (case field ...))) ...
                         (else (bad-wire "wire data has a different schema")))))))))))

    ;; ---- Scalars, text and collections ----

    (instance (Serialize I64)
      (define (encode (value I64) (encoder Encoder)) (→ Encoder)
        (encode-signed encoder value)))

    (instance (Deserialize I64)
      (define (decode (decoder Decoder)) (→ (Pair I64 Decoder)) (! Invalid-Wire)
        (decode-signed decoder)))

    (instance (Serialize I32)
      (define (encode (value I32) (encoder Encoder)) (→ Encoder)
        (encode-signed encoder (i32->i64 value))))

    (instance (Deserialize I32)
      (define (decode (decoder Decoder)) (→ (Pair I32 Decoder)) (! Invalid-Wire)
        (convert i64->i32 (decode-signed decoder))))

    (instance (Serialize U8)
      (define (encode (value U8) (encoder Encoder)) (→ Encoder)
        (Cons value encoder)))

    (instance (Deserialize U8)
      (define (decode (decoder Decoder)) (→ (Pair U8 Decoder)) (! Invalid-Wire)
        (decode-byte decoder)))

    (instance (Serialize Bool)
      (define (encode (value Bool) (encoder Encoder)) (→ Encoder)
        (Cons (if value 1 0) encoder)))

    (instance (Deserialize Bool)
      (define (decode (decoder Decoder)) (→ (Pair Bool Decoder)) (! Invalid-Wire)
        (convert (lambda (byte) (= byte 1)) (decode-byte decoder))))

    (instance (Serialize Char)
      (define (encode (value Char) (encoder Encoder)) (→ Encoder)
        (encode-unsigned encoder (char->integer value))))

    (instance (Deserialize Char)
      (define (decode (decoder Decoder)) (→ (Pair Char Decoder)) (! Invalid-Wire)
        (convert integer->char (decode-unsigned decoder))))

    (instance (Serialize Unit)
      (define (encode (value Unit) (encoder Encoder)) (→ Encoder)
        encoder))

    (instance (Deserialize Unit)
      (define (decode (decoder Decoder)) (→ (Pair Unit Decoder)) (! Invalid-Wire)
        (Pair (unit) decoder)))

    (instance (Serialize F64)
      (define (encode (value F64) (encoder Encoder)) (→ Encoder)
        (encode-signed encoder (f64->bits value))))

    (instance (Deserialize F64)
      (define (decode (decoder Decoder)) (→ (Pair F64 Decoder)) (! Invalid-Wire)
        (convert bits->f64 (decode-signed decoder))))

    (instance (Serialize F32)
      (define (encode (value F32) (encoder Encoder)) (→ Encoder)
        (encode-signed encoder (i32->i64 (f32->bits value)))))

    (instance (Deserialize F32)
      (define (decode (decoder Decoder)) (→ (Pair F32 Decoder)) (! Invalid-Wire)
        (convert (lambda (bits) (bits->f32 (i64->i32 bits))) (decode-signed decoder))))

    (instance (Serialize String)
      (define (encode (value String) (encoder Encoder)) (→ Encoder)
        (encode (string->utf8 value) encoder)))

    (instance (Deserialize String)
      (define (decode (decoder Decoder)) (→ (Pair String Decoder)) (! Invalid-Wire)
        (match (ann (decode decoder) (Pair Bytes Decoder))
          ((Pair bytes rest)
           (match (utf8->string bytes)
             ((Ok text) (Pair text rest))
             ((Err _) (panic "decoded text is not UTF-8")))))))

    ;; The collection length comes first. Decoding threads the cursor once
    ;; per element, then materializes the requested collection.
    (define (decode-list (decoder Decoder)
                         (read (Fn Decoder → (Pair T Decoder) ! Invalid-Wire)))
      (→ (Pair (List T) Decoder)) (! Invalid-Wire) (∀ (T))
      (match (decode-unsigned decoder)
        ((Pair n start)
         (when (< n 0) (bad-wire "wire collection has a negative length"))
         (let loop ((left n) (rest start) (items (Nil)))
           (if (= left 0) (Pair (reverse items) rest)
               (match (read rest)
                 ((Pair value after) (loop (- left 1) after (Cons value items)))))))))

    (instance (Serialize (Array T))
      (⊨ (Serialize T))
      (define (encode (value (Array T)) (encoder Encoder)) (→ Encoder)
        (array-fold (lambda (out item) (encode item out))
                    (encode-unsigned encoder (array-length value)) value)))

    (instance (Deserialize (Array T))
      (⊨ (Deserialize T))
      (define (decode (decoder Decoder)) (→ (Pair (Array T) Decoder)) (! Invalid-Wire)
        (convert list->array (decode-list decoder decode))))

    (instance (Serialize (List T))
      (⊨ (Serialize T))
      (define (encode (value (List T)) (encoder Encoder)) (→ Encoder)
        (fold-left (lambda (out item) (encode item out))
                   (encode-unsigned encoder (length value)) value)))

    (instance (Deserialize (List T))
      (⊨ (Deserialize T))
      (define (decode (decoder Decoder)) (→ (Pair (List T) Decoder)) (! Invalid-Wire)
        (decode-list decoder decode)))

    (instance (Serialize (Option T))
      (⊨ (Serialize T))
      (define (encode (value (Option T)) (encoder Encoder)) (→ Encoder)
        (match value ((None) (Cons 0 encoder)) ((Some item) (encode item (Cons 1 encoder))))))

    (instance (Deserialize (Option T))
      (⊨ (Deserialize T))
      (define (decode (decoder Decoder)) (→ (Pair (Option T) Decoder)) (! Invalid-Wire)
        (match (decode-byte decoder)
          ((Pair tag rest) (if (= tag 0) (Pair (None) rest)
                               (convert (lambda (v) (Some v)) (decode rest)))))))

    ))

;; SHA-256, as FIPS 180-4 defines it, over a whole byte array, and digests
;; as the lowercase hex Node's `digest('hex')` writes. The compiler names a
;; file it links by this digest, so stage 0 computes it too, and both hosts
;; must agree on every word: a word is an I64 holding an unsigned 32-bit
;; value, and each sum and left shift is masked back to 32 bits, where Wasm's
;; i32 arithmetic would wrap and Chez's integers would grow.
;;
;; "Objects" is the physical representation of what one digest names: the
;; compiler encodes this layout in links, and builders, producers and
;; hosts use the same contract.
(define-library (snail shell compiler digest)
  (export
   sha256
   Sha256
   sha256-start
   sha256-update
   sha256-finish
   bytes->hex
   blob-part-size
   blob-parts-prefix
   blob-raw-path
   blob-directory
   blob-link-symbol
   blob-parent
   blob-digest?
   Blob-Part
   blob-parts)
  (import
   (snail core base))
  (begin

    ;; ---- Words ----

    (define word-mask (→ I64) 4294967295)

    (define (wrap (value I64)) (→ I64)
      (i64-and value word-mask))

    ;; Words written as the standard prints them: eight lowercase hex
    ;; digits each, one space after every word.

    (define (hex-words (text String)) (→ (Array I64))
      (let ((chars (string->utf32-array text)))
        (array-generate (quotient (array-length chars) 9)
                        (lambda (word)
                          (fold-left (lambda (value digit)
                                       (+ (* value 16)
                                          (hex-value (array-ref chars (+ (* word 9) digit)))))
                                     0 (iota 8))))))

    (define (hex-value (char Char)) (→ I64)
      (let ((code (char->integer char)))
        (if (<= code 57) (- code 48) (- code 87))))

    ;; ---- Constants ----

    ;; §5.3.3: the first 32 bits of the fractional parts of the square
    ;; roots of the first eight primes.

    (define initial-state (→ (Array I64))
      (hex-words "6a09e667 bb67ae85 3c6ef372 a54ff53a 510e527f 9b05688c 1f83d9ab 5be0cd19 "))

    ;; §4.2.2: the first 32 bits of the fractional parts of the cube roots
    ;; of the first 64 primes.

    (define round-constants (→ (Array I64))
      (hex-words
       (string-append "428a2f98 71374491 b5c0fbcf e9b5dba5 3956c25b 59f111f1 923f82a4 ab1c5ed5 "
                      "d807aa98 12835b01 243185be 550c7dc3 72be5d74 80deb1fe 9bdc06a7 c19bf174 "
                      "e49b69c1 efbe4786 0fc19dc6 240ca1cc 2de92c6f 4a7484aa 5cb0a9dc 76f988da "
                      "983e5152 a831c66d b00327c8 bf597fc7 c6e00bf3 d5a79147 06ca6351 14292967 "
                      "27b70a85 2e1b2138 4d2c6dfc 53380d13 650a7354 766a0abb 81c2c92e 92722c85 "
                      "a2bfe8a1 a81a664b c24b8b70 c76c51a3 d192e819 d6990624 f40e3585 106aa070 "
                      "19a4c116 1e376c08 2748774c 34b0bcb5 391c0cb3 4ed8aa4a 5b9cca4f 682e6ff3 "
                      "748f82ee 78a5636f 84c87814 8cc70208 90befffa a4506ceb bef9a3f7 c67178f2 ")))

    ;; ---- Word functions ----

    ;; §4.1.2. `rotate` is ROTR; the sigmas mix a word's bits with
    ;; rotations and, for the schedule's small ones, a shift.

    (define (rotate (word I64) (count I64)) (→ I64)
      (i64-or (i64-shift-right/logical word count) (wrap (i64-shift-left word (- 32 count)))))

    (define (big-sigma0 (word I64)) (→ I64)
      (i64-xor (i64-xor (rotate word 2) (rotate word 13)) (rotate word 22)))

    (define (big-sigma1 (word I64)) (→ I64)
      (i64-xor (i64-xor (rotate word 6) (rotate word 11)) (rotate word 25)))

    (define (small-sigma0 (word I64)) (→ I64)
      (i64-xor (i64-xor (rotate word 7) (rotate word 18)) (i64-shift-right/logical word 3)))

    (define (small-sigma1 (word I64)) (→ I64)
      (i64-xor (i64-xor (rotate word 17) (rotate word 19)) (i64-shift-right/logical word 10)))

    ;; Each bit of `x` chooses between the bits of `y` and `z`.

    (define (choose (x I64) (y I64) (z I64)) (→ I64)
      (i64-xor (i64-and x y) (i64-and (i64-xor x word-mask) z)))

    ;; Each bit is the majority of three.

    (define (majority (x I64) (y I64) (z I64)) (→ I64)
      (i64-xor (i64-xor (i64-and x y) (i64-and x z)) (i64-and y z)))

    ;; ---- Padding ----

    ;; §5.1.1: the message is followed by one 1 bit, zeros, and its length
    ;; in bits as a 64-bit big-endian integer, filling whole 64-byte
    ;; blocks. The blocks the message fills are read from it in place;
    ;; only the last one or two, which the padding reaches, are made.

    (define (tail-blocks (suffix Bytes) (length I64)) (→ Bytes)
      (let* ((n (array-length suffix)) (total (if (< n 56) 64 128)))
        (array-generate total
                        (lambda (index)
                          (cond ((< index n) (array-ref suffix index))
                                ((= index n) (i32->u8 128))
                                ((< index (- total 8)) (i32->u8 0))
                                (else (length-byte length (- (- total 1) index))))))))

    ;; Byte `place` of the message's length in bits, counting from the
    ;; least significant.

    (define (length-byte (length I64) (place I64)) (→ U8)
      (i32->u8 (i64->i32 (i64-and (i64-shift-right/logical (* 8 length) (* 8 place)) 255))))

    ;; ---- Compression ----

    ;; Word `word` of the block that starts at byte `start`, big-endian.

    (define (block-word (bytes Bytes) (start I64) (word I64)) (→ I64)
      (fold-left (lambda (value index)
                   (+ (* value 256)
                      (i32->i64 (u8->i32 (array-ref bytes (+ start (+ (* 4 word) index)))))))
                 0 (iota 4)))

    ;; §6.2.2 step 1: the block's sixteen words, then 48 more, each from
    ;; four earlier ones. The array is local to this call.

    (define (schedule (bytes Bytes) (start I64)) (→ (Array I64))
      (let ((words (make-array 64 (ann 0 I64))))
        (let fill ((t 0))
          (if (= t 64)
              words
              (begin
                (array-set! words t (if (< t 16)
                                        (block-word bytes start t)
                                        (wrap
                                         (+ (+ (small-sigma1 (array-ref words (- t 2)))
                                               (array-ref words (- t 7)))
                                            (+ (small-sigma0 (array-ref words (- t 15)))
                                               (array-ref words (- t 16)))))))
                (fill (+ t 1)))))))

    ;; §6.2.2 steps 2 to 4: 64 rounds over eight working words, which are
    ;; then added to the state.

    (define (compress (constants (Array I64)) (state (Array I64)) (words (Array I64)))
      (→ (Array I64))
      (let rounds ((t 0)
                   (a (array-ref state 0))
                   (b (array-ref state 1))
                   (c (array-ref state 2))
                   (d (array-ref state 3))
                   (e (array-ref state 4))
                   (f (array-ref state 5))
                   (g (array-ref state 6))
                   (h (array-ref state 7)))
        (if (= t 64)
            (let ((working (list->array (list a b c d e f g h))))
              (array-generate 8
                              (lambda (index)
                                (wrap (+ (array-ref state index) (array-ref working index))))))
            (let ((t1 (+ (+ (+ h (big-sigma1 e)) (choose e f g))
                         (+ (array-ref constants t) (array-ref words t))))
                  (t2 (+ (big-sigma0 a) (majority a b c))))
              (rounds (+ t 1) (wrap (+ t1 t2)) a b c (wrap (+ d t1)) e f g)))))

    ;; The state after each 64-byte block of `bytes`, from `state`.

    (define (compress-blocks (constants (Array I64))
                             (state (Array I64))
                             (bytes Bytes)
                             (blocks I64))
      (→ (Array I64))
      (let loop ((i 0) (words state))
        (if (= i blocks) words
            (loop (+ i 1) (compress constants words (schedule bytes (* 64 i)))))))

    ;; ---- Digests ----

    ;; The final state's eight words, big-endian.

    (record Sha256
      ((words (Array I64))
       (suffix Bytes)
       (size I64)))

    (define (sha256-start) (→ Sha256)
      (new Sha256 (words initial-state) (suffix (make-array 0 (i32->u8 0))) (size 0)))

    (define (sha256-update (state Sha256) (input Bytes)) (→ Sha256)
      (let* ((tail (● state suffix))
             (bytes (if (= (array-length tail) 0) input (array-append tail input)))
             (n (array-length bytes)) (blocks (quotient n 64)))
        (new Sha256 (words (compress-blocks round-constants (● state words) bytes blocks))
             (suffix (subarray bytes (* 64 blocks) n))
             (size (+ (● state size) (array-length input))))))

    (define (sha256 (message Bytes)) (→ Bytes)
      (sha256-finish (sha256-update (sha256-start) message)))

    (define (sha256-finish (hash Sha256)) (→ Bytes)
      (let* ((tail (tail-blocks (● hash suffix) (● hash size)))
             (state (compress-blocks round-constants
                                     (● hash words)
                                     tail
                                     (quotient (array-length tail) 64))))
        (array-generate 32
                        (lambda (index)
                          (i32->u8 (i64->i32 (i64-and (i64-shift-right/logical
                                                       (array-ref state (quotient index 4))
                                                       (* 8 (- 3 (remainder index 4))))
                                                      255)))))))

    (define (bytes->hex (bytes Bytes)) (→ String)
      (string-generate (* 2 (array-length bytes))
                       (lambda (index)
                         (let ((byte (i32->i64 (u8->i32 (array-ref bytes (quotient index 2))))))
                           (hex-digit (if (= (remainder index 2) 0)
                                          (quotient byte 16)
                                          (remainder byte 16)))))))

    (define (hex-digit (value I64)) (→ Char)
      (integer->char (if (< value 10) (+ value 48) (+ value 87))))

    ;; ---- Objects ----

    (define blob-part-size (→ I64) (* 25 1048576))

    ;; The width is part of the address. An immutable part URL always names
    ;; the same bytes, including alongside older generations in one store.
    (define blob-parts-prefix (→ String)
      (string-append "chunks/" (i64->string blob-part-size)))

    (define (blob-key (digest String)) (→ String)
      (string-append (substring digest 0 2) "/" digest))

    (define (blob-raw-path (digest String)) (→ String)
      (string-append "sha256/" (blob-key digest)))

    (define (blob-directory (digest String)) (→ String)
      (string-append blob-parts-prefix "/" (blob-key digest)))

    (define (blob-parent (digest String) (size I64)) (→ String)
      (if (> size blob-part-size) (blob-directory digest)
          (string-append "sha256/" (substring digest 0 2))))

    (define (blob-digest? (digest String)) (→ Bool)
      (and (= (string-length digest) 64)
           (every? (lambda (c) (or (and (>= c #\0) (<= c #\9))
                                   (and (>= c #\a) (<= c #\f)))) (string->list digest))))

    (define (blob-link-symbol (digest String) (size I64)) (→ String)
      (if (<= size blob-part-size) digest
          (string-append digest ":" (i64->string size) ":" (i64->string blob-part-size))))

    (record Blob-Part
      ((path String)
       (offset I64)
       (size I64)))

    (define (blob-parts (digest String) (size I64)) (→ (List Blob-Part))
      (if (<= size blob-part-size)
          (list (new Blob-Part (path (blob-raw-path digest)) (offset 0) (size size)))
          (let ((directory (blob-directory digest)))
            (map (lambda (i)
                   (let ((offset (* i blob-part-size)))
                     (new Blob-Part (path (string-append directory "/" (i64->string i)))
                          (offset offset) (size (min blob-part-size (- size offset))))))
                 (iota (+ 1 (quotient (- size 1) blob-part-size)))))))

    )

  ;; ---- Tests ----

  (cond-expand
   (snail-tests
    (export test-digest)
    (import
     (snail stage0 testing))
    (begin
      (define (streamed-hex)
        (let ((bytes (make-array 64 (i32->u8 120))))
          (bytes->hex
           (sha256-finish
            (fold-left sha256-update (sha256-start)
                       (list (subarray bytes 0 3) (subarray bytes 3 3)
                             (subarray bytes 3 63) (subarray bytes 63 64)))))))

      ;; The FIPS 180-2 examples, and lengths on either side of the
      ;; padding's block boundaries, where the length moves to a second
      ;; tail block or the message fills a block of its own.
      (define test-digest
        (lambda () (expect (streamed-hex)
                           "7ce100971f64e7001e8fe5a51973ecdfe1ced42befe7ee8d5fd6219506b5393c")
                (expect (hex "")
                        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
                (expect (hex "abc")
                        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
                (expect (hex "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
                        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
                (expect (hex (make-string 55 #\x))
                        "d5e285683cd4efc02d021a5c62014694958901005d6f71e89e0989fac77e4072")
                (expect (hex (make-string 56 #\x))
                        "04c26261370ee7541549d16dee320c723e3fd14671e66a099afe0a377c16888e")
                (expect (hex (make-string 64 #\x))
                        "7ce100971f64e7001e8fe5a51973ecdfe1ced42befe7ee8d5fd6219506b5393c")))

      (define hex
        (lambda (text) (bytes->hex (sha256 (string->utf8 text)))))))))

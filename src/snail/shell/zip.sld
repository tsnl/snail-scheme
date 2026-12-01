;; Zip archives, read a member at a time, and the DEFLATE streams their
;; members, gzip files and PNG images keep their bytes in.
(define-library (snail shell zip)
  (export
   Zip-Directory
   Zip-Entry
   end-bytes
   zip-directory
   zip-entries
   entry-contents
   crc32
   inflate inflate-or-panic)
  (import
   (snail core base))
  (begin

    ;; ---- Archives ----

    ;; Zip archives, read a member at a time. An archive ends with its
    ;; directory, a header for each member that says where the member's own
    ;; header and bytes are, so a reader that can ask for any range of an
    ;; archive, as HTTP's ranges ask a server, asks for the end, then for the
    ;; directory, then for each member it wants, and never for the rest:
    ;;
    ;;   [local header, bytes] ... directory [Zip64 end, locator] end
    ;;
    ;; An archive past 4 GiB, or of more than 65,535 members, keeps the
    ;; numbers too wide for their fields in Zip64's records: the directory's
    ;; in a record before the end, which a locator points to, and a member's
    ;; in an extra field of its header. Each function here reads bytes it is
    ;; given and asks for none: `zip-directory` reads the archive's last
    ;; `end-bytes`, `zip-entries` the directory, and `entry-contents` the
    ;; bytes of the member's span, checked against the directory's length and
    ;; CRC-32. A member's bytes are kept as they are or deflated
    ;; ((snail shell zip)); encrypted members, and other methods, are
    ;; refused, as are names that are not UTF-8.

    ;; ---- Records ----

    ;; Where the directory is in the archive, and how many bytes it has.
    (record Zip-Directory
      ((start I64)
       (size I64)))

    ;; A member as the directory gives it: its name, a folder's ending in
    ;; `/`; how its bytes are kept, 0 as they are and 8 deflated; their
    ;; CRC-32; how many bytes it keeps and how many it holds; and its span
    ;; of the archive, from its local header to the next member's, or to
    ;; the directory.
    (record Zip-Entry
      ((name String)
       (method I64)
       (crc I64)
       (compressed I64)
       (size I64)
       (start I64)
       (end I64)))

    ;; ---- Failures ----

    ;; ZIP parsing and DEFLATE decoding both turn a format error into a
    ;; Result at their boundary. A bad byte discards the rest of the read.
    (effect Invalid-Zip ((invalid-zip (Fn String → Never))))

    (define (fail (why String)) (→ A) (! Invalid-Zip) (∀ (A))
      (absurd (invalid-zip why)))

    (define (reading (work (Fn → T ! Invalid-Zip))) (→ (Result T String)) (∀ (T))
      (handle Invalid-Zip ((invalid-zip (lambda (why resume) (Err why))))
        (Ok (work))))

    ;; ---- Numbers ----

    ;; Each number is little-endian.

    (define (byte-at (bytes Bytes) (at I64)) (→ I64) (! Invalid-Zip)
      (if (and (>= at 0) (< at (array-length bytes)))
          (i32->i64 (u8->i32 (array-ref bytes at)))
          (fail "the archive's records run past the bytes read")))

    (define (u16 (bytes Bytes) (at I64)) (→ I64) (! Invalid-Zip)
      (i64-or (byte-at bytes at) (i64-shift-left (byte-at bytes (+ at 1)) 8)))

    (define (u32 (bytes Bytes) (at I64)) (→ I64) (! Invalid-Zip)
      (i64-or (u16 bytes at) (i64-shift-left (u16 bytes (+ at 2)) 16)))

    (define (u64 (bytes Bytes) (at I64)) (→ I64) (! Invalid-Zip)
      (i64-or (u32 bytes at) (i64-shift-left (u32 bytes (+ at 4)) 32)))

    ;; A field whose number is too wide holds all ones.
    (define wide (→ I64) 4294967295)

    ;; ---- The end ----

    ;; The most bytes the end's records take: the end record, 22 bytes,
    ;; with a comment of up to 65,535, and Zip64's locator, 20, and end
    ;; record, 56, before it.
    (define end-bytes (→ I64) 65633)

    ;; The directory, from the archive's last bytes, `tail`: at most
    ;; `end-bytes` of them, and enough to hold its end records. The end
    ;; record is the last that its comment's length carries to the end, as
    ;; a comment may hold its signature too.

    (define (zip-directory (tail Bytes)) (→ (Result Zip-Directory String))
      (reading (lambda ()
                 (let* ((end (end-record tail))
                        (size (u32 tail (+ end 12)))
                        (start (u32 tail (+ end 16))))
                   (if (or (= size wide) (= start wide) (= (u16 tail (+ end 10)) 65535))
                       (zip64-directory tail end)
                       (new Zip-Directory (start start) (size size)))))))

    (define (end-record (tail Bytes)) (→ I64) (! Invalid-Zip)
      (let loop ((at (- (array-length tail) 22)))
        (cond ((< at 0) (fail "the bytes read hold no archive's end record"))
              ((and (= (u32 tail at) 101010256)
                    (= (+ at (+ 22 (u16 tail (+ at 20)))) (array-length tail)))
               at)
              (else (loop (- at 1))))))

    ;; Zip64's locator is just before the end record, and its end record,
    ;; 56 bytes when it carries nothing more, just before the locator, as
    ;; archivers write them; the locator's own pointer to it is not needed.

    (define (zip64-directory (tail Bytes) (end I64)) (→ Zip-Directory) (! Invalid-Zip)
      (let* ((locator (- end 20)) (record (- locator 56)))
        (unless (and (>= locator 0) (= (u32 tail locator) 117853008))
          (fail "the archive's end record has numbers too wide for it, and no Zip64 locator"))
        (unless (and (>= record 0) (= (u32 tail record) 101075792) (= (u64 tail (+ record 4)) 44))
          (fail "the archive's Zip64 end record is not just before its locator"))
        (new Zip-Directory (start (u64 tail (+ record 48))) (size (u64 tail (+ record 40))))))

    ;; ---- The directory ----

    ;; The members the directory at `start` of the archive holds, in the
    ;; archive's order, each with its span.

    (define (zip-entries (directory Bytes) (start I64))
      (→ (Result (List Zip-Entry) String))
      (reading (lambda ()
                 (spanned (list-sort (lambda (a b) (< (● a start) (● b start)))
                                     (directory-headers directory))
                          start))))

    ;; A header is 46 bytes, then the name, the extra fields and the
    ;; comment, whose lengths it gives.

    (define (directory-headers (directory Bytes)) (→ (List Zip-Entry)) (! Invalid-Zip)
      (let loop ((at 0) (found (Nil)))
        (if (>= at (array-length directory))
            (reverse found)
            (loop (+ at
                     (+ 46 (+ (u16 directory (+ at 28))
                              (+ (u16 directory (+ at 30)) (u16 directory (+ at 32))))))
                  (Cons (directory-header directory at) found)))))

    ;; A member's header. Its length held and kept, and where its local
    ;; header is, are each read from Zip64's field when the header's own
    ;; is all ones.

    (define (directory-header (directory Bytes) (at I64)) (→ Zip-Entry) (! Invalid-Zip)
      (unless (= (u32 directory at) 33639248) (fail "the directory holds something not a header"))
      (let* ((name-length (u16 directory (+ at 28)))
             (extra (+ at (+ 46 name-length)))
             (numbers (widened directory
                               (zip64-field directory extra (+ extra (u16 directory (+ at 30))))
                               (list (u32 directory (+ at 24))
                                     (u32 directory (+ at 20))
                                     (u32 directory (+ at 42))))))
        (new Zip-Entry
          (name (entry-name (subarray directory (+ at 46) extra)))
          (method (u16 directory (+ at 10)))
          (crc (u32 directory (+ at 16)))
          (compressed (list-ref numbers 1))
          (size (list-ref numbers 0))
          (start (list-ref numbers 2))
          (end 0))))

    ;; Where the data of the extra field with id 1, Zip64's, begins.

    (define (zip64-field (bytes Bytes) (at I64) (end I64)) (→ (Option I64)) (! Invalid-Zip)
      (cond ((> (+ at 4) end) (None))
            ((= (u16 bytes at) 1) (Some (+ at 4)))
            (else (zip64-field bytes (+ at (+ 4 (u16 bytes (+ at 2)))) end))))

    ;; Zip64's field holds, in order, eight bytes for each number that was
    ;; too wide, and nothing for the others.

    (define (widened (bytes Bytes) (field (Option I64)) (numbers (List I64)))
      (→ (List I64))
      (! Invalid-Zip)
      (match numbers
        ((Nil) (Nil))
        ((Cons number rest)
         (cond ((not (= number wide)) (Cons number (widened bytes field rest)))
               (else
                (match field
                  ((Some at) (Cons (u64 bytes at) (widened bytes (Some (+ at 8)) rest)))
                  ((None)
                   (fail "a member's header has numbers too wide for it, and no Zip64 field"))))))))

    (define (entry-name (bytes Bytes)) (→ String) (! Invalid-Zip)
      (match (utf8->string bytes)
        ((Ok name) name)
        ((Err _) (fail "a member's name is not UTF-8"))))

    ;; Each member's span ends where the next one's begins, and the last's
    ;; where the directory does. An archive may hold many thousands of
    ;; members, so this loops rather than recursing on each.

    (define (spanned (entries (List Zip-Entry)) (directory I64)) (→ (List Zip-Entry))
      (let loop ((entries entries) (done (Nil)))
        (match entries
          ((Nil) (reverse done))
          ((Cons entry rest)
           (loop rest
                 (Cons (Zip-Entry-end-set entry
                                          (match rest
                                            ((Cons next _) (● next start))
                                            ((Nil) directory)))
                       done))))))

    ;; ---- Members ----

    ;; A member's bytes, from the archive's bytes over its span: a local
    ;; header of 30 bytes, then the name and extra fields again, which may
    ;; differ from the directory's, then the bytes as kept.

    (define (entry-contents (entry Zip-Entry) (span Bytes)) (→ (Result Bytes String))
      (reading (lambda ()
                 (unless (= (u32 span 0) 67324752)
                   (fail (string-append (● entry name) " has no local header where it should")))
                 (when (= (i64-and (u16 span 6) 1) 1)
                   (fail (string-append (● entry name) " is encrypted")))
                 (let ((contents (held entry span (+ 30 (+ (u16 span 26) (u16 span 28))))))
                   (unless (= (crc32 contents) (● entry crc))
                     (fail (string-append (● entry name) " does not match its CRC-32")))
                   contents))))

    (define (held (entry Zip-Entry) (span Bytes) (data I64)) (→ Bytes) (! Invalid-Zip)
      (when (> (+ data (● entry compressed)) (array-length span))
        (fail (string-append (● entry name) " runs past its span")))
      (cond ((= (● entry method) 0)
             (unless (= (● entry compressed) (● entry size))
               (fail (string-append (● entry name) " is kept as it is, at another length")))
             (subarray span data (+ data (● entry size))))
            ((= (● entry method) 8)
             (match (inflate span data (● entry size))
               ((Ok contents) contents)
               ((Err why) (fail (string-append (● entry name) ": " why)))))
            (else
             (fail (string-append (● entry name)
                                  " is kept by method "
                                  (repr (● entry method))
                                  ", which this reader does not decode")))))

    ;; ---- Checks ----

    ;; CRC-32, which an archive checks each member's bytes with: the
    ;; remainder of their bits, lowest first, divided by the polynomial
    ;; 0xEDB88320, a byte at a time through the table of what each byte's
    ;; eight steps make.

    (define crc-table (→ (Array I64))
      (array-generate 256
                      (lambda (byte)
                        (let loop ((c byte) (k 0))
                          (if (= k 8)
                              c
                              (loop (if (= (i64-and c 1) 1)
                                        (i64-xor 3988292384 (i64-shift-right/logical c 1))
                                        (i64-shift-right/logical c 1))
                                    (+ k 1)))))))

    (define (crc32 (bytes Bytes)) (→ I64)
      (let ((table crc-table))
        (let loop ((k 0) (c wide))
          (if (= k (array-length bytes))
              (i64-xor c wide)
              (loop (+ k 1)
                    (i64-xor (array-ref table
                                        (i64-and
                                         (i64-xor c (i32->i64 (u8->i32 (array-ref bytes k))))
                                         255))
                             (i64-shift-right/logical c 8)))))))

    ;; ---- Inflating ----

    ;; DEFLATE streams, as RFC 1951 defines them, decompressed: the format a
    ;; zip archive's members, gzip files and PNG images keep their bytes in.
    ;; A stream is a run of blocks, each one stored as it is or coded with two
    ;; Huffman codes, one for literal bytes, the block's end and the lengths
    ;; of copies, the other for how far back a copy starts. A fixed block uses
    ;; the codes the standard gives; a dynamic one sends its own first.
    ;;
    ;; `inflate` decodes the stream at a byte of its input into exactly the
    ;; number of bytes it must make, as a zip archive's directory gives it. The
    ;; input is a stream of bits, each byte's lowest first, and a bit's place
    ;; in it is threaded through every step. Parsing checks the output bounds
    ;; and records literal spans and backreferences. One private array loop
    ;; expands those runs, including copies that overlap their own output.

    ;; ---- Bits ----

    ;; `count` bits, at most 25, from bit `at` of the input, the first the
    ;; value's lowest. Past the input's end every bit is 0: the decoder
    ;; checks where it ended.

    (define (bits (input Bytes) (at I64) (count I64)) (→ I64)
      (i64-and
       (i64-shift-right/logical (window input (i64-shift-right/logical at 3)) (i64-and at 7))
       (- (i64-shift-left 1 count) 1)))

    ;; The four bytes from byte `index` on, as one number, the first lowest.

    (define (window (input Bytes) (index I64)) (→ I64)
      (i64-or (i64-or (input-byte input index) (i64-shift-left (input-byte input (+ index 1)) 8))
              (i64-or (i64-shift-left (input-byte input (+ index 2)) 16)
                      (i64-shift-left (input-byte input (+ index 3)) 24))))

    (define (input-byte (input Bytes) (index I64)) (→ I64)
      (if (< index (array-length input)) (i32->i64 (u8->i32 (array-ref input index))) 0))

    ;; ---- Codes ----

    ;; A Huffman code, made from the length of each symbol's code, which is
    ;; all a block sends: the codes of one length are consecutive numbers,
    ;; in the order of their symbols, and each length's come after the
    ;; shorter ones', so the lengths say every code. A code arrives first
    ;; bit first. `fast` gives, for each value of the next `fast-bits` bits,
    ;; the symbol whose code they begin with and the code's length, as
    ;; symbol × 16 + length, for every code no longer than that; a longer
    ;; code's entries are 0, and it is read a bit at a time from `counts`,
    ;; how many codes each length has, and `symbols`, the symbols in the
    ;; order of their codes.
    (record Code
      ((fast (Array I64))
       (counts (Array I64))
       (symbols (Array I64))))

    (define fast-bits (→ I64) 10)

    ;; The code whose symbols have `lengths`, a length of 0 being no code.
    ;; Lengths that ask for more codes than there are fail; fewer are
    ;; allowed, as a block with a single distance sends.

    (define (make-code (lengths (Array I64))) (→ Code) (! Invalid-Zip)
      (let ((counts (length-counts lengths)))
        (when (oversubscribed? counts)
          (fail "a block's code lengths ask for more codes than there are"))
        (new Code
          (fast (fast-table lengths counts))
          (counts counts)
          (symbols (code-order lengths)))))

    (define (length-counts (lengths (Array I64))) (→ (Array I64))
      (let count ((k 0) (counts (make-array 16 0)))
        (if (= k (array-length lengths)) counts
            (let ((width (array-ref lengths k)))
              (if (= width 0) (count (+ k 1) counts)
                  (count (+ k 1) (array-set counts width (+ (array-ref counts width) 1))))))))

    ;; Of the 2^L codes of length L, those that do not begin with a shorter
    ;; code are left for length L.

    (define (oversubscribed? (counts (Array I64))) (→ Bool)
      (let loop ((length 1) (left 2))
        (let ((left (- left (array-ref counts length))))
          (cond ((< left 0) #t)
                ((= length 15) #f)
                (else (loop (+ length 1) (* left 2)))))))

    ;; The symbols by the length of their codes, then by symbol.

    (define (code-order (lengths (Array I64))) (→ (Array I64))
      (let order ((width 1) (symbol 0) (symbols (Nil)))
        (cond ((> width 15) (list->array (reverse symbols)))
              ((= symbol (array-length lengths)) (order (+ width 1) 0 symbols))
              ((= width (array-ref lengths symbol))
               (order width (+ symbol 1) (Cons symbol symbols)))
              (else (order width (+ symbol 1) symbols)))))

    ;; Each length's first code: one past the last code of the length
    ;; before it, doubled.

    (define (first-codes (counts (Array I64))) (→ (Array I64))
      (let loop ((width 1) (first 0) (codes (make-array 16 0)))
        (if (= width 16) codes
            (let ((next (* 2 (+ first (array-ref counts (- width 1))))))
              (loop (+ width 1) next (array-set codes width next))))))

    ;; A code reaches the table first bit first, the lowest of the next
    ;; bits, so its entries are at the code's bits reversed, with every
    ;; value of the bits that follow it.

    (record Fast-Code
      ((start I64)
       (step I64)
       (entry I64)))

    (define (short-codes (lengths (Array I64)) (counts (Array I64))) (→ (List Fast-Code))
      (let loop ((symbol 0) (next (first-codes counts)) (found (Nil)))
        (if (= symbol (array-length lengths)) found
            (let ((width (array-ref lengths symbol)))
              (if (or (= width 0) (> width fast-bits)) (loop (+ symbol 1) next found)
                  (let ((code (array-ref next width)))
                    (loop (+ symbol 1) (array-set next width (+ code 1))
                          (Cons (new Fast-Code (start (reversed code width))
                                     (step (i64-shift-left 1 width))
                                     (entry (+ (* symbol 16) width))) found))))))))

    (define (fast-table (lengths (Array I64)) (counts (Array I64))) (→ (Array I64))
      (let fill ((codes (short-codes lengths counts)) (offset 0)
                 (fast (make-array (i64-shift-left 1 fast-bits) 0)))
        (match codes
          ((Nil) fast)
          ((Cons code rest)
           (let ((index (+ (● code start) offset)))
             (if (>= index (array-length fast)) (fill rest 0 fast)
                 (fill codes (+ offset (● code step)) (array-set fast index (● code entry)))))))))

    (define (reversed (code I64) (length I64)) (→ I64)
      (let loop ((code code) (length length) (result 0))
        (if (= length 0)
            result
            (loop (i64-shift-right/logical code 1)
                  (- length 1)
                  (i64-or (* result 2) (i64-and code 1))))))

    ;; The symbol whose code begins at bit `at`, and the code's length, as
    ;; symbol × 16 + length.

    (define (decode (code Code) (input Bytes) (at I64)) (→ I64) (! Invalid-Zip)
      (let ((entry (array-ref (● code fast) (bits input at fast-bits))))
        (if (> entry 0) entry (decode-slowly code input at))))

    ;; A code longer than the table's, a bit at a time: the codes of each
    ;; length run on from that length's first, so a value fewer than the
    ;; length's count past its first is one of its codes.

    (define (decode-slowly (code Code) (input Bytes) (at I64)) (→ I64) (! Invalid-Zip)
      (let loop ((length 1) (value (bits input at 1)) (first 0) (index 0))
        (let ((count (array-ref (● code counts) length)))
          (cond ((< (- value first) count)
                 (+ (* (array-ref (● code symbols) (+ index (- value first))) 16) length))
                ((= length 15) (fail "a block holds a code its Huffman code does not have"))
                (else (loop (+ length 1)
                            (i64-or (* value 2) (bits input (+ at length) 1))
                            (* (+ first count) 2)
                            (+ index count)))))))

    ;; The fixed block's codes: literal and length symbols 0 to 143 in 8
    ;; bits, 144 to 255 in 9, 256 to 279 in 7 and 280 to 287 in 8; every
    ;; distance in 5. Each is a code `make-code` accepts, so its failure
    ;; would be the reader's own error, and panics.

    (define (fixed-code (lengths (Array I64))) (→ Code)
      (handle Invalid-Zip ((invalid-zip (lambda (why resume) (panic why))))
        (make-code lengths)))

    (define fixed-literals (→ Code)
      (fixed-code (array-generate 288
                                  (lambda (symbol)
                                    (cond ((< symbol 144) 8)
                                          ((< symbol 256) 9)
                                          ((< symbol 280) 7)
                                          (else 8))))))

    (define fixed-distances (→ Code)
      (fixed-code (make-array 30 5)))

    ;; ---- Copies ----

    ;; Length symbols 257 to 285 and distance symbols 0 to 29: how many
    ;; bits follow each, to add to the least it says. Each symbol's least is
    ;; one past the most the symbol before it says, from 3 for lengths and
    ;; 1 for distances, but for length 258, which has a symbol of its own.

    (define length-extras (→ (Array I64))
      (array 0 0 0 0 0 0 0 0 1 1 1 1 2 2 2 2 3 3 3 3 4 4 4 4 5 5 5 5 0))

    (define distance-extras (→ (Array I64))
      (array 0 0 0 0 1 1 2 2 3 3 4 4 5 5 6 6 7 7 8 8 9 9 10 10 11 11 12 12 13 13))

    (define length-bases (→ (Array I64))
      (array-set (least-amounts 3 length-extras) 28 258))

    (define distance-bases (→ (Array I64))
      (least-amounts 1 distance-extras))

    (define (least-amounts (first I64) (extras (Array I64))) (→ (Array I64))
      (let loop ((k 1) (least (make-array (array-length extras) first)))
        (if (= k (array-length least)) least
            (loop (+ k 1)
                  (array-set least k (+ (array-ref least (- k 1))
                                        (i64-shift-left 1 (array-ref extras (- k 1)))))))))

    ;; The length or distance that symbol `index` begins at bit `at`, whose
    ;; extra bits follow it.

    (define (copy-amount (bases (Array I64)) (extras (Array I64))
                         (input Bytes)
                         (at I64)
                         (index I64))
      (→ I64)
      (+ (array-ref bases index) (bits input at (array-ref extras index))))

    (define (too-long) (→ A) (! Invalid-Zip) (∀ (A))
      (fail "the stream makes more bytes than it should"))

    ;; ---- Blocks ----

    ;; A stored block can point into the original input. Literal bytes are
    ;; grouped to bound the size of the temporary list in a long coded block.
    ;; Backreferences remain compact even when they expand to many bytes.
    (enum Run
      (Literals ((bytes Bytes)))
      (Stored ((start I64) (length I64)))
      (Backreference ((distance I64) (length I64))))

    (record Place
      ((at I64)
       (written I64)
       (runs (List Run))))

    (define (flush-literals (pending (List U8)) (runs (List Run))) (→ (List Run))
      (if (null? pending) runs (Cons (Literals (list->array (reverse pending))) runs)))

    ;; A coded block's symbols up to its end: a literal is a byte, 256 is
    ;; the end, and 257 to 285 are lengths, each followed by a distance;
    ;; together they copy what was written before. Bits past the input's
    ;; end read as 0, so each symbol, and each copy, is checked to have
    ;; ended within it before it is used.

    (define (block-symbols (input Bytes) (size I64) (literals Code) (distances Code) (place Place))
      (→ Place) (! Invalid-Zip)
      (let loop ((at (● place at))
                 (written (● place written))
                 (runs (● place runs))
                 (pending (Nil)))
        (let* ((entry (decode literals input at))
               (symbol (i64-shift-right/logical entry 4))
               (at (within input (+ at (i64-and entry 15)))))
          (cond ((< symbol 256)
                 (when (>= written size) (too-long))
                 (let ((bytes (Cons (i32->u8 (i64->i32 symbol)) pending)))
                   (if (= (i64-and (+ written 1) 4095) 0)
                       (loop at (+ written 1) (flush-literals bytes runs) (Nil))
                       (loop at (+ written 1) runs bytes))))
                ((= symbol 256)
                 (new Place (at at) (written written) (runs (flush-literals pending runs))))
                ((> symbol 285) (fail "a block holds a length symbol of no length"))
                (else
                 (let* ((index (- symbol 257))
                        (length (copy-amount length-bases length-extras input at index))
                        (at (+ at (array-ref length-extras index)))
                        (entry (decode distances input at))
                        (code (i64-shift-right/logical entry 4))
                        (at (+ at (i64-and entry 15)))
                        (distance (copy-amount distance-bases distance-extras input at code))
                        (end (within input (+ at (array-ref distance-extras code)))))
                   (when (> distance written)
                     (fail "a copy reaches back before the stream's start"))
                   (when (> (+ written length) size) (too-long))
                   (loop end (+ written length)
                         (Cons (Backreference distance length) (flush-literals pending runs))
                         (Nil))))))))

    (define (within (input Bytes) (at I64)) (→ I64) (! Invalid-Zip)
      (if (> at (* (array-length input) 8)) (fail "the stream ends inside a block") at))

    ;; A stored block starts at the next byte: its length in two bytes,
    ;; their complement, then that many bytes as they are.

    (define (stored-block (input Bytes) (size I64) (place Place)) (→ Place) (! Invalid-Zip)
      (let* ((from (+ (quotient (+ (● place at) 7) 8) 4))
             (length (bits input (* (- from 4) 8) 16))
             (written (● place written)))
        (unless (= (i64-xor length (bits input (* (- from 2) 8) 16)) 65535)
          (fail "a stored block's length and its complement disagree"))
        (when (> (+ from length) (array-length input))
          (fail "the stream ends inside a block"))
        (when (> (+ written length) size) (too-long))
        (new Place (at (* (+ from length) 8)) (written (+ written length))
             (runs (Cons (Stored from length) (● place runs))))))

    ;; A dynamic block sends its codes before its symbols: how many literal
    ;; and length codes (257 to 286) and distance codes (1 to 30) it has,
    ;; and how many lengths of the code lengths' own code (4 to 19), three
    ;; bits each in a fixed order; then every literal's and distance's
    ;; code length, coded by that code.

    (define (dynamic-block (input Bytes) (size I64) (place Place)) (→ Place) (! Invalid-Zip)
      (let* ((at (● place at))
             (literals (+ (bits input at 5) 257))
             (distances (+ (bits input (+ at 5) 5) 1))
             (sent (+ (bits input (+ at 10) 4) 4)))
        (when (or (> literals 286) (> distances 30))
          (fail "a block has more codes than symbols"))
        (let* ((read (code-lengths input
                                   (length-code input (+ at 14) sent)
                                   (+ literals distances)
                                   (+ at (+ 14 (* 3 sent)))))
               (lengths (● read lengths)))
          (when (= (array-ref lengths 256) 0) (fail "a block's code has no end"))
          (block-symbols input
                         size
                         (make-code (subarray lengths 0 literals))
                         (make-code (subarray lengths literals (+ literals distances)))
                         (Place-at-set place (● read at))))))

    (define length-order (→ (Array I64))
      (array 16 17 18 0 8 7 9 6 10 5 11 4 12 3 13 2 14 1 15))

    (define (length-code (input Bytes) (at I64) (sent I64)) (→ Code) (! Invalid-Zip)
      (let loop ((k 0) (lengths (make-array 19 0)))
        (if (= k sent) (make-code lengths)
            (loop (+ k 1) (array-set lengths (array-ref length-order k)
                                     (bits input (+ at (* 3 k)) 3))))))

    ;; The lengths a dynamic block sends, and the bit after them. Symbols
    ;; 0 to 15 are lengths; 16 repeats the last length 3 to 6 times, 17
    ;; gives 3 to 10 zeros and 18 gives 11 to 138, as their extra bits say.
    (record Lengths
      ((lengths (Array I64))
       (at I64)))

    (define (code-lengths (input Bytes) (code Code) (count I64) (at I64))
      (→ Lengths) (! Invalid-Zip)
      (let loop ((k 0) (at at) (last 0) (lengths (Nil)))
        (if (= k count) (new Lengths (lengths (list->array (reverse lengths))) (at at))
            (let* ((entry (decode code input at))
                   (symbol (i64-shift-right/logical entry 4))
                   (at (+ at (i64-and entry 15))))
              (if (< symbol 16) (loop (+ k 1) at symbol (Cons symbol lengths))
                  (let* ((extra (cond ((= symbol 16) 2) ((= symbol 17) 3) (else 7)))
                         (times (+ (if (= symbol 18) 11 3) (bits input at extra)))
                         (value (if (= symbol 16) last 0)))
                    (when (> (+ k times) count) (fail "a block's code lengths run past its codes"))
                    (when (and (= k 0) (= symbol 16)) (fail "a block repeats a length before any"))
                    (loop (+ k times) (+ at extra) value (repeat-length lengths times value))))))))

    (define (repeat-length (lengths (List I64)) (times I64) (value I64)) (→ (List I64))
      (if (= times 0) lengths (repeat-length (Cons value lengths) (- times 1) value)))

    ;; ---- Streams ----

    ;; Type 0 is stored, 1 coded by the fixed codes, 2 by codes the block
    ;; sends; 3 is no type.

    (define (read-block (input Bytes) (size I64) (type I64) (place Place)) (→ Place) (! Invalid-Zip)
      (cond ((= type 0) (stored-block input size place))
            ((= type 1) (block-symbols input size fixed-literals fixed-distances place))
            ((= type 2) (dynamic-block input size place))
            (else (fail "a block of no type"))))

    ;; A backreference starts with the preceding `back` bytes already present.
    ;; Each move doubles the available prefix until the run is complete.
    ;; The output never escapes this loop.
    (define (expand-runs (input Bytes) (size I64) (runs (List Run))) (→ Bytes)
      (let fill ((runs runs) (at 0) (left 0) (back 0) (out (make-array size (i32->u8 0))))
        (if (> left 0)
            (let ((n (min left back)))
              (fill runs (+ at n) (- left n) (+ back n)
                    (array-replace-range out at out (- at back) n)))
            (match runs
              ((Nil) out)
              ((Cons (Backreference distance length) rest) (fill rest at length distance out))
              ((Cons (Stored from length) rest)
               (fill rest (+ at length) 0 0 (array-replace-range out at input from length)))
              ((Cons (Literals bytes) rest)
               (let ((n (array-length bytes)))
                 (fill rest (+ at n) 0 0 (array-replace-range out at bytes 0 n))))))))

    (define (inflated (input Bytes) (start I64) (size I64)) (→ Bytes) (! Invalid-Zip)
      (let loop ((place (new Place (at (* start 8)) (written 0) (runs (Nil)))))
        (let* ((at (● place at))
               (next (read-block input size (bits input (+ at 1) 2) (Place-at-set place (+ at 3)))))
          (if (= (bits input at 1) 0) (loop next)
              (begin
                (unless (= (● next written) size)
                  (fail "the stream makes fewer bytes than it should"))
                (expand-runs input size (reverse (● next runs))))))))

    ;; The `size` bytes the stream at byte `start` of `input` makes.

    (define (inflate-or-panic (input Bytes) (start I64) (size I64)) (→ Bytes)
      (handle Invalid-Zip ((invalid-zip (lambda (why resume) (panic why))))
        (inflated input start size)))

    (define (inflate (input Bytes) (start I64) (size I64)) (→ (Result Bytes String))
      (reading (lambda () (inflated input start size))))

    ))

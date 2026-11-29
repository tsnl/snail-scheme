;; A renderer's recording: a sequence of entries, each a kind and its
;; bytes: what a resource was made from, its disposal, or a frame. An
;; entry is a JSON header line naming its kind and size, then its bytes as
;; base64 lines of at most 24 KiB each, so a large mesh never becomes one
;; JSON string. A reader
;; stops right after the last entry it was asked for.
(define-library (snail shell graphics recording)
  (export Entry write-entry! read-entries!)
  (import
   (snail core base)
   (snail core io)
   (snail shell base64)
   (snail shell json)
   (snail shell json read))
  (begin
    (record Entry
      ((kind String)
       (bytes Bytes)))

    ;; Binary lines are bounded so a large mesh never becomes one JSON string.
    (define part-size (→ I64) 24576)
    (define (write-block! (out Output-Port) (bytes Bytes)) (→ Unit)
      (let loop ((at 0))
        (when (< at (array-length bytes))
          (let ((end (min (array-length bytes) (+ at part-size))))
            (write-line out (string-append "\"" (base64-text (subarray bytes at end)) "\""))
            (loop end)))))
    (define (write-entry! (out Output-Port) (kind String) (bytes Bytes)) (→ Unit)
      (write-line out
                  (json->string (Json-Object (list (new Pair (first "v") (second (Json-Integer 2)))
                                                   (new Pair
                                                     (first "entry")
                                                     (second (Json-String kind)))
                                                   (new Pair (first "bytes")
                                                        (second
                                                         (Json-Integer (array-length bytes))))))))
      (write-block! out bytes))

    (define (read-part (in Input-Port) (n I64)) (→ Bytes)
      (match (read-line in)
        ((None) (panic "truncated recording block"))
        ((Some line)
         (let ((len (string-length line)))
           (unless (and (= len (+ 2 (* 4 (quotient (+ n 2) 3))))
                        (char=? (string-ref line 0) #\") (char=? (string-ref line (- len 1)) #\"))
             (panic "invalid recording block line"))
           (let ((part (decode-base64 (substring line 1 (- len 1)))))
             (unless (= n (array-length part)) (panic "recording block size mismatch"))
             part)))))
    ;; Allocate the joined block only after every promised chunk has arrived.
    (define (read-block (in Input-Port) (size I64)) (→ Bytes)
      (unless (and (>= size 0) (<= size 2147483647)) (panic "invalid recording block size"))
      (if (<= size part-size) (if (= size 0) (array) (read-part in size))
          (let loop ((left size) (parts (ann (Nil) (List Bytes))))
            (if (= left 0)
                (let ((bytes (make-array size (i32->u8 0))))
                  (fold-left (lambda (end part) (let ((n (array-length part)))
                                                  (array-copy! bytes (- end n) part 0 n) (- end n)))
                             size
                             parts)
                  bytes)
                (let* ((n (min left part-size)) (part (read-part in n)))
                  (loop (- left n) (Cons part parts)))))))
    (define (member (json Json) (key String)) (→ Json)
      (match (json-member json key)
        ((Some v) v)
        ((None) (panic (string-append "a recording entry lacks " key)))))
    (define (read-entry (in Input-Port) (header String)) (→ Entry)
      (match (string->json header)
        ((Some object)
         (unless (match (member object "v") ((Json-Integer 2) #t) (_ #f))
           (panic "unsupported recording version"))
         (match (new Pair (first (member object "entry")) (second (member object "bytes")))
           ((Pair (Json-String kind) (Json-Integer size))
            (new Entry (kind kind) (bytes (read-block in size))))
           (_ (panic "invalid recording entry header"))))
        ((None) (panic "invalid recording entry header"))))
    ;; Each entry in turn, up to `limit` of them; how many were read.
    (define (read-entries! (in Input-Port) (limit (Option I64)) (each (Fn Entry → Unit))) (→ I64)
      (match limit ((Some n) (when (< n 0) (panic "negative recording limit"))) (_ (unit)))
      (let loop ((count 0))
        (if (match limit ((Some n) (= count n)) (_ #f))
            count
            (match (read-line in)
              ((None) count)
              ((Some header) (each (read-entry in header)) (loop (+ count 1)))))))))

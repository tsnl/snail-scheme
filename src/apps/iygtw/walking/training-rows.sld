;; ROW1 holds the names of the cycle files for one training split. The
;; header ends with the EOF offset, so two adjacent offsets bound any row.
(define-library (apps iygtw walking training-rows)
  (export Training-Rows decode-training-rows reference-name)
  (import
   (snail core base)
   (only (snail shell little-endian) u32)
   (only (snail shell utf8) utf8->string))
  (begin
    (record Training-Rows
      ((count I64)
       (bytes Bytes)))

    (define (row-offset (b Bytes) (i I64)) (→ I64)
      (let ((at (+ 8 (* 8 i))))
        (+ (u32 b at) (* 4294967296 (u32 b (+ at 4))))))

    (define (decode-training-rows (b Bytes)) (→ Training-Rows)
      (let ((end (array-length b)))
        (unless (and (>= end 8) (= (u32 b 0) 827805522)) (panic "invalid ROW1 signature"))
        (let* ((n (u32 b 4)) (header (+ 8 (* 8 (+ n 1)))))
          (unless (and (> n 0) (<= header end) (= (row-offset b 0) header)
                       (= (row-offset b n) end))
            (panic "invalid ROW1 header"))
          (let loop ((i 1) (previous header))
            (when (<= i n)
              (let ((next (row-offset b i)))
                (unless (and (> next previous) (<= next end)) (panic "invalid ROW1 row extent"))
                (loop (+ i 1) next))))
          (new Training-Rows (count n) (bytes b)))))

    (define (reference-name (rows Training-Rows) (i I64)) (→ String)
      (unless (and (>= i 0) (< i (● rows count))) (panic "training row out of bounds"))
      (let* ((b (● rows bytes)) (start (row-offset b i)) (end (row-offset b (+ i 1))))
        (match (utf8->string (subarray b start end))
          ((Ok name)
           (when (or (string=? name ".") (string=? name "..")
                     (any? (lambda (c)
                             (or (char=? c #\/) (= (char->integer c) 92) (= (char->integer c) 0)))
                           (string->list name)))
             (panic "expected a cycle filename"))
           name)
          (_ (panic "invalid UTF-8 in training row")))))))

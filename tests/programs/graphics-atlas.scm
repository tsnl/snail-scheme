;; Atlas slots, through the recording handler: pictures fill shelves and
;; pages, one a call, a version already there is not composed again, and
;; one that no longer fits clears the pages.
(import
 (snail core base)
 (snail core io)
 (snail shell gpu)
 (snail shell graphics pod)
 (snail shell graphics atlas))

(legacy-mutation)

(define two-texels (→ Bytes)
  #u8(137 80
          78
          71
          13
          10
          26
          10
          0
          0
          0
          13
          73
          72
          68
          82
          0
          0
          0
          2
          0
          0
          0
          1
          8
          6
          0
          0
          0
          244
          34
          127
          138
          0
          0
          0
          14
          73
          68
          65
          84
          120
          156
          99
          248
          207
          192
          240
          31
          4
          1
          16
          248
          3
          253
          78
          149
          193
          111
          0
          0
          0
          0
          73
          69
          78
          68
          174
          66
          96 130))

(define source (→ Source) (new Source (key 1) (bytes (lambda () two-texels))))

(define (picture (key I32) (version I32) (width I32) (height I32)) (→ Picture)
  (new Picture
    (key key)
    (version version)
    (width width)
    (height height)
    (layers (lambda ()
              (list (new Layer
                      (source source)
                      (from (new Rect (x 0) (y 0) (width 2) (height 1)))
                      (x 0)
                      (y 0)
                      (swaps (list (Pair 16711680 255)))))))))

(define (slots (atlas Atlas) (keys (List I32))) (→ String)
  (string-join (map (lambda (key)
                      (match (atlas-slot atlas key)
                        ((Some slot)
                         (string-append (repr key)
                                        ": page "
                                        (repr (● slot page))
                                        " at "
                                        (repr (● slot x))
                                        ","
                                        (repr (● slot y))))
                        ((None) (string-append (repr key) ": none"))))
                    keys)
               "; "))

;; Only the commands, without their descriptors.
;; A created object's kind, id and path, and a pass's id and encoder,
;; without their descriptors.
(define (heads (lines (List String))) (→ (List String))
  (map (lambda (line)
         (let ((words (words-of line)))
           (cond ((= (list-ref words 0) "create") (string-join (take words 4) " "))
                 ((= (list-ref words 0) "pass") (string-join (take words 3) " "))
                 (else line))))
       lines))

(define (words-of (text String)) (→ (List String))
  (match (string-index text #\space)
    ((Some at)
     (Cons (substring text 0 at) (words-of (substring text (+ at 1) (string-length text)))))
    ((None) (list text))))

(define (compose (gpu Recorded-Gpu) (atlas Atlas) (pictures (List Picture)))
  (→ Atlas)
  (! IO Suspend)
  (let* ((encoder (create-command-encoder gpu))
         (next (atlas-pictures gpu atlas encoder pictures)))
    (submit gpu (list (finish gpu encoder)))
    next))

;; Composed a call at a time, `calls` times.
(define (settled (gpu Recorded-Gpu) (atlas Atlas) (pictures (List Picture)) (calls I64))
  (→ Atlas) (! IO Suspend)
  (if (= calls 0) atlas (settled gpu (compose gpu atlas pictures) pictures (- calls 1))))

(define (frames (gpu Recorded-Gpu)) (→ (List Atlas)) (! IO Suspend)
  (request-device gpu)
  (let* ((first (settled gpu (make-atlas gpu "test" 64 2)
                         (list (picture 1 1 30 20) (picture 2 1 30 20) (picture 3 1 30 40))
                         3))
         (again (compose gpu first (list (picture 1 1 30 20) (picture 2 1 30 20))))
         (fourth (compose gpu again (list (picture 4 1 60 60))))
         (full (compose gpu fourth (list (picture 4 1 60 60) (picture 5 1 60 60)))))
    (list first again fourth full)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  (result-let* ((_ (let ((recorded (with-recorded-gpu (lambda (gpu) (frames gpu)))))
                     (result-let* ((_ (result-for-each (lambda (atlas)
                                                         (write-line out
                                                                     (slots atlas
                                                                            (list 1 2 3 4 5))))
                                                       (● recorded first))))
                       (result-for-each (lambda (text)
                                          (write-line out text)) (heads (● recorded second)))))))
    (Ok (unit))))

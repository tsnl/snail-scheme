(import
 (snail core base)
 (snail core io))

;; Every nested record is a separate heap object. Fields hold references,
;; so constructing a Segment preserves the identity of its Point arguments.
;; ANCHOR: segment
(record Point
  ((x I64)
   (y I64)))

(record Segment
  ((from Point)
   (to Point)
   (label String)))

;; ANCHOR_END: segment

(define (show-point (point Point)) (→ String)
  (match point
    ((Point x y) (string-append "(" (show x) ", " (show y) ")"))))

(define (show-segment (segment Segment)) (→ String)
  (string-append (● segment label)
                 ": "
                 (show-point (● segment from))
                 " to "
                 (show-point (● segment to))))

;; A pure replacement makes a new record with one field replaced. The
;; replacement expression can inspect the record's fields.
(record Job
  ((at Point)
   (work (Fn → Unit))))

(define (flip (job Job)) (→ Job)
  (Job-at-set job (new Point (x (● (● job at) y)) (y (● (● job at) x)))))

(define (nearest (points (List Point))) (→ Point)
  (fold-left (lambda (best point) (if (< (● point x) (● best x)) point best))
             (new Point (x 100) (y 100))
             points))

;; An enum case holds object references after its tag.
(enum Shape
  (Dot
   ((at Point)))
  (Line
   ((segment Segment)))
  (Empty))

(define (describe (shape Shape)) (→ String)
  (match shape
    ((Dot (Point x y)) (string-append "dot at " (show x) "," (show y)))
    ((Line segment) (string-append "line " (show-segment segment)))
    ((Empty) "nothing")))

;; Each nested Point can be mutated or replaced independently.
(record Cursor
  ((home Point)
   (clicks I64)
   (last Point)))

;; A call that may suspend leaves an inactive result, here null for a
;; Segment, before the frames resume.
(define asking (→ (Prompt Unit I64)) (make-prompt))

(define (ask) (→ I64)
  (suspend asking (unit)))

(define (build) (→ Segment)
  (new Segment (from (new Point (x (ask)) (y 0))) (to (new Point (x 0) (y (ask)))) (label "asked")))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error))
  ;; Nested construction, a chain of accessors, and a nested pattern.
  (result-let* ((_ (let ((segment (new Segment
                                    (from (new Point (x 1) (y 2)))
                                    (to (new Point (x 3) (y 4)))
                                    (label "diagonal"))))
                     (result-let* ((_ (write-line out (show-segment segment)))
                                   (_ (write-line out (show (● (● segment to) y)))))
                       (match segment ((Segment (Point x _) to label) (write-line out
                                                                                  (string-append
                                                                                   label
                                                                                   " starts at x "
                                                                                   (show x)
                                                                                   " and ends at "
                                                                                   (show-point
                                                                                    to))))))))
                ;; A pure replacement creates a new outer record and shares other fields.
                (_ (let* ((segment
                           (new Segment
                             (from (new Point (x 0) (y 0)))
                             (to (new Point (x 1) (y 1)))
                             (label "unit")))
                          (moved (Segment-to-set segment (new Point (x 5) (y 5)))))
                     (result-let* ((_ (write-line out (show-segment segment))))
                       (write-line out (show-segment moved))))) (_ (match (flip
                                                                           (new Job
                                                                             (at (new Point
                                                                                   (x 1)
                                                                                   (y 2)))
                                                                             (work (lambda ()
                                                                                     (ok-or-panic
                                                                                      (write-line
                                                                                       out
                                                                                       "worked"))))))
                                                                     ((Job at work)
                                                                      (result-let* ((_
                                                                                     (write-line out
                                                                                                 (show-point
                                                                                                  at))))
                                                                        (work)
                                                                        (Ok (unit))))))
                       ;; A generic record also stores its object argument by reference.
                       (_ (let ((pair
                                 (new Pair (first (new Point (x 7) (y 8))) (second "seven-eight"))))
                            (write-line out
                                        (string-append (● pair second)
                                                       " "
                                                       (show-point (● pair first))))))
                       (_ (write-line out (show-point (nearest (list (new Point (x 3) (y 1))
                                                                     (new Point (x 2) (y 9))
                                                                     (new Point (x 5) (y 5)))))))
                       (_ (result-for-each (lambda (shape)
                                             (write-line out (describe shape)))
                                           (list (Dot (new Point (x 4) (y 4)))
                                                 (Line (new Segment
                                                         (from (new Point (x 0) (y 1)))
                                                         (to (new Point (x 2) (y 3)))
                                                         (label "l")))
                                                 (Empty)))) (_ (match (Dot (new Point (x 6) (y 0)))
                                                                 ((Dot at)
                                                                  (write-line out (show (● at x))))
                                                                 (_ (panic "expected dot")
                                                                    (Ok (unit)))))
                                                 (_ (let ((cursor
                                                           (new Cursor
                                                             (home (new Point (x 0) (y 0)))
                                                             (clicks 0)
                                                             (last (new Point (x 1) (y 1))))))
                                                      (set! (● cursor clicks)
                                                            (+ (● cursor clicks) 1))
                                                      (set! (● cursor last) (new Point (x 2) (y 2)))
                                                      (result-let* ((_ (write-line out
                                                                                   (string-append
                                                                                    (show (● cursor
                                                                                             clicks))
                                                                                    " "
                                                                                    (show-point
                                                                                     (● cursor
                                                                                        home))
                                                                                    " "
                                                                                    (show-point
                                                                                     (● cursor
                                                                                        last)))))
                                                                    (_ (write-line out
                                                                                   (show-point
                                                                                    (● cursor
                                                                                       last)))))
                                                        (set! (● cursor last)
                                                              (new Point (x 3) (y 3)))
                                                        (write-line out
                                                                    (show-point (● cursor last))))))
                                                 ;; Accessors are functions too, and an Any holds a Point as itself.
                                                 (_ (write-line out
                                                                (string-join (map show
                                                                                  (map
                                                                                   (lambda (record)
                                                                                     (● record x))
                                                                                   (list (new Point
                                                                                           (x 1)
                                                                                           (y 0))
                                                                                         (new Point
                                                                                           (x 2)
                                                                                           (y 0)))))
                                                                             " ")))
                                                 (_ (write-line out
                                                                (show-point (match (downcast Point
                                                                                             (Any
                                                                                              (new Point
                                                                                                (x
                                                                                                 9)
                                                                                                (y
                                                                                                 9))))
                                                                              ((Some value) value)
                                                                              ((None)
                                                                               (panic
                                                                                "point round trip failed")))))))
    (write-line out
                (show-segment
                 (with-prompt asking build (lambda (value resume) (resume 1)))))))

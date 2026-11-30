(import
 (snail core base)
 (snail core io))

(legacy-mutation)

(record Point
  ((x I64)
   (y I64)))

(record Scene
  ((position Point)
   (target Point)))

(record Calls
  ((count I64)))

;; Receiver evaluation happens once for the entire path.
(define (visit! (calls Calls) (scene Scene)) (→ Scene)
  (set! (● calls count) (+ (● calls count) 1))
  scene)

;; Reads through a deferred receiver are pure.
(define (read-x (point Point)) (→ I64)
  (let ((select (lambda (record) (● record x))))
    (select point)))

(define (main (out Standard-Output)) (→ (Result Unit Io-Error)) (! IO Suspend)
  ;; Both child fields refer to independently mutable objects.
  (result-let* ((_ (let ((scene (new Scene
                                  (position (new Point (x 1) (y 2)))
                                  (target (new Point (x 3) (y 4))))))
                     (result-let* ((_ (write-line out (repr (● scene position x))))
                                   (_ (write-line out (repr (● scene target y)))))
                       (set! (● scene target) (new Point (x 5) (y 6)))
                       (set! (● scene position x) 7)
                       (result-let* ((_ (write-line out (repr (● scene target y)))))
                         (set! (● scene target y) 8)
                         (result-let* ((_ (write-line out (repr (● scene position x)))))
                           (write-line out (repr (● scene target y))))))))
                (_ (write-line out (repr (● (new Point (x 9) (y 10)) x))))
                (_ (let ((calls (new Calls (count 0)))
                         (scene (new Scene
                                  (position (new Point (x 13) (y 14)))
                                  (target (new Point (x 15) (y 16))))))
                     (result-let* ((_ (write-line out (repr (● (visit! calls scene) target x)))))
                       (write-line out (repr (● calls count))))))
                ;; So does a write's, whatever expression computes it.
                (_ (let ((calls (new Calls (count 0)))
                         (scene (new Scene
                                  (position (new Point (x 13) (y 14)))
                                  (target (new Point (x 15) (y 16))))))
                     (set! (● (match (Some (visit! calls scene))
                                ((Some found) found)
                                ((None) scene))
                              target
                              x)
                           19)
                     (result-let* ((_ (write-line out (repr (● scene target x)))))
                       (write-line out (repr (● calls count)))))))
    (write-line out (repr (read-x (new Point (x 17) (y 18)))))))

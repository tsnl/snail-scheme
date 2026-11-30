;; A library imports the macro that derives a class; what the macro expands
;; to resolves in the macro's library, even when this one does not import it.
(define-library (sample representation)
  (export
   Envelope)
  (import
   (only (snail core base) record String List derive-repr))
  (begin
    (record Envelope
      ((name String)
       (contents (List String)))
      (deriving Repr))))

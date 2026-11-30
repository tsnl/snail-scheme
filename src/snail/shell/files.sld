;; Files the user hands the program, dropped on the page or chosen with
;; its pickers: each is its path within what was chosen and an address
;; a `Fetch` reads its bytes from. The user chooses; the program
;; only asks, so a program reads no file it was not given. A link dropped
;; on the page is a file whose path is its address.
;;
;; `open-picker` asks the user and returns at once. A choice, picked or
;; dropped, arrives as a Files-Event ((snail shell app)), and a cancelled
;; picker as nothing. `chosen-files` then lists the latest choice; listing
;; it stops the addresses of the choice listed before.
(define-library (snail shell files)
  (export
   Chosen
   Choice
   Some-Files
   Folder
   File-Picker
   open-picker
   chosen-files
   download-text
   Download)
  (import
   (snail core base)
   (only (snail core io) Write-Port write-all Io-Error))
  (begin

    (record Chosen
      ((path String)
       (address String)))

    ;; A choice of files, or of a folder and every file under it.
    (enum Choice
      (Some-Files)
      (Folder))

    (typeclass (File-Picker P)
      (declare (open-picker (picker P) (choice Choice)) (→ Unit) (! IO))
      (declare (chosen-files (picker P)) (→ (List Chosen)) (! IO))
      (declare (download-text (picker P) (name String)) (→ Download) (! IO)))

    ;; A file offered for download, written a part at a time: a function
    ;; that writes the next part, so a test's picker makes its own.
    (record Download
      ((write (Fn Bytes → (Result Unit Io-Error) ! IO))))

    (instance (Write-Port Download)
      (define (write-all (port Download) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO)
        ((● port write) bytes)))

    ))

;; The source compiler uses text files and byte arrays through this boundary.
;; A capability is a token here: Chez's own files and standard output stand
;; behind the one `Fs` and the one output port.
(library (snail core io)
  (export unsafe-host
          host-fs
          standard-output
          any-length
          read-text-file
          read-binary-file
          write-text-file
          Write-Mode Create-Or-Replace
          expect-file
          file-error-message
          fold-file-chunks
          file-exists?
          followed-status
          File-Status
          File-Kind
          Regular-File
          Directory File-Error Not-Found command-line write-string write-line newline)
  (import
   (rename (chezscheme) (file-exists? chez:file-exists?) (newline chez:newline))
   (only (snail core base) array-generate enum record new match unit panic Ok Err))
  ;; What is at a path, the link followed, as (snail core io) answers it:
  ;; the compiler reads a linked file's size and modification time.
  (enum File-Kind (Regular-File) (Directory))
  (enum File-Error (Not-Found))
  (enum Write-Mode (Create-Or-Replace))
  (define (file-error-message error) "no such file or directory")
  (define (expect-file result path)
    (match result
      ((Ok value) value)
      ((Err error) (panic (string-append path ": " (file-error-message error))))))
  (record File-Status
    ((kind File-Kind)
     (size I64)
     (modified I64)))
  (define (unsafe-host) 'host)
  (define (host-fs host) 'host-fs)
  (define (standard-output host) 'standard-output)
  (define (followed-status fs path)
    (if (chez:file-exists? path)
        (let ([time (file-modification-time path)])
          (Ok (new File-Status
                (kind (if (file-directory? path) (Directory) (Regular-File)))
                (size (if (file-directory? path)
                          0
                          (call-with-port (open-file-input-port path) port-length)))
                (modified (+ (* (time-second time) 1000000000) (time-nanosecond time))))))
        (Err (Not-Found))))
  ;; A file read whole, as (snail core io) answers it; the limit is not
  ;; enforced here, where the compiler asks for a file of any length.
  (define any-length 2147483647)
  (define (read-text-file fs path limit)
    (if (chez:file-exists? path)
        (Ok (call-with-input-file path get-string-all))
        (Err (Not-Found))))
  (define (read-binary-file fs path limit)
    (if (chez:file-exists? path)
        (let ((bytes (call-with-port (open-file-input-port path) get-bytevector-all)))
          (Ok (array-generate (if (eof-object? bytes) 0 (bytevector-length bytes))
                              (lambda (index) (bytevector-u8-ref bytes index)))))
        (Err (Not-Found))))
  (define (fold-file-chunks fs path width initial step)
    (unless (<= 1 width 2147483647) (error 'fold-file-chunks "invalid file chunk width" width))
    (call-with-port (open-file-input-port path)
      (lambda (port)
        (let loop ([state initial])
          (let ([part (get-bytevector-n port width)])
            (if (eof-object? part) state
                (loop (step state (array-generate (bytevector-length part)
                                                  (lambda (i) (bytevector-u8-ref part i)))))))))))

  (define (write-text-file fs path text mode)
    (call-with-port (open-file-output-port path (file-options no-fail) (buffer-mode block)
                                           (native-transcoder))
      (lambda (port) (put-string port text)))
    (Ok (unit)))
  (define (write-string out text) (put-string (current-output-port) text))
  (define (file-exists? fs path) (chez:file-exists? path))
  (define (newline out) (chez:newline (current-output-port)))
  (define (write-line out text) (write-string out text) (newline out)))

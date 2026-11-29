;; The source compiler uses text files and byte arrays through this boundary.
;; A capability is a token here: Chez's own files and standard output stand
;; behind the one `Fs` and the one output port.
(library (snail core io)
  (export unsafe-host
          host-fs
          standard-output
          read-file
          read-bytes
          fold-file-chunks
          write-file
          file-exists?
          followed-status
          File-Status
          File-Kind
          Regular-File
          Directory File-Error Not-Found command-line write-string write-line newline)
  (import
   (rename (chezscheme) (file-exists? chez:file-exists?) (newline chez:newline))
   (only (snail core base) array-generate enum record new Ok Err))
  ;; What is at a path, the link followed, as (snail core io) answers it:
  ;; the compiler reads a linked file's size and modification time.
  (enum File-Kind (Regular-File) (Directory))
  (enum File-Error (Not-Found))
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
  (define (read-file fs path) (call-with-input-file path get-string-all))
  (define (read-bytes fs path)
    (let ((bytes (call-with-port (open-file-input-port path) get-bytevector-all)))
      (array-generate (if (eof-object? bytes) 0 (bytevector-length bytes))
                      (lambda (index) (bytevector-u8-ref bytes index)))))
  (define (fold-file-chunks fs path width initial step)
    (unless (<= 1 width 2147483647) (error 'fold-file-chunks "invalid file chunk width" width))
    (call-with-port (open-file-input-port path)
      (lambda (port)
        (let loop ([state initial])
          (let ([part (get-bytevector-n port width)])
            (if (eof-object? part) state
                (loop (step state (array-generate (bytevector-length part)
                                                  (lambda (i) (bytevector-u8-ref part i)))))))))))

  (define (write-file fs path text)
    (call-with-port (open-file-output-port path (file-options no-fail) (buffer-mode block)
                                           (native-transcoder))
      (lambda (port) (put-string port text))))
  (define (write-string out text) (put-string (current-output-port) text))
  (define (file-exists? fs path) (chez:file-exists? path))
  (define (newline out) (chez:newline (current-output-port)))
  (define (write-line out text) (write-string out text) (newline out)))

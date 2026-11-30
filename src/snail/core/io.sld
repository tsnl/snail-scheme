;; Input and output ports, files, directories, the clock, and what a
;; program was started with, each a capability: a value a function is
;; given, and so may use. A port, a clock and an environment are each a
;; class, which a program may give a type of its own an instance of, to
;; keep what is written or to fix the time. `Fs` is the host's file system whole, and holds
;; nothing: having it is the permission. The host's own are made from a
;; `Host`, which a target holds and gives to the program's `main`
;; (src/snail/target).
(define-library (snail core io)
  (export
   Host
   unsafe-host
   call-with-input-file call-with-output-file
   Io-Error
   Write-Port write-all
   Read-Port read-some
   Standard-Output Standard-Error Standard-Input
   standard-output standard-error standard-input
   File-Output File-Input
   Byte-Writer byte-writer written-bytes written-text
   Byte-Reader byte-reader
   write-string
   newline
   write-line
   write
   Buffered-Reader buffered-reader
   read-line!
   read-exactly!
   read-all
   Fs
   host-fs
   fold-file-chunks
   file-exists?
   any-length
   read-text-file
   read-binary-file
   write-text-file
   write-binary-file
   Write-Mode Create-New Replace-Existing Create-Or-Replace
   expect-file
   File-Error
   file-error-message
   Not-Found
   Already-Exists
   Not-Regular-File
   Too-Long
   Not-Text
   Changed-While-Read
   Not-A-Directory
   Permission-Denied
   Other-Error
   File-Kind
   Regular-File
   Directory
   Symbolic-Link
   Other-Kind
   File-Status
   make-directory
   make-directories
   rename-file
   remove-file
   remove-directory
   remove-tree
   list-directory
   file-status
   followed-status
   make-symbolic-link
   read-symbolic-link
   make-hard-link
   Clock
   monotonic-nanoseconds
   Host-Clock
   host-clock
   Arguments
   host-arguments
   command-line
   Process-Environment
   environment-variable
   working-directory
   Host-Environment
   host-environment)
  (import
   (snail core base)
   (only (snail core task) through-host))
  (begin

    ;; ---- The host ----

    ;; A `Host` is the ability to make the host's capabilities. Every
    ;; function that makes one takes it, here and in the libraries built on
    ;; this one (`standard-output`, `host-fs`, `host-gpu`, ...), so code
    ;; handed neither a `Host` nor something made from one reaches nothing
    ;; of the host's. A target makes the one there is, with `unsafe-host`,
    ;; and a program's `main` asks it for what it needs (src/snail/target):
    ;; a capability by its type, or the `Host` itself, to make one later or
    ;; not at all.
    (enum Host
      (The-Host))

    (define (unsafe-host) (→ Host)
      (The-Host))

    ;; ---- Ports ----

    ;; A port is a value of a type that writes bytes, or reads them, as
    ;; the classes say: text is bytes that are UTF-8, which the functions
    ;; after them encode and decode. Every operation answers what went
    ;; wrong as an Io-Error, which a body may not drop: its code names the
    ;; failure as the host does, such as ENOENT or ECONNRESET, for a
    ;; program to act on, and its message says it for a person. A program
    ;; makes a port of its own by giving its type an instance, as
    ;; Byte-Writer is, to keep what is written.
    (record Io-Error
      ((code String)
       (message String))
      (deriving Repr))

    ;; Writes every byte, or fails.
    (typeclass (Write-Port P)
      (declare (write-all (port P) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO Suspend)))

    ;; The next bytes, at most `maximum` and at least one, or None at the
    ;; end of the input.
    (typeclass (Read-Port P)
      (declare (read-some (port P) (maximum I64))
        (→ (Result (Option Bytes) Io-Error))
        (! IO Suspend)))

    ;; ---- The host's streams ----

    ;; Each stream the host holds is a number: a file it opened, or one of
    ;; the standard streams, input 0, output 1 and error 2. Every operation
    ;; waits for the host as a task does, by ticket ((snail core task)'s
    ;; `through-host`), so no read or write holds up another task. An open
    ;; answers the stream, a read the count of bytes it holds, 0 at the
    ;; end, and a write or a close 0. A failure answers -1 and holds its
    ;; code and message, joined by a NUL. What the host holds is read
    ;; before anything else asks it: the host copies it into the runtime's
    ;; reply, and the bytes are read from there.

    (extern host-start-open "snail.core.streams" "start-open" (Fn I64 I32 Bytes → Unit ! IO))
    (extern host-start-read "snail.core.streams" "start-read" (Fn I64 I32 I32 → Unit ! IO))
    (extern host-start-write "snail.core.streams" "start-write" (Fn I64 I32 Bytes → Unit ! IO))
    (extern host-start-close "snail.core.streams" "start-close" (Fn I64 I32 → Unit ! IO))
    (extern host-start-read-file
            "snail.core.streams"
            "start-read-file"
            (Fn I64 I32 Bytes → Unit ! IO))
    (extern host-start-write-file
            "snail.core.streams"
            "start-write-file"
            (Fn I64 Bytes → Unit ! IO))
    (extern host-finish "snail.core.streams" "finish" (Fn I64 → I32 ! IO))
    (extern host-held-length "snail.core.streams" "held-length" (Fn → I32 ! IO))
    (extern host-held-copy "snail.core.streams" "held-copy" (Fn I32 → Unit ! IO))
    (extern support-reply-reserve "snail.core.support" "snail:io/reply-reserve" (Fn I32 → I32 ! IO))

    (define (stream-answer (start (Fn I64 → Unit ! IO))) (→ (Result I32 Io-Error)) (! IO Suspend)
      (let ((answer (through-host start host-finish)))
        (if (< answer 0)
            (Err (held-error))
            (Ok answer))))

    (define (held-error) (→ Io-Error) (! IO)
      (let* ((text (host-text (held-reply) reply-byte-at))
             (end (match (string-index text #\null) ((Some at) at) ((None) 0))))
        (new Io-Error
          (code (substring text 0 end))
          (message (substring text (min (+ end 1) (string-length text)) (string-length text))))))

    (define (held-reply) (→ I32) (! IO)
      (let ((count (host-held-length)))
        (host-held-copy (support-reply-reserve count))
        count))

    (define (reply-byte-at (index I64)) (→ U8) (! IO)
      (support-reply-byte (i64->i32 index)))

    (define (held-bytes) (→ Bytes) (! IO)
      (array-generate (i32->i64 (held-reply)) reply-byte-at))

    ;; A read asks for at most a mebibyte, which the host holds at once.
    (define (stream-read (stream I32) (maximum I64))
      (→ (Result (Option Bytes) Io-Error))
      (! IO Suspend)
      (let ((count (i64->i32 (min (max maximum 1) 1048576))))
        (match (stream-answer (lambda (ticket) (host-start-read ticket stream count)))
          ((Ok 0) (Ok (None)))
          ((Ok _) (Ok (Some (held-bytes))))
          ((Err error) (Err error)))))

    (define (stream-write (stream I32) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (stream-done (stream-answer (lambda (ticket) (host-start-write ticket stream bytes)))))

    (define (stream-done (answer (Result I32 Io-Error))) (→ (Result Unit Io-Error))
      (match answer
        ((Ok _) (Ok (unit)))
        ((Err error) (Err error))))

    ;; A mode of 0 opens a file to read, and 1 makes it empty to write.
    (define (stream-open (mode I32) (path String)) (→ (Result I32 Io-Error)) (! IO Suspend)
      (stream-answer (lambda (ticket) (host-start-open ticket mode (string->utf8 path)))))

    (define (stream-close (stream I32)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (stream-done (stream-answer (lambda (ticket) (host-start-close ticket stream)))))

    ;; A whole file is one operation: the host opens, reads or writes, and
    ;; closes it. A read takes at most `limit` bytes, or any number for a
    ;; limit of -1, and fails EFBIG for a longer file. A write takes its
    ;; path and bytes as one, the path's UTF-8 and a NUL, which no path
    ;; holds, before the bytes.

    (define (stream-read-file (path String) (limit I32)) (→ (Result Bytes Io-Error)) (! IO Suspend)
      (match (stream-answer (lambda (ticket)
                              (host-start-read-file ticket limit (string->utf8 path))))
        ((Ok _) (Ok (held-bytes)))
        ((Err error) (Err error))))

    (define (stream-write-file (path String) (bytes Bytes))
      (→ (Result Unit Io-Error))
      (! IO Suspend)
      (let ((request (array-append (array-append (string->utf8 path) #u8(0)) bytes)))
        (stream-done (stream-answer (lambda (ticket) (host-start-write-file ticket request))))))

    ;; ---- Standard streams ----

    ;; Only a Host makes one. Each is an enum whose one case is not
    ;; exported, so no program makes one or takes anything from one: a
    ;; record's fields are any holder's to read and write.
    (enum Standard-Output
      (The-Standard-Output))

    (enum Standard-Error
      (The-Standard-Error))

    (enum Standard-Input
      (The-Standard-Input))

    (define (standard-output (host Host)) (→ Standard-Output)
      (The-Standard-Output))

    (define (standard-error (host Host)) (→ Standard-Error)
      (The-Standard-Error))

    (define (standard-input (host Host)) (→ Standard-Input)
      (The-Standard-Input))

    (instance (Write-Port Standard-Output)
      (define (write-all (port Standard-Output) (bytes Bytes))
        (→ (Result Unit Io-Error))
        (! IO Suspend)
        (stream-write 1 bytes)))

    (instance (Write-Port Standard-Error)
      (define (write-all (port Standard-Error) (bytes Bytes))
        (→ (Result Unit Io-Error))
        (! IO Suspend)
        (stream-write 2 bytes)))

    (instance (Read-Port Standard-Input)
      (define (read-some (port Standard-Input) (maximum I64))
        (→ (Result (Option Bytes) Io-Error))
        (! IO Suspend)
        (stream-read 0 maximum)))

    ;; ---- Ports in memory ----

    ;; A writer that keeps what is written, a chunk a write, and a reader
    ;; of bytes it was given.
    (enum Byte-Writer (Writing ((state Output-Chunks))))
    (record Output-Chunks
      ((chunks (List Bytes))))

    (define (byte-writer) (→ Byte-Writer) (! IO)
      (Writing (new Output-Chunks (chunks (Nil)))))

    (instance (Write-Port Byte-Writer)
      (define (write-all (port Byte-Writer) (bytes Bytes)) (→ (Result Unit Io-Error))
        (match port
          ((Writing state)
           (set! (● state chunks) (Cons (array-copy bytes) (● state chunks)))
           (Ok (unit))))))

    (define (written-bytes (writer Byte-Writer)) (→ Bytes) (! IO)
      (match writer ((Writing state) (array-concatenate (reverse (● state chunks))))))

    ;; What was written, which text functions wrote as UTF-8.
    (define (written-text (writer Byte-Writer)) (→ String) (! IO)
      (match (utf8->string (written-bytes writer))
        ((Ok text) text)
        ((Err _) (panic "a Byte-Writer holds bytes that are not UTF-8"))))

    (enum Byte-Reader (Reading ((state Input-Position))))
    (record Input-Position
      ((bytes Bytes)
       (at I64)))

    (define (byte-reader (bytes Bytes)) (→ Byte-Reader) (! IO)
      (Reading (new Input-Position (bytes bytes) (at 0))))

    (instance (Read-Port Byte-Reader)
      (define (read-some (port Byte-Reader) (maximum I64)) (→ (Result (Option Bytes) Io-Error))
        (match port
          ((Reading state)
           (let* ((at (● state at))
                  (end (min (array-length (● state bytes)) (+ at (max maximum 1)))))
             (if (= at end)
                 (Ok (None))
                 (begin
                   (set! (● state at) end)
                   (Ok (Some (subarray (● state bytes) at end))))))))))

    ;; ---- Text output ----

    (define (write-string (out P) (text String)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (write-all out (string->utf8 text)))

    (define (newline (out P)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (write-string out "\n"))

    (define (write-line (out P) (text String)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Write-Port P))
      (write-string out (string-append text "\n")))

    (define (write (out P) (value T)) (→ (Result Unit Io-Error)) (! IO Suspend)
      (∀ (P T))
      (⊨ (Write-Port P) (Repr T))
      (write-string out (repr value)))

    ;; ---- Text input ----

    ;; A port read in lines or counts of bytes: a read may end inside a
    ;; line, so what it held past what was asked for waits here for the
    ;; next.
    (enum (Buffered-Reader P) (Buffering ((state (Read-Buffer P)))))
    (record (Read-Buffer P)
      ((port P)
       (pending Bytes)))

    (define (read-buffer (reader (Buffered-Reader P))) (→ (Read-Buffer P)) (∀ (P))
      (match reader ((Buffering state) state)))

    (define (buffered-reader (port P)) (→ (Buffered-Reader P)) (! IO) (∀ (P))
      (Buffering (new Read-Buffer (port port) (pending (array)))))

    ;; The next line without its newline, or None at the end of the input.
    ;; A last line needs no newline.
    (define (read-line! (reader (Buffered-Reader P)))
      (→ (Result (Option String) Io-Error))
      (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (let* ((state (read-buffer reader)) (pending (● state pending)))
        (match (newline-at pending)
          ((Some at)
           (set! (● state pending) (subarray pending (+ at 1) (array-length pending)))
           (line-text (subarray pending 0 at)))
          ((None)
           (match (read-some (● state port) 4096)
             ((Err error) (Err error))
             ((Ok (Some more))
              (set! (● state pending) (array-append pending more))
              (read-line! reader))
             ((Ok (None))
              (set! (● state pending) (array))
              (if (= (array-length pending) 0) (Ok (None)) (line-text pending))))))))

    (define (newline-at (bytes Bytes)) (→ (Option I64))
      (let loop ((at 0))
        (cond ((= at (array-length bytes)) (None))
              ((= (u8->i32 (array-ref bytes at)) 10) (Some at))
              (else (loop (+ at 1))))))

    (define (line-text (bytes Bytes)) (→ (Result (Option String) Io-Error))
      (match (utf8->string bytes)
        ((Ok text) (Ok (Some text)))
        ((Err _) (Err (new Io-Error (code "EILSEQ") (message "a line is not UTF-8"))))))

    ;; The next `count` bytes, or fewer at the end of the input.
    (define (read-exactly! (reader (Buffered-Reader P)) (count I64))
      (→ (Result Bytes Io-Error))
      (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (let* ((state (read-buffer reader)) (pending (● state pending)))
        (if (>= (array-length pending) count)
            (begin
              (set! (● state pending) (subarray pending count (array-length pending)))
              (Ok (subarray pending 0 count)))
            (match (read-some (● state port) (- count (array-length pending)))
              ((Err error) (Err error))
              ((Ok (Some more))
               (set! (● state pending) (array-append pending more))
               (read-exactly! reader count))
              ((Ok (None)) (set! (● state pending) (array)) (Ok pending))))))

    ;; Every byte to the end of the input.
    (define (read-all (in P)) (→ (Result Bytes Io-Error)) (! IO Suspend)
      (∀ (P))
      (⊨ (Read-Port P))
      (let loop ((chunks (Nil)))
        (match (read-some in 65536)
          ((Err error) (Err error))
          ((Ok (Some bytes)) (loop (Cons bytes chunks)))
          ((Ok (None)) (Ok (array-concatenate (reverse chunks)))))))

    ;; ---- Files ----

    ;; The host's file system. It holds nothing: a function given one may
    ;; read and write the host's files, and one given none cannot.
    (enum Fs
      (Host-Fs))

    (define (host-fs (host Host)) (→ Fs)
      (Host-Fs))

    ;; Each of the runtime's path operations receives its complete path,
    ;; and answers a nonnegative result or the negative code of a
    ;; File-Error (path-result). What one finds besides, a directory's
    ;; names, a link's target or a status's numbers, waits for the reads
    ;; that follow it (reply-byte, status-size and status-modified) until
    ;; the next. One that takes two paths takes them as one text, joined by
    ;; a NUL, which no path can hold (path-pair).

    (extern support-path-exists
            "snail.core.support"
            "snail:io/file-exists"
            (Fn String → I32 ! IO))
    (extern support-path-make-directory
            "snail.core.support"
            "snail:io/make-directory"
            (Fn String → I32 ! IO))
    (extern support-path-rename "snail.core.support" "snail:io/rename" (Fn String → I32 ! IO))
    (extern support-path-remove-file
            "snail.core.support"
            "snail:io/remove-file"
            (Fn String → I32 ! IO))
    (extern support-path-remove-directory
            "snail.core.support"
            "snail:io/remove-directory"
            (Fn String → I32 ! IO))
    (extern support-path-list
            "snail.core.support"
            "snail:io/list-directory"
            (Fn String → I32 ! IO))
    (extern support-path-status
            "snail.core.support"
            "snail:io/file-status"
            (Fn String → I32 ! IO))
    (extern support-path-followed-status
            "snail.core.support"
            "snail:io/followed-status"
            (Fn String → I32 ! IO))
    (extern support-path-make-link
            "snail.core.support"
            "snail:io/make-symbolic-link"
            (Fn String → I32 ! IO))
    (extern support-path-read-link
            "snail.core.support"
            "snail:io/read-symbolic-link"
            (Fn String → I32 ! IO))
    (extern support-path-hard-link
            "snail.core.support"
            "snail:io/make-hard-link"
            (Fn String → I32 ! IO))
    (extern support-reply-byte "snail.core.support" "snail:io/reply-byte" (Fn I32 → U8 ! IO))
    (extern support-status-size "snail.core.support" "snail:io/status-size" (Fn → I64 ! IO))
    (extern support-status-modified
            "snail.core.support"
            "snail:io/status-modified"
            (Fn → I64 ! IO))
    (extern support-path-read-text
            "snail.core.support"
            "snail:io/read-text"
            (Fn I64 String → I32 ! IO))
    (extern support-path-write-text
            "snail.core.support"
            "snail:io/write-text"
            (Fn I32 String → I32 ! IO))

    (define (file-exists? (fs Fs) (path String)) (→ Bool) (! IO)
      (= (support-path-exists path) 1))

    ;; A file open to read or write, for the length of one call. The
    ;; program fails if the file cannot be opened, or closed. Its stream
    ;; is in a case that is not exported, as a standard stream is, so no
    ;; program names a stream by its number.
    (enum File-Input
      (Open-Input
       ((stream I32))))

    (enum File-Output
      (Open-Output
       ((stream I32))))

    (instance (Read-Port File-Input)
      (define (read-some (port File-Input) (maximum I64))
        (→ (Result (Option Bytes) Io-Error))
        (! IO Suspend)
        (match port
          ((Open-Input stream) (stream-read stream maximum)))))

    (instance (Write-Port File-Output)
      (define (write-all (port File-Output) (bytes Bytes)) (→ (Result Unit Io-Error)) (! IO Suspend)
        (match port
          ((Open-Output stream) (stream-write stream bytes)))))

    (define (call-with-input-file (fs Fs) (path String) (body (Fn File-Input → A ! IO Suspend)))
      (→ A)
      (! IO Suspend)
      (∀ (A))
      (let* ((handle (or-fail (stream-open 0 path) path))
             (result (body (Open-Input handle))))
        (or-fail (stream-close handle) path)
        result))

    (define (call-with-output-file (fs Fs) (path String) (body (Fn File-Output → A ! IO Suspend)))
      (→ A)
      (! IO Suspend)
      (∀ (A))
      (let* ((handle (or-fail (stream-open 1 path) path))
             (result (body (Open-Output handle))))
        (or-fail (stream-close handle) path)
        result))

    (define (or-fail (result (Result T Io-Error)) (path String)) (→ T) (∀ (T))
      (match result
        ((Ok value) value)
        ((Err error) (panic (string-append path ": " (● error message))))))

    ;; Fold a binary file without holding it all in memory. Each callback
    ;; receives a fresh array, exactly width bytes except at the end.
    (define (fold-file-chunks (fs Fs)
                              (path String)
                              (width I64)
                              (initial T)
                              (step (Fn T Bytes → T ! IO Suspend)))
      (→ T) (! IO Suspend)
      (∀ (T))
      (when (or (<= width 0) (> width 2147483647)) (panic "invalid file chunk width"))
      (call-with-input-file fs path
                            (lambda (in)
                              (let loop ((state initial))
                                (let ((chunk (file-chunk in width path)))
                                  (if (= (array-length chunk) 0)
                                      state
                                      (let ((next (step state chunk)))
                                        (if (< (array-length chunk) width) next (loop next)))))))))

    ;; Up to `width` bytes, fewer only at the end, from reads that may each
    ;; answer fewer.
    (define (file-chunk (in File-Input) (width I64) (path String)) (→ Bytes) (! IO Suspend)
      (let loop ((chunks (Nil)) (count 0))
        (if (= count width)
            (array-concatenate (reverse chunks))
            (match (or-fail (read-some in (- width count)) path)
              ((Some bytes) (loop (Cons bytes chunks) (+ count (array-length bytes))))
              ((None) (array-concatenate (reverse chunks)))))))

    ;; ---- Paths and directories ----

    ;; Why a path operation failed, a whole file's reading and writing
    ;; among them. A kind is here because a program acts on it: a missing
    ;; path is made or skipped, a name already taken is replaced by another,
    ;; a path through a file is gone, and a refusal is answered as one. A
    ;; file read whole may also not be a regular file, hold more than the
    ;; limit asked, hold bytes that are not UTF-8 where text was asked for,
    ;; or change while it is read. Every other failure is Other-Error, as is
    ;; every path operation on a host with no filesystem, such as a page.
    (enum File-Error
      (Not-Found)
      (Already-Exists)
      (Not-A-Directory)
      (Permission-Denied)
      (Not-Regular-File)
      (Too-Long)
      (Not-Text)
      (Changed-While-Read)
      (Other-Error)
      (deriving Repr))

    ;; What went wrong, as a person reads it.
    (define (file-error-message (error File-Error)) (→ String)
      (match error
        ((Not-Found) "no such file or directory")
        ((Already-Exists) "it already exists")
        ((Not-A-Directory) "not a directory")
        ((Permission-Denied) "permission denied")
        ((Not-Regular-File) "not a regular file")
        ((Too-Long) "the file is too long")
        ((Not-Text) "the file is not UTF-8 text")
        ((Changed-While-Read) "the file changed while it was read")
        ((Other-Error) "the operation failed")))

    ;; The value of a path operation a program cannot go on without: a
    ;; failure ends the program, naming the path and what went wrong.
    (define (expect-file (result (Result T File-Error)) (path String)) (→ T) (∀ (T))
      (match result
        ((Ok value) value)
        ((Err error) (panic (string-append path ": " (file-error-message error))))))

    (enum File-Kind
      (Regular-File)
      (Directory)
      (Symbolic-Link)
      (Other-Kind))

    ;; What is at a path: its kind, its size in bytes, and when its
    ;; contents last changed, in nanoseconds since the Unix epoch.
    (record File-Status
      ((kind File-Kind)
       (size I64)
       (modified I64)))

    ;; A code as the runtime answers it. crates/snail-scheme-support/src/paths.rs gives
    ;; each File-Error its number, in this order.

    (define (path-result (code I32)) (→ (Result I32 File-Error))
      (case code
        ((-1) (Err (Not-Found)))
        ((-2) (Err (Already-Exists)))
        ((-3) (Err (Not-A-Directory)))
        ((-4) (Err (Permission-Denied)))
        (else (if (< code 0) (Err (Other-Error)) (Ok code)))))

    (define (path-done (code I32)) (→ (Result Unit File-Error))
      (match (path-result code)
        ((Ok _) (Ok (unit)))
        ((Err error) (Err error))))

    (define (path-pair (first String) (second String)) (→ String)
      (string-append first (make-string 1 #\null) second))

    ;; Makes one directory, whose parent must exist.

    (define (make-directory (fs Fs) (path String)) (→ (Result Unit File-Error)) (! IO)
      (path-done (support-path-make-directory path)))

    ;; Makes the directory and each missing parent. A directory already there
    ;; is success; anything else there is Already-Exists.

    (define (make-directories (fs Fs) (path String)) (→ (Result Unit File-Error)) (! IO)
      (match (make-directory fs path)
        ((Err (Not-Found)) (make-with-parents fs path))
        (made (directory-there fs path made))))

    ;; The last directory is made once its parents are, and may be there by
    ;; then: a trailing or doubled slash names a parent twice, as `a/b` and
    ;; `a/b/`, and another process may have made it meanwhile.

    (define (make-with-parents (fs Fs) (path String)) (→ (Result Unit File-Error)) (! IO)
      (match (parent-path path)
        ((Some parent) (match (make-directories fs parent)
                         ((Ok _) (directory-there fs path (make-directory fs path)))
                         (failed failed)))
        ((None) (Err (Not-Found)))))

    ;; What making the directory at `path` answered, with Already-Exists
    ;; made a success when what is there is a directory.

    (define (directory-there (fs Fs) (path String) (made (Result Unit File-Error)))
      (→ (Result Unit File-Error)) (! IO)
      (match made
        ((Err (Already-Exists)) (if (directory? fs path) (Ok (unit)) made))
        (_ made)))

    ;; The path up to its last separator, if that leaves a name.

    (define (parent-path (path String)) (→ (Option String))
      (let ((bytes (string->utf8 path)))
        (let loop ((index (- (array-length bytes) 1)))
          (cond ((<= index 0) (None))
                ((= (array-ref bytes index) (char->byte #\/)) (Some (substring path 0 index)))
                (else (loop (- index 1)))))))

    (define (directory? (fs Fs) (path String)) (→ Bool) (! IO)
      (match (file-status fs path)
        ((Ok status) (match (● status kind)
                       ((Directory) #t)
                       (_ #f)))
        ((Err _) #f)))

    ;; Gives `from`'s file or directory the name `to`, replacing a file
    ;; there at once, so a reader of `to` sees the old file or the new one
    ;; and never neither: this is how a writer publishes a complete file.

    (define (rename-file (fs Fs) (from String) (to String)) (→ (Result Unit File-Error)) (! IO)
      (path-done (support-path-rename (path-pair from to))))

    ;; Removes a file or a symbolic link, never a directory.

    (define (remove-file (fs Fs) (path String)) (→ (Result Unit File-Error)) (! IO)
      (path-done (support-path-remove-file path)))

    ;; Removes an empty directory.

    (define (remove-directory (fs Fs) (path String)) (→ (Result Unit File-Error)) (! IO)
      (path-done (support-path-remove-directory path)))

    ;; Removes what is at `path` and, if it is a directory, everything in it
    ;; first. A symbolic link is removed, never followed.

    (define (remove-tree (fs Fs) (path String)) (→ (Result Unit File-Error)) (! IO)
      (match (file-status fs path)
        ((Ok status) (match (● status kind)
                       ((Directory) (match (list-directory fs path)
                                      ((Ok names) (remove-entries fs path names))
                                      ((Err error) (Err error))))
                       (_ (remove-file fs path))))
        ((Err error) (Err error))))

    (define (remove-entries (fs Fs) (directory String) (names (List String)))
      (→ (Result Unit File-Error)) (! IO)
      (match names
        ((Nil) (remove-directory fs directory))
        ((Cons name rest) (match (remove-tree fs (string-append directory "/" name))
                            ((Ok _) (remove-entries fs directory rest))
                            (failed failed)))))

    ;; The names in a directory, without "." and "..", in the order of
    ;; their scalars, whatever order the host keeps them in.

    (define (list-directory (fs Fs) (path String)) (→ (Result (List String) File-Error)) (! IO)
      (match (path-result (support-path-list path))
        ((Ok 0) (Ok (Nil)))
        ((Ok count) (Ok (reply-names fs count)))
        ((Err error) (Err error))))

    ;; The reply's text, split at each NUL, which begins no other scalar.

    (define (reply-names (fs Fs) (count I32)) (→ (List String)) (! IO)
      (let loop ((text (reply-text fs count)) (names (Nil)))
        (match (string-index text #\null)
          ((Some at) (loop (substring text (+ at 1) (string-length text))
                           (Cons (substring text 0 at) names)))
          ((None) (reverse (Cons text names))))))

    (define (reply-text (fs Fs) (count I32)) (→ String) (! IO)
      (host-text count (lambda (index) (support-reply-byte (i64->i32 index)))))

    ;; Text the host hands over a byte at a time: `count` bytes, which it
    ;; promises are UTF-8, and the program checks.

    (define (host-text (count I32) (byte (Fn I64 → U8 ! IO))) (→ String) (! IO)
      (match (utf8->string (array-generate (i32->i64 count) byte))
        ((Ok text) text)
        ((Err _) (panic "the host's text is not UTF-8"))))

    (define (char->byte (char Char)) (→ U8)
      (i32->u8 (char->i32 char)))

    ;; The status of the path itself: a symbolic link is a Symbolic-Link,
    ;; whatever it names.

    (define (file-status (fs Fs) (path String)) (→ (Result File-Status File-Error)) (! IO)
      (status-result fs (support-path-status path)))

    ;; The status of what a read of `path` finds, following each symbolic
    ;; link to the file it names, so never a Symbolic-Link. A link that names
    ;; nothing is Not-Found here, though file-status finds the link.

    (define (followed-status (fs Fs) (path String)) (→ (Result File-Status File-Error)) (! IO)
      (status-result fs (support-path-followed-status path)))

    (define (status-result (fs Fs) (code I32)) (→ (Result File-Status File-Error)) (! IO)
      (match (path-result code)
        ((Ok kind)
         (Ok (new File-Status
               (kind (file-kind kind))
               (size (support-status-size))
               (modified (support-status-modified)))))
        ((Err error) (Err error))))

    (define (file-kind (code I32)) (→ File-Kind)
      (case code
        ((0) (Regular-File))
        ((1) (Directory))
        ((2) (Symbolic-Link))
        (else (Other-Kind))))

    ;; Makes `path` a symbolic link to `target`, in `ln -s` order. The
    ;; target is kept as given: a relative one is read from the link's own
    ;; directory.

    (define (make-symbolic-link (fs Fs) (target String) (path String))
      (→ (Result Unit File-Error)) (! IO)
      (path-done (support-path-make-link (path-pair target path))))

    ;; A symbolic link's target. A path that is not a link is Other-Error.

    (define (read-symbolic-link (fs Fs) (path String)) (→ (Result String File-Error)) (! IO)
      (match (path-result (support-path-read-link path))
        ((Ok count) (Ok (reply-text fs count)))
        ((Err error) (Err error))))

    ;; Makes `path` another name for the file `existing` names, without
    ;; copying it: both hold the same bytes while either remains. It fails
    ;; where the two would lie on different file systems.

    (define (make-hard-link (fs Fs) (existing String) (path String))
      (→ (Result Unit File-Error)) (! IO)
      (path-done (support-path-hard-link (path-pair existing path))))

    ;; ---- Whole files ----

    ;; A file read or written as one value, each failure a File-Error: a
    ;; file of text, which is UTF-8, or of bytes, such as an image. A read
    ;; takes at most `limit` bytes, and `any-length` asks for the file
    ;; however long it is.

    (define any-length (→ I64) 2147483647)

    ;; The text of the regular file at `path`, if it holds at most `limit`
    ;; bytes of UTF-8. The path must name the file itself: a symbolic link
    ;; is not followed. The text is one version of the file, which kept its
    ;; length and modification time while it was read.
    ;; crates/snail-scheme-support/src/paths.rs numbers the refusals after
    ;; the other File-Errors' codes.

    (define (read-text-file (fs Fs) (path String) (limit I64)) (→ (Result String File-Error)) (! IO)
      (let ((code (support-path-read-text limit path)))
        (case code
          ((-6) (Err (Not-Regular-File)))
          ((-7) (Err (Too-Long)))
          ((-8) (Err (Not-Text)))
          ((-9) (Err (Changed-While-Read)))
          (else (match (path-result code)
                  ((Ok count) (Ok (reply-text fs count)))
                  ((Err error) (Err error)))))))

    ;; The bytes of the file at `path`, if it holds at most `limit`. The
    ;; task waits while the host reads.

    (define (read-binary-file (fs Fs) (path String) (limit I64))
      (→ (Result Bytes File-Error))
      (! IO Suspend)
      (if (< limit 0)
          (Err (Other-Error))
          (match (stream-read-file path (i64->i32 (min limit any-length)))
            ((Ok bytes) (Ok bytes))
            ((Err error) (Err (stream-file-error error))))))

    ;; The file at `path` holding `bytes`, made or replaced. The task waits
    ;; while the host writes.

    (define (write-binary-file (fs Fs) (path String) (bytes Bytes))
      (→ (Result Unit File-Error))
      (! IO Suspend)
      (match (stream-write-file path bytes)
        ((Ok _) (Ok (unit)))
        ((Err error) (Err (stream-file-error error)))))

    ;; A stream's failure as a path operation's, by the host's code.

    (define (stream-file-error (error Io-Error)) (→ File-Error)
      (let ((code (● error code)))
        (cond ((= code "ENOENT") (Not-Found))
              ((= code "EEXIST") (Already-Exists))
              ((= code "ENOTDIR") (Not-A-Directory))
              ((or (= code "EACCES") (= code "EPERM")) (Permission-Denied))
              ((= code "EISDIR") (Not-Regular-File))
              ((= code "EFBIG") (Too-Long))
              (else (Other-Error)))))

    ;; Writes are whole values, with an explicit policy for the leaf path.
    ;; Create-New refuses every existing leaf, including a dangling symlink.
    ;; Replace-Existing never creates a file; Create-Or-Replace permits either.
    (enum Write-Mode (Create-New) (Replace-Existing) (Create-Or-Replace))

    (define (write-mode-code (mode Write-Mode)) (→ I32)
      (match mode ((Create-New) 0) ((Replace-Existing) 1) ((Create-Or-Replace) 2)))

    ;; The path is staged before the text, separated by NUL, so a path
    ;; holding NUL fails before the scalar service runs.

    (define (write-text-file (fs Fs) (path String) (text String) (mode Write-Mode))
      (→ (Result Unit File-Error)) (! IO)
      (match (string-index path #\null)
        ((Some _) (Err (Other-Error)))
        ((None)
         (path-done (support-path-write-text (write-mode-code mode) (path-pair path text))))))

    ;; ---- Clock ----

    ;; Nanoseconds since an origin the clock chooses, which only ever grow:
    ;; the difference between two readings is the time between them. A
    ;; program gives a type of its own an instance to fix the time a test
    ;; sees.
    (typeclass (Clock C)
      (declare (monotonic-nanoseconds (clock C)) (→ I64) (! IO)))

    ;; The host's clock, which only a Host makes.
    (enum Host-Clock
      (The-Clock))

    (define (host-clock (host Host)) (→ Host-Clock)
      (The-Clock))

    (instance (Clock Host-Clock)
      (define (monotonic-nanoseconds (clock Host-Clock)) (→ I64) (! IO)
        (support-monotonic-nanoseconds)))

    (extern support-monotonic-nanoseconds
            "snail.core.support"
            "snail:clock/monotonic"
            (Fn → I64 ! IO))

    ;; ---- Command line ----

    ;; The arguments a program was started with, first its own path. They
    ;; never change while it runs, but they are the host's to give: a
    ;; program's `main` asks for its `Arguments`, and a test makes its own.
    (record Arguments
      ((values (List String))))

    (define (command-line (arguments Arguments)) (→ (List String))
      (● arguments values))

    (extern argument-count "snail.core.support" "snail:process/argument-count" (Fn → I32 ! IO))
    (extern argument-length
            "snail.core.support"
            "snail:process/argument-length"
            (Fn I32 → I32 ! IO))
    (extern argument-byte "snail.core.support" "snail:process/argument-byte" (Fn I32 I32 → U8 ! IO))

    (define (host-arguments (host Host)) (→ Arguments) (! IO)
      (new Arguments (values (host-command-line))))

    (define (host-command-line) (→ (List String)) (! IO)
      (map (lambda (index)
             (let ((argument (i64->i32 index)))
               (host-text (argument-length argument)
                          (lambda (position) (argument-byte argument (i64->i32 position))))))
           (iota (i32->i64 (argument-count)))))

    ;; ---- Environment ----

    ;; The environment a program started with: its variables, and the
    ;; working directory, the one relative paths resolve against; a host
    ;; with no filesystem, such as a page, has none. It never changes
    ;; while the program runs. A class of the two functions that read it,
    ;; so a test gives a type of its own an instance.
    (typeclass (Process-Environment E)
      (declare (environment-variable (environment E) (name String)) (→ (Option String)) (! IO))
      (declare (working-directory (environment E)) (→ (Option String)) (! IO)))

    ;; The host's environment, which only a Host makes.
    (enum Host-Environment
      (The-Environment))

    (define (host-environment (host Host)) (→ Host-Environment)
      (The-Environment))

    (instance (Process-Environment Host-Environment)
      (define (environment-variable (environment Host-Environment) (name String))
        (→ (Option String)) (! IO)
        (host-variable name))
      (define (working-directory (environment Host-Environment)) (→ (Option String)) (! IO)
        (host-directory)))

    (extern variable-length
            "snail.core.support"
            "snail:process/variable-length"
            (Fn String → I32 ! IO))
    (extern variable-byte
            "snail.core.support"
            "snail:process/variable-byte"
            (Fn I32 String → U8 ! IO))
    (extern directory-length
            "snail.core.support"
            "snail:process/directory-length"
            (Fn → I32 ! IO))
    (extern directory-byte "snail.core.support" "snail:process/directory-byte" (Fn I32 → U8 ! IO))

    (define (host-variable (name String)) (→ (Option String)) (! IO)
      (let ((length (variable-length name)))
        (if (< length 0)
            (None)
            (Some
             (host-text length (lambda (position) (variable-byte (i64->i32 position) name)))))))

    (define (host-directory) (→ (Option String)) (! IO)
      (let ((length (directory-length)))
        (if (< length 0)
            (None)
            (Some (host-text length (lambda (position) (directory-byte (i64->i32 position))))))))

    ))

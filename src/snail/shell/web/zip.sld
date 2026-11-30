;; Zip archives on the web, pinned, read a member at a time and kept in the
;; machine's cache: what a generated library's recipe fetches, as a
;; dataset's does ((datasets mipnerf360)).
;;
;; A `Web-Zip` names an archive by its URL and pins it by the SHA-256 of
;; its end: its directory and the records after it, which give every
;; member's name, length, CRC-32 and place. The pin is what makes caching
;; correct, whatever the server does later: an archive whose end has
;; another digest fails, naming the one it has, and each member's bytes
;; are checked against the pinned directory's CRC-32 before they are kept.
;; So what the cache holds was read from the archive the recipe names, and
;; a build that finds it there needs no network. The machine's cache is
;; shared by every workspace on it:
;;
;;   CACHE/zip/PIN.end    a small pinned archive end
;;   CACHE/zip/PIN.end.size and CACHE/zip/store/    a multipart end
;;   CACHE/zip/PIN/NAME   each member read, by its name in the archive
;;
;; CACHE is snail-scheme in $XDG_CACHE_HOME, or ~/.cache/snail-scheme. A
;; file is written in a folder beside its place that this process alone
;; made, then renamed into it, so a reader sees all of it or none, and two
;; builds that fetch one member at once each rename the same bytes. A
;; fetch that fails stops the build, and the members it kept stay kept,
;; so the next build fetches only the rest. Members are read eight at a
;; time, which takes stump's 125 MB in 16 seconds where one at a time
;; takes 38. Nothing reclaims the cache: deleting any of it costs only
;; fetching it again.
(define-library (snail shell web zip)
  (export
   Web-Zip
   machine-cache
   zip-members)
  (import
   (snail core base)
   (snail core io)
   (snail shell web)
   (snail shell zip)
   (only (snail shell blob-store) blob-part-size put-blob! read-blob)
   (only (snail shell compiler digest) sha256 bytes->hex))
  (begin

    ;; ---- Archives ----

    ;; An archive's URL, and the SHA-256 of its end, in lowercase hex.
    (record Web-Zip
      ((url String)
       (end String)))

    (define (parsed (result (Result T String))) (→ T) (∀ (T))
      (match result
        ((Ok value) value)
        ((Err why) (panic why))))

    ;; ---- The cache ----

    (define (machine-cache (environment E)) (→ String) (! IO) (∀ (E)) (⊨ (Process-Environment E))
      (match (environment-variable environment "XDG_CACHE_HOME")
        ((Some home)
         (if (= home "") (home-cache environment) (string-append home "/snail-scheme")))
        ((None) (home-cache environment))))

    (define (home-cache (environment E)) (→ String) (! IO) (∀ (E)) (⊨ (Process-Environment E))
      (match (environment-variable environment "HOME")
        ((Some home) (string-append home "/.cache/snail-scheme"))
        ((None) (panic "there is no HOME to keep the machine's cache in"))))

    ;; Bytes written in a folder made beside their place, then renamed into
    ;; it. Making a folder fails when one is there, so no two writers share
    ;; one; a writer that stopped midway leaves its folder, and the next
    ;; takes the next name.

    (define (keep! (fs Fs) (path String) (bytes Bytes)) (→ Unit) (! IO Suspend)
      (expect-done (make-directories fs (parent path))
                   (string-append "cannot make the folder of " path))
      (let* ((folder (fresh-folder fs (string-append path ".writing-") 0))
             (writing (string-append folder "/bytes")))
        (expect-file (write-binary-file fs writing bytes) writing)
        (expect-done (rename-file fs writing path) (string-append "cannot keep " path))
        (expect-done (remove-directory fs folder) (string-append "cannot remove " folder))))

    (define (fresh-folder (fs Fs) (stem String) (n I64)) (→ String) (! IO)
      (let ((folder (string-append stem (repr n))))
        (match (make-directory fs folder)
          ((Ok _) folder)
          ((Err (Already-Exists)) (fresh-folder fs stem (+ n 1)))
          ((Err error)
           (panic (string-append "cannot make " folder ": " (file-error-message error)))))))

    (define (expect-done (result (Result Unit File-Error)) (why String)) (→ Unit)
      (match result
        ((Ok _) (unit))
        ((Err error) (panic (string-append why ": " (file-error-message error))))))

    (define (parent (path String)) (→ String)
      (match (string-index-right path #\/)
        ((Some index) (if (= index 0) "/" (substring path 0 index)))
        ((None) "/")))

    ;; ---- The end ----

    ;; The archive's end, the cache's while it has the pinned digest, or
    ;; else the web's, which must.

    (define (archive-end (fs Fs) (web W) (archive Web-Zip) (path String))
      (→ Bytes) (! IO Suspend)
      (∀ (W))
      (⊨ (Web W))
      (let ((store (string-append (parent path) "/store")))
        (match (cached-end fs archive path store)
          ((Some end) end)
          ((None)
           (let ((end (fetched-end web archive)))
             (match (pinned archive end)
               ((Some end) (keep-end! fs path store end) end)
               ((None) (panic (string-append "the end of " (● archive url) " has the SHA-256 "
                                             (bytes->hex (sha256 end))
                                             ", not the pinned "
                                             (● archive end))))))))))

    (define (cached-end (fs Fs) (archive Web-Zip) (path String) (store String))
      (→ (Option Bytes))
      (! IO Suspend)
      (match (match (read-text-file fs (string-append path ".size") 32)
               ((Ok text) (match (string->i64 text)
                            ((Some n) (read-blob fs store (● archive end) n)) ((None) (None))))
               ((Err _) (None)))
        ((Some end) (Some end))
        ((None)
         (if (file-exists? fs path)
             (match (pinned archive (expect-file (read-binary-file fs path any-length) path))
               ((Some end)
                (when (> (array-length end) blob-part-size) (keep-end! fs path store end))
                (Some end))
               ((None) (None)))
             (None)))))

    (define (keep-end! (fs Fs) (path String) (store String) (end Bytes)) (→ Unit) (! IO Suspend)
      (if (<= (array-length end) blob-part-size) (keep! fs path end)
          (begin
            (parsed (put-blob! fs store end))
            (keep! fs (string-append path ".size") (string->utf8 (repr (array-length end))))
            (match (remove-file fs path)
              ((Err (Not-Found)) (unit))
              (result
               (expect-done result (string-append "cannot remove old archive end " path)))))))

    (define (pinned (archive Web-Zip) (end Bytes)) (→ (Option Bytes))
      (if (= (bytes->hex (sha256 end)) (● archive end)) (Some end) (None)))

    ;; The archive's last bytes say where its directory starts, and its
    ;; end runs from there.

    (define (fetched-end (web W) (archive Web-Zip)) (→ Bytes) (! IO Suspend) (∀ (W)) (⊨ (Web W))
      (let* ((url (● archive url))
             (size (parsed (web-size web url)))
             (tail (one-part web url (max 0 (- size end-bytes)) (min size end-bytes)))
             (start (● (parsed (zip-directory tail)) start)))
        (one-part web url start (- size start))))

    (define (one-part (web W) (url String) (start I64) (count I64))
      (→ Bytes)
      (! IO Suspend)
      (∀ (W))
      (⊨ (Web W))
      (parsed (list-ref (web-parts web url (list (new Span (start start) (count count)))) 0)))

    ;; The members the end's directory holds.

    (define (archive-entries (end Bytes)) (→ (List Zip-Entry)) (! Suspend)
      (let ((directory (parsed (zip-directory end))))
        (parsed (zip-entries (subarray end 0 (● directory size)) (● directory start)))))

    ;; ---- Members ----

    ;; The members of `archive` whose names `wanted` takes, but not its
    ;; folders, each with the path of its file in the cache `cache`: kept
    ;; there already, or read from the web now, eight at a time.

    (define (zip-members (fs Fs) (web W)
                         (cache String)
                         (archive Web-Zip)
                         (wanted (Fn String → Bool)))
      (→ (List (Pair String String))) (! IO Suspend) (∀ (W)) (⊨ (Web W))
      (let* ((root (string-append cache "/zip/" (● archive end)))
             (entries (filter (lambda (entry) (and (not (folder? entry)) (wanted (● entry name))))
                              (archive-entries
                               (archive-end fs web archive (string-append root ".end"))))))
        (keep-members! fs
                       web
                       archive
                       root
                       (filter (lambda (entry) (not (kept? fs root entry))) entries))
        (map (lambda (entry) (Pair (● entry name) (member-path root entry)))
             entries)))

    (define (folder? (entry Zip-Entry)) (→ Bool)
      (let ((name (● entry name)))
        (string-suffix? "/" name)))

    ;; A member's file is at its name under the archive's folder, so its
    ;; name must stay there: no empty part, no `.` or `..`, and not
    ;; absolute.

    (define (member-path (root String) (entry Zip-Entry)) (→ String)
      (let ((name (● entry name)))
        (when (any? (lambda (part) (member? part (list "" "." "..")))
                    (split-name name))
          (panic (string-append "the archive's member " name " would leave its folder")))
        (string-append root "/" name)))

    (define (split-name (name String)) (→ (List String))
      (match (string-index name #\/)
        ((Some at)
         (Cons (substring name 0 at) (split-name (substring name (+ at 1) (string-length name)))))
        ((None) (list name))))

    ;; A member is kept once its file has the member's length: it is
    ;; written whole or not at all.

    (define (kept? (fs Fs) (root String) (entry Zip-Entry)) (→ Bool) (! IO)
      (match (file-status fs (member-path root entry))
        ((Ok status) (= (● status size) (● entry size)))
        ((Err _) #f)))

    (define (keep-members! (fs Fs) (web W)
                           (archive Web-Zip)
                           (root String)
                           (entries (List Zip-Entry)))
      (→ Unit) (! IO Suspend) (∀ (W)) (⊨ (Web W))
      (unless (null? entries)
        (let ((batch (take entries 8)))
          (for-each (lambda (read)
                      (let ((entry (● read first)))
                        (keep! fs (member-path root entry)
                               (parsed (entry-contents entry (parsed (● read second)))))))
                    (zip batch
                         (web-parts web (● archive url)
                                    (map (lambda (entry)
                                           (new Span
                                             (start (● entry start))
                                             (count (- (● entry end) (● entry start)))))
                                         batch))))
          (keep-members! fs web archive root (list-drop entries 8)))))

    ))

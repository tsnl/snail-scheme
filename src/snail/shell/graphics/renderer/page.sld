;; Any browser app can record its renderer with ?trace=1: the recording is
;; offered as a download, renderer.jsonl.
(define-library (snail shell graphics renderer page)
  (export page-recording)
  (import
   (snail core base)
   (snail core io)
   (snail shell fetch)
   (snail shell files)
   (only (snail shell graphics recording) Recording recording-to))
  (begin
    (define (trace-query? (query String)) (→ Bool)
      (let ((end (match (string-index query #\&) ((Some i) i) (_ (string-length query)))))
        (or (string=? (substring query 0 end) "trace=1")
            (and (< end (string-length query))
                 (trace-query? (substring query (+ end 1) (string-length query)))))))
    ;; Where the page's renderer records, when its address asks it to.
    (define (page-recording (fetch Fetch) (files File-Picker)) (→ (Option Recording))
      (let* ((url ((● fetch page-address)))
             (base (match (string-index url #\#) ((Some n) (substring url 0 n)) (_ url)))
             (on (match (string-index base #\?)
                   ((Some n) (trace-query? (substring base (+ n 1) (string-length base))))
                   (_ #f))))
        (if on (Some (recording-to ((● files download-text) "renderer.jsonl"))) (None))))))

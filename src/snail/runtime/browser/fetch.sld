;; The page's requests and event streams, as host/browser/ui.mjs provides
;; them: a request is staged a part at a time and then started, and its reply
;; is read back a scalar at a time. (snail shell fetch page) makes its
;; `Fetch` over these.
(define-library (snail runtime browser fetch)
  (export
   request-method
   request-url
   request-header
   request-body
   start-request
   finish-request
   start-bytes
   start-static
   static-received
   reply-byte
   page-address
   stream-open
   stream-start
   stream-finish
   stream-close
   reply-count
   reply-scalar)
  (import
   (snail core base))
  (begin
    (extern request-method "snail.runtime.browser.fetch" "request-method" (Fn Bytes → Unit ! IO))
    (extern request-url "snail.runtime.browser.fetch" "request-url" (Fn Bytes → Unit ! IO))
    (extern request-header "snail.runtime.browser.fetch" "request-header" (Fn Bytes → Unit ! IO))
    (extern request-body "snail.runtime.browser.fetch" "request-body" (Fn Bytes → Unit ! IO))
    (extern start-request "snail.runtime.browser.fetch" "start-request" (Fn I64 → Unit ! IO))
    (extern finish-request "snail.runtime.browser.fetch" "finish-request" (Fn I64 → I32 ! IO))
    (extern start-bytes "snail.runtime.browser.fetch" "start-bytes" (Fn I64 → Unit ! IO))
    (extern start-static
            "snail.runtime.browser.fetch"
            "start-static"
            (Fn I64 I32 Bytes → Unit ! IO))
    (extern static-received "snail.runtime.browser.fetch" "static-received" (Fn I64 → I32 ! IO))
    (extern reply-byte "snail.runtime.browser.fetch" "reply-byte" (Fn I32 → U8 ! IO))
    (extern page-address "snail.runtime.browser.fetch" "page-address" (Fn → I32 ! IO))
    (extern stream-open "snail.runtime.browser.fetch" "stream-open" (Fn Bytes → I32 ! IO))
    (extern stream-start "snail.runtime.browser.fetch" "stream-start" (Fn I64 I32 → Unit ! IO))
    (extern stream-finish "snail.runtime.browser.fetch" "stream-finish" (Fn I64 → I32 ! IO))
    (extern stream-close "snail.runtime.browser.fetch" "stream-close" (Fn I32 → Unit ! IO))
    (extern reply-count "snail.runtime.browser.fetch" "reply-count" (Fn → I32 ! IO))
    (extern reply-scalar "snail.runtime.browser.fetch" "reply-scalar" (Fn I32 → I32 ! IO))))

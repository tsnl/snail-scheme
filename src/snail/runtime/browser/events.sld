;; The page's input and boot report, as host/browser/runtime.mjs provides
;; them. (snail shell page)'s `host-events` is made of these;
;; waiting for an event is a started and finished host operation.
(define-library (snail runtime browser events)
  (export
   start-wait
   finish-wait
   poll
   field
   seed
   width
   height
   boot
   ready)
  (import
   (snail core base))
  (begin
    (extern start-wait "snail.runtime.browser.events" "start-wait" (Fn I64 → Unit ! IO))
    (extern finish-wait "snail.runtime.browser.events" "finish-wait" (Fn I64 → Unit ! IO))
    (extern poll "snail.runtime.browser.events" "poll" (Fn → I32 ! IO))
    (extern field "snail.runtime.browser.events" "field" (Fn I32 → I32 ! IO))
    (extern seed "snail.runtime.browser.events" "seed" (Fn → I32 ! IO))
    (extern width "snail.runtime.browser.events" "width" (Fn → I32 ! IO))
    (extern height "snail.runtime.browser.events" "height" (Fn → I32 ! IO))
    (extern boot "snail.runtime.browser.events" "boot" (Fn I32 → Unit ! IO))
    (extern ready "snail.runtime.browser.events" "ready" (Fn → Unit ! IO))))

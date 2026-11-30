;; The page's document, as host/browser/ui.mjs provides it: nodes and
;; listeners are I32 handles. A string crosses as UTF-8 Bytes, the call's
;; last argument. A name and its value cross as one, the name ended by a
;; NUL, which no attribute or property name holds. A string coming back
;; crosses a scalar at a time: the call answers how many, and
;; `reply-scalar` reads each, until the next call that answers a string.
;; (snail shell dom page) makes its `Dom` over these.
(define-library (snail runtime browser dom)
  (export
   root
   create-element
   create-text
   set-attribute
   set-text
   set-string-property
   set-number-property
   set-flag-property
   string-property
   number-property
   reply-scalar
   insert
   remove
   listen
   listen-chord
   unlisten
   focus
   confirm
   fullscreen
   start-fullscreen
   finish-fullscreen
   element-by-id
   select-range
   selection-start
   selection-end
   insert-text
   measure
   measured
   wake
   event-number
   event-text)
  (import
   (snail core base))
  (begin
    (extern root "snail.runtime.browser.dom" "root" (Fn → I32 ! IO))
    (extern create-element "snail.runtime.browser.dom" "create-element" (Fn Bytes → I32 ! IO))
    (extern create-text "snail.runtime.browser.dom" "create-text" (Fn Bytes → I32 ! IO))
    (extern set-attribute "snail.runtime.browser.dom" "set-attribute" (Fn I32 Bytes → Unit ! IO))
    (extern set-text "snail.runtime.browser.dom" "set-text" (Fn I32 Bytes → Unit ! IO))
    (extern set-string-property
            "snail.runtime.browser.dom"
            "set-string-property"
            (Fn I32 Bytes → Unit ! IO))
    (extern set-number-property
            "snail.runtime.browser.dom"
            "set-number-property"
            (Fn I32 F64 Bytes → Unit ! IO))
    (extern set-flag-property
            "snail.runtime.browser.dom"
            "set-flag-property"
            (Fn I32 I32 Bytes → Unit ! IO))
    (extern string-property
            "snail.runtime.browser.dom"
            "string-property"
            (Fn I32 Bytes → I32 ! IO))
    (extern number-property
            "snail.runtime.browser.dom"
            "number-property"
            (Fn I32 Bytes → F64 ! IO))
    (extern reply-scalar "snail.runtime.browser.dom" "reply-scalar" (Fn I32 → I32 ! IO))
    (extern insert "snail.runtime.browser.dom" "insert" (Fn I32 I32 I32 → Unit ! IO))
    (extern remove "snail.runtime.browser.dom" "remove" (Fn I32 → Unit ! IO))
    (extern listen "snail.runtime.browser.dom" "listen" (Fn I32 I32 I32 Bytes → I32 ! IO))
    (extern listen-chord
            "snail.runtime.browser.dom"
            "listen-chord"
            (Fn I32 I32 Bytes → Unit ! IO))
    (extern unlisten "snail.runtime.browser.dom" "unlisten" (Fn I32 → Unit ! IO))
    (extern focus "snail.runtime.browser.dom" "focus" (Fn I32 → Unit ! IO))
    (extern fullscreen "snail.runtime.browser.dom" "fullscreen" (Fn → I32 ! IO))
    (extern start-fullscreen
            "snail.runtime.browser.dom"
            "start-fullscreen"
            (Fn I64 I32 → Unit ! IO))
    (extern finish-fullscreen
            "snail.runtime.browser.dom"
            "finish-fullscreen"
            (Fn I64 → I32 ! IO))
    (extern confirm "snail.runtime.browser.dom" "confirm" (Fn Bytes → I32 ! IO))
    (extern element-by-id "snail.runtime.browser.dom" "element-by-id" (Fn Bytes → I32 ! IO))
    (extern select-range "snail.runtime.browser.dom" "select-range" (Fn I32 I32 I32 → Unit ! IO))
    (extern selection-start "snail.runtime.browser.dom" "selection-start" (Fn I32 → I32 ! IO))
    (extern selection-end "snail.runtime.browser.dom" "selection-end" (Fn I32 → I32 ! IO))
    (extern insert-text
            "snail.runtime.browser.dom"
            "insert-text"
            (Fn I32 I32 I32 Bytes → I32 ! IO))
    (extern measure "snail.runtime.browser.dom" "measure" (Fn I32 → Unit ! IO))
    (extern measured "snail.runtime.browser.dom" "measured" (Fn I32 → F64 ! IO))
    (extern wake "snail.runtime.browser.dom" "wake" (Fn → Unit ! IO))
    (extern event-number "snail.runtime.browser.dom" "event-number" (Fn I32 → F64 ! IO))
    (extern event-text "snail.runtime.browser.dom" "event-text" (Fn I32 → I32 ! IO))))

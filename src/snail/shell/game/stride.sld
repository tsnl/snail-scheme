;; A centroidal Rapier walker on a two-dimensional ground patch. Impulses
;; are in newton-seconds, positions in metres and motor updates at 30 Hz.
(define-library (snail shell game stride)
  (export ground-sample!
          reset-stride!
          reset-shaped-stride!
          place-foot!
          support-step!
          push-stride!
          stride-state
          stride-height)
  (import
   (snail core base))
  (begin
    (extern ground-sample! "snail.core.support" "snail:stride/sample" (Fn I64 I64 F64 → Unit))
    (extern reset-stride! "snail.core.support" "snail:stride/reset" (Fn I64 F64 F64 → Unit))
    (extern reset-shaped-stride! "snail.core.support" "snail:stride/reset-shaped"
            (Fn I64 F64 F64 F64 F64 F64 F64 → Unit))
    (extern place-foot! "snail.core.support" "snail:stride/foot" (Fn I64 F64 F64 F64 F64 → Unit))
    (extern support-step! "snail.core.support" "snail:stride/drive"
            (Fn F64 F64 F64 F64 F64 F64 F64 F64 → Unit))
    (extern push-stride! "snail.core.support" "snail:stride/push" (Fn F64 F64 F64 → Unit))
    (extern stride-height "snail.core.support" "snail:stride/height" (Fn F64 F64 → F64))
    ;; 0..2 pelvis, 3..5 velocity, 6..8 up, 9 yaw, 10 ground below pelvis.
    ;; 11..16 sole positions, 17..18 commanded stance, right foot first. 19 is leg scale.
    ;; 20..21 mark soles currently eligible to exert a contact wrench.
    (extern stride-state "snail.core.support" "snail:stride/state" (Fn I64 → F64))))

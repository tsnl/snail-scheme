;; One likelihood is assigned to the jointly sampled six motor commands.
(define-library (apps iygtw walking policy-samples)
  (export Policy-Sample Policy-Batch exploration-sd)
  (import
   (snail core base)
   (snail shell wire)
   (apps iygtw walking motor-flow))
  (begin
    (record Policy-Sample
      ((observations (Array F64))
       (raw (Array F64))
       (mean (Array F64))
       (advantage F64)) (deriving Serialize Deserialize))
    (record Policy-Batch
      ((actor Motor-Flow)
       (samples (List Policy-Sample))) (deriving Serialize Deserialize))
    (define exploration-sd (→ F64) 0.12)))

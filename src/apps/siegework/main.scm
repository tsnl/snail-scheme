;; Siegework: the page's scene, from its game, view and HUD.
(import
 (except (snail core base) Resume)
 (only (snail shell dom page) Page-Dom)
 (only (snail shell files page) Page-File-Picker)
 (only (snail shell fetch page) Page-Fetch)


 (snail shell graphics renderer page)
 (snail shell app)
 (snail shell wire)
 (apps siegework game)
 (apps siegework view)
 (apps siegework draw)
 (apps siegework hud)
 (only (snail shell gpu) Host-Gpu)

 (only (snail shell page) Host-Events Host-Storage)
 (only (snail core io) Host-Clock))

(legacy-mutation)

(define (main (fetch Page-Fetch)
              (picker Page-File-Picker)
              (gpu Host-Gpu)
              (dom Page-Dom)
              (events Host-Events)
              (storage Host-Storage))
  (→ Unit) (! IO Suspend)
  (run-scene dom events storage (new Scene-Handler
                                  (initialize new-game)
                                  (update update-game)
                                  (start (lambda () (start-drawing (page-recording fetch picker))))
                                  (draw
                                   (lambda (game drawing) (draw! gpu (view-game game) drawing)))
                                  (hud game-hud)
                                  (image-url (lambda (drawing image) ""))
                                  (save (lambda (game) (serialize (game-save game))))
                                  (restore
                                   (lambda (bytes) (game-restore (deserialize bytes))))))
  (unit))

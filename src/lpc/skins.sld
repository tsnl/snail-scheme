;; The LPC skin ramps, read from the character bases' palette file when this
;; library is built: `(ramp "olive")` gives that skin's colors, darkest
;; first, as 0xRRGGBB. A head drawn in one ramp is recolored to another by
;; swapping each color for the one at the same place.
(generate-library (lpc skins)
                  (import
                   (snail core base)
                   (lpc embed)
                   (snail shell resource))
                  (lambda ((resources Host-Resources))
                    (ramps-library (list "lpc" "skins")
                                   (read-resource resources
                                                  (link-file
                                                   "lpc-character-bases-v3_1/_build/palettes/skin.json")))))

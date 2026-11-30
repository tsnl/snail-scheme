;; Tensors as a graph, built lazily and lowered explicitly, in the shape of
;; Resin's DSL: a program composes nodes, each writing one dense buffer a
;; port, and works with views of those ports. Symbolic passes rewrite the
;; graph: `grad` builds the gradient as more nodes ("Gradients"), and
;; `adam-updates` an optimizer's update the same way ("Adam").
;; (snail shell tensor lower) lowers the nodes a program asks for to
;; buffers and WebGPU dispatches the caller owns, once, to run as often as
;; it likes; `evaluate` runs the same graph on the CPU ("Evaluation on the
;; CPU"), as the specification the kernels are tested against.
;;
;;   (let* ((x (param "x" (list 64 3) (Float)))
;;          (w (param "w" (list 3 1) (Float)))
;;          (loss (mean (square (- (matmul x w) (param "y" (list 64 1) (Float)))))))
;;     (grad loss (list w)))                       ; one view: dloss/dw
;;
;; A view is an accessor over a port: an offset, a shape, and a pitch per
;; axis in elements, so slicing, transposing and broadcasting (pitch 0)
;; make no node. An operation on views makes a node whose arguments are
;; those views; one that needs dense input, such as a sort, densifies a
;; view with a copy first.
;;
;; A node is known by its key, a hash of what it computes: its kind and
;; parameters and its arguments' keys and accessors. Building the same
;; computation twice builds the same node, so a graph shares its common
;; parts; a param is known by its name. Keys are 64-bit, so two different
;; nodes collide with odds of about 2^-64 a pair.
(define-library (snail shell tensor)
  (export
   Etype
   Float
   Half
   Unsigned
   Signed
   etype-wgsl
   same-etype?
   floating?
   etype-bytes
   buffer-bytes
   finite-in?
   rounded-to
   Accessor
   dense-accessor
   contiguous-pitch
   product
   Port
   Op
   Neg
   Exp
   Sigmoid
   Tanh
   Erf
   Log
   Sqrt
   Sin
   Cos
   Abs
   Floor
   Round
   Sign
   Add
   Sub
   Mul
   Div
   Pow
   Max
   Min
   Less
   Less-Equal
   Greater
   Greater-Equal
   Equal
   Not-Equal
   Bit-And
   Bit-Or
   Bit-Xor
   Shift-Left
   Shift-Right
   Select
   Convert
   Bitcast
   Pack
   Pick
   Halves
   Product
   Fold
   Expr
   Load
   Literal
   Apply
   expr-etype
   expr-tile
   op-text
   expr-text
   tile-indices
   map-loads
   Reduction
   Sum
   Largest
   Smallest
   Kernel
   Custom
   Kind
   Param
   Constant
   Fill
   Map
   Reduce
   Place
   Gather
   Concat
   Scatter-Add
   Sort
   Prefix-Sum
   Compact
   Custom-Kind
   Matrix-Product
   Node
   View
   View-accessor-set
   default-port
   view-key
   port-of
   shape-of
   etype-of
   rank
   element-count
   identity?
   whole-buffer?
   dense?
   equal-lists?
   param
   constant
   fill
   scalar
   zeros-like
   ones-like
   mapped
   mapped-ports
   map-port-name
   unary
   binary
   exp
   log
   sin
   cos
   sign
   absolute
   square
   sigmoid
   tanh
   erf
   maximum
   minimum
   power
   less
   less-equal
   greater
   greater-equal
   equal
   not-equal
   where
   convert
   bitcast
   halves
   reduced
   reduce
   sum
   sum-all
   mean
   amax
   amin
   matmul
   copy
   place
   reshape
   permute
   transpose
   narrow
   broadcast-to
   squeeze
   unsqueeze
   gather
   concat
   stack
   scatter-add
   sort-pairs
   sort-first-pairs
   exclusive-scan
   Filtered
   filter-rows
   kept-rows
   custom
   node-view
   with-args
   toposort
   one-param-a-name
   grad
   Adam
   adam
   Trained
   adam-updates
   moment-names
   Loss-Scaling
   Scaled-Updates
   loss-scale
   scaled-loss
   overflowed
   scaled-adam-updates
   evaluate
   bytes->values
   values->bytes)
  (import
   (snail core base)
   (snail core table)
   (prefix (only (snail shell math) exp log sin cos) math:)
   (only (snail shell math) expt half-bits half-value))
  (begin

    ;; ---- The graph ----

    ;; Tensors as a graph, built lazily and lowered explicitly, in the shape of
    ;; Resin's DSL: a program composes nodes, each writing one dense buffer a
    ;; port, and works with views of those ports. Symbolic passes rewrite the
    ;; graph: (snail shell tensor) builds the gradient as more nodes, and
    ;; (snail shell tensor) builds an optimizer's update the same way.
    ;; (snail shell tensor lower) lowers the nodes a program asks for to
    ;; buffers and WebGPU dispatches the caller owns, once, to run as often as
    ;; it likes; (snail shell tensor) evaluates the same graph on the CPU,
    ;; as the specification the kernels are tested against.
    ;;
    ;;   (let* ((x (param "x" (list 64 3) (Float)))
    ;;          (w (param "w" (list 3 1) (Float)))
    ;;          (loss (mean (square (- (matmul x w) (param "y" (list 64 1) (Float)))))))
    ;;     (grad loss (list w)))                       ; one view: dloss/dw
    ;;
    ;; A view is an accessor over a port: an offset, a shape, and a pitch per
    ;; axis in elements, so slicing, transposing and broadcasting (pitch 0)
    ;; make no node. An operation on views makes a node whose arguments are
    ;; those views; one that needs dense input, such as a sort, densifies a
    ;; view with a copy first.
    ;;
    ;; A node is known by its key, a hash of what it computes: its kind and
    ;; parameters and its arguments' keys and accessors. Building the same
    ;; computation twice builds the same node, so a graph shares its common
    ;; parts; a param is known by its name. Keys are 64-bit, so two different
    ;; nodes collide with odds of about 2^-64 a pair.

    ;; ---- Element types ----

    ;; What an element is: a float in single precision, f32; a binary16
    ;; float, f16, a `Half`; or a 32-bit integer. Every operation answers
    ;; a type its operands name, and nothing converts between types but a
    ;; `convert` the graph holds, so a program in halves says where it
    ;; widens. The library's own sums of halves, `sum`, `mean` and
    ;; `matmul`, convert each half to a float and the total back, as tensor
    ;; cores sum products of halves in floats. A graph of halves is built
    ;; and evaluated anywhere; lowering one panics on a device without
    ;; WGSL's `f16` (`shader-f16`).
    (enum Etype
      (Float)
      (Half)
      (Unsigned)
      (Signed))

    (define (etype-wgsl (etype Etype)) (→ String)
      (match etype
        ((Float) "f32")
        ((Half) "f16")
        ((Unsigned) "u32")
        ((Signed) "i32")))

    (define (same-etype? (a Etype) (b Etype)) (→ Bool)
      (= (etype-wgsl a) (etype-wgsl b)))

    (define (floating? (etype Etype)) (→ Bool)
      (match etype
        ((Float) #t)
        ((Half) #t)
        (_ #f)))

    ;; An element's bytes in a buffer; a buffer of `count` of them, at
    ;; least one word and a whole number of words, as WebGPU copies and
    ;; binds them.
    (define (etype-bytes (etype Etype)) (→ I64)
      (match etype
        ((Half) 2)
        (_ 4)))

    (define (buffer-bytes (etype Etype) (count I64)) (→ I64)
      (max 4 (* 4 (quotient (+ (* (etype-bytes etype) count) 3) 4))))

    ;; Whether a value is one a literal of the type can hold: a float
    ;; finite once rounded to its precision, since WGSL has no literal for
    ;; an infinity or NaN and may assume none arise; any integer, wrapped.
    (define (finite-in? (etype Etype) (value F64)) (→ Bool)
      (if (floating? etype)
          (let ((held (rounded-to etype value)))
            (and (= held held) (< (abs held) (/ 1.0 0.0))))
          #t))

    ;; ---- Accessors ----

    ;; Where a view's elements sit in its port's buffer: element
    ;; (i0, i1, ...) at offset + i0 p0 + i1 p1 + ..., counted in elements.
    (record Accessor
      ((offset I64)
       (shape (List I64))
       (pitch (List I64))))

    (define (product (shape (List I64))) (→ I64) (fold-left * 1 shape))

    ;; Row-major pitches: the last axis is adjacent.
    (define (contiguous-pitch (shape (List I64))) (→ (List I64))
      (match shape
        ((Nil) (Nil))
        ((Cons _ rest) (Cons (product rest) (contiguous-pitch rest)))))

    (define (dense-accessor (shape (List I64))) (→ Accessor)
      (new Accessor (offset 0) (shape shape) (pitch (contiguous-pitch shape))))

    (define (accessor-text (accessor Accessor)) (→ String)
      (string-append (repr (● accessor offset))
                     ":"
                     (string-join (map repr (● accessor shape)) ",")
                     ":"
                     (string-join (map repr (● accessor pitch)) ",")))

    ;; ---- Operations ----

    (enum Reduction
      (Sum)
      (Largest)
      (Smallest))

    (define (reduction-text (op Reduction)) (→ String)
      (match op
        ((Sum) "sum")
        ((Largest) "max")
        ((Smallest) "min")))

    ;; What a map's body applies. `Round` rounds to the nearest integer, a
    ;; tie to the even one, as WGSL's `round` does; `Erf` is the error
    ;; function, 2/sqrt(pi) times the integral of e^(-t^2) from 0. A
    ;; conversion between floats rounds to the nearest, and one past 65504,
    ;; the largest half, is an infinity of its sign, as the device's
    ;; conversion makes it, so that a gradient too large for halves shows up
    ;; as one (Loss scaling). A comparison answers 1 or 0 in its operands' type; `Select`
    ;; takes a condition, then the value where it is not 0, then the value
    ;; where it is. The last five are of tiles: `Pack` joins its operands'
    ;; elements, in order, into one tile; `Pick` takes its operand's
    ;; elements at the given places, counted row-major, so it transposes,
    ;; reshapes and selects; `Halves` reads each u32 of its operand as the
    ;; two binary16 floats it holds, low half first, as WGSL's
    ;; `unpack2x16float` does, so m words are 2m floats; `Product`
    ;; multiplies a tile of (m, k), or a row of k, by one of (k, c); `Fold`
    ;; combines all of its operand's elements into one.
    (enum Op
      (Neg)
      (Exp)
      (Sigmoid)
      (Tanh)
      (Erf)
      (Log)
      (Sqrt)
      (Sin)
      (Cos)
      (Abs)
      (Floor)
      (Round)
      (Sign)
      (Add)
      (Sub)
      (Mul)
      (Div)
      (Pow)
      (Max)
      (Min)
      (Less)
      (Less-Equal)
      (Greater)
      (Greater-Equal)
      (Equal)
      (Not-Equal)
      (Bit-And)
      (Bit-Or)
      (Bit-Xor)
      (Shift-Left)
      (Shift-Right)
      (Select)
      (Convert ((to Etype)))
      (Bitcast ((to Etype)))
      (Pack)
      (Pick ((indices (List I64))))
      (Halves)
      (Product)
      (Fold ((op Reduction))))

    (define (op-text (op Op)) (→ String)
      (match op
        ((Neg) "neg")
        ((Exp) "exp")
        ((Sigmoid) "sigmoid")
        ((Tanh) "tanh")
        ((Erf) "erf")
        ((Log) "log")
        ((Sqrt) "sqrt")
        ((Sin) "sin")
        ((Cos) "cos")
        ((Abs) "abs")
        ((Floor) "floor")
        ((Round) "round")
        ((Sign) "sign")
        ((Add) "add")
        ((Sub) "sub")
        ((Mul) "mul")
        ((Div) "div")
        ((Pow) "pow")
        ((Max) "max")
        ((Min) "min")
        ((Less) "lt")
        ((Less-Equal) "le")
        ((Greater) "gt")
        ((Greater-Equal) "ge")
        ((Equal) "eq")
        ((Not-Equal) "ne")
        ((Bit-And) "and")
        ((Bit-Or) "or")
        ((Bit-Xor) "xor")
        ((Shift-Left) "shl")
        ((Shift-Right) "shr")
        ((Select) "select")
        ((Convert to) (string-append "convert " (etype-wgsl to)))
        ((Bitcast to) (string-append "bitcast " (etype-wgsl to)))
        ((Pack) "pack")
        ((Pick indices) (string-append "pick " (string-join (map repr indices) ",")))
        ((Halves) "halves")
        ((Product) "product")
        ((Fold op) (string-append "fold " (reduction-text op)))))

    ;; ---- Expressions ----

    ;; What a map computes at each element of its leading axes, from its
    ;; arguments' elements there: `Load k` reads argument k's, a `Literal`
    ;; is one value, and `Apply` is an operation on others. Each carries
    ;; its type, so one body can convert between types, and its tile: the
    ;; shape of the block of values it is, () for one value. A load of a
    ;; tile reads as many trailing axes of its argument, so a body can
    ;; build a small matrix at each element and multiply it by another; an
    ;; elementwise operation applies to each element of its operands'
    ;; tiles, a value standing for every element. A load never addresses:
    ;; its argument is a view, and the view says where its elements are.
    (enum Expr
      (Load ((arg I64) (etype Etype) (tile (List I64))))
      (Literal ((value F64) (etype Etype)))
      (Apply ((op Op) (operands (List Expr)) (etype Etype) (tile (List I64)))))

    (define (expr-etype (e Expr)) (→ Etype)
      (match e
        ((Load _ etype _) etype)
        ((Literal _ etype) etype)
        ((Apply _ _ etype _) etype)))

    (define (expr-tile (e Expr)) (→ (List I64))
      (match e
        ((Load _ _ tile) tile)
        ((Literal _ _) (Nil))
        ((Apply _ _ _ tile) tile)))

    ;; Each index of a tile, row-major; a value's one index is ().
    (define (tile-indices (tile (List I64))) (→ (List (List I64)))
      (match tile
        ((Nil) (list (Nil)))
        ((Cons size rest)
         (concatenate (map (lambda (i) (map (lambda (t) (Cons i t)) (tile-indices rest)))
                           (iota size))))))

    (define (tile-text (tile (List I64))) (→ String)
      (if (null? tile) "" (string-append ":" (string-join (map repr tile) "x"))))

    (define (expr-text (e Expr)) (→ String)
      (match e
        ((Load k _ tile) (string-append "$" (repr k) (tile-text tile)))
        ((Literal value etype) (string-append (f64->string value) (etype-wgsl etype)))
        ((Apply op operands _ tile)
         (string-append "("
                        (op-text op)
                        " "
                        (string-join (map expr-text operands) " ")
                        ")"
                        (tile-text tile)))))

    ;; `e` with each load replaced by what `f` answers for it.
    (define (map-loads (e Expr) (f (Fn I64 Etype (List I64) → Expr))) (→ Expr)
      (match e
        ((Load k etype tile) (f k etype tile))
        ((Literal _ _) e)
        ((Apply op operands etype tile)
         (Apply op (map (lambda (o) (map-loads o f)) operands) etype tile))))

    ;; The type an operation answers: a conversion's the one asked for, a
    ;; choice's that of what it chooses, and any other's its first
    ;; operand's, so a comparison answers 1 or 0 in its operands' type.
    (define (result-etype (op Op) (operands (List Etype))) (→ Etype)
      (match op
        ((Convert to) to)
        ((Bitcast to) to)
        ((Halves) (Float))
        ((Select) (list-ref operands 1))
        (_ (list-ref operands 0))))

    ;; ---- Checking bodies ----

    ;; `e`, refused unless each operation has as many operands as it takes,
    ;; of types WGSL takes, and the tile and type they make: an elementwise
    ;; operation's every operand a value or its tile; a pack's elements its
    ;; operands'; a pick's places inside its operand; a halves' twice its
    ;; words; a product's (m, c) or c, of (m, k) or k by (k, c); and a
    ;; fold's one value. Lowering and the evaluator trust the tile and type
    ;; an operation states, and a kernel WGSL refuses makes its whole pass
    ;; invalid, so that every sink reads zeros.
    (define (well-formed (e Expr)) (→ Expr)
      (if (fits? e) e (panic "tensor: a body that does not fit")))

    ;; Whether each operation of `e` fits its operands; a panic naming the
    ;; first that does not.
    (define (fits? (e Expr)) (→ Bool)
      (match e
        ((Apply op operands etype tile)
         (and (every? fits? operands)
              (or (and (arity-fits? op (length operands))
                       (tile-fits? op (map expr-tile operands) tile)
                       (etypes-fit? op (map expr-etype operands) etype))
                  (panic (string-append "tensor: a body's "
                                        (op-text op)
                                        " of "
                                        (string-join (map expr-words operands) ", ")
                                        " cannot make "
                                        (tile-words tile)
                                        " of "
                                        (etype-wgsl etype))))))
        ((Literal value etype)
         (or (finite-in? etype value)
             (panic (string-append "tensor: a body's literal "
                                   (f64->string value)
                                   ", which "
                                   (etype-wgsl etype)
                                   " cannot hold"))))
        (_ #t)))

    (define (tile-words (tile (List I64))) (→ String)
      (if (null? tile) "a value" (string-append "a tile " (string-join (map repr tile) "x"))))

    (define (expr-words (e Expr)) (→ String)
      (string-append (tile-words (expr-tile e)) " of " (etype-wgsl (expr-etype e))))

    ;; Whether an operation's operands are of types WGSL takes, and its
    ;; type the one they make (`result-etype`): floats alone for the
    ;; transcendental operations, `floor`, `round` and `pow`; integers alone
    ;; for the bit operations; no u32 for `sign`; u32 words for `halves`;
    ;; a bitcast between types of one width, so never of a half; and the
    ;; operands an operation combines of one type.
    (define (etypes-fit? (op Op) (types (List Etype)) (etype Etype)) (→ Bool)
      (let* ((float (floating? (list-ref types 0)))
             (unsigned (same-etype? (list-ref types 0) (Unsigned)))
             (alike (lambda (ks)
                      (every? (lambda (k)
                                (same-etype? (list-ref types k) (list-ref types (list-ref ks 0))))
                              ks)))
             (combined (lambda () (alike (list 0 1)))))
        (and (same-etype? etype (result-etype op types))
             (match op
               ((Neg) #t)
               ((Exp) float)
               ((Sigmoid) float)
               ((Tanh) float)
               ((Erf) float)
               ((Log) float)
               ((Sqrt) float)
               ((Sin) float)
               ((Cos) float)
               ((Abs) #t)
               ((Floor) float)
               ((Round) float)
               ((Sign) (not unsigned))
               ((Pow) (and float (combined)))
               ((Bit-And) (and (not float) (combined)))
               ((Bit-Or) (and (not float) (combined)))
               ((Bit-Xor) (and (not float) (combined)))
               ((Shift-Left) (not float))
               ((Shift-Right) (not float))
               ((Select) (alike (list 1 2)))
               ((Convert _) #t)
               ((Bitcast to) (= (etype-bytes (list-ref types 0)) (etype-bytes to)))
               ((Pack) (alike (iota (length types))))
               ((Pick _) #t)
               ((Halves) unsigned)
               ((Fold _) #t)
               (_ (combined))))))

    (define (arity-fits? (op Op) (count I64)) (→ Bool)
      (match op
        ((Pack) (>= count 1))
        ((Select) (= count 3))
        ((Add) (= count 2))
        ((Sub) (= count 2))
        ((Mul) (= count 2))
        ((Div) (= count 2))
        ((Pow) (= count 2))
        ((Max) (= count 2))
        ((Min) (= count 2))
        ((Less) (= count 2))
        ((Less-Equal) (= count 2))
        ((Greater) (= count 2))
        ((Greater-Equal) (= count 2))
        ((Equal) (= count 2))
        ((Not-Equal) (= count 2))
        ((Bit-And) (= count 2))
        ((Bit-Or) (= count 2))
        ((Bit-Xor) (= count 2))
        ((Shift-Left) (= count 2))
        ((Shift-Right) (= count 2))
        ((Product) (= count 2))
        (_ (= count 1))))

    (define (tile-fits? (op Op) (operands (List (List I64))) (tile (List I64))) (→ Bool)
      (let ((size (product tile)) (first-size (product (list-ref operands 0))))
        (match op
          ((Pack) (= size (fold-left + 0 (map product operands))))
          ((Pick indices)
           (and (= size (length indices))
                (every? (lambda (i) (and (>= i 0) (< i first-size))) indices)))
          ((Halves) (= size (* 2 first-size)))
          ((Product) (product-tile-fits? (list-ref operands 0) (list-ref operands 1) tile))
          ((Fold _) (null? tile))
          (_ (every? (lambda (t) (or (null? t) (equal-lists? t tile))) operands)))))

    (define (product-tile-fits? (ta (List I64)) (tb (List I64)) (tile (List I64))) (→ Bool)
      (and (>= (length ta) 1)
           (<= (length ta) 2)
           (= (length tb) 2)
           (= (list-ref ta (- (length ta) 1)) (list-ref tb 0))
           (equal-lists? tile (append (take ta (- (length ta) 1)) (list (list-ref tb 1))))))

    ;; ---- Custom kernels ----

    ;; One dispatch of a custom node: WGSL whose bindings 0, 1, ... are the
    ;; node's arguments, dense, then its ports, as `array<T>` storage, and
    ;; whose entry runs `workgroups` workgroups. More than 65535 are laid
    ;; out in rows, so a kernel finds its workgroup's index as
    ;; `wid.y * nwg.x + wid.x` from `workgroup_id` and `num_workgroups`.
    ;; `bindings` are those its entry uses, since a pipeline's layout has
    ;; only those. Every port is zeros when the first kernel starts.
    (record Kernel
      ((code String)
       (entry String)
       (bindings (List I64))
       (workgroups I64)))

    ;; A node whose kernels a library writes: its name and parameters make
    ;; its key; its kernels run in order; `adjoint` answers the gradient of
    ;; each argument, given the arguments and the gradient of each port,
    ;; or None for one with no gradient, such as an index.
    (record Custom
      ((name String)
       (kernels (List Kernel))
       (adjoint (Fn (List View) (List (Option View)) → (List (Option View))))))

    ;; ---- Nodes ----

    ;; What a node computes. A `Fill` is every element one value; a `Map`
    ;; computes each of its bodies at each element of its ports' leading
    ;; axes, port k being those axes followed by body k's tile, so a copy,
    ;; the one way a view becomes a buffer, is a map of one load, and a
    ;; small matrix product is a map multiplying tiles. A map of several
    ;; bodies computes them all in one kernel, a port for each
    ;; (`mapped-ports`), as fusing makes one where a kernel can compute
    ;; what a map reads and also write it. A `Reduce` computes its
    ;; body at each element of its arguments' shape and combines it over
    ;; the trailing `span` axes, so its port is that shape without them,
    ;; and a large matrix product is a sum of products; a `Place` writes its
    ;; argument into zeros at the addresses an accessor gives, the adjoint
    ;; of seeing a port through that accessor; a `Gather` takes the rows of
    ;; its first argument at the indices of its second; a `Scatter-Add` adds
    ;; each row of its first argument to row `index` of `rows` zero rows; a
    ;; `Concat` joins its arguments along an axis; a `Sort` sorts u32 keys
    ;; and values on their low `bits` bits, stably, all of them or as many
    ;; as a third argument counts; a `Prefix-Sum` replaces each u32 number
    ;; by the sum of those before it; a `Compact` packs the rows whose
    ;; flag, its first argument, is not 0, given its second, the flags'
    ;; exclusive sums: port `ids` holds their indices in order and 0 past
    ;; them, `live` 1 below their count and 0 from it, and `count` the
    ;; count; a `Matrix-Product` multiplies its first argument, (..., m,
    ;; k), by its second, (..., k, c), floats or halves, summing the
    ;; products in floats and rounding each sum to the type once
    ;; (Matrices).
    (enum Kind
      (Param ((name String)))
      (Constant ((name String) (data Bytes)))
      (Fill ((value F64)))
      (Map ((bodies (List Expr))))
      (Reduce ((op Reduction) (span (List I64)) (body Expr)))
      (Place ((accessor Accessor)))
      (Gather)
      (Scatter-Add ((rows I64)))
      (Concat ((axis I64)))
      (Sort ((bits I64)))
      (Prefix-Sum)
      (Compact)
      (Matrix-Product)
      (Custom-Kind ((custom Custom))))

    (define (kind-text (kind Kind)) (→ String)
      (match kind
        ((Param name) (string-append "param " name))
        ((Constant name _) (string-append "constant " name))
        ((Fill value) (string-append "fill " (f64->string value)))
        ((Map bodies) (string-append "map " (string-join (map expr-text bodies) " ")))
        ((Reduce op span body)
         (string-append (reduction-text op)
                        " "
                        (string-join (map repr span) ",")
                        " "
                        (expr-text body)))
        ((Place accessor) (string-append "place " (accessor-text accessor)))
        ((Gather) "gather")
        ((Scatter-Add rows) (string-append "scatter-add " (repr rows)))
        ((Concat axis) (string-append "concat " (repr axis)))
        ((Sort bits) (string-append "sort " (repr bits)))
        ((Prefix-Sum) "scan")
        ((Compact) "compact")
        ((Matrix-Product) "matrix-product")
        ((Custom-Kind c) (string-append "custom " (● c name)))))

    ;; A port: what one buffer of a node holds.
    (record Port
      ((name String)
       (shape (List I64))
       (etype Etype)))

    (record Node
      ((key String)
       (kind Kind)
       (args (List View))
       (ports (List Port))))

    (record View
      ((node Node)
       (port String)
       (accessor Accessor)))

    (define default-port (→ String) "out")

    (define (hash-step (hash I64) (word I64)) (→ I64)
      (* (i64-xor hash word) 1099511628211))

    (define (view-key (view View)) (→ String)
      (string-append (● view node key) "." (● view port) "@" (accessor-text (● view accessor))))

    (define (port-text (port Port)) (→ String)
      (string-append (● port name)
                     ":"
                     (etype-wgsl (● port etype))
                     ":"
                     (string-join (map repr (● port shape)) ",")))

    ;; Constants also hash the bytes they supply to the CPU and GPU.
    (define (node-key (kind Kind) (args (List View)) (ports (List Port))) (→ String)
      (let* ((parts (Cons (kind-text kind) (append (map port-text ports) (map view-key args))))
             (hash (fold-left (lambda (h c) (hash-step h (char->integer c)))
                              -3750763034362895579
                              (string->list (string-join parts "|")))))
        (repr (match kind
                ((Constant _ data)
                 (array-fold (lambda (h byte) (hash-step h (i32->i64 (u8->i32 byte)))) hash data))
                (_ hash)))))

    (define (node (kind Kind) (args (List View)) (ports (List Port))) (→ Node)
      (new Node (key (node-key kind args ports)) (kind kind) (args args) (ports ports)))

    ;; The same node over other arguments, as a rewrite of the graph builds
    ;; it; its key is new, since its arguments are.
    (define (with-args (n Node) (args (List View))) (→ Node)
      (node (● n kind) args (● n ports)))

    (define (port-of (node Node) (name String)) (→ Port)
      (match (find (lambda (port) (= (● port name) name)) (● node ports))
        ((Some port) port)
        ((None) (panic (string-append "tensor: no port " name)))))

    ;; A port's whole buffer, dense.
    (define (node-view (node Node) (name String)) (→ View)
      (new View
        (node node)
        (port name)
        (accessor (dense-accessor (● (port-of node name) shape)))))

    ;; A node with one port, `out`, seen whole.
    (define (single (kind Kind) (args (List View)) (shape (List I64)) (etype Etype)) (→ View)
      (node-view (node kind args (list (new Port (name default-port) (shape shape) (etype etype))))
                 default-port))

    (define (shape-of (view View)) (→ (List I64)) (● view accessor shape))

    (define (etype-of (view View)) (→ Etype) (● (port-of (● view node) (● view port)) etype))

    (define (rank (view View)) (→ I64) (length (shape-of view)))

    ;; Axis operations index the input rank. Inserting an axis indexes the
    ;; output rank, so the position after the last input axis is valid too.
    (define (axis-index (axis I64) (count I64)) (→ I64)
      (let ((i (if (< axis 0) (+ count axis) axis)))
        (unless (and (>= i 0) (< i count))
          (panic (string-append "tensor: axis " (repr axis) " out of bounds"
                                (if (= count 0) " (no axes)"
                                    (string-append " (valid range " (repr (- 0 count))
                                                   " through " (repr (- count 1)) ")")))))
        i))

    (define (axis-indices (axes (List I64)) (count I64)) (→ (List I64))
      (let loop ((rest axes) (seen (Nil)))
        (match rest
          ((Nil) (reverse seen))
          ((Cons k tail)
           (let ((i (axis-index k count)))
             (when (member? i seen) (panic (string-append "tensor: repeated axis " (repr i))))
             (loop tail (Cons i seen)))))))

    (define (element-count (view View)) (→ I64) (product (shape-of view)))

    ;; Whether a view is its port's whole buffer in order.
    (define (identity? (view View)) (→ Bool)
      (let ((port (port-of (● view node) (● view port))) (a (● view accessor)))
        (and (= (● a offset) 0)
             (equal-lists? (● a shape) (● port shape))
             (equal-lists? (● a pitch) (contiguous-pitch (● a shape))))))

    ;; Whether a view reads its port's buffer in order, every element once,
    ;; in any shape.
    (define (whole-buffer? (view View)) (→ Bool)
      (and (= (● view accessor offset) 0)
           (dense? view)
           (= (element-count view) (product (● (port-of (● view node) (● view port)) shape)))))

    ;; Whether a view's elements are adjacent and in order, from its offset.
    (define (dense? (view View)) (→ Bool)
      (equal-lists? (● view accessor pitch) (contiguous-pitch (shape-of view))))

    (define (equal-lists? (a (List I64)) (b (List I64))) (→ Bool)
      (and (= (length a) (length b))
           (every? (lambda (pair) (= (● pair first) (● pair second))) (zip a b))))

    ;; ---- Sources ----

    (define (param (name String) (shape (List I64)) (etype Etype)) (→ View)
      (single (Param name) (Nil) shape etype))

    ;; Keep the row-major bytes that established the constant's key.
    (define (constant (name String) (shape (List I64)) (etype Etype) (data Bytes)) (→ View)
      (unless (= (array-length data) (* (etype-bytes etype) (product shape)))
        (panic (string-append "tensor: constant "
                              name
                              " needs "
                              (repr (etype-bytes etype))
                              " bytes an element")))
      (single (Constant name (array-copy data)) (Nil) shape etype))

    (define (fill (value F64) (shape (List I64)) (etype Etype)) (→ View)
      (unless (finite-in? etype value)
        (panic (string-append "tensor: a fill of "
                              (f64->string value)
                              ", which "
                              (etype-wgsl etype)
                              " cannot hold")))
      (single (Fill value) (Nil) shape etype))

    (define (scalar (value F64)) (→ View) (fill value (Nil) (Float)))

    (define (zeros-like (view View)) (→ View) (fill 0.0 (shape-of view) (etype-of view)))

    (define (ones-like (view View)) (→ View) (fill 1.0 (shape-of view) (etype-of view)))

    ;; ---- Broadcasting ----

    ;; Shapes aligned at their last axes; an axis of 1 stretches to the
    ;; other's size, as NumPy's do.

    (define (broadcast-shape (a (List I64)) (b (List I64))) (→ (List I64))
      (let ((n (max (length a) (length b))))
        (map (lambda (pair)
               (let ((x (● pair first)) (y (● pair second)))
                 (cond ((= x y) x)
                       ((= x 1) y)
                       ((= y 1) x)
                       (else (panic (string-append "tensor: shapes "
                                                   (string-join (map repr a) "x")
                                                   " and "
                                                   (string-join (map repr b) "x")
                                                   " do not broadcast"))))))
             (zip (padded a n) (padded b n)))))

    (define (padded (shape (List I64)) (n I64)) (→ (List I64))
      (append (map (lambda (_) 1) (iota (- n (length shape)))) shape))

    ;; A view stretched to `shape`: new leading axes and axes of 1 take
    ;; pitch 0, so every index reads the same element.

    (define (broadcast-to (view View) (shape (List I64))) (→ View)
      (when (< (length shape) (rank view)) (panic "tensor: broadcast drops an axis"))
      (let* ((a (● view accessor))
             (n (length shape))
             (from-shape (padded (● a shape) n))
             (from-pitch
              (append (map (lambda (_) 0) (iota (- n (length (● a shape))))) (● a pitch))))
        (View-accessor-set view
                           (new Accessor
                             (offset (● a offset))
                             (shape shape)
                             (pitch (map (lambda (k)
                                           (let ((from (list-ref from-shape k))
                                                 (to (list-ref shape k)))
                                             (cond ((= from to) (list-ref from-pitch k))
                                                   ((and (= from 1) (>= to 0)) 0)
                                                   (else (panic
                                                          "tensor: incompatible broadcast axis")))))
                                         (iota n)))))))

    ;; ---- Maps ----

    ;; A map of `body` over `args` at each element of `lead`: each
    ;; argument is seen at `lead` followed by its loads' tile, and the
    ;; map's port is `lead` followed by the body's.
    (define (mapped (body Expr) (args (List View)) (lead (List I64))) (→ View)
      (node-view (mapped-ports (list body) args lead) default-port))

    ;; A map of each of `bodies` over `args` at each element of `lead`, one
    ;; kernel: port k, named by `map-port-name`, is `lead` followed by body
    ;; k's tile. Fills become literals of every body, as in `bodied`.
    (define (mapped-ports (bodies (List Expr)) (args (List View)) (lead (List I64))) (→ Node)
      (let ((folded (map (lambda (body)
                           (well-formed (map-loads body
                                                   (lambda (k etype tile)
                                                     (folded-load args lead k etype tile)))))
                         bodies)))
        (node (Map folded)
              (filter (lambda (a) (not (fill-view? a))) args)
              (map-indexed (lambda (k body)
                             (new Port
                               (name (map-port-name k))
                               (shape (append lead (expr-tile body)))
                               (etype (expr-etype body))))
                           folded))))

    ;; A map's port k: `out`, then `out1`, `out2` and on.
    (define (map-port-name (k I64)) (→ String)
      (if (= k 0) default-port (string-append default-port (repr k))))

    ;; A node of `kind` computing `body` at each element of `lead` over
    ;; `args`, into a port of `shape`. A `Fill` argument becomes literals
    ;; of the body, so the node reads only buffers; the others keep their
    ;; order.
    (define (bodied (kind (Fn Expr → Kind))
                    (body Expr)
                    (args (List View))
                    (lead (List I64))
                    (shape (List I64)))
      (→ View)
      (let ((folded (well-formed
                     (map-loads body
                                (lambda (k etype tile) (folded-load args lead k etype tile))))))
        (single (kind folded)
                (filter (lambda (a) (not (fill-view? a))) args)
                shape
                (expr-etype folded))))

    ;; Argument k's load once fills are literals: the fill's value, in each
    ;; element of a tile, or a load of its place among the arguments that
    ;; are not fills. A load has its argument's type, and the argument is
    ;; seen at the node's leading axes followed by the load's tile.
    (define (folded-load (args (List View))
                         (lead (List I64))
                         (k I64)
                         (etype Etype)
                         (tile (List I64)))
      (→ Expr)
      (let ((a (list-ref args k)))
        (unless (same-etype? (etype-of a) etype)
          (panic (string-append "tensor: a body loads argument "
                                (repr k)
                                " as "
                                (etype-wgsl etype)
                                ", which holds "
                                (etype-wgsl (etype-of a)))))
        (unless (or (fill-view? a) (equal-lists? (shape-of a) (append lead tile)))
          (panic (string-append "tensor: a body loads argument "
                                (repr k)
                                " at "
                                (string-join (map repr (append lead tile)) "x")
                                ", which is "
                                (string-join (map repr (shape-of a)) "x"))))
        (match (● a node kind)
          ((Fill value) (filled value etype tile))
          (_ (Load (length (filter (lambda (b) (not (fill-view? b))) (take args k))) etype tile)))))

    ;; A fill's value as a load of it: a literal, or a tile of them.
    (define (filled (value F64) (etype Etype) (tile (List I64))) (→ Expr)
      (if (null? tile)
          (Literal value etype)
          (Apply (Pack) (map (lambda (_) (Literal value etype)) (iota (product tile))) etype tile)))

    (define (fill-view? (view View)) (→ Bool)
      (match (● view node kind)
        ((Fill _) #t)
        (_ #f)))

    ;; An operation on views of one shape, each its operand's load.
    (define (applied (op Op) (operands (List View)) (shape (List I64))) (→ View)
      (let ((etypes (map etype-of operands)))
        (mapped (Apply op
                       (map-indexed (lambda (k etype) (Load k etype (Nil))) etypes)
                       (result-etype op etypes)
                       (Nil))
                operands
                shape)))

    (define (unary (op Op) (a View)) (→ View) (applied op (list a) (shape-of a)))

    ;; Operands broadcast together and of one type.
    (define (binary (op Op) (a View) (b View)) (→ View)
      (unless (same-etype? (etype-of a) (etype-of b))
        (panic (string-append "tensor: "
                              (op-text op)
                              " of "
                              (etype-wgsl (etype-of a))
                              " and "
                              (etype-wgsl (etype-of b)))))
      (let ((shape (broadcast-shape (shape-of a) (shape-of b))))
        (applied op (list (broadcast-to a shape) (broadcast-to b shape)) shape)))

    (define (exp (a View)) (→ View) (unary (Exp) a))
    (define (log (a View)) (→ View) (unary (Log) a))
    (define (sin (a View)) (→ View) (unary (Sin) a))
    (define (cos (a View)) (→ View) (unary (Cos) a))
    (define (sign (a View)) (→ View) (unary (Sign) a))
    (define (absolute (a View)) (→ View) (unary (Abs) a))
    (define (square (a View)) (→ View) (binary (Mul) a a))
    (define (sigmoid (a View)) (→ View) (unary (Sigmoid) a))
    (define (tanh (a View)) (→ View) (unary (Tanh) a))
    (define (erf (a View)) (→ View) (unary (Erf) a))
    (define (maximum (a View) (b View)) (→ View) (binary (Max) a b))
    (define (minimum (a View) (b View)) (→ View) (binary (Min) a b))
    (define (power (a View) (b View)) (→ View) (binary (Pow) a b))
    (define (less (a View) (b View)) (→ View) (binary (Less) a b))
    (define (less-equal (a View) (b View)) (→ View) (binary (Less-Equal) a b))
    (define (greater (a View) (b View)) (→ View) (binary (Greater) a b))
    (define (greater-equal (a View) (b View)) (→ View) (binary (Greater-Equal) a b))
    (define (equal (a View) (b View)) (→ View) (binary (Equal) a b))
    (define (not-equal (a View) (b View)) (→ View) (binary (Not-Equal) a b))
    (define (convert (a View) (to Etype)) (→ View) (unary (Convert to) a))
    (define (bitcast (a View) (to Etype)) (→ View) (unary (Bitcast to) a))

    ;; Each u32 of `a`'s last axis as the two binary16 floats it holds, low
    ;; half first: a row of m words becomes one of 2m floats, one operation
    ;; on a tile of the row. A kernel reading some of a row's floats takes
    ;; the map in, and computes only the words it reads.
    (define (halves (a View)) (→ View)
      (let* ((shape (shape-of a)) (m (list-ref shape (- (length shape) 1))))
        (mapped (Apply (Halves) (list (Load 0 (Unsigned) (list m))) (Float) (list (* 2 m)))
                (list a)
                (take shape (- (length shape) 1)))))

    ;; `a` where `condition` is not 0, `b` where it is.
    (define (where (condition View) (a View) (b View)) (→ View)
      (let ((shape
             (broadcast-shape (shape-of condition) (broadcast-shape (shape-of a) (shape-of b)))))
        (applied (Select)
                 (list (broadcast-to condition shape) (broadcast-to a shape) (broadcast-to b shape))
                 shape)))

    (instance (Num View)
      (define + (lambda (a b) (binary (Add) a b)))
      (define - (lambda (a b) (binary (Sub) a b)))
      (define * (lambda (a b) (binary (Mul) a b)))
      (define negate (lambda (a) (unary (Neg) a))))

    (instance (Fractional View)
      (define / (lambda (a b) (binary (Div) a b)))
      (define sqrt (lambda (a) (unary (Sqrt) a)))
      (define floor (lambda (a) (unary (Floor) a)))
      (define ceiling (lambda (a) (negate (unary (Floor) (negate a)))))
      (define round (lambda (a) (unary (Round) a)))
      (define truncate (lambda (a) (* (sign a) (unary (Floor) (absolute a))))))

    ;; ---- Reductions ----

    ;; A reduction of `body` over `args`, each seen at `shape` followed by
    ;; `span`, combined over the span into a port of `shape`.
    (define (reduced (op Reduction)
                     (body Expr)
                     (args (List View))
                     (shape (List I64))
                     (span (List I64)))
      (→ View)
      (if (= (product span) 0)
          (match op
            ((Sum) (fill 0.0 shape (expr-etype body)))
            (_ (panic "tensor: an empty reduction has no extremum")))
          (bodied (lambda (folded) (Reduce op span folded)) body args (append shape span) shape)))

    ;; The reduced axes keep size 1, so the result broadcasts back against
    ;; its operand; `squeeze` drops them. A reduction combines trailing
    ;; axes, so the operand is seen with the reduced ones last. A sum of
    ;; halves is a sum of floats, converted back once.
    (define (reduce (op Reduction) (a View) (indices (List I64))) (→ View)
      (match (Pair op (etype-of a))
        ((Pair (Sum) (Half)) (convert (reduce op (convert a (Float)) indices) (Half)))
        (_ (reduce-axes op a indices))))

    (define (reduce-axes (op Reduction) (a View) (indices (List I64))) (→ View)
      (let* ((axes (axis-indices indices (rank a)))
             (kept (filter (lambda (k) (not (member? k axes))) (iota (rank a))))
             (gone (filter (lambda (k) (member? k axes)) (iota (rank a))))
             (sizes (lambda (ks) (map (lambda (k) (list-ref (shape-of a) k)) ks))))
        (reshape (combined op (permute a (append kept gone)) (sizes kept) (sizes gone))
                 (map-indexed (lambda (k size) (if (member? k axes) 1 size)) (shape-of a)))))

    ;; `a`, seen at `kept` followed by `span`, combined over the span: by a
    ;; map folding each tile of up to 16 elements, which a kernel reading
    ;; the result can take in, or by a reduction.
    (define (combined (op Reduction) (a View) (kept (List I64)) (span (List I64))) (→ View)
      (let ((etype (etype-of a)))
        (if (and (> (product span) 0) (<= (product span) 16))
            (mapped (Apply (Fold op) (list (Load 0 etype span)) etype (Nil)) (list a) kept)
            (reduced op (Load 0 etype (Nil)) (list a) kept span))))

    (define (sum (a View) (axes (List I64))) (→ View) (reduce (Sum) a axes))
    (define (amax (a View) (axes (List I64))) (→ View) (reduce (Largest) a axes))
    (define (amin (a View) (axes (List I64))) (→ View) (reduce (Smallest) a axes))

    ;; Every element summed, as a scalar.
    (define (sum-all (a View)) (→ View)
      (reshape (sum a (iota (rank a))) (Nil)))

    ;; The mean of halves is that of floats, converted back once: a count
    ;; past 65504 is no half.
    (define (mean (a View)) (→ View)
      (let ((n (element-count a)))
        (match (etype-of a)
          ((Half) (convert (mean (convert a (Float))) (Half)))
          ;; Store the f32 quiet NaN directly: WGSL rejects a constant 0/0.
          ((Float)
           (if (= n 0)
               (constant "empty mean" (Nil) (Float) #u8(0 0 192 127))
               (/ (sum-all a) (fill (i64->f64 n) (Nil) (Float)))))
          (_ (if (= n 0)
                 (panic "tensor: an empty integer mean is undefined")
                 (/ (sum-all a) (fill (i64->f64 n) (Nil) (etype-of a))))))))

    ;; ---- Matrices ----

    ;; (..., m, k) by (..., k, c), their leading axes broadcast together and
    ;; the types one: at each (..., m, c), the sum over k of a's row times
    ;; b's column. A product over k of at most 16, into rows of at most
    ;; 16, is a map of tiles, which kernels reading it can take in; one of
    ;; floats or halves into at least 32 rows and 32 columns is a matrix
    ;; product node, which the lowering computes a block at a time, on the
    ;; device's cooperative matrices for halves where it has them; any
    ;; other is a reduction of the products. Halves are multiplied exactly
    ;; and summed in floats, as tensor cores sum them, and each sum is
    ;; rounded to a half once: a small product of halves is one of floats,
    ;; converted.
    (define (matmul (a View) (b View)) (→ View)
      (let ((na (- (rank a) 2)) (nb (- (rank b) 2)) (sa (shape-of a)) (sb (shape-of b)))
        (unless (and (>= na 0)
                     (>= nb 0)
                     (= (list-ref sa (+ na 1)) (list-ref sb nb))
                     (same-etype? (etype-of a) (etype-of b)))
          (panic "tensor: matmul needs (..., m, k) and (..., k, c) of one type"))
        (let* ((batch (broadcast-shape (take sa na) (take sb nb)))
               (left (broadcast-to a (append batch (list-drop sa na))))
               (right (broadcast-to b (append batch (list-drop sb nb))))
               (etype (etype-of a))
               (m (list-ref sa na))
               (k (list-ref sb nb))
               (c (list-ref sb (+ nb 1))))
          (cond ((or (= (element-count left) 0) (= c 0)) (fill 0.0 (append batch (list m c)) etype))
                ((and (>= m 32) (>= c 32) (floating? etype))
                 (single (Matrix-Product) (list left right) (append batch (list m c)) etype))
                ((same-etype? etype (Half))
                 (convert (matmul (convert a (Float)) (convert b (Float))) (Half)))
                ((and (<= k 16) (<= c 16)) (tile-product left right))
                (else (summed-product left right))))))

    ;; At each matrix of the leading axes, a's tile by b's, when the
    ;; product has at most 16 elements; otherwise at each row of a, the
    ;; row by b's tile. An outer product, over k of 1, goes a row at a
    ;; time too: its rows share nothing, so it computes nothing twice, and
    ;; a kernel taking it in runs a thread a row, which reads and writes
    ;; its tiles nearer in order. Adam's update of the harmonics, whose
    ;; gradient is such a product, took 1.18 ms so against 1.79 a whole
    ;; tile a thread, on an RTX 5090.
    (define (tile-product (a View) (b View)) (→ View)
      (let* ((sa (shape-of a))
             (n (length sa))
             (m (list-ref sa (- n 2)))
             (k (list-ref sa (- n 1)))
             (lead (take sa (- n 2)))
             (tb (list-drop (shape-of b) (- n 2))))
        (if (and (<= (* m (list-ref tb 1)) 16) (or (> k 1) (= m 1)))
            (mapped (product-of (etype-of a) (list-drop sa (- n 2)) tb)
                    (list a b)
                    lead)
            (mapped (product-of (etype-of a) (list (list-ref sa (- n 1))) tb)
                    (list a (broadcast-to (unsqueeze b (- n 2)) (append lead (Cons m tb))))
                    (append lead (list m))))))

    ;; A load of a tile of `ta`, (m, k) or a row of k, by a load of one of
    ;; `tb`, (k, c).
    (define (product-of (etype Etype) (ta (List I64)) (tb (List I64))) (→ Expr)
      (Apply (Product)
             (list (Load 0 etype ta) (Load 1 etype tb))
             etype
             (append (take ta (- (length ta) 1)) (list (list-ref tb 1)))))

    ;; A reduction of a's rows times b's columns, both seen at (..., m, c,
    ;; k).
    (define (summed-product (a View) (b View)) (→ View)
      (let* ((sa (shape-of a))
             (n (length sa))
             (out (append (take sa (- n 1)) (list (list-ref (shape-of b) (- n 1)))))
             (seen (append out (list (list-ref sa (- n 1)))))
             (etype (etype-of a)))
        (reduced (Sum)
                 (Apply (Mul) (list (Load 0 etype (Nil)) (Load 1 etype (Nil))) etype (Nil))
                 (list (broadcast-to (unsqueeze a (- n 1)) seen)
                       (broadcast-to (unsqueeze (transpose b) (- n 2)) seen))
                 out
                 (list (list-ref sa (- n 1))))))

    ;; ---- Views ----

    ;; A view's elements written densely, in order.
    (define (copy (a View)) (→ View) (mapped (Load 0 (etype-of a) (Nil)) (list a) (shape-of a)))

    ;; Zeros of `shape`, with `g`'s elements at `accessor`'s addresses,
    ;; whose shape is g's.
    (define (place (g View) (accessor Accessor) (shape (List I64))) (→ View)
      (single (Place accessor) (list g) shape (etype-of g)))

    ;; The same elements in another shape of the same count: a new
    ;; accessor when the view is dense, a copy first when it is not.
    (define (reshape (a View) (shape (List I64))) (→ View)
      (unless (= (product shape) (element-count a))
        (panic "tensor: reshape changes the element count"))
      (let ((dense (if (dense? a) a (copy a))))
        (View-accessor-set dense
                           (new Accessor
                             (offset (● dense accessor offset))
                             (shape shape)
                             (pitch (contiguous-pitch shape))))))

    (define (permute (a View) (order (List I64))) (→ View)
      (let ((x (● a accessor)) (axes (axis-indices order (rank a))))
        (unless (= (length axes) (rank a)) (panic "tensor: permute needs every axis"))
        (View-accessor-set a
                           (new Accessor
                             (offset (● x offset))
                             (shape (map (lambda (k) (list-ref (● x shape) k)) axes))
                             (pitch (map (lambda (k) (list-ref (● x pitch) k)) axes))))))

    ;; The last two axes swapped.
    (define (transpose (a View)) (→ View)
      (let ((n (rank a)))
        (when (< n 2) (panic "tensor: transpose needs at least two axes"))
        (permute a (append (iota (- n 2)) (list (- n 1) (- n 2))))))

    ;; `count` elements of `axis` from `start`.
    (define (narrow (a View) (k I64) (start I64) (count I64)) (→ View)
      (let* ((x (● a accessor)) (axis (axis-index k (rank a)))
             (size (list-ref (● x shape) axis)) (from (if (< start 0) (+ size start) start)))
        (unless (and (>= from 0) (<= from size) (>= count 0) (<= count (- size from)))
          (panic "tensor: narrow outside its axis"))
        (View-accessor-set a
                           (new Accessor
                             (offset (+ (● x offset) (* from (list-ref (● x pitch) axis))))
                             (shape (map-indexed (lambda (k size) (if (= k axis) count size))
                                                 (● x shape)))
                             (pitch (● x pitch))))))

    (define (squeeze (a View) (k I64)) (→ View)
      (let ((x (● a accessor)) (axis (axis-index k (rank a))))
        (unless (= (list-ref (● x shape) axis) 1) (panic "tensor: squeeze of an axis not 1"))
        (View-accessor-set a
                           (new Accessor
                             (offset (● x offset))
                             (shape (without (● x shape) axis))
                             (pitch (without (● x pitch) axis))))))

    (define (unsqueeze (a View) (k I64)) (→ View)
      (let ((x (● a accessor)) (axis (axis-index k (+ (rank a) 1))))
        (View-accessor-set a
                           (new Accessor
                             (offset (● x offset))
                             (shape (inserted (● x shape) axis 1))
                             (pitch (inserted (● x pitch) axis 0))))))

    (define (without (items (List I64)) (k I64)) (→ (List I64))
      (append (take items k) (list-drop items (+ k 1))))

    (define (inserted (items (List I64)) (k I64) (value I64)) (→ (List I64))
      (append (take items k) (Cons value (list-drop items k))))

    ;; ---- Rows ----

    ;; Row `indices[i]` of `source` as row i: (n, ...) at m u32 indices
    ;; gives (m, ...), the indices read in order whatever their shape. Rows
    ;; that are all one row, of a fill or of a view broadcasting its first
    ;; axis, are that row broadcast, a view: a kernel addressing them by
    ;; index would read no index, and WebGPU refuses a binding a kernel
    ;; does not read.
    (define (gather (source View) (indices View)) (→ View)
      (unless (>= (rank source) 1) (panic "tensor: a gather takes rows of a view of rows"))
      (let* ((ids (row-indices indices))
             (shape (Cons (element-count ids) (list-tail (shape-of source) 1))))
        (match (● source node kind)
          ((Fill value) (fill value shape (etype-of source)))
          (_ (if (= (list-ref (● source accessor pitch) 0) 0)
                 (broadcast-to (narrow source 0 0 1) shape)
                 (single (Gather) (list source ids) shape (etype-of source)))))))

    ;; Each row i of `source` added to row `indices[i]` of `rows` zero rows,
    ;; an index a row. A device adds atomically to words, so halves are
    ;; added as floats and converted back once.
    (define (scatter-add (source View) (indices View) (rows I64)) (→ View)
      (if (same-etype? (etype-of source) (Half))
          (convert (scatter-add (convert source (Float)) indices rows) (Half))
          (scatter-rows source indices rows)))

    (define (scatter-rows (source View) (indices View) (rows I64)) (→ View)
      (let ((ids (row-indices indices)))
        (unless (and (>= (rank source) 1) (= (element-count ids) (list-ref (shape-of source) 0)))
          (panic "tensor: a scatter adds each row of its source by an index of its own"))
        (single (Scatter-Add rows)
                (list source ids)
                (Cons rows (list-tail (shape-of source) 1))
                (etype-of source))))

    ;; Row indices, u32, as a view of one axis in their order: their axes of
    ;; 1 dropped, which makes no node, as a column of a wider buffer is;
    ;; reshaped when more than one axis is left. A kernel addresses an
    ;; index by its row alone.
    (define (row-indices (indices View)) (→ View)
      (unless (same-etype? (etype-of indices) (Unsigned))
        (panic "tensor: row indices are u32"))
      (let ((kept (without-ones indices)))
        (if (= (rank kept) 1) kept (reshape kept (list (element-count kept))))))

    ;; A view without its axes of 1, which address nothing.
    (define (without-ones (a View)) (→ View)
      (let* ((x (● a accessor))
             (kept (filter (lambda (k) (not (= (list-ref (● x shape) k) 1)))
                           (iota (length (● x shape))))))
        (View-accessor-set a
                           (new Accessor
                             (offset (● x offset))
                             (shape (map (lambda (k) (list-ref (● x shape) k)) kept))
                             (pitch (map (lambda (k) (list-ref (● x pitch) k)) kept))))))

    ;; ---- Joining ----

    ;; The views joined along `axis`, of one type and equal on every other
    ;; axis. A node joins at most six, so its kernel binds at most the
    ;; eight storage buffers every device allows; more are joined in a
    ;; tree. Views joined along their last axis into at most 16 are a map
    ;; packing each element's tile, which kernels reading it can take in;
    ;; any others a concat.
    (define (concat (views (List View)) (axis I64)) (→ View)
      (when (null? views) (panic "tensor: concat needs at least one view"))
      (if (<= (length views) 6)
          (joined views axis)
          (concat (map (lambda (six) (joined six axis)) (in-sixes views)) axis)))

    ;; The views in order, six to a group, the last with what is left, in
    ;; one pass: a gradient may join thousands.
    (define (in-sixes (views (List View))) (→ (List (List View)))
      (let loop ((rest views) (groups (Nil)))
        (match rest
          ((Nil) (reverse groups))
          (_ (loop (list-drop rest 6) (Cons (take rest 6) groups))))))

    (define (joined (views (List View)) (k I64)) (→ View)
      (let* ((first-view (list-ref views 0))
             (shape (shape-of first-view))
             (axis (axis-index k (rank first-view))))
        (unless (every? (lambda (v)
                          (and (= (rank v) (rank first-view))
                               (same-etype? (etype-of v) (etype-of first-view))
                               (equal-lists? (without (shape-of v) axis) (without shape axis))))
                        views)
          (panic "tensor: concat of views that differ off its axis"))
        (let* ((sizes (map (lambda (v) (list-ref (shape-of v) axis)) views))
               (total (fold-left + 0 sizes)))
          (if (and (= axis (- (length shape) 1)) (<= total 16))
              (packed views (take shape axis) sizes)
              (single (Concat axis) views
                      (map-indexed (lambda (k size) (if (= k axis) total size)) shape)
                      (etype-of first-view))))))

    ;; Views of `lead` followed by `sizes` along their last axis, packed:
    ;; at each element of `lead`, each view's tile there, in order.
    (define (packed (views (List View)) (lead (List I64)) (sizes (List I64))) (→ View)
      (let ((etype (etype-of (list-ref views 0))))
        (mapped (Apply (Pack)
                       (map-indexed (lambda (k size) (Load k etype (list size))) sizes)
                       etype
                       (list (fold-left + 0 sizes)))
                views
                lead)))

    ;; Views of one shape along a new axis.
    (define (stack (views (List View)) (axis I64)) (→ View)
      (concat (map (lambda (v) (unsqueeze v axis)) views) axis))

    ;; ---- Sorting and scanning ----

    ;; u32 keys and their u32 values sorted by the keys' low `bits` bits,
    ;; 8, 16, 24 or 32, equal keys keeping their order.
    (define (sort-pairs (keys View) (values View) (bits I64)) (→ (Pair View View))
      (sorted-pairs (list keys values) bits))

    ;; The first `count` pairs sorted as `sort-pairs` sorts them, `count` a
    ;; view of one u32, at most the keys' length: the work is that of the
    ;; pairs counted, whatever room the keys have. The pairs after them are
    ;; unspecified, since the sort writes none of them; the evaluator
    ;; leaves them as they were. The sort reads its count from a buffer of
    ;; its own.
    (define (sort-first-pairs (keys View) (values View) (count View) (bits I64))
      (→ (Pair View View))
      (unless (and (= (element-count count) 1) (same-etype? (etype-of count) (Unsigned)))
        (panic "tensor: a sort's count is one u32"))
      (sorted-pairs (list keys
                          values
                          (if (and (whole-buffer? count) (not (fill-view? count)))
                              count
                              (copy count)))
                    bits))

    (define (sorted-pairs (args (List View)) (bits I64)) (→ (Pair View View))
      (unless (and (same-etype? (etype-of (list-ref args 0)) (Unsigned))
                   (same-etype? (etype-of (list-ref args 1)) (Unsigned)))
        (panic "tensor: a sort sorts u32 keys and values; bitcast others"))
      (unless (= (element-count (list-ref args 0)) (element-count (list-ref args 1)))
        (panic "tensor: a sort's keys and values are as many"))
      (let ((n (node (Sort bits)
                     args
                     (list (new Port
                             (name "keys")
                             (shape (shape-of (list-ref args 0)))
                             (etype (Unsigned)))
                           (new Port
                             (name "values")
                             (shape (shape-of (list-ref args 1)))
                             (etype (Unsigned)))))))
        (Pair (node-view n "keys") (node-view n "values"))))

    ;; Each u32 number replaced by the sum of those before it, in order
    ;; whatever its shape.
    (define (exclusive-scan (a View)) (→ View)
      (unless (same-etype? (etype-of a) (Unsigned)) (panic "tensor: a scan sums u32 numbers"))
      (single (Prefix-Sum) (list a) (shape-of a) (Unsigned)))

    ;; ---- Filters ----

    ;; The rows a filter keeps, on the device: `ids`, their indices in
    ;; order, packed to the front, and 0 past them; `live`, 1 for each row
    ;; below their count and 0 from it; and `count`, one u32. A `gather`
    ;; by `ids` takes the kept rows, and `(where live value 0)` computes a
    ;; value only for them (lowering's `if`), so work after a filter runs
    ;; for as many rows as it kept.
    (record Filtered
      ((ids View)
       (live View)
       (count View)))

    ;; The rows of `keep`, a value a row, that are not 0, kept.
    (define (filter-rows (keep View)) (→ Filtered)
      (unless (= (rank keep) 1)
        (panic "tensor: a filter keeps rows by one value a row"))
      (let* ((rows (element-count keep))
             (flags (convert (not-equal keep (zeros-like keep)) (Unsigned)))
             (n (node (Compact)
                      (list flags (exclusive-scan flags))
                      (list (new Port (name "ids") (shape (list rows)) (etype (Unsigned)))
                            (new Port (name "live") (shape (list rows)) (etype (Float)))
                            (new Port (name "count") (shape (list 1)) (etype (Unsigned)))))))
        (new Filtered
          (ids (node-view n "ids"))
          (live (node-view n "live"))
          (count (node-view n "count")))))

    ;; The rows of `v` that `f` kept, in order, packed to the front, and 0
    ;; past them: a gather by the filter's indices, chosen by its rows'
    ;; liveness, so a kernel that takes the choice in reads a row of `v`
    ;; only below the count.
    (define (kept-rows (f Filtered) (v View)) (→ View)
      (let ((rows (element-count (● f live))))
        (unless (= (list-ref (shape-of v) 0) rows)
          (panic "tensor: a filter keeps rows of a view as long as the one it was made from"))
        (where (reshape (● f live) (Cons rows (map (lambda (n) 1) (list-tail (shape-of v) 1))))
               (gather v (● f ids))
               (fill 0.0 (Nil) (etype-of v)))))

    ;; ---- Custom nodes ----

    ;; A custom node's ports, each seen whole, in order; an argument that is
    ;; not a whole port's buffer in order is copied into one first.
    (define (custom (c Custom) (args (List View)) (ports (List Port))) (→ (List View))
      (let ((n
             (node (Custom-Kind c)
                   (map (lambda (a) (if (whole-buffer? a) a (copy a))) args)
                   ports)))
        (map (lambda (port) (node-view n (● port name))) ports)))

    ;; ---- Order ----

    ;; Every node the roots depend on, each after its arguments, once.

    (define (toposort (roots (List View))) (→ (List Node))
      (reverse (● (fold-left visit (Pair (Nil) (empty-table)) roots) first)))

    ;; `order`, refused where two params share a name in other shapes or
    ;; types: a host writes a param by its name, so one name is one buffer,
    ;; and lowering the two apart would leave one of them zeros.
    (define (one-param-a-name (order (List Node))) (→ (List Node))
      (fold-left (lambda (seen n)
                   (match (● n kind)
                     ((Param name)
                      (match (table-ref seen name)
                        ((Some key)
                         (if (= key (● n key))
                             seen
                             (panic
                              (string-append "tensor: param " name " in two shapes or types"))))
                        ((None) (table-set seen name (● n key)))))
                     (_ seen)))
                 (empty-table)
                 order)
      order)

    (define (visit (seen (Pair (List Node) (Table Bool))) (view View))
      (→ (Pair (List Node) (Table Bool)))
      (let ((n (● view node)))
        (if (table-contains? (● seen second) (● n key))
            seen
            (let ((after (fold-left visit
                                    (Pair (● seen first) (table-set (● seen second) (● n key) #t))
                                    (● n args))))
              (Pair (Cons n (● after first)) (● after second))))))

    ;; ---- Gradients ----

    ;; Reverse-mode gradients as more graph: `grad` walks the nodes a scalar
    ;; depends on from the last to the first, and builds, for each port, the
    ;; gradient of the scalar with respect to that port's buffer, as views of
    ;; new nodes. Nothing runs: the gradient is lowered with everything else.
    ;;
    ;;   (grad loss (list w b))   ; dloss/dw and dloss/db, shaped as w and b
    ;;
    ;; Each kind of node answers the gradient of each argument given the
    ;; gradient of each port, none for a port nothing the loss depends on
    ;; reads (`adjoints` below): a map back through each of its bodies, a body
    ;; of several operations as one expression, so that its gradient is one
    ;; map for each argument; a reduction over its span and then back through
    ;; its body; a custom node answers its own.
    ;; A view's gradient reaches its port through the view's accessor: summed
    ;; over the axes it broadcasts, then a view of the port when the view
    ;; reads all of it in some order of its axes, and a part, with the
    ;; addresses it reads, otherwise. Once every reader has handed back its
    ;; share, parts that split one axis of the port between them are joined
    ;; along it, zeros where none reads, as a concat; any other part is placed
    ;; among zeros and added.

    ;; ---- Walking back ----

    ;; The gradient of `loss`, a scalar, with respect to each view.

    (define (grad (loss View) (wrt (List View))) (→ (List View))
      (unless (null? (shape-of loss)) (panic "grad: the loss must be a scalar"))
      (unless (floating? (etype-of loss)) (panic "grad: the loss must be floating point"))
      (let ((shares (fold-left backward
                               (accumulate (empty-table) loss (ones-like loss))
                               (reverse (toposort (list loss))))))
        (map (lambda (w) (gradient-of shares w)) wrt)))

    (define (port-key (n Node) (port String)) (→ String) (string-append (● n key) "." port))

    ;; Each argument's share of a node's port gradients, handed back. Every
    ;; node reading a port comes later, so its port's shares are all in.

    (define (backward (shares (Table Shares)) (n Node)) (→ (Table Shares))
      (let ((outs (map (lambda (port) (port-gradient shares n port)) (● n ports))))
        (if (every? none? outs)
            shares
            (fold-left (lambda (shares pair)
                         (match (● pair second)
                           ((Some g) (accumulate shares (● pair first) g))
                           ((None) shares)))
                       shares
                       (zip (● n args) (adjoints n outs))))))

    (define (none? (value (Option View))) (→ Bool)
      (match value
        ((Some _) #f)
        ((None) #t)))

    ;; ---- Shares ----

    ;; What a port's readers have handed back: the sum of the shares of
    ;; those that read all of it, and the shares of those that read part of
    ;; it, each with the addresses it read. The port's gradient is made
    ;; from them once all are in, so that parts splitting the port between
    ;; them are joined, where each placed among zeros and the places added
    ;; would write and read the whole port once a part.
    (record Shares
      ((whole (Option View))
       (parts (List Part))))

    (record Part
      ((g View)
       (seen Accessor)))

    ;; The gradient `g` of a view, as its port sees it, among the port's
    ;; shares. A view reading no elements hands back nothing: the loss
    ;; depends on none of the port through it. So every share below reads
    ;; at least one element, and every port it reads has no empty axis.
    (define (accumulate (shares (Table Shares)) (view View) (g View)) (→ (Table Shares))
      (if (= (product (● view accessor shape)) 0)
          shares
          (let ((key (port-key (● view node) (● view port))))
            (table-set shares
                       key
                       (with-share (match (table-ref shares key)
                                     ((Some s) s)
                                     ((None) (new Shares (whole (None)) (parts (Nil)))))
                                   view
                                   g)))))

    ;; A view's gradient as its port sees it: summed over the axes the view
    ;; broadcasts, then the port's shape. A view that reads its whole port,
    ;; in its port's order or another order of its axes, passes the
    ;; gradient back as a view, its axes put back in the port's order; any
    ;; other hands back a part.

    (define (with-share (s Shares) (view View) (g View)) (→ Shares)
      (let* ((a (● view accessor))
             (spread (filter (lambda (k)
                               (and (= (list-ref (● a pitch) k) 0) (> (list-ref (● a shape) k) 1)))
                             (iota (length (● a shape)))))
             (summed (if (null? spread) g (sum g spread)))
             (seen
              (new Accessor (offset (● a offset)) (shape (shape-of summed)) (pitch (● a pitch))))
             (shape (● (port-of (● view node) (● view port)) shape)))
        (match (port-order seen shape)
          ((Some order)
           (let ((share (shaped (permute summed order) shape)))
             (Shares-whole-set s
                               (Some (match (● s whole)
                                       ((Some total) (+ total share))
                                       ((None) share))))))
          ((None) (Shares-parts-set s (Cons (new Part (g summed) (seen seen)) (● s parts)))))))

    ;; A port's gradient, when any reader handed back a share.
    (define (port-gradient (shares (Table Shares)) (n Node) (port Port)) (→ (Option View))
      (match (table-ref shares (port-key n (● port name)))
        ((Some s) (Some (gathered s (● port shape))))
        ((None) (None))))

    (define (gathered (s Shares) (shape (List I64))) (→ View)
      (match (● s parts)
        ((Nil) (match (● s whole)
                 ((Some whole) whole)
                 ((None) (panic "grad: a port with no shares"))))
        (_ (let ((joined (parts-joined (by-addresses (● s parts)) shape)))
             (match (● s whole)
               ((Some whole) (+ whole joined))
               ((None) joined))))))

    ;; Parts at the same addresses as one, their gradients added, in the
    ;; order each first appears: in the first's shape, since a view may
    ;; hold axes of 1 another lacks. A part finds its group by its
    ;; addresses without those axes, so a port read in many parts costs
    ;; one lookup a part.
    (define (by-addresses (parts (List Part))) (→ (List Part))
      (let ((groups (fold-left grouped (new Groups (order (Nil)) (found (empty-table))) parts)))
        (map (lambda (key) (group-of groups key)) (reverse (● groups order)))))

    ;; The groups so far: each one's key, the newest first, and its part.
    (record Groups
      ((order (List String))
       (found (Table Part))))

    (define (grouped (groups Groups) (part Part)) (→ Groups)
      (let ((key (addresses-key (accessor-without-ones (● part seen)))))
        (match (table-ref (● groups found) key)
          ((Some k)
           (Groups-found-set
            groups
            (table-set (● groups found)
                       key
                       (Part-g-set k (+ (● k g) (shaped (● part g) (shape-of (● k g))))))))
          ((None)
           (new Groups
             (order (Cons key (● groups order)))
             (found (table-set (● groups found) key part)))))))

    (define (group-of (groups Groups) (key String)) (→ Part)
      (match (table-ref (● groups found) key)
        ((Some part) part)
        ((None) (panic "grad: a group with no part"))))

    (define (addresses-key (a Accessor)) (→ String)
      (string-append (repr (● a offset))
                     " "
                     (string-join (map repr (● a shape)) ",")
                     " "
                     (string-join (map repr (● a pitch)) ",")))

    (define (same-addresses? (a Accessor) (b Accessor)) (→ Bool)
      (and (= (● a offset) (● b offset))
           (equal-lists? (● a shape) (● b shape))
           (equal-lists? (● a pitch) (● b pitch))))

    ;; Parts that split one axis of the port between them, joined along it
    ;; in order with zeros where none reads: a concat, which a kernel reading
    ;; the gradient takes in when the axis is the last and narrow. Any
    ;; others are each placed among zeros and added.
    (define (parts-joined (parts (List Part)) (shape (List I64))) (→ View)
      (match (find (lambda (c) (split-along? parts (● c first) (● c second)))
                   (concatenate (map (lambda (s)
                                       (map (lambda (axis) (Pair s axis))
                                            (iota (length s))))
                                     (merged-shapes shape))))
        ((Some c) (shaped (joined-runs (runs-along parts (● c first) (● c second))
                                       (● c second)
                                       (● c first))
                          shape))
        ((None)
         (let ((placed (map (lambda (p) (place (● p g) (● p seen) shape)) parts)))
           (fold-left (lambda (total v) (+ total v)) (list-ref placed 0) (list-tail placed 1))))))

    ;; A port's shape, then with its last two axes as one, its last three,
    ;; and on: a dense port read through a reshape, as the columns of
    ;; (n, 4) read a port of (n, 2, 2), splits a merged axis between them.
    (define (merged-shapes (shape (List I64))) (→ (List (List I64)))
      (map (lambda (k)
             (let ((lead (- (length shape) (+ k 1))))
               (append (take shape lead) (list (product (list-drop shape lead))))))
           (iota (length shape))))

    ;; A part's run of a port along one axis: where it starts on the axis,
    ;; how far it goes, and its gradient.
    (record Run
      ((start I64)
       (size I64)
       (g View)))

    (define (split-along? (parts (List Part)) (shape (List I64)) (axis I64)) (→ Bool)
      (and (every? (lambda (p) (some-span? (span-of (● p seen) shape axis))) parts)
           (apart? (runs-along parts shape axis))))

    (define (some-span? (span (Option (Pair I64 I64)))) (→ Bool)
      (match span
        ((Some _) #t)
        ((None) #f)))

    ;; Where the run along `axis` that an accessor reads of a port of
    ;; `shape` starts on the axis and how far it goes, when it reads one:
    ;; all of every other axis, in the port's order. Axes of 1 address
    ;; nothing, so they are left out of the comparison: a view may hold
    ;; more of them than the port, unsqueezed or summed.
    (define (span-of (a Accessor) (shape (List I64)) (axis I64)) (→ (Option (Pair I64 I64)))
      (let* ((pitch (contiguous-pitch shape))
             (start (quotient (● a offset) (list-ref pitch axis)))
             (size
              (quotient (product (● a shape)) (quotient (product shape) (list-ref shape axis))))
             (run (new Accessor
                    (offset (* start (list-ref pitch axis)))
                    (shape (run-shape shape axis size))
                    (pitch pitch))))
        (if (and (> size 0)
                 (<= (+ start size) (list-ref shape axis))
                 (same-addresses? (accessor-without-ones run) (accessor-without-ones a)))
            (Some (Pair start size))
            (None))))

    (define (run-shape (shape (List I64)) (axis I64) (size I64)) (→ (List I64))
      (map-indexed (lambda (k n) (if (= k axis) size n)) shape))

    ;; An accessor without its axes of 1.
    (define (accessor-without-ones (a Accessor)) (→ Accessor)
      (let ((kept (filter (lambda (k) (> (list-ref (● a shape) k) 1)) (iota (length (● a shape))))))
        (new Accessor
          (offset (● a offset))
          (shape (map (lambda (k) (list-ref (● a shape) k)) kept))
          (pitch (map (lambda (k) (list-ref (● a pitch) k)) kept)))))

    ;; Each part's run along `axis`, first to last, its gradient in the
    ;; shape of the port's run.
    (define (runs-along (parts (List Part)) (shape (List I64)) (axis I64)) (→ (List Run))
      (list-sort (lambda (x y) (< (● x start) (● y start)))
                 (map (lambda (p)
                        (match (span-of (● p seen) shape axis)
                          ((Some span)
                           (new Run
                             (start (● span first))
                             (size (● span second))
                             (g (shaped (● p g) (run-shape shape axis (● span second))))))
                          ((None) (panic "grad: a part with no run"))))
                      parts)))

    ;; Whether each run ends before the next starts.
    (define (apart? (runs (List Run))) (→ Bool)
      (match runs
        ((Cons x (Cons y rest))
         (and (<= (+ (● x start) (● x size)) (● y start)) (apart? (Cons y rest))))
        (_ #t)))

    ;; The runs along `axis`, zeros before, between and after them. The
    ;; pieces gather last first, and are put in order once.
    (define (joined-runs (runs (List Run)) (axis I64) (shape (List I64))) (→ View)
      (let* ((etype (etype-of (● (list-ref runs 0) g)))
             (gap (lambda (size) (fill 0.0 (run-shape shape axis size) etype)))
             (end (fold-left (lambda (state run)
                               (Pair (Cons (● run g)
                                           (if (> (● run start) (● state second))
                                               (Cons (gap (- (● run start) (● state second)))
                                                     (● state first))
                                               (● state first))) (+ (● run start) (● run size))))
                             (Pair (Nil) 0)
                             runs))
             (pieces (if (< (● end second) (list-ref shape axis))
                         (Cons (gap (- (list-ref shape axis) (● end second))) (● end first))
                         (● end first))))
        (concat (reverse pieces) axis)))

    ;; The order of an accessor's axes, largest pitch first, when in that
    ;; order it reads every element of a port of `shape` in order.
    (define (port-order (a Accessor) (shape (List I64))) (→ (Option (List I64)))
      (let* ((order (list-sort (lambda (j k) (> (list-ref (● a pitch) j) (list-ref (● a pitch) k)))
                               (iota (length (● a shape)))))
             (pick (lambda (items) (map (lambda (k) (list-ref items k)) order))))
        (if (whole? (new Accessor
                      (offset (● a offset))
                      (shape (pick (● a shape)))
                      (pitch (pick (● a pitch))))
                    shape)
            (Some order)
            (None))))

    ;; A view in `shape`, reshaped only when its own shape is another.
    (define (shaped (v View) (shape (List I64))) (→ View)
      (if (and (= (length (shape-of v)) (length shape))
               (every? (lambda (pair) (= (● pair first) (● pair second))) (zip (shape-of v) shape)))
          v
          (reshape v shape)))

    ;; Whether an accessor reads every element of a port of `shape` in
    ;; order, apart from axes of 1.
    (define (whole? (a Accessor) (shape (List I64))) (→ Bool)
      (let* ((kept (filter (lambda (k) (not (= (list-ref (● a shape) k) 1)))
                           (iota (length (● a shape)))))
             (sizes (map (lambda (k) (list-ref (● a shape) k)) kept))
             (pitches (map (lambda (k) (list-ref (● a pitch) k)) kept)))
        (and (= (● a offset) 0)
             (= (product sizes) (product shape))
             (every? (lambda (pair) (= (● pair first) (● pair second)))
                     (zip pitches (contiguous-pitch sizes))))))

    ;; A port's gradient seen through a view of it: the view's own
    ;; accessor over the gradient made dense; zeros when the loss does not
    ;; depend on it.
    (define (gradient-of (shares (Table Shares)) (w View)) (→ View)
      (match (port-gradient shares (● w node) (port-of (● w node) (● w port)))
        ((Some g)
         (let ((dense (if (identity? g) g (copy g))))
           (if (identity? w) dense (View-accessor-set dense (● w accessor)))))
        ((None) (zeros-like w))))

    ;; ---- Adjoints ----

    ;; The gradient of each argument of a node, given the gradient of each
    ;; port, or None where an argument has none.

    (define (adjoints (n Node) (outs (List (Option View)))) (→ (List (Option View)))
      (let ((args (● n args)) (g (lambda () (first-gradient outs))))
        (match (● n kind)
          ((Param _) (Nil))
          ((Constant _ _) (Nil))
          ((Fill _) (Nil))
          ((Sort _) (map (lambda (_) (None)) args))
          ((Compact) (list (None) (None)))
          ((Prefix-Sum) (list (None)))
          ((Custom-Kind c) (custom-adjoints c args outs))
          ((Map bodies) (map-node-adjoints n bodies outs))
          ((Reduce op span body) (reduce-adjoints op span body args (node-view n default-port) (g)))
          ((Place accessor)
           (let ((v (g))) (list (Some (View-accessor-set (if (identity? v) v (copy v)) accessor)))))
          ((Gather)
           (list
            (Some (scatter-add (g) (list-ref args 1) (list-ref (shape-of (list-ref args 0)) 0)))
            (None)))
          ((Scatter-Add _) (list (Some (gather (g) (list-ref args 1))) (None)))
          ((Concat axis) (concat-adjoints args axis (g)))
          ((Matrix-Product) (matrix-adjoints (list-ref args 0) (list-ref args 1) (g))))))

    ;; d/da = g b^T and d/db = a^T g, products again, of the forward
    ;; product's type: halves for halves, as mixed-precision training
    ;; computes gradients in the precision of the forward pass.
    (define (matrix-adjoints (a View) (b View) (g View)) (→ (List (Option View)))
      (list (Some (matmul g (transpose b))) (Some (matmul (transpose a) g))))

    ;; A custom rule must account for each argument, including the ones
    ;; it marks discrete. Dropping a share here would silently produce zero.
    (define (custom-adjoints (c Custom) (args (List View)) (outs (List (Option View))))
      (→ (List (Option View)))
      (let ((shares ((● c adjoint) args outs)))
        (unless (= (length shares) (length args))
          (panic (string-append "grad: wrong number of argument gradients from " (● c name))))
        (for-each (lambda (pair)
                    (match (● pair second)
                      ((None) (unit))
                      ((Some g)
                       (unless (and (equal-lists? (shape-of g) (shape-of (● pair first)))
                                    (same-etype? (etype-of g) (etype-of (● pair first))))
                         (panic
                          (string-append "grad: wrong gradient shape or type from " (● c name)))))))
                  (zip args shares))
        shares))

    ;; Each argument's span of the joined axis.
    (define (concat-adjoints (args (List View)) (axis I64) (g View)) (→ (List (Option View)))
      (reverse (● (fold-left (lambda (state a)
                               (let ((size (list-ref (shape-of a) axis)))
                                 (Pair (Cons (Some (narrow g axis (● state second) size))
                                             (● state first)) (+ (● state second) size))))
                             (Pair (Nil) 0)
                             args)
                  first)))

    (define (first-gradient (outs (List (Option View)))) (→ View)
      (match (find (lambda (out) (not (none? out))) outs)
        ((Some (Some g)) g)
        (_ (panic "grad: a node with no port gradient"))))

    ;; A reduction's gradient reaches each element of its span: all of g
    ;; for a sum, or an equal share for each extremum. It goes on back
    ;; through the body, as a map's does.
    (define (reduce-adjoints (op Reduction)
                             (span (List I64))
                             (body Expr)
                             (args (List View))
                             (y View)
                             (g View))
      (→ (List (Option View)))
      (let* ((shape (append (shape-of y) span))
             (value (expr-view body args shape))
             (share (reduction-share op value y g shape)))
        (map-adjoints body args value share)))

    (define (reduction-share (op Reduction) (a View) (y View) (g View) (shape (List I64))) (→ View)
      (let ((upstream (spread g shape)))
        (match op
          ((Sum) upstream)
          (_ (let ((winners (equal a (spread y shape)))
                   (axes (list-drop (iota (length shape)) (rank y))))
               (* winners (/ upstream (sum winners axes))))))))

    ;; `v` at each element of the trailing axes of `shape` it lacks.
    (define (spread (v View) (shape (List I64))) (→ View)
      (broadcast-to (fold-left (lambda (v _) (unsqueeze v (rank v))) v (list-drop shape (rank v)))
                    shape))

    ;; ---- Maps ----

    ;; Each argument's gradient from every port of a map: each port's body
    ;; carries the port's gradient back, and the shares add up. A port with
    ;; no gradient, which nothing the loss depends on reads, adds nothing,
    ;; as a gradient of zeros would.
    (define (map-node-adjoints (n Node) (bodies (List Expr)) (outs (List (Option View))))
      (→ (List (Option View)))
      (fold-left (lambda (sums p)
                   (match (list-ref outs p)
                     ((Some g)
                      (let ((y (node-view n (map-port-name p))))
                        (map (lambda (pair) (added (● pair first) (● pair second)))
                             (zip sums (map-adjoints (list-ref bodies p) (● n args) y g)))))
                     ((None) sums)))
                 (map (lambda (_) (None)) (● n args))
                 (iota (length bodies))))

    (define (added (a (Option View)) (b (Option View))) (→ (Option View))
      (match a
        ((Some x)
         (match b
           ((Some y) (Some (+ x y)))
           ((None) a)))
        ((None) b)))

    ;; The rules on views can reuse a scalar operation's output and turn
    ;; a matrix product into two matmuls. Elementwise tile broadcasting,
    ;; picks, and the rules shared with compound bodies use expressions.
    (define (view-rule? (body Expr)) (→ Bool)
      (match body
        ((Apply op operands _ tile)
         (and (every? (lambda (o) (not (computed? o))) operands)
              (match op
                ((Product) #t)
                ((Pack) (= (length tile) 1))
                ((Pick _) #f)
                ((Max) #f)
                ((Min) #f)
                ((Pow) #f)
                (_ (null? tile)))))
        (_ #t)))

    ;; Whether an expression is an operation of something loaded.
    (define (computed? (e Expr)) (→ Bool)
      (match e
        ((Apply _ operands _ _) (any? loads? operands))
        (_ #f)))

    (define (loads? (e Expr)) (→ Bool)
      (match e
        ((Load _ _ _) #t)
        ((Literal _ _) #f)
        ((Apply _ operands _ _) (any? loads? operands))))

    ;; The gradient of each argument of a map whose port's gradient is g,
    ;; back through its body from the top, whose value is the port's, y:
    ;; each operation hands each operand its share of the operation's
    ;; gradient, and each load adds its share to its argument's. An
    ;; operand that is itself an operation is built again as a node of its
    ;; own, for the rules that need its value. Each expression's value,
    ;; and its gradient, is a view of the map's leading axes followed by
    ;; the expression's tile.

    (define (map-adjoints (body Expr) (args (List View)) (y View) (g View)) (→ (List (Option View)))
      (let ((lead (take (shape-of g) (- (rank g) (length (expr-tile body))))))
        (if (view-rule? body)
            (let ((shares (expr-adjoints body y g args lead (empty-table))))
              (map (lambda (k) (table-ref shares (repr k))) (iota (length args))))
            (expression-adjoints body args lead g))))

    (define (expr-adjoints (e Expr)
                           (value View)
                           (g View)
                           (args (List View))
                           (lead (List I64))
                           (shares (Table View)))
      (→ (Table View))
      (match e
        ((Load k _ _)
         (table-set shares
                    (repr k)
                    (match (table-ref shares (repr k))
                      ((Some share) (+ share g))
                      ((None) g))))
        ((Literal _ _) shares)
        ((Apply op operands _ _)
         (if (not (any? loads? operands))
             shares
             (let ((values (map (lambda (o) (expr-view o args lead)) operands)))
               (fold-left (lambda (shares pair)
                            (match (● pair second)
                              ((Some share)
                               (expr-adjoints (list-ref operands (● pair first))
                                              (list-ref values (● pair first))
                                              share
                                              args
                                              lead
                                              shares))
                              ((None) shares)))
                          shares
                          (zip (iota (length operands))
                               (operation-adjoints op operands values value g))))))))

    ;; What an expression of a map's body computes, as a view of `lead`
    ;; followed by its tile: an argument itself for a load.
    (define (expr-view (e Expr) (args (List View)) (lead (List I64))) (→ View)
      (match e
        ((Load k _ _) (list-ref args k))
        ((Literal value etype) (fill value (Nil) etype))
        ((Apply op operands etype tile)
         (mapped (Apply op
                        (map-indexed (lambda (k o) (Load k (expr-etype o) (expr-tile o))) operands)
                        etype
                        tile)
                 (map (lambda (o) (expr-view o args lead)) operands)
                 lead))))

    ;; ---- Tiles ----

    ;; The share of each operand of a tile's own operation, then of the
    ;; elementwise ones. Fusing makes picks, after gradients are built.
    (define (operation-adjoints (op Op)
                                (operands (List Expr))
                                (values (List View))
                                (y View)
                                (g View))
      (→ (List (Option View)))
      (match op
        ((Pack) (pack-adjoints operands g))
        ((Product) (product-adjoints (list-ref values 0) (list-ref values 1) g))
        ((Fold combining)
         (let ((a (list-ref values 0)))
           (list (Some (reduction-share combining a y g (shape-of a))))))
        (_ (op-adjoints op values y g))))

    ;; Each operand's elements of g, in order along its tile's one axis. A
    ;; literal takes none, so a fill's tile of literals, which may have
    ;; more axes, is never narrowed.
    (define (pack-adjoints (operands (List Expr)) (g View)) (→ (List (Option View)))
      (let ((axis (- (rank g) 1)))
        (reverse (● (fold-left (lambda (state o)
                                 (let ((size (product (expr-tile o))) (at (● state second)))
                                   (Pair (Cons (match o
                                                 ((Literal _ _) (None))
                                                 (_ (Some (shaped (narrow g axis at size)
                                                                  (append
                                                                   (take (shape-of g) axis)
                                                                   (expr-tile o))))))
                                               (● state first)) (+ at size))))
                               (Pair (Nil) 0)
                               operands)
                    first))))

    ;; d/da = g b^T and d/db = a^T g, for a of (m, k) and b of (k, c); for
    ;; a row of k, d/db is the row's outer product with g. Each is a
    ;; product of tiles again.
    (define (product-adjoints (a View) (b View) (g View)) (→ (List (Option View)))
      (if (= (rank a) (rank b))
          (list (Some (matmul g (transpose b))) (Some (matmul (transpose a) g)))
          (list (Some (squeeze (matmul (unsqueeze g (- (rank g) 1)) (transpose b)) (- (rank g) 1)))
                (Some (matmul (unsqueeze a (rank a)) (unsqueeze g (- (rank g) 1)))))))

    ;; ---- Operations ----

    ;; d/da and d/db of y = op(a, b), each times g; operations that are
    ;; flat or not continuous pass no gradient.

    (define (op-adjoints (op Op) (args (List View)) (y View) (g View))
      (→ (List (Option View)))
      (let* ((a (list-ref args 0))
             (b (if (> (length args) 1) (list-ref args 1) y))
             (literal (lambda (value) (fill value (Nil) (etype-of y))))
             (two (literal 2.0)))
        (match op
          ((Neg) (list (Some (negate g))))
          ((Exp) (list (Some (* g y))))
          ((Sigmoid) (list (Some (* g (* y (- (ones-like y) y))))))
          ((Tanh) (list (Some (* g (- (ones-like y) (square y))))))
          ((Erf) (list (Some (* g (* (literal two-over-root-pi) (exp (negate (square a))))))))
          ((Log) (list (Some (/ g a))))
          ((Sqrt) (list (Some (/ g (* two y)))))
          ((Sin) (list (Some (* g (cos a)))))
          ((Cos) (list (Some (negate (* g (sin a))))))
          ((Abs) (list (Some (* g (sign a)))))
          ((Add) (list (Some g) (Some g)))
          ((Sub) (list (Some g) (Some (negate g))))
          ((Mul) (list (Some (* g b)) (Some (* g a))))
          ((Div) (list (Some (/ g b)) (Some (negate (/ (* g y) b)))))
          ((Select)
           (let ((zero (zeros-like g)))
             (list (None) (Some (where a g zero)) (Some (where a zero g)))))
          ((Convert to)
           (list (if (and (floating? (etype-of a)) (floating? to))
                     (Some (if (same-etype? to (etype-of a)) g (convert g (etype-of a))))
                     (None))))
          (_ (flat-shares op args)))))

    ;; 2/sqrt(pi), the error function's slope at 0.
    (define two-over-root-pi (→ F64) 1.1283791670955126)

    ;; Only explicitly discrete or locally constant operations stop the
    ;; gradient. A missing rule for a new operation must be observable.
    (define (flat-shares (op Op) (operands (List T))) (→ (List (Option T))) (∀ (T))
      (let ((none (map (lambda (_) (None)) operands)))
        (match op
          ((Floor) none)
          ((Round) none)
          ((Sign) none)
          ((Less) none)
          ((Less-Equal) none)
          ((Greater) none)
          ((Greater-Equal) none)
          ((Equal) none)
          ((Not-Equal) none)
          ((Bit-And) none)
          ((Bit-Or) none)
          ((Bit-Xor) none)
          ((Shift-Left) none)
          ((Shift-Right) none)
          ((Bitcast _) none)
          ((Halves) none)
          (_ (panic (string-append "grad: missing rule for " (op-text op)))))))

    ;; ---- Bodies of several operations ----

    ;; A body of several operations is differentiated as one expression,
    ;; so that its gradient is one map for each argument, where a body of
    ;; one operation gets a node for each share. The port's gradient,
    ;; loaded after the arguments, is carried back through each operation
    ;; to the loads, and each argument's gradient is the sum of its loads'
    ;; shares. A rule that needs an operand's value uses the operand's own
    ;; expression, which the map computes again; lowering computes each
    ;; distinct value once, however many shares use it. A load picked
    ;; apart, as a row's elements, takes each element's share at its place.
    (define (expression-adjoints (body Expr) (args (List View)) (lead (List I64)) (g View))
      (→ (List (Option View)))
      (let ((shares (carried body
                             (Load (length args) (expr-etype body) (expr-tile body))
                             (empty-table)))
            (tiles (load-tiles body (empty-table)))
            (operands (append args (list g))))
        (map (lambda (k)
               (match (load-share shares k (tile-of tiles k) (etype-of (list-ref args k)))
                 ((Some e) (Some (body-map e operands lead)))
                 ((None) (None))))
             (iota (length args)))))

    ;; `shares` with those of the loads in `e`, whose gradient is `g`.
    (define (carried (e Expr) (g Expr) (shares (Table Expr))) (→ (Table Expr))
      (match e
        ((Load k _ _) (share-added shares (repr k) g))
        ((Literal _ _) shares)
        ((Apply _ (Nil) _ _) shares)
        ((Apply (Pick indices) (Cons (Load k _ _) (Nil)) _ _)
         (fold-left (lambda (shares pair)
                      (share-added shares
                                   (element-key k (● pair second))
                                   (element-of g (● pair first))))
                    shares
                    (zip (iota (length indices)) indices)))
        ((Apply op operands _ _)
         (fold-left (lambda (shares pair)
                      (match (● pair second)
                        ((Some share) (carried (list-ref operands (● pair first)) share shares))
                        ((None) shares)))
                    shares
                    (zip (iota (length operands)) (expression-shares op operands e g))))))

    (define (share-added (shares (Table Expr)) (key String) (g Expr)) (→ (Table Expr))
      (table-set shares
                 key
                 (match (table-ref shares key)
                   ((Some share) (operation (Add) (list share g)))
                   ((None) g))))

    (define (element-key (k I64) (place I64)) (→ String)
      (string-append (repr k) "." (repr place)))

    ;; Element i of a tile, or a value itself.
    (define (element-of (e Expr) (i I64)) (→ Expr)
      (if (null? (expr-tile e))
          e
          (Apply (Pick (list i)) (list e) (expr-etype e) (Nil))))

    ;; Argument k's gradient: its whole loads' shares, and its elements'
    ;; at their places in its tile, zero where none was picked.
    (define (load-share (shares (Table Expr)) (k I64) (tile (List I64)) (etype Etype))
      (→ (Option Expr))
      (let ((picked (map (lambda (p) (table-ref shares (element-key k p))) (iota (product tile))))
            (whole (table-ref shares (repr k))))
        (if (every? none-share? picked)
            whole
            (let ((elements (Apply (Pack)
                                   (map (lambda (share)
                                          (match share
                                            ((Some e) e)
                                            ((None) (Literal 0.0 etype))))
                                        picked)
                                   etype
                                   tile)))
              (match whole
                ((Some e) (Some (operation (Add) (list e elements))))
                ((None) (Some elements)))))))

    (define (none-share? (share (Option Expr))) (→ Bool)
      (match share
        ((Some _) #f)
        ((None) #t)))

    ;; The tile each argument is loaded at, by its number.
    (define (load-tiles (e Expr) (tiles (Table (List I64)))) (→ (Table (List I64)))
      (match e
        ((Load k _ tile) (table-set tiles (repr k) tile))
        ((Literal _ _) tiles)
        ((Apply _ operands _ _)
         (fold-left (lambda (tiles o) (load-tiles o tiles)) tiles operands))))

    (define (tile-of (tiles (Table (List I64))) (k I64)) (→ (List I64))
      (match (table-ref tiles (repr k))
        ((Some tile) tile)
        ((None) (Nil))))

    ;; A map of `e` over the operands it loads, in their order.
    (define (body-map (e Expr) (operands (List View)) (lead (List I64))) (→ View)
      (let* ((loaded (loads-of e (Nil)))
             (kept (filter (lambda (k) (member? k loaded)) (iota (length operands)))))
        (mapped (map-loads e (lambda (k etype tile) (Load (position-in kept k) etype tile)))
                (map (lambda (k) (list-ref operands k)) kept)
                lead)))

    (define (loads-of (e Expr) (found (List I64))) (→ (List I64))
      (match e
        ((Load k _ _) (Cons k found))
        ((Literal _ _) found)
        ((Apply _ operands _ _) (fold-left (lambda (found o) (loads-of o found)) found operands))))

    (define (position-in (items (List I64)) (k I64)) (→ I64)
      (match (list-index (lambda (j) (= j k)) items)
        ((Some at) at)
        ((None) (panic "grad: a load of no operand"))))

    ;; An operation on expressions, a value broadcasting against a tile:
    ;; its type its operands', a choice's that of what it chooses, and its
    ;; tile the widest of theirs.
    (define (operation (op Op) (operands (List Expr))) (→ Expr)
      (Apply op
             operands
             (expr-etype (list-ref operands
                                   (match op
                                     ((Select) 1)
                                     (_ 0))))
             (fold-left (lambda (tile o)
                          (if (> (length (expr-tile o)) (length tile)) (expr-tile o) tile))
                        (Nil)
                        operands)))

    ;; The share of each operand of an operation, given the operation's
    ;; value `y` and gradient `g`, by the rules a body of one operation's
    ;; shares follow (`op-adjoints`); a share wider than its operand, a
    ;; value broadcast against a tile, is summed over the tile. A tile's
    ;; own operations hand each operand its elements of g, put back at the
    ;; places a pick took, or g at each element a fold combined.
    (define (expression-shares (op Op) (operands (List Expr)) (y Expr) (g Expr))
      (→ (List (Option Expr)))
      (let* ((a (list-ref operands 0))
             (b (if (> (length operands) 1) (list-ref operands 1) y))
             (times (lambda (u v) (operation (Mul) (list u v))))
             (over (lambda (u v) (operation (Div) (list u v))))
             (minus (lambda (u) (operation (Neg) (list u))))
             (of (lambda (o u) (operation o (list u))))
             (both (lambda (o u v) (operation o (list u v))))
             (fit (lambda (shares) (fitted-shares operands shares))))
        (match op
          ((Neg) (fit (list (minus g))))
          ((Exp) (fit (list (times g y))))
          ((Sigmoid) (fit (list (times g (times y (both (Sub) (Literal 1.0 (expr-etype y)) y))))))
          ((Tanh) (fit (list (times g (both (Sub) (Literal 1.0 (expr-etype y)) (times y y))))))
          ((Erf)
           (fit (list (times g
                             (times (Literal two-over-root-pi (expr-etype y))
                                    (of (Exp) (minus (times a a))))))))
          ((Log) (fit (list (over g a))))
          ((Sqrt) (fit (list (over g (times (Literal 2.0 (expr-etype y)) y)))))
          ((Sin) (fit (list (times g (of (Cos) a)))))
          ((Cos) (fit (list (minus (times g (of (Sin) a))))))
          ((Abs) (fit (list (times g (of (Sign) a)))))
          ((Add) (fit (list g g)))
          ((Sub) (fit (list g (minus g))))
          ((Mul) (fit (list (times g b) (times g a))))
          ((Div) (fit (list (over g b) (minus (over (times g y) b)))))
          ((Pow)
           (let* ((zero (Literal 0.0 (expr-etype y)))
                  (one (Literal 1.0 (expr-etype y)))
                  (da (times b (both (Pow) a (both (Sub) b one))))
                  (db (times (of (Log) a) y)))
             (fit (list (times g (operation (Select) (list (both (Equal) b zero) zero da)))
                        (times g (operation (Select)
                                            (list (times (both (Equal) a zero)
                                                         (both (Greater-Equal) b zero))
                                                  zero db)))))))
          ((Max) (fit (extremum-shares (Greater) a b g)))
          ((Min) (fit (extremum-shares (Less) a b g)))
          ((Select)
           (let ((zero (Literal 0.0 (expr-etype g))) (condition a))
             (list (None)
                   (Some
                    (fitted (operation (Select) (list condition g zero)) (list-ref operands 1)))
                   (Some
                    (fitted (operation (Select) (list condition zero g)) (list-ref operands 2))))))
          ((Convert to)
           (list (cond ((not (and (floating? (expr-etype a)) (floating? to))) (None))
                       ((same-etype? to (expr-etype a)) (Some g))
                       (else (Some (Apply (Convert (expr-etype a))
                                          (list g)
                                          (expr-etype a)
                                          (expr-tile g)))))))
          ((Pack) (pack-shares operands g))
          ((Pick indices) (list (Some (scattered g indices a))))
          ((Fold combining) (list (Some (folded-share combining a y g))))
          ((Product) (product-shares a b g))
          (_ (flat-shares op operands)))))

    (define (fitted-shares (operands (List Expr)) (shares (List Expr))) (→ (List (Option Expr)))
      (map (lambda (pair) (Some (fitted (● pair second) (● pair first)))) (zip operands shares)))

    (define (extremum-shares (wins Op) (a Expr) (b Expr) (g Expr)) (→ (List Expr))
      (let* ((half (Literal 0.5 (expr-etype g)))
             (tie (operation (Equal) (list a b)))
             (share (lambda (x y)
                      (operation (Mul) (list g (operation (Select)
                                                          (list tie
                                                                half
                                                                (operation wins (list x y)))))))))
        (list (share a b) (share b a))))

    ;; Within a compound body the same two matrix products use picks to
    ;; transpose tiles. A row of k is a 1 by k matrix for the outer product.
    (define (product-shares (a Expr) (b Expr) (g Expr)) (→ (List (Option Expr)))
      (let* ((ta (expr-tile a))
             (tb (expr-tile b))
             (m (if (= (length ta) 1) 1 (list-ref ta 0)))
             (k (list-ref tb 0))
             (c (list-ref tb 1))
             (matrix-g (if (= (length ta) 1) (Apply (Pack) (list g) (expr-etype g) (list 1 c)) g)))
        (list (Some (Apply (Product) (list g (transposed-tile b k c)) (expr-etype a) ta))
              (Some (Apply (Product) (list (transposed-tile a m k) matrix-g) (expr-etype b) tb)))))

    (define (transposed-tile (e Expr) (rows I64) (cols I64)) (→ Expr)
      (let ((places (map (lambda (i) (+ (* (remainder i rows) cols) (quotient i rows)))
                         (iota (* rows cols)))))
        (Apply (Pick places) (list e) (expr-etype e) (list cols rows))))

    ;; A share as wide as its operand: a value's share of a tile, summed.
    (define (fitted (share Expr) (o Expr)) (→ Expr)
      (cond ((= (length (expr-tile share)) (length (expr-tile o))) share)
            ((null? (expr-tile o)) (Apply (Fold (Sum)) (list share) (expr-etype share) (Nil)))
            (else (panic "grad: a share wider than its operand's tile"))))

    ;; Each operand's elements of g, in order, but a literal's, which takes
    ;; none.
    (define (pack-shares (operands (List Expr)) (g Expr)) (→ (List (Option Expr)))
      (reverse
       (● (fold-left (lambda (state o)
                       (let ((size (product (expr-tile o))) (at (● state second)))
                         (Pair (Cons (match o
                                       ((Literal _ _) (None))
                                       (_ (Some
                                           (Apply (Pick (map (lambda (j) (+ at j)) (iota size)))
                                                  (list g)
                                                  (expr-etype g)
                                                  (expr-tile o)))))
                                     (● state first)) (+ at size))))
                     (Pair (Nil) 0)
                     operands)
          first)))

    ;; g put back at the places `indices` took from a's tile: summed where
    ;; a place was taken twice, zero where none took it.
    (define (scattered (g Expr) (indices (List I64)) (a Expr)) (→ Expr)
      (let ((etype (expr-etype g)))
        (Apply (Pack)
               (map (lambda (p)
                      (fold-left (lambda (sum i) (operation (Add) (list sum (element-of g i))))
                                 (Literal 0.0 etype)
                                 (filter (lambda (i) (= (list-ref indices i) p))
                                         (iota (length indices)))))
                    (iota (product (expr-tile a))))
               etype
               (expr-tile a))))

    ;; g at each element a fold combined: all of them for a sum, the chosen
    ;; ones for the largest or smallest.
    (define (folded-share (combining Reduction) (a Expr) (y Expr) (g Expr)) (→ Expr)
      (let ((spread (lambda (v)
                      (Apply (Pack)
                             (map (lambda (_) v) (iota (product (expr-tile a))))
                             (expr-etype v)
                             (expr-tile a)))))
        (match combining
          ((Sum) (spread g))
          (_ (let* ((winners (operation (Equal) (list a (spread y))))
                    (count (Apply (Fold (Sum)) (list winners) (expr-etype a) (Nil))))
               (operation (Mul) (list winners (operation (Div) (list g count)))))))))

    ;; ---- Adam ----

    ;; Adam (Kingma and Ba, 2015) as more graph: the update of each trained
    ;; param, and of the moments Adam keeps for it, built as views a program
    ;; commits after each run. Nothing here runs or holds state; the moments
    ;; and the step count are params of the program, which start at zeros as
    ;; every buffer does, and which a host may write, as densification does
    ;; when it changes how many gaussians a param holds.
    ;;
    ;;   (adam-updates "adam" (adam 0.9 0.999 1e-15)
    ;;                 (list (new Trained (param w) (grad dw) (rate (scalar 0.01)))))
    ;;
    ;; A learning rate is a view, so a schedule is a param the host writes
    ;; each step. A param, its gradient and its moments are f32: a program
    ;; computing in halves trains an f32 copy of each param and converts it
    ;; where it uses it, so a step too small for a half still adds up. For
    ;; each param p with gradient g, at step t from 1:
    ;;
    ;;   m := b1 m + (1 - b1) g            v := b2 v + (1 - b2) g^2
    ;;   p := p - rate (m / (1 - b1^t)) / (sqrt(v / (1 - b2^t)) + epsilon)

    ;; ---- Settings ----

    (record Adam
      ((beta1 F64)
       (beta2 F64)
       (epsilon F64)))

    (define (adam (beta1 F64) (beta2 F64) (epsilon F64)) (→ Adam)
      (new Adam (beta1 beta1) (beta2 beta2) (epsilon epsilon)))

    ;; A param trained with its gradient at its rate.
    (record Trained
      ((param View)
       (grad View)
       (rate View)))

    ;; ---- Updates ----

    ;; The names of a param's first and second moments under `prefix`.
    (define (moment-names (prefix String) (param View)) (→ (Pair String String))
      (let ((name (param-name param)))
        (Pair (string-append prefix "/m/" name) (string-append prefix "/v/" name))))

    (define (param-name (view View)) (→ String)
      (match (● view node kind)
        ((Param name) name)
        (_ (panic "adam: a trained view must be a param"))))

    ;; The step count's update, then each param's and its moments'.
    (define (adam-updates (prefix String) (settings Adam) (trained (List Trained)))
      (→ (List (Pair View View)))
      (let* ((step (param (string-append prefix "/step") (Nil) (Float)))
             (t (+ step (scalar 1.0))))
        (Cons (Pair step t)
              (concatenate
               (map (lambda (each) (param-updates prefix settings t each)) trained)))))

    (define (param-updates (prefix String) (settings Adam) (t View) (each Trained))
      (→ (List (Pair View View)))
      (unless (equal-lists? (shape-of (● each grad)) (shape-of (● each param)))
        (panic "adam: the gradient must have its parameter's shape"))
      (unless (and (same-etype? (etype-of (● each param)) (Float))
                   (same-etype? (etype-of (● each grad)) (Float)))
        (panic "adam: a trained param and its gradient are f32; train halves through an f32 copy"))
      (let* ((p (● each param))
             (g (● each grad))
             (names (moment-names prefix p))
             (m (param (● names first) (shape-of p) (Float)))
             (v (param (● names second) (shape-of p) (Float)))
             (b1 (● settings beta1))
             (b2 (● settings beta2))
             (m2 (+ (* (scalar b1) m) (* (scalar (- 1.0 b1)) g)))
             (v2 (+ (* (scalar b2) v) (* (scalar (- 1.0 b2)) (square g))))
             (step (/ (* (broadcast-to (● each rate) (shape-of p)) (corrected m2 b1 t))
                      (+ (sqrt (corrected v2 b2 t)) (scalar (● settings epsilon))))))
        (list (Pair m m2)
              (Pair v v2)
              (Pair p (- p step)))))


    ;; A moment over its bias correction, m / (1 - beta^t), as one map of
    ;; the moment and the step. As three maps, the correction a map of its
    ;; own, a kernel taking the quotient in would bind the correction as one
    ;; buffer more before taking it in too; at its eight, fusing declines
    ;; that, and the harmonics' updates split into two kernels each, which
    ;; computed their gradient twice: 1.6 ms of a step on an RTX 5090 at
    ;; 4,194,304 gaussians. In one map the step is bound already.
    (define (corrected (moment View) (beta F64) (t View)) (→ View)
      (mapped (Apply (Div)
                     (list (Load 0 (Float) (Nil))
                           (Apply (Sub)
                                  (list (Literal 1.0 (Float))
                                        (Apply (Pow)
                                               (list (Literal beta (Float)) (Load 1 (Float) (Nil)))
                                               (Float)
                                               (Nil)))
                                  (Float)
                                  (Nil)))
                     (Float)
                     (Nil))
              (list moment (broadcast-to t (shape-of moment)))
              (shape-of moment)))

    ;; ---- Loss scaling ----

    ;; Dynamic loss scaling (Micikevicius et al., 2018) as more graph, for a
    ;; program whose gradients pass through halves. A half flushes a
    ;; gradient under 2^-24 to zero, and cross-entropy's are often that
    ;; small; scaling the loss by S scales every gradient by S, into a half's
    ;; range, and the updates divide S back out in floats. A gradient too
    ;; large for a half converts to an infinity (Halves), so a step whose
    ;; gradients hold an infinity or NaN is skipped, every param, moment and
    ;; count left as it was, and S halves; after `interval` steps without
    ;; one, S doubles. Doubling and halving are exact, so S never rounds a
    ;; gradient.
    ;;
    ;; S is `initial` times 2^e, for a param e that starts at 0 as every
    ;; buffer does, so a program needs no first write; another param counts
    ;; the steps since S last changed. Both are f32 scalars named under the
    ;; scaling's prefix, `PREFIX/exponent` and `PREFIX/good`, which a host may
    ;; read, or write to start again.
    ;;
    ;;   (let* ((scaling (new Loss-Scaling (prefix "scale") (initial 65536.0) (interval 2000)))
    ;;          (grads (grad (scaled-loss scaling loss) params))
    ;;          (step (scaled-adam-updates "adam" settings scaling trained)))
    ;;     (lower gpu "step" (list loss (● step skipped)) (● step updates)))

    (record Loss-Scaling
      ((prefix String)
       (initial F64)
       (interval I64)))

    ;; A step's updates, gated; whether it was skipped, a u32 scalar, 1 when
    ;; its gradients overflowed; and the scale it used, an f32 scalar.
    (record Scaled-Updates
      ((updates (List (Pair View View)))
       (skipped View)
       (scale View)))

    (define (scale-exponent (scaling Loss-Scaling)) (→ View)
      (param (string-append (● scaling prefix) "/exponent") (Nil) (Float)))

    (define (good-steps (scaling Loss-Scaling)) (→ View)
      (param (string-append (● scaling prefix) "/good") (Nil) (Float)))

    ;; S, `initial` times 2^e.
    (define (loss-scale (scaling Loss-Scaling)) (→ View)
      (* (scalar (● scaling initial)) (power (scalar 2.0) (scale-exponent scaling))))

    ;; The loss in floats times S, whose gradient is S times the loss's.
    (define (scaled-loss (scaling Loss-Scaling) (loss View)) (→ View)
      (* (if (same-etype? (etype-of loss) (Float)) loss (convert loss (Float)))
         (loss-scale scaling)))

    ;; 1 when an element of `g`, floats, is an infinity or NaN, whose
    ;; exponent's bits are all ones; 0 otherwise, and for no elements. A
    ;; device may assume no float is either, so the test reads the bits.
    (define (overflowed (g View)) (→ View)
      (let ((exponent (fill 2139095040.0 (Nil) (Unsigned))) (n (element-count g)))
        (if (= n 0)
            (fill 0.0 (Nil) (Unsigned))
            (reshape
             (amax (reshape (equal (binary (Bit-And) (bitcast g (Unsigned)) exponent) exponent)
                            (list n))
                   (list 0))
             (Nil)))))

    ;; Adam's updates of `trained`, whose gradients are of a scaled loss:
    ;; each divided by S, and every update, Adam's step count's too, kept
    ;; from taking effect when any gradient overflowed; then the scale's.
    (define (scaled-adam-updates (prefix String)
                                 (settings Adam)
                                 (scaling Loss-Scaling)
                                 (trained (List Trained)))
      (→ Scaled-Updates)
      (let* ((scale (loss-scale scaling))
             (inverse (/ (scalar 1.0) scale))
             (skipped (fold-left maximum
                                 (fill 0.0 (Nil) (Unsigned))
                                 (map (lambda (each) (overflowed (● each grad))) trained)))
             (unscaled
              (map (lambda (each) (Trained-grad-set each (* (● each grad) inverse))) trained))
             (kept (lambda (u) (Pair (● u first) (where skipped (● u first) (● u second))))))
        (new Scaled-Updates
          (updates (append (map kept (adam-updates prefix settings unscaled))
                           (scale-updates scaling skipped)))
          (skipped skipped)
          (scale scale))))

    ;; The exponent and the count of good steps after this one: on an
    ;; overflow, one less and none; on the `interval`th good step, one more
    ;; and none; otherwise the same, and one more.
    (define (scale-updates (scaling Loss-Scaling) (skipped View)) (→ (List (Pair View View)))
      (let* ((e (scale-exponent scaling))
             (good (good-steps scaling))
             (counted (+ good (scalar 1.0)))
             (grown (greater-equal counted (scalar (i64->f64 (● scaling interval))))))
        (list (Pair e (where skipped (- e (scalar 1.0)) (+ e grown)))
              (Pair good (where skipped (scalar 0.0) (where grown (scalar 0.0) counted))))))

    ;; ---- Evaluation on the CPU ----

    ;; Evaluating a tensor graph on the CPU: the executable specification of
    ;; each kind of node, which the GPU's kernels are tested against and which
    ;; checks gradients by finite differences without a device. Every port is
    ;; an array of F64, row-major; an F32 result is rounded to single
    ;; precision and a U32 or I32 one wrapped to 32 bits, as the GPU computes
    ;; them. A custom node has no CPU form, so a graph with one is not
    ;; evaluated here.
    ;;
    ;;   (evaluate (list loss) inputs)   ; inputs: each param's array, by name

    ;; ---- Evaluating ----

    ;; Each root's elements, in order, given each param's by name.

    (define (evaluate (roots (List View)) (inputs (Table (Array F64)))) (→ (List (Array F64)))
      (let ((ports (fold-left (lambda (ports n) (evaluated n ports inputs))
                              (empty-table)
                              (one-param-a-name (toposort roots)))))
        (map (lambda (root)
               (array-generate (element-count root)
                               (lambda (i) (element ports root (unflatten i (shape-of root))))))
             roots)))

    ;; The ports with this node's added, each by node key and port.

    (define (evaluated (n Node) (ports (Table (Array F64))) (inputs (Table (Array F64))))
      (→ (Table (Array F64)))
      (fold-left (lambda (ports pair)
                   (table-set ports (port-key n (● (● pair first) name)) (● pair second)))
                 ports
                 (zip (● n ports) (computed n ports inputs))))

    ;; Element `index` of a view, read through its accessor.
    (define (element (ports (Table (Array F64))) (view View) (index (List I64))) (→ F64)
      (match (table-ref ports (port-key (● view node) (● view port)))
        ((Some values)
         (array-ref values
                    (fold-left +
                               (● view accessor offset)
                               (map (lambda (pair) (* (● pair first) (● pair second)))
                                    (zip index (● view accessor pitch))))))
        ((None) (panic "eval: a port read before its node"))))

    ;; Flat index i as an index into `shape`, row-major.
    (define (unflatten (i I64) (shape (List I64))) (→ (List I64))
      (map (lambda (pair) (remainder (quotient i (● pair second)) (● pair first)))
           (zip shape (contiguous-pitch shape))))

    (define (dense-of (n Node) (port String) (f (Fn (List I64) → F64))) (→ (Array F64))
      (let ((shape (● (port-of n port) shape)))
        (array-generate (product shape) (lambda (i) (f (unflatten i shape))))))

    ;; ---- Kinds ----

    ;; Each port's values, in the node's port order.

    (define (computed (n Node) (ports (Table (Array F64))) (inputs (Table (Array F64))))
      (→ (List (Array F64)))
      (let ((arg (lambda (k) (list-ref (● n args) k)))
            (out (● (car-of (● n ports)) etype)))
        (match (● n kind)
          ((Param name) (list (input-of inputs name (car-of (● n ports)))))
          ((Constant _ data) (list (bytes->values data out)))
          ((Fill value) (list (dense-of n default-port (lambda (_) (rounded-to out value)))))
          ((Map bodies)
           (map-indexed (lambda (k body)
                          (dense-of n
                                    (map-port-name k)
                                    (lambda (index) (mapped-at body ports (● n args) index))))
                        bodies))
          ((Reduce op span body)
           (list (dense-of n
                           default-port
                           (lambda (index) (reduced-at ports op span body (● n args) index)))))
          ((Place accessor)
           (list (placed ports (arg 0) accessor (product (● (car-of (● n ports)) shape)))))
          ((Gather)
           (list (dense-of n default-port
                           (lambda (index)
                             (element ports (arg 0)
                                      (Cons (f64->i64 (element ports (arg 1) (list (car-of index))))
                                            (cdr-of index)))))))
          ((Scatter-Add _)
           (list
            (dense-of n
                      default-port
                      (lambda (index) (scattered-value ports (arg 0) (arg 1) index)))))
          ((Concat axis)
           (list
            (dense-of n default-port (lambda (index) (joined-value ports (● n args) axis index)))))
          ((Sort bits) (sorted ports (arg 0) (arg 1) (sort-count ports n) bits))
          ((Prefix-Sum) (list (scanned ports (arg 0))))
          ((Compact) (compacted ports (arg 0)))
          ((Matrix-Product)
           (list (dense-of n
                           default-port
                           (lambda (index) (product-at ports (arg 0) (arg 1) out index)))))
          ((Custom-Kind c)
           (panic (string-append "eval: custom node " (● c name) " has no CPU form"))))))

    (define (input-of (inputs (Table (Array F64))) (name String) (port Port)) (→ (Array F64))
      (match (table-ref inputs name)
        ((Some values)
         (unless (= (array-length values) (product (● port shape)))
           (panic (string-append "eval: wrong number of elements for param " name)))
         (array-map (lambda (x) (rounded-to (● port etype) x)) values))
        ((None) (panic (string-append "eval: no input for param " name)))))

    (define (car-of (items (List T))) (→ T) (∀ (T))
      (match items
        ((Cons item _) item)
        ((Nil) (panic "eval: empty list"))))

    (define (cdr-of (items (List T))) (→ (List T)) (∀ (T))
      (match items
        ((Cons _ rest) rest)
        ((Nil) (Nil))))

    ;; A reduction's body at each element of the span that follows
    ;; `index`, combined.
    (define (reduced-at (ports (Table (Array F64)))
                        (op Reduction)
                        (span (List I64))
                        (body Expr)
                        (args (List View))
                        (index (List I64)))
      (→ F64)
      (let ((values (map (lambda (j)
                           (car-of (body-at body ports args (append index (unflatten j span)))))
                         (iota (product span)))))
        (folded op (expr-etype body) values)))

    ;; Row `index[0]` gathers every source row whose index names it.
    (define (scattered-value (ports (Table (Array F64)))
                             (source View)
                             (indices View)
                             (index (List I64)))
      (→ F64)
      (fold-left (lambda (sum i)
                   (if (= (f64->i64 (element ports indices (list i))) (car-of index))
                       (rounded-to (etype-of source)
                                   (+ sum (element ports source (Cons i (cdr-of index)))))
                       sum))
                 0.0
                 (iota (car-of (shape-of source)))))

    ;; The argument whose span of `axis` holds the index, at the index
    ;; within its span.
    (define (joined-value (ports (Table (Array F64)))
                          (args (List View))
                          (axis I64)
                          (index (List I64)))
      (→ F64)
      (let ((at (list-ref index axis)))
        (match args
          ((Cons a rest)
           (let ((size (list-ref (shape-of a) axis)))
             (if (< at size)
                 (element ports a index)
                 (joined-value ports
                               rest
                               axis
                               (map-indexed (lambda (k i) (if (= k axis) (- i size) i)) index)))))
          ((Nil) (panic "eval: an index past a concat")))))

    ;; The first `count` pairs in order of their keys' low bits, equal keys
    ;; in their order, and the rest as they are.
    (define (sorted (ports (Table (Array F64))) (keys View) (values View) (count I64) (bits I64))
      (→ (List (Array F64)))
      (let* ((low (lambda (key)
                    (if (= bits 32) key (i64->f64 (remainder (f64->i64 key) (expt-i 2 bits))))))
             (pair-at (lambda (i)
                        (Pair (element ports keys (unflatten i (shape-of keys)))
                              (element ports values (unflatten i (shape-of values))))))
             (all (iota (element-count keys)))
             (pairs (append (list-sort (lambda (a b) (< (low (● a first)) (low (● b first))))
                                       (map pair-at (take all count)))
                            (map pair-at (list-tail all count)))))
        (list (list->array (map (lambda (pair) (● pair first)) pairs))
              (list->array (map (lambda (pair) (● pair second)) pairs)))))

    ;; How many pairs a sort sorts: as many as its count, at most all.
    (define (sort-count (ports (Table (Array F64))) (n Node)) (→ I64)
      (let ((all (element-count (list-ref (● n args) 0))))
        (match (list-tail (● n args) 2)
          ((Cons count _)
           (min all (f64->i64 (element ports count (map (lambda (_) 0) (shape-of count))))))
          ((Nil) all))))

    ;; Zeros, with each element of `g` at its address under `accessor`.
    (define (placed (ports (Table (Array F64))) (g View) (accessor Accessor) (count I64))
      (→ (Array F64))
      (let ((out (make-array count 0.0)))
        (for-each (lambda (i)
                    (let ((index (unflatten i (shape-of g))))
                      (array-set! out
                                  (fold-left + (● accessor offset)
                                             (map
                                              (lambda (pair)
                                                (* (● pair first)
                                                   (● pair second)))
                                              (zip index
                                                   (● accessor pitch))))
                                  (element ports g index))))
                  (iota (element-count g)))
        out))

    (define (expt-i (base I64) (power I64)) (→ I64)
      (if (= power 0) 1 (* base (expt-i base (- power 1)))))

    (define (scanned (ports (Table (Array F64))) (a View)) (→ (Array F64))
      (list->array (reverse (● (fold-left (lambda (state i)
                                            (Pair (Cons (● state second) (● state first))
                                                  (rounded-to (Unsigned)
                                                              (+ (● state second)
                                                                 (element ports
                                                                   a
                                                                   (unflatten i (shape-of a)))))))
                                          (Pair (Nil) 0.0)
                                          (iota (element-count a)))
                               first))))

    ;; The rows whose flag is not 0: their indices, then 0; 1 below their
    ;; count and 0 from it; and the count.
    (define (compacted (ports (Table (Array F64))) (flags View)) (→ (List (Array F64)))
      (let* ((rows (element-count flags))
             (kept (list->array (filter (lambda (i) (not (= (element ports flags (list i)) 0.0)))
                                        (iota rows))))
             (count (array-length kept)))
        (list (array-generate rows
                              (lambda (i) (if (< i count) (i64->f64 (array-ref kept i)) 0.0)))
              (array-generate rows (lambda (i) (if (< i count) 1.0 0.0)))
              (list->array (list (i64->f64 count))))))

    ;; ---- Elements ----

    ;; Element `index` of a map's port: its body's tile at the port's
    ;; leading axes, at its place in the tile.
    (define (mapped-at (body Expr)
                       (ports (Table (Array F64)))
                       (args (List View))
                       (index (List I64)))
      (→ F64)
      (let* ((tile (expr-tile body)) (lead (- (length index) (length tile))))
        (list-ref (body-at body ports args (take index lead))
                  (fold-left + 0
                             (map (lambda (pair) (* (● pair first) (● pair second)))
                                  (zip (list-drop index lead) (contiguous-pitch tile)))))))

    ;; A body's tile at one index of its leading axes, row-major: each
    ;; load its argument's elements there, and each operation's values
    ;; rounded to its type, as the GPU rounds each.
    (define (body-at (e Expr) (ports (Table (Array F64))) (args (List View)) (index (List I64)))
      (→ (List F64))
      (match e
        ((Load k _ tile)
         (map (lambda (t) (element ports (list-ref args k) (append index t))) (tile-indices tile)))
        ((Literal value etype) (list (rounded-to etype value)))
        ((Apply op operands etype tile)
         (tiled op operands etype tile (map (lambda (o) (body-at o ports args index)) operands)))))

    ;; An operation's tile from its operands': a tile's own operations
    ;; rearrange or combine their operands' elements; any other applies to
    ;; each element, a value standing for every element.
    (define (tiled (op Op)
                   (operands (List Expr))
                   (to Etype)
                   (tile (List I64))
                   (values (List (List F64))))
      (→ (List F64))
      (let ((from (expr-etype (car-of operands)))
            (at (lambda (xs j) (if (null? (cdr-of xs)) (car-of xs) (list-ref xs j)))))
        (match op
          ((Pack) (concatenate values))
          ((Pick indices) (map (lambda (j) (list-ref (car-of values) j)) indices))
          ((Halves)
           (concatenate (map (lambda (value)
                               (let ((word (f64->i64 value)))
                                 (list (half-value (i64-and word 65535))
                                       (half-value
                                        (i64-and (i64-shift-right/logical word 16) 65535)))))
                             (car-of values))))
          ((Product)
           (multiplied-value to
                             (car-of values)
                             (list-ref values 1)
                             (expr-tile (list-ref operands 1))))
          ((Fold combining) (list (folded combining to (car-of values))))
          (_ (map (lambda (j) (operated op from to (map (lambda (xs) (at xs j)) values)))
                  (iota (product tile)))))))

    ;; Each element of a's tile, (m, k) or a row of k, by b's, (k, c): its
    ;; products summed in order, each product and sum rounded, as a kernel
    ;; computes them.
    (define (multiplied-value (etype Etype) (a (List F64)) (b (List F64)) (tb (List I64)))
      (→ (List F64))
      (let ((k (list-ref tb 0)) (c (list-ref tb 1)))
        (map (lambda (at)
               (folded (Sum)
                       etype
                       (map (lambda (j)
                              (rounded-to etype
                                          (* (list-ref a (+ (* (quotient at c) k) j))
                                             (list-ref b (+ (* j c) (remainder at c))))))
                            (iota k))))
             (iota (* (quotient (length a) k) c)))))

    ;; Values combined in order, each step rounded.
    (define (folded (op Reduction) (etype Etype) (xs (List F64))) (→ F64)
      (fold-left (lambda (acc x)
                   (rounded-to etype
                               (match op
                                 ((Sum) (+ acc x))
                                 ((Largest) (max acc x))
                                 ((Smallest) (min acc x)))))
                 (car-of xs)
                 (cdr-of xs)))

    ;; An operation on its operands' values, of type `from`, answering
    ;; type `to`.

    (define (operated (op Op) (from Etype) (to Etype) (xs (List F64))) (→ F64)
      (let ((a (car-of xs))
            (b (if (null? (cdr-of xs)) 0.0 (car-of (cdr-of xs))))
            (float (floating? from)))
        (rounded-to to
                    (match op
                      ((Neg) (negate a))
                      ((Exp) (math:exp a))
                      ((Sigmoid)
                       (let ((z (math:exp (negate (abs a)))))
                         (/ (if (< a 0.0) z 1.0) (+ 1.0 z))))
                      ((Tanh) (tanh-value a))
                      ((Erf) (erf-value a))
                      ((Log) (math:log a))
                      ((Sqrt) (sqrt a))
                      ((Sin) (math:sin a))
                      ((Cos) (math:cos a))
                      ((Abs) (abs a))
                      ((Floor) (floor a))
                      ((Round) (round a))
                      ((Sign) (cond ((> a 0.0) 1.0) ((< a 0.0) -1.0) (else 0.0)))
                      ((Add) (+ a b))
                      ((Sub) (- a b))
                      ((Mul) (* a b))
                      ((Div) (divided float a b))
                      ((Pow) (expt a b))
                      ((Max) (max a b))
                      ((Min) (min a b))
                      ((Less) (truth (< a b)))
                      ((Less-Equal) (truth (<= a b)))
                      ((Greater) (truth (> a b)))
                      ((Greater-Equal) (truth (>= a b)))
                      ((Equal) (truth (= a b)))
                      ((Not-Equal) (truth (not (= a b))))
                      ((Bit-And) (i64->f64 (i64-and (f64->i64 a) (f64->i64 b))))
                      ((Bit-Or) (i64->f64 (i64-or (f64->i64 a) (f64->i64 b))))
                      ((Bit-Xor) (i64->f64 (i64-xor (f64->i64 a) (f64->i64 b))))
                      ((Shift-Left) (i64->f64 (i64-shift-left (f64->i64 a) (shift-amount b))))
                      ((Shift-Right) (i64->f64 (i64-shift-right (f64->i64 a) (shift-amount b))))
                      ((Select) (if (= a 0.0) (list-ref xs 2) b))
                      ((Convert _) (converted from to a))
                      ((Bitcast _) (bitcast-value from to a))
                      (_ (panic "eval: a tile's own operation applied to each element"))))))

    (define (truth (value Bool)) (→ F64) (if value 1.0 0.0))

    ;; A shift's amount as WGSL takes it: its low five bits.
    (define (shift-amount (b F64)) (→ I64) (i64-and (f64->i64 b) 31))

    ;; A quotient as WGSL's: an integer one rounds toward zero, and by zero
    ;; answers the dividend.
    (define (divided (float Bool) (a F64) (b F64)) (→ F64)
      (cond (float (/ a b))
            ((= b 0.0) a)
            (else (i64->f64 (quotient (f64->i64 a) (f64->i64 b))))))

    ;; A conversion as WGSL's: a float to an integer rounds toward zero and
    ;; saturates at the type's bounds that a float holds, NaN at 0; an
    ;; integer to another wraps, and any value to a float rounds
    ;; (`rounded-to`).
    (define (converted (from Etype) (to Etype) (a F64)) (→ F64)
      (cond ((floating? to) a)
            ((not (floating? from)) a)
            ((not (= a a)) 0.0)
            (else (match to
                    ((Unsigned) (max 0.0 (min 4294967040.0 (truncate a))))
                    (_ (max -2147483648.0 (min 2147483520.0 (truncate a))))))))

    ;; tanh x, from e^(2|x|): 1 within single precision past 20, and x
    ;; itself within it below 10^-6, where e^(2|x|) - 1 would cancel.
    (define (tanh-value (x F64)) (→ F64)
      (let ((m (abs x)) (sign (if (< x 0.0) -1.0 1.0)))
        (cond ((not (= x x)) x)
              ((< m 1e-6) x)
              ((> m 20.0) sign)
              (else (let ((e (math:exp (* 2.0 m)))) (* sign (/ (- e 1.0) (+ e 1.0))))))))

    ;; erf x as 2/sqrt(pi) e^(-x^2) times the sum over n of
    ;; 2^n x^(2n+1) / (1 3 5 ... (2n+1)), whose terms are all of x's sign,
    ;; so nothing cancels; past 6, erf is 1 within double precision.
    (define (erf-value (x F64)) (→ F64)
      (cond ((not (= x x)) x)
            ((> (abs x) 6.0) (if (< x 0.0) -1.0 1.0))
            (else (* two-over-root-pi (* (math:exp (negate (* x x))) (erf-series x))))))

    (define (erf-series (x F64)) (→ F64)
      (let loop ((n 0) (term x) (total x))
        (let ((next (/ (* term (* 2.0 (* x x))) (i64->f64 (+ (* 2 n) 3)))))
          (if (<= (abs next) (* 1e-17 (abs total)))
              total
              (loop (+ n 1) next (+ total next))))))

    ;; Element (..., i, j) of a's matrix product by b: the sum over k of
    ;; a's (..., i, k) times b's (..., k, j), summed exactly and rounded to
    ;; the product's type once.
    (define (product-at (ports (Table (Array F64)))
                        (a View)
                        (b View)
                        (etype Etype)
                        (index (List I64)))
      (→ F64)
      (let* ((n (length index))
             (lead (take index (- n 2)))
             (i (list-ref index (- n 2)))
             (j (list-ref index (- n 1)))
             (k (list-ref (shape-of a) (- n 1))))
        (rounded-to etype
                    (fold-left (lambda (total kk)
                                 (+ total
                                    (* (element ports a (append lead (list i kk)))
                                       (element ports b (append lead (list kk j))))))
                               0.0
                               (iota k)))))

    ;; A value as its type holds it: a float rounded to single precision or
    ;; to the nearest half, past 65504 an infinity, through single
    ;; precision as the device rounds a float; an integer wrapped to 32
    ;; bits.
    (define (rounded-to (etype Etype) (value F64)) (→ F64)
      (match etype
        ((Float) (f32->f64 (f64->f32 value)))
        ((Half) (half-value (half-bits (f64->f32 value))))
        ((Unsigned) (i64->f64 (modulo (f64->i64 value) 4294967296)))
        ((Signed) (i64->f64 (- (modulo (+ (f64->i64 value) 2147483648) 4294967296) 2147483648)))))

    ;; The same 32 bits read as another type.
    (define (bitcast-value (from Etype) (to Etype) (value F64)) (→ F64)
      (let ((bits (match from
                    ((Float) (i32->i64 (f32->bits (f64->f32 value))))
                    (_ (f64->i64 value)))))
        (match to
          ((Float)
           (f32->f64 (bits->f32 (i64->i32 (- (modulo (+ bits 2147483648) 4294967296) 2147483648)))))
          (_ (rounded-to to (i64->f64 bits))))))

    ;; ---- Bytes ----

    ;; Elements as a buffer holds them, little-endian: a half in two
    ;; bytes, any other in a word of four.

    (define (bytes->values (data Bytes) (etype Etype)) (→ (Array F64))
      (let ((width (etype-bytes etype)))
        (array-generate (quotient (array-length data) width)
                        (lambda (i)
                          (bits-value etype
                                      (fold-left (lambda (bits k)
                                                   (+ (* bits 256)
                                                      (i32->i64 (u8->i32 (array-ref data
                                                                                    (+ (* width i)
                                                                                       k))))))
                                                 0
                                                 (reverse (iota width))))))))

    (define (values->bytes (values (Array F64)) (etype Etype)) (→ Bytes)
      (let ((width (etype-bytes etype)))
        (array-generate (* width (array-length values))
                        (lambda (b)
                          (let ((bits (value-bits etype (array-ref values (quotient b width)))))
                            (i32->u8 (i64->i32 (remainder (quotient bits
                                                                    (expt-i 256
                                                                            (remainder b width)))
                                                          256))))))))

    ;; An element's bits, unsigned, and the element of those bits.

    (define (value-bits (etype Etype) (value F64)) (→ I64)
      (match etype
        ((Half) (half-bits (f64->f32 value)))
        (_ (f64->i64 (bitcast-value etype (Unsigned) value)))))

    (define (bits-value (etype Etype) (bits I64)) (→ F64)
      (match etype
        ((Half) (half-value bits))
        (_ (bitcast-value (Unsigned) etype (i64->f64 bits)))))

    ))

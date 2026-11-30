;; Tensors as a graph, built lazily and lowered explicitly, in the shape of
;; Resin's DSL: a program composes nodes, each writing one dense buffer a
;; port, and works with views of those ports. Symbolic passes rewrite the
;; graph: (snail shell tensor grad) builds the gradient as more nodes, and
;; (snail shell tensor adam) builds an optimizer's update the same way.
;; (snail shell tensor lower) lowers the nodes a program asks for to
;; buffers and WebGPU dispatches the caller owns, once, to run as often as
;; it likes; (snail shell tensor eval) evaluates the same graph on the CPU,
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
(define-library (snail shell tensor)
  (export
   Etype
   Float
   Unsigned
   Signed
   etype-wgsl
   same-etype?
   finite-in?
   Accessor
   dense-accessor
   contiguous-pitch
   product
   Port
   Op
   Neg
   Exp
   Sigmoid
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
   Half-Round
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
   half-round
   reduced
   reduce
   sum
   sum-all
   mean
   amax
   amin
   matmul
   matmul/f16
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
   toposort)
  (import
   (snail core base)
   (snail core table))
  (begin

    ;; ---- Element types ----

    (enum Etype
      (Float)
      (Unsigned)
      (Signed))

    (define (etype-wgsl (etype Etype)) (→ String)
      (match etype
        ((Float) "f32")
        ((Unsigned) "u32")
        ((Signed) "i32")))

    (define (same-etype? (a Etype) (b Etype)) (→ Bool)
      (= (etype-wgsl a) (etype-wgsl b)))

    ;; Whether a value is one a literal of the type can hold: a float
    ;; finite in single precision, since WGSL has no literal for an
    ;; infinity or NaN and may assume none arise; any integer, wrapped.
    (define (finite-in? (etype Etype) (value F64)) (→ Bool)
      (match etype
        ((Float) (let ((single (f32->f64 (f64->f32 value))))
                   (and (= single single) (< (abs single) (/ 1.0 0.0)))))
        (_ #t)))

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
    ;; tie to the even one, as WGSL's `round` does; `Half-Round` rounds a
    ;; float to the nearest binary16, a tie to the even one, and keeps it a
    ;; float, saturating at 65504, the largest binary16. A comparison answers 1
    ;; or 0 in its operands' type; `Select` takes a condition, then the value where it is not 0,
    ;; then the value where it is. The last five are of tiles: `Pack` joins
    ;; its operands' elements, in order, into one tile; `Pick` takes its
    ;; operand's elements at the given places, counted row-major, so it
    ;; transposes, reshapes and selects; `Halves` reads each u32 of its
    ;; operand as the two binary16 floats it holds, low half first, as WGSL's
    ;; `unpack2x16float` does, so m words are 2m floats; `Product` multiplies a tile of (m, k), or a
    ;; row of k, by one of (k, c); `Fold` combines all of its operand's
    ;; elements into one.
    (enum Op
      (Neg)
      (Exp)
      (Sigmoid)
      (Log)
      (Sqrt)
      (Sin)
      (Cos)
      (Abs)
      (Floor)
      (Round)
      (Half-Round)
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
        ((Log) "log")
        ((Sqrt) "sqrt")
        ((Sin) "sin")
        ((Cos) "cos")
        ((Abs) "abs")
        ((Floor) "floor")
        ((Round) "round")
        ((Half-Round) "half")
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
                                   ", which f32 cannot hold"))))
        (_ #t)))

    (define (tile-words (tile (List I64))) (→ String)
      (if (null? tile) "a value" (string-append "a tile " (string-join (map repr tile) "x"))))

    (define (expr-words (e Expr)) (→ String)
      (string-append (tile-words (expr-tile e)) " of " (etype-wgsl (expr-etype e))))

    ;; Whether an operation's operands are of types WGSL takes, and its
    ;; type the one they make (`result-etype`): floats alone for the
    ;; transcendental operations, `floor`, `round` and `pow`; integers alone
    ;; for the bit operations; no u32 for `sign`; u32 words for `halves`;
    ;; and the operands an operation combines of one type.
    (define (etypes-fit? (op Op) (types (List Etype)) (etype Etype)) (→ Bool)
      (let* ((float (same-etype? (list-ref types 0) (Float)))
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
               ((Log) float)
               ((Sqrt) float)
               ((Sin) float)
               ((Cos) float)
               ((Abs) #t)
               ((Floor) float)
               ((Round) float)
               ((Half-Round) float)
               ((Sign) (not unsigned))
               ((Pow) (and float (combined)))
               ((Bit-And) (and (not float) (combined)))
               ((Bit-Or) (and (not float) (combined)))
               ((Bit-Xor) (and (not float) (combined)))
               ((Shift-Left) (not float))
               ((Shift-Right) (not float))
               ((Select) (alike (list 1 2)))
               ((Convert _) #t)
               ((Bitcast _) #t)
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
    ;; k), by its second, (..., k, c), in floats, each rounded to binary16
    ;; first when `half` (Matrices).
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
      (Matrix-Product ((half Bool)))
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
        ((Matrix-Product half) (if half "matrix-product f16" "matrix-product"))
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
      (unless (= (array-length data) (* 4 (product shape)))
        (panic (string-append "tensor: constant " name " needs four bytes an element")))
      (single (Constant name (array-copy data)) (Nil) shape etype))

    (define (fill (value F64) (shape (List I64)) (etype Etype)) (→ View)
      (unless (finite-in? etype value)
        (panic (string-append "tensor: a fill of " (f64->string value) ", which f32 cannot hold")))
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
    (define (half-round (a View)) (→ View) (unary (Half-Round) a))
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
    ;; axes, so the operand is seen with the reduced ones last.
    (define (reduce (op Reduction) (a View) (indices (List I64))) (→ View)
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

    (define (mean (a View)) (→ View)
      (let ((n (element-count a)))
        (if (= n 0)
            (match (etype-of a)
              ;; Store the f32 quiet NaN directly: WGSL rejects a constant 0/0.
              ((Float) (constant "empty mean" (Nil) (Float) #u8(0 0 192 127)))
              (_ (panic "tensor: an empty integer mean is undefined")))
            (/ (sum-all a) (fill (i64->f64 n) (Nil) (etype-of a))))))

    ;; ---- Matrices ----

    ;; (..., m, k) by (..., k, c), their leading axes broadcast together and
    ;; the types one: at each (..., m, c), the sum over k of a's row times
    ;; b's column. A product over k of at most 16, into rows of at most
    ;; 16, is a map of tiles, which kernels reading it can take in; one of
    ;; floats into at least 32 rows and 32 columns is a matrix product
    ;; node, which the lowering computes a block at a time; any other is a
    ;; reduction of the products.
    (define (matmul (a View) (b View)) (→ View)
      (multiplied a b #f))

    ;; The product of a and b with each element rounded to binary16 first
    ;; (`half-round`) and the products summed in floats: what tensor cores
    ;; compute from halves, and on any device the same products, summed in
    ;; another order. A large one is lowered on the device's cooperative
    ;; matrices where it has them; a small one is the product of the
    ;; rounded operands.
    (define (matmul/f16 (a View) (b View)) (→ View)
      (unless (and (same-etype? (etype-of a) (Float)) (same-etype? (etype-of b) (Float)))
        (panic "tensor: matmul/f16 multiplies floats"))
      (multiplied a b #t))

    (define (multiplied (a View) (b View) (half Bool)) (→ View)
      (let ((na (- (rank a) 2)) (nb (- (rank b) 2)) (sa (shape-of a)) (sb (shape-of b)))
        (unless (and (>= na 0)
                     (>= nb 0)
                     (= (list-ref sa (+ na 1)) (list-ref sb nb))
                     (same-etype? (etype-of a) (etype-of b)))
          (panic "tensor: matmul needs (..., m, k) and (..., k, c) of one type"))
        (let* ((batch (broadcast-shape (take sa na) (take sb nb)))
               (left (broadcast-to a (append batch (list-drop sa na))))
               (right (broadcast-to b (append batch (list-drop sb nb))))
               (m (list-ref sa na))
               (k (list-ref sb nb))
               (c (list-ref sb (+ nb 1))))
          (cond ((or (= (element-count left) 0) (= c 0))
                 (fill 0.0 (append batch (list m c)) (etype-of a)))
                ((and (>= m 32) (>= c 32) (same-etype? (etype-of a) (Float)))
                 (single (Matrix-Product half)
                         (list left right)
                         (append batch (list m c))
                         (Float)))
                (half (multiplied (half-round a) (half-round b) #f))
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
    ;; an index a row.
    (define (scatter-add (source View) (indices View) (rows I64)) (→ View)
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

    (define (visit (seen (Pair (List Node) (Table Bool))) (view View))
      (→ (Pair (List Node) (Table Bool)))
      (let ((n (● view node)))
        (if (table-contains? (● seen second) (● n key))
            seen
            (let ((after (fold-left visit
                                    (Pair (● seen first) (table-set (● seen second) (● n key) #t))
                                    (● n args))))
              (Pair (Cons n (● after first)) (● after second))))))

    ))

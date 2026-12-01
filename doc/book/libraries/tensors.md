# Tensors

A GPU tensor library in the shape of [Resin](https://github.com/tsnl/resin)'s:
a program builds a lazy graph of nodes, rewrites it symbolically for
gradients and optimizer steps, fuses it, and lowers it explicitly to plain
WebGPU objects the caller owns, which run as often as a training loop likes,
on the page or on Node. Splat training is its main user
([tensors and training](../graphics/tensors.md)).

Two libraries hold it: the graph, with its gradients, Adam's update and
the evaluator on the CPU, and its lowering to the GPU, with fusing. A
program uses them in this order:

```scheme
(let* ((loss ...)                                    ; (snail shell tensor)
       (dw (list-ref (grad loss (list w)) 0))
       (updates (adam-updates "adam" (adam 0.9 0.999 1e-15)
                              (list (new Trained (param w) (grad dw) (rate (scalar 0.01))))))
       (fused (fuse-program (list loss) updates))     ; (snail shell tensor lower)
       (program (lower gpu "fit" (● fused first) (● fused second))))
  (run-program gpu program))
```

## `(snail shell tensor)`

Nodes, ports and views, and the operations that build them. A node computes
one dense buffer for each of its ports, and a program works with `View`s:
an accessor over a port, an offset, a shape and a pitch for each axis, in
elements. So `narrow`, `transpose`, `permute`, `squeeze`, `unsqueeze` and
`broadcast-to` make no node, and a pitch of 0 repeats an element. `View` is
an instance of `Num` and `Fractional`, so `(+ a b)` and `(sqrt v)` build
nodes, broadcasting as NumPy does.

Axes count from zero. A negative axis counts from the end, so `-1` is
the last. For rank `r`, the valid range is `-r` through `r - 1`.
`unsqueeze` and `stack` insert an axis, so their range is `-(r + 1)`
through `r`. An out-of-range axis raises an error giving the index and
the valid range. Reductions and permutations reject repeated axes.

`matmul` broadcasts the leading axes of both matrices. It accepts
`(..., m, k)` and `(..., k, n)` of one type and returns `(..., m, n)` in
their shared batch shape. A product of halves multiplies them exactly and
sums in floats, rounding each sum to a half once: what tensor cores compute.
On a device with cooperative matrices of halves a large one runs on them,
and anywhere else as a product of floats of the same values, so the two
differ only in the order of the sums
([Matrix products](../graphics/tensors.md#matrix-products)). A contraction
or sum over zero elements gives zero. The mean of an empty floating-point
tensor is NaN.

### Halves

An element is an `Etype`: `Float` (f32), `Half` (f16, binary16), or a
32-bit integer, `Unsigned` or `Signed`. Nothing converts between types but
a `convert` in the graph, so a program in halves says where it widens: no
operation casts its operands on its own. Converting a float to a half
rounds to the nearest, a tie to the even one, and a value past 65504 is an
infinity of its sign, as the device's conversion makes it, so a gradient too
large for halves shows up as one ([loss scaling](#loss-scaling)). Halves compute in halves, and the library's
own sums of them widen explicitly: `sum`, `mean`, `scatter-add` and a small
`matmul` convert each half to a float and the total back once, so a sum of
4,096 ones is 4,096, not the 2,048 a half accumulator stops at. A half
takes two bytes in a buffer; `write-param`, `read-param` and `read-sink`
move its elements' bytes, and lowering pads an odd count to a whole word.

A graph of halves is built and evaluated on the CPU anywhere. Lowering one
panics on a device without WGSL's `f16` (the `shader-f16` feature), which
Node's device has on most GPUs, and on lavapipe, CI's; a page has it where
its browser exposes it. Gradients of halves are halves, converted back where the graph
converted: a param trained in halves is an f32 param converted where it is
used, and Adam updates the f32 one (`adam-updates` refuses any other).

- **Leaves**: `param` (a buffer the host writes, by name), `constant`,
  `fill`, `scalar`, `zeros-like`, `ones-like`. A float fill is finite in
  its precision, since WGSL has no literal for an infinity. A name is
  one param: two of one name in other shapes or types are refused.
- **Maps and reductions**: the elementwise operations (`exp`, `log`,
  `sigmoid`, `tanh`, `erf`, `where`, `maximum`, comparisons, `convert`,
  `bitcast` between types of one width, …; `halves` reads each u32 of a
  row as the two f16s it holds, as floats; `sin` and `cos` are as WGSL's,
  to 2^-11 within [-π, π] and less beyond it, where the evaluator is
  exact), `sum`, `sum-all`, `mean`, `amax`, `amin` and `matmul`; `mapped` and
  `reduced` take an `Expr` body directly, and `mapped-ports` a map of
  several bodies, one kernel writing a port for each, as fusing also
  makes them. A body is refused where an operation's operands, tile or
  types do not fit it, as a square root of u32s, since lowering trusts
  what an operation states and WGSL refuses the rest.
- **Data movement**: `copy`, `reshape`, `gather`, `scatter-add`, `concat`,
  `stack` and `place`. Row indices are `u32`, read in order whatever
  their shape: a column of a wider view gathers without a copy.
- **Sorts and scans**: `sort-pairs`, `sort-first-pairs` (only as many pairs
  as a one-element `u32` view says, the rest unspecified) and
  `exclusive-scan`, all of `u32`; a sort by floats bitcasts them.
- **Filters**: `filter-rows` keeps the rows whose value is not 0, as a
  `Filtered`: their indices packed to the front and 0 past them (`ids`),
  1 for each row below their count and 0 from it (`live`), and the count,
  one `u32` on the device. `kept-rows` takes a view's kept rows by them,
  0 past the count.
- **Custom kernels**: `custom` runs WGSL a library writes, with its own
  adjoint, on ports the lowering zeroes first.

A node is known by its key, a hash of what it computes: its kind, its
parameters, and its arguments' keys and accessors. Building the same
computation twice builds the same node, so a graph shares its common parts,
and a custom node's adjoint can rebuild its forward node and get the same
one back ([graphs and views](../graphics/tensors.md#graphs-and-views)).

### Gradients

`(grad loss views)` builds the gradient of a floating-point scalar.
Each requested view reads its port's accumulated gradient through its
own accessor. For example, if a scalar parameter occurs three times
through a broadcast in a sum, its gradient is three. `grad` walks the nodes
the loss depends on from last to first, and each kind of node hands each argument
its share of its ports' gradients: a map back through each of its bodies,
a reduction over its span, a custom node by its own adjoint. A port that
nothing the loss depends on reads has no gradient, and adds nothing.

A matrix product hands back two matrix products. Scalar operations can
reuse their output, as `sigmoid` does for its derivative `y * (1 - y)` and
`tanh` for `1 - y^2`; `erf`'s is `2/sqrt(pi) e^(-x^2)`. A conversion
between floats hands back the gradient converted to its operand's type,
and one to or from an integer hands back none.
Elementwise minima and maxima split the gradient equally at a tie, and
`amin` and `amax` divide it among all winners in each reduction slice.
The derivative of `x^0` with respect to `x` is zero, including at zero.
For a floating-point exponent of zero, PyTorch 2.15 gives this derivative
at zero and JAX 0.12.1 gives NaN.
A compound `mapped` body is differentiated as one expression per argument.
The splat trainer writes the harmonics' basis so, sixteen numbers a
gaussian from its direction
([gradients and Adam](../graphics/tensors.md#gradients-and-adam)).

A port's shares are gathered once every node reading it has handed one
back. A share through a view that reads the whole port comes back as a
view. Shares through views that each read a run of one axis, as the
columns of a matrix do, are joined along it with zeros between, a concat
the reading kernel takes in, the port's last axes taken as one where a
view reshapes them; anything else is placed among zeros and added.
Joining took bicycle's training step from 35.6 ms to 27.6 ms on an RTX 5090,
since placing wrote and read the whole port once a share
([gradients and Adam](../graphics/tensors.md#gradients-and-adam)).

### Adam

Adam (Kingma and Ba, 2015) as more graph. `adam-updates` builds the update
of each `Trained` param and of the two moments Adam keeps for it, as
`(param new-value)` pairs a program commits after each run. The moments and
the step count are params of the program (`moment-names`), which start at
zeros as every buffer does and which a host may write, as densification
does. A learning rate is a view, so a schedule is a param the host writes
each step. Each supplied gradient has its parameter's shape, and both are
f32, as the moments are. At step `t`,
the update divides the first moment by `1 - beta1^t` and the second by
`1 - beta2^t`. Epsilon is added to the square root of the corrected
second moment.

### Loss scaling

Dynamic loss scaling (Micikevicius et al., 2018) as more graph, for a
program whose gradients pass through halves. A half flushes anything under
2^-24 to zero, and gradients such as cross-entropy's are often that small.
`scaled-loss` multiplies the loss, in floats, by a scale `S`, so every
gradient `grad` builds from it is `S` times the true one and fits a half's
range. `scaled-adam-updates` divides each gradient by `S` in floats before
Adam's update, and gates every update, Adam's step count's too, on
`overflowed`: when any gradient holds an infinity or NaN, the step is
skipped and every param, moment and count keeps its value. The test reads
each float's exponent bits, since a device may assume no float is infinite.
A skipped step halves `S`; the `interval`th good step in a row doubles it.
Doubling and halving are exact, so `S` never rounds a gradient.

`S` is `initial` times 2^e, for a param `e` that starts at zero as every
buffer does, so a program needs no first write. `e` and the count of good
steps are f32 scalars named `PREFIX/exponent` and `PREFIX/good` after the
`Loss-Scaling`'s prefix; a host may read them, or write them to start
again. The `Scaled-Updates` a step builds holds its updates, `skipped` (a
`u32` scalar, 1 when this step was skipped, for a sink) and `scale`.

```scheme
(let* ((scaling (new Loss-Scaling (prefix "scale") (initial 65536.0) (interval 2000)))
       (grads (grad (scaled-loss scaling loss) params))
       (step (scaled-adam-updates "adam" (adam 0.9 0.999 1e-8) scaling trained)))
  (lower gpu "step" (list loss (● step skipped)) (● step updates)))
```

The check reads every gradient once more, a reduction a param, which fusing
cannot take into Adam's maps: a pass over the gradients each step.

### Evaluation on the CPU

`(evaluate sinks inputs)` evaluates the same graph on the CPU, each port an
array of `F64` rounded, wrapped or saturated as the GPU computes it
(`rounded-to`), a half rounded after each operation as the device rounds
it: the executable
specification each kind of node's kernels are tested against, and the way
gradients are checked by finite differences without a device. A custom
node has no CPU form, so a graph with one is not evaluated here.
`bytes->values` and `values->bytes` convert a port's buffer.

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/tensor.sld)

## `(snail shell tensor lower)`

`lower` turns the nodes a program's sinks and updates need into plain
WebGPU objects, once: a buffer for each port, a pipeline and bind group for
each dispatch, and their order, all in a `Program` the caller owns.
`run-program` runs it in a compute pass of its own, or `encode-steps` into
the caller's, as often as it likes; `write-param`, `read-param` and
`read-sink` move data; `release-program` lets it all go.

- **Kernels** are generated per node with every size a literal, so two
  nodes computing alike share a pipeline. A kernel naming `f16` enables
  it, and `lower` panics on a device without `shader-f16` when any port
  holds halves. WGSL has no erf: `tensor_erf` is a polynomial in single
  precision within 1.1 units in the last place, and a half's erf and power
  are computed in floats. A `Fill` argument is a literal
  too, with no buffer. A kernel WGSL refuses would leave the whole pass
  invalid, every sink reading zeros, so what builds a node refuses what
  WGSL would, and lowering refuses a buffer past the device's
  `storage-binding-size`, which WebGPU would make invalid too. A choice
  of zero, `(where condition value 0)` with one condition a row, computes its value inside an `if`, so the rows the
  condition culls skip what the value computes in that kernel: a mask.
  A kernel computes each choice once, however many places fusing copied
  it to.
  A filter packs the rows it keeps, so a choice by its `live` skips the
  rest together.
- **Buffers** return to a pool once the last node reading them has run,
  for any later port they hold, bound at its size; params, constants,
  sinks and updates keep theirs. An update that a map
  computes whole is written in place, into its param's buffer, each port
  of a map of several into its own param; the map runs after every node
  reading its param, so that it can.
- **Counts the device computes** size the work of sorts and of custom
  kernels that take them: a fixed number of workgroups loop over the work
  below the count ([lowering and running](../graphics/tensors.md#lowering-and-running)).
- **Sharing params**: `lower-with` and `given-by` lower programs that take
  turns on one set of params, as a training step and densification do, and
  `stash-params` and `unstash-params` carry them into a larger program.
  A `Given` also sets how lowering sweeps a node's candidate kernels
  (`Given-sweep-set`, `default-sweep`, `Given-candidate-set`;
  [matrix products](../graphics/tensors.md#matrix-products)).
  `profile-program` times each step alone, and `program-memory` totals the
  bytes its buffers take, by use.

### Fusing maps

`fuse-program` rewrites a program's sinks and updates into fewer nodes
computing the same values: a map whose argument another map computes takes
that map's body in place of the load, so one kernel computes both and the
producer's buffer is written only if something else reads it. A
reduction's body takes in maps the same way, so a summed product computes
its products as it sums them; nothing takes in a reduction, a gather, a
concat that is not a pack, a sort, a matrix product or a custom kernel.

Two limits shape it: a body stays within 256 distinct expressions, each
counted once however many times it is inlined, and within 65,536 counted
as a tree, which passes walk; and a kernel
within the eight storage buffers every device allows, its ports among them.
A producer read by several kernels is computed in each, so it is taken in
only where that holds no more memory, for no longer, than its own buffer
would. A producer whose port is kept anyway, such as an update's value or
a buffer a later kernel reads, is written by the map reading it whole, as
a port of its own, so Adam's three updates of a param are one kernel
([fusing](../graphics/tensors.md#fusing)).

[Source](https://github.com/tsnl/snail-scheme/blob/main/src/snail/shell/tensor/lower.sld)

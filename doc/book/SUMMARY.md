# Summary

[`snail-scheme`](index.md)

# The language

- [`snail-scheme`](snail-scheme/index.md)
  - [Terms](snail-scheme/terms.md)
  - [Types](snail-scheme/types.md)
  - [Capabilities](snail-scheme/capabilities.md)
  - [Suspension](snail-scheme/suspension.md)
  - [Values](snail-scheme/values.md)
  - [Macros and generated libraries](snail-scheme/macros.md)
  - [Notable omissions](snail-scheme/omissions.md)
  - [References](snail-scheme/references.md)
- [Tutorials](snail-scheme/tutorials/index.md)
  - [`snail-scheme` in ten minutes](snail-scheme/tutorials/tour.md)
  - [Fibonacci](snail-scheme/tutorials/fibonacci.md)
  - [Colors](snail-scheme/tutorials/colors.md)
  - [Capabilities](snail-scheme/tutorials/capabilities.md)
  - [Values and mutation](snail-scheme/tutorials/values.md)

# Building programs

- [Application model](snail-scheme/applications.md)
- [Workspaces and builds](snail-scheme/workspaces.md)
  - [Scripts and targets](snail-scheme/scripts.md)
- [Development toolchain](snail-scheme/toolchain.md)
- [Compiler architecture](snail-scheme/compilers.md)
  - [Bootstrap and self-hosting](snail-scheme/bootstrap.md)

# Libraries

- [Library reference](libraries/index.md)
  - [Core](libraries/core.md)
  - [Text and data](libraries/data.md)
  - [Tasks, files, processes and networks](libraries/system.md)
    - [HTTP protocol](snail-scheme/http.md)
  - [Pages, documents and interfaces](libraries/pages.md)
  - [The GPU](libraries/gpu.md)
  - [Rasterized graphics](libraries/rendering.md)
  - [Gaussian splats](libraries/splats.md)
  - [Rendering glTF scenes](libraries/tracing.md)
  - [Game simulation](libraries/games.md)
  - [Tensors](libraries/tensors.md)
  - [Tools](libraries/tools.md)
  - [Runtime interfaces and targets](libraries/runtime.md)
  - [Liberated Pixel Cup art](libraries/lpc.md)
  - [Datasets](libraries/datasets.md)

# Runtimes

- [Runtimes](runtimes/index.md)
  - [Task operations](runtimes/tasks.md)
  - [Driving the scheduler](runtimes/scheduling.md)
  - [Native networking and processes](runtimes/networking.md)
  - [Language contract](runtimes/contract.md)
  - [Instances, queues and shared memory](runtimes/instances.md)
  - [Continuations and parallel execution](runtimes/future.md)

# Graphics and games

- [Graphics](graphics/index.md)
  - [WebGPU design](graphics/plan.md)
  - [The forward renderer](graphics/rasterizer.md)
  - [Tensors and training](graphics/tensors.md)
  - [The retired path tracer](graphics/tracer.md)
- [Games](games/index.md)
  - [Siegework](games/siegework.md)
  - [The Last Mile](games/last-mile.md)
  - [If You’re Going That Way](games/iygtw.md)
    - [What a walking policy has to learn](games/iygtw-motion-research.md)
    - [Controller experiments](games/iygtw-experiments/index.md)
      - [One reference](games/iygtw-experiments/one.md)
      - [Ten and one hundred references](games/iygtw-experiments/panels.md)
      - [The full reference library](games/iygtw-experiments/library.md)
    - [Willowbank cycling prototype](games/willowbank.md)

# Proposals

- [Proposed typed state](snail-scheme/state.md)

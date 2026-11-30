# Siegework

**[Play Siegework](../play/siegework/)** in a browser with WebGPU. The game
saves itself in the browser and continues where you left it.

Explore a seeded map, wire an energy network across it, and destroy three
nests before their attacks destroy your hub.

{{#include ../../../src/apps/siegework/README.md:guide}}

## Reading the code

Siegework's [source](https://github.com/tsnl/snail-scheme/tree/main/src/apps/siegework)
is a tour of a complete application: seeded terrain, an energy network
derived from the buildings, a siege on a fixed schedule, a world that
changes only through orders and ticks, and a scene and HUD drawn from the
state alone.

Terrain generation and enemy routing use the same breadth-first search.
It visits one distance at a time, from every goal, and returns a distance
array for that query. Walkers and burrowers can retain different fields
for the same map. When terrain generation needs a pass through closed
ground, its search counts closed cells and stops as soon as it reaches
the requested start.

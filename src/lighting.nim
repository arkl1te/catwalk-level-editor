## Baked vertex lighting from the lights placed in the level (point, spot and
## directional lights, in lights.xml): their light, with shadows, is summed into
## every visible face corner's color, on top of an ambient color. The game shows
## those colors as the level's lighting (texture × vertex color). Corners set to
## override the lights (CornerAnim.manual) keep their own color.
##
## Faces set Emissive (Face.light) light their surroundings too: the bake puts
## a point light just in front of each of their corners (emissiveLights), which
## lights everything but the face itself.
##
## An animated light also leaves a layer on each corner it reaches
## (Face.lightAnims): the corner's color with that light at the other end of
## its animation, which Arklite plays in the game.
##
## With Bounce.passes, light also bounces off the faces (indirect light): see
## "light bouncing" below.
##
## A corner buried under a solid touching its face (a sign on a wall, a buttress)
## can't see any light, and being black would darken the whole visible face
## around it, so it takes its light from the nearest uncovered spots beside it.
##
## Shadow rays run against a uniform grid of the geometry's triangles, which
## is kept until the geometry's shape changes; corners are split across threads.
## Each spot only looks at the lights that can reach it (LightGrid). The
## realtime sound preview casts its occlusion rays through the same kind of
## grid (soundscene.nim).
##
## Bakes are incremental: the last bake's light at every corner is kept, with
## an exact record of the faces and lights it came from. The next bake compares
## the faces and lights with that record and works out again only the corners a
## difference can reach (see "incremental bakes" below); the others keep their
## light. A small edit in one corner of a big level reshades the corners around
## it, not the whole level. The result is the same as baking everything again.

import std/[math, strutils, cpuinfo, typedthreads, algorithm, tables]
import vmath
import geometry

# The bake is tight number crunching run during drags: stack traces (see
# config.nims) would double its time, and a crash in it is still reported from
# bakeLighting's caller.
{.push stackTrace: off, lineTrace: off.}

type
  LightKind* = enum lkPoint, lkSpot, lkDirectional

  Light* = object
    kind*: LightKind
    pos*: Vec3            ## Point, spot: where it is.
    dir*: Vec3            ## Spot, directional: unit vector the light travels along.
    color*: Vec3          ## 0..1 per channel, times the light's intensity.
    radius*: float32      ## Point, spot: light reaches no further.
    cosOuter*, cosInner*: float32
      ## Spot: cosines of the angles off its axis where its light ends, and
      ## where it starts fading toward that edge.
    shadows*: bool
    anim*: CornerAnim     ## Mode, interp, period and offset of its animation (color unused)...
    other*: Vec3          ## ...toward this color (like color, times the intensity).
    facing*: Vec3         ## Point: lights only what's in front of this direction (zero = all
                          ## around). An emissive face's lights face out of it.
    face*: int32          ## Point: the emissive face it comes from, which it doesn't light
                          ## (placed lights: -1; Light() is 0, so emissiveLights sets it).

  Tri = object
    a, e1, e2: Vec3

  Grid* = object
    lo: Vec3
    cell: float32
    dims: array[3, int32]
    start: seq[int32]     ## Per cell, where its triangles begin in items (cells + 1 entries).
    items: seq[int32]
    tris: seq[Tri]
    face: seq[int32]      ## Per triangle, the face it came from...
    fan: seq[int32]       ## ...and which of its fan: corners 0, fan + 1, fan + 2.

  BvhNode = object
    lo, hi: Vec3
    first, count: int32   ## A leaf: its triangles first ..< first + count. An inner node
                          ## (count 0): its second child at first; its first follows it.

  Bvh* = object
    nodes: seq[BvhNode]
    tris: seq[Tri]
    face: seq[int32]      ## Per triangle, the face it came from...
    fan: seq[int32]       ## ...and which of its fan: corners 0, fan + 1, fan + 2.

  LightGrid = object
    ## Which lights can reach a spot: per cell, the indices of the point and
    ## spot lights whose reach overlaps it, in ascending order, then every
    ## directional light. In the bake's list (sortedLights) the directional
    ## ones come last, so that's the order their light is summed in, as with
    ## the whole list.
    lo, hi: Vec3
    cell: float32
    dims: array[3, int32]
    start: seq[int32]     ## Per cell, where its lights begin in items (cells + 1 entries).
    items: seq[int32]
    always: seq[int32]    ## The directional lights.

  Work = object
    bvh: ptr Bvh
    lights: ptr UncheckedArray[Light]
    lgrid: ptr LightGrid
    pos, nrm, toCenter: ptr UncheckedArray[Vec3]
    snrm: ptr UncheckedArray[Vec3]      ## Per spot: the normal its light comes in by (smooth
                                        ## light; nil: nrm, the face's own).
    twoSided: ptr UncheckedArray[bool]
    faceOf: ptr UncheckedArray[int32]   ## Per corner: its face (nil: none, sampleLight).
    outSum: ptr UncheckedArray[Vec3]    ## Per corner: the lights' light (no ambient)...
    outDark: ptr UncheckedArray[bool]   ## ...and whether none reached it (so it looked beside it).
    probe: ptr UncheckedArray[bool]     ## Per spot: a light sample inside a face (nil: none), which
                                        ## doesn't look beside it when buried but says so...
    outCovered: ptr UncheckedArray[bool] ## ...here: a solid covers it (fitCorners leaves it out).
    slot: ptr UncheckedArray[int32]     ## Per light: its column in outAnim, or -1 (not animated).
    slots: int
    outAnim: ptr UncheckedArray[float32] ## Per corner and animated light: how much of its light arrives.
    soft: float32         ## Soft shadows: how far around a corner it takes its light from.

  Slice = tuple[work: ptr Work, first, last: int]

const
  RayLift = 0.05'f32        ## Shadow rays start this far off the surface...
  EmitLift = 0.5'f32        ## An emissive face's lights sit this far in front of it...
  EmitInset = 1'f32         ## ...and up to this far in from the corner, toward the face's center.
  CornerInset = 0.5'f32     ## ...and up to this far in from the corner, toward the face's center.
  BuriedDepth = 32'f32      ## A corner is buried if this close above it is the inside of a solid.
  UncoverSteps = [2'f32, 4, 8, 16, 32] ## How far beside a buried corner to look for uncovered spots.
  UncoverSpots = 8          ## Spots tried at each of those distances, around the corner.
  MaxCells = 4_000_000
  LightCells = 262_144      ## A LightGrid has at most about this many cells.


proc castsShadow(f: Face): bool =
  f.verts.len >= 3 and (f.flags and (gfGhost or gfDoorFrame or gfInvisible or gfTransparent or gfNoShadow)) == 0 and
    not f.texture.startsWith("_marker")

proc isLit*(f: Face): bool =
  ## Faces the bake colors: everything the game draws.
  f.verts.len >= 3 and (f.flags and (gfGhost or gfDoorFrame or gfInvisible)) == 0 and
    not f.texture.startsWith("_marker")

proc inHiddenPiece(g: Geometry, f: Face): bool =
  ## Build leaves hidden pieces out of the level, so the bake leaves them out too:
  ## they cast no shadow, give no bounced or emitted light, and aren't colored.
  f.piece >= 0 and f.piece < g.pieces.len and g.pieces[f.piece].hidden

proc cellOf(gr: Grid, p: Vec3, axis: int): int32 =
  clamp(int32(floor((p[axis] - gr.lo[axis]) / gr.cell)), 0'i32, gr.dims[axis] - 1)

proc triangles*(gr: Grid): int = gr.tris.len

proc buildGrid*(g: Geometry, keep: proc(f: Face): bool {.nimcall.}, skipHidden = false): Grid =
  ## A grid of the triangles of the faces keep accepts (with at least 3 corners),
  ## with skipHidden none of hidden pieces.
  for fi, f in g.faces:
    if f.verts.len < 3 or not keep(f) or (skipHidden and g.inHiddenPiece(f)): continue
    let a = g.points[f.verts[0]]
    for k in 1 ..< f.verts.len - 1:
      let b = g.points[f.verts[k]]
      let c = g.points[f.verts[k + 1]]
      result.tris.add Tri(a: a, e1: b - a, e2: c - a)
      result.face.add fi.int32
      result.fan.add int32(k - 1)
  if result.tris.len == 0: return
  var lo = result.tris[0].a
  var hi = lo
  for t in result.tris:
    for p in [t.a, t.a + t.e1, t.a + t.e2]:
      lo = min(lo, p)
      hi = max(hi, p)
  lo -= vec3(1, 1, 1)
  hi += vec3(1, 1, 1)
  let size = hi - lo
  # About two cells per triangle, none smaller than 2 units.
  let cells = clamp(result.tris.len * 2, 1, MaxCells).float64
  result.cell = max(float32(cbrt(size.x.float64 * size.y.float64 * size.z.float64 / cells)), 2'f32)
  result.lo = lo
  for i in 0 .. 2:
    result.dims[i] = max(1'i32, int32(ceil(size[i] / result.cell)))
  while result.dims[0].int64 * result.dims[1] * result.dims[2] > MaxCells:
    result.cell *= 1.25
    for i in 0 .. 2: result.dims[i] = max(1'i32, int32(ceil(size[i] / result.cell)))
  let n = result.dims[0].int * result.dims[1].int * result.dims[2].int
  var counts = newSeq[int32](n + 1)
  proc span(gr: Grid, t: Tri): (array[3, int32], array[3, int32]) =
    let a = t.a
    let b = t.a + t.e1
    let c = t.a + t.e2
    let tlo = min(a, min(b, c))
    let thi = max(a, max(b, c))
    for i in 0 .. 2:
      result[0][i] = gr.cellOf(tlo, i)
      result[1][i] = gr.cellOf(thi, i)
  let (dx, dy) = (result.dims[0].int, result.dims[1].int)
  for t in result.tris:
    let (l, h) = result.span(t)
    for z in l[2] .. h[2]:
      for y in l[1] .. h[1]:
        for x in l[0] .. h[0]: inc counts[x + dx * (y + dy * z)]
  result.start = newSeq[int32](n + 1)
  for i in 0 ..< n: result.start[i + 1] = result.start[i] + counts[i]
  result.items = newSeq[int32](result.start[n])
  var fill = result.start
  for ti, t in result.tris:
    let (l, h) = result.span(t)
    for z in l[2] .. h[2]:
      for y in l[1] .. h[1]:
        for x in l[0] .. h[0]:
          let c = x + dx * (y + dy * z)
          result.items[fill[c]] = ti.int32
          inc fill[c]

proc hitTri(t: Tri, o, d: Vec3, tmax: float32): float32 {.inline.} =
  ## Möller–Trumbore, either side: the distance along d to the triangle, or -1.
  result = -1
  let p = cross(d, t.e2)
  let det = dot(t.e1, p)
  if abs(det) < 1e-9: return
  let inv = 1 / det
  let s = o - t.a
  let u = dot(s, p) * inv
  if u < 0 or u > 1: return
  let q = cross(s, t.e1)
  let v = dot(d, q) * inv
  if v < 0 or u + v > 1: return
  let tt = dot(t.e2, q) * inv
  if tt > 1e-4 and tt < tmax: result = tt

proc enter(gr: ptr Grid, o, d: Vec3, len: float32): float32 =
  ## Where the segment from o, len along the unit vector d, enters the grid's
  ## box: its distance from o (0 when o is inside), or -1 if it misses the box.
  var t0 = 0'f32
  var t1 = len
  for i in 0 .. 2:
    let lo = gr.lo[i]
    let hi = gr.lo[i] + gr.dims[i].float32 * gr.cell
    if abs(d[i]) <= 1e-9:
      if o[i] < lo or o[i] > hi: return -1
    else:
      var a = (lo - o[i]) / d[i]
      var b = (hi - o[i]) / d[i]
      if a > b: swap(a, b)
      t0 = max(t0, a)
      t1 = min(t1, b)
  if t0 > t1: -1 else: t0

iterator cellsAlong(gr: ptr Grid, o, d: Vec3, len: float32): int32 =
  ## The cells the segment from o, len along the unit vector d, passes
  ## through, in order (3D DDA). A segment starting outside the grid starts
  ## where it enters it; len may be infinite (a ray).
  let t0 = gr.enter(o, d, len)
  if t0 >= 0:
    let s = o + d * t0
    var cellI: array[3, int32]
    var step: array[3, int32]
    var tNext, tDelta: array[3, float32]
    for i in 0 .. 2:
      cellI[i] = gr[].cellOf(s, i)
      if d[i] > 1e-9:
        step[i] = 1
        tNext[i] = (gr.lo[i] + (cellI[i] + 1).float32 * gr.cell - o[i]) / d[i]
        tDelta[i] = gr.cell / d[i]
      elif d[i] < -1e-9:
        step[i] = -1
        tNext[i] = (gr.lo[i] + cellI[i].float32 * gr.cell - o[i]) / d[i]
        tDelta[i] = -gr.cell / d[i]
      else:
        step[i] = 0
        tNext[i] = Inf.float32
        tDelta[i] = Inf.float32
    let (dx, dy) = (gr.dims[0], gr.dims[1])
    while true:
      yield cellI[0] + dx * (cellI[1] + dy * cellI[2])
      var axis = 0
      if tNext[1] < tNext[axis]: axis = 1
      if tNext[2] < tNext[axis]: axis = 2
      if tNext[axis] > len: break
      cellI[axis] += step[axis]
      if cellI[axis] < 0 or cellI[axis] >= gr.dims[axis]: break
      tNext[axis] += tDelta[axis]

proc crossings*(gr: ptr Grid, o, target: Vec3, stamp: var seq[int32], ray: int32): seq[(float32, int32)] =
  ## The faces between o and target: (distance from o, face index), nearest
  ## first, each face once. stamp has one entry per triangle; ray must differ
  ## from every earlier call's.
  var d = target - o
  let len = d.length
  if len < 1e-6 or gr.tris.len == 0: return
  d /= len
  for c in cellsAlong(gr, o, d, len):
    for k in gr.start[c] ..< gr.start[c + 1]:
      let ti = gr.items[k]
      if stamp[ti] == ray: continue
      stamp[ti] = ray
      let t = gr.tris[ti].hitTri(o, d, len)
      if t >= 0: result.add (t, gr.face[ti])
  result.sort()
  var n = 0
  for i in 0 ..< result.len:
    var seen = false
    for j in 0 ..< n:
      if result[j][1] == result[i][1]: seen = true
    if not seen:
      result[n] = result[i]
      inc n
  result.setLen n

# --- the bake's rays ------------------------------------------------------------------------
#
# The bake's shadow and bounce rays run against a bounding volume hierarchy of
# the shadow casters' triangles: levels have dense models (lamps, furniture)
# where a grid cell holds hundreds of triangles, and a ray there would test
# them all. Its boxes only decide which triangles a ray is tested against
# (they're a little bigger than what they hold, so rounding never skips one):
# what a ray hits is the same however the hierarchy is laid out.

const
  BvhLeaf = 4               ## Triangles a leaf holds at most.
  BvhBins = 12
  BvhStack = 128            ## Deepest a ray's walk can go (the build stays well under it).
  BvhSlack = 0.01'f32       ## Node boxes are this much bigger all around.

var
  bvhCache: Bvh
  bvhTopo: seq[int32]       ## Which faces bvhCache holds, and their corners' indices (casterTopo)...
  bvhPoints: seq[Vec3]      ## ...and the points they were at.
  bvhBuiltCost: float32     ## Its boxes' total area when built (refits let it grow).

type
  BvhBuild = object
    lo, hi, mid: array[3, seq[float32]]  ## Per triangle, per axis: its box and middle.
    order: seq[int32]
    nodes: seq[BvhNode]

proc buildNode(s: var BvhBuild, first, last, depth: int, blo, bhi: Vec3) =
  ## Adds the node for order[first ..< last] (and its children), whose
  ## triangles' box is blo, bhi.
  let ni = s.nodes.len
  let slack = vec3(BvhSlack, BvhSlack, BvhSlack)
  s.nodes.add BvhNode(lo: blo - slack, hi: bhi + slack, first: first.int32, count: int32(last - first))
  if last - first <= BvhLeaf: return
  var clo, chi: array[3, float32]
  for axis in 0 .. 2:
    clo[axis] = Inf.float32
    chi[axis] = -Inf.float32
    let m = s.mid[axis][0].addr
    let mid = cast[ptr UncheckedArray[float32]](m)
    for i in first ..< last:
      let v = mid[s.order[i]]
      if v < clo[axis]: clo[axis] = v
      if v > chi[axis]: chi[axis] = v
  # The cheapest cut between bins of the triangles' middles, on any axis.
  var bestAxis = -1
  var bestCut = 0
  var bestCost = Inf.float32
  var bestLo, bestHi: array[2, Vec3]
  for axis in 0 .. 2:
    let ext = chi[axis] - clo[axis]
    if not (ext > 0): continue
    let scale = BvhBins.float32 / ext
    var bc: array[BvhBins, int32]
    var bl, bh: array[BvhBins, array[3, float32]]
    for b in 0 ..< BvhBins:
      for k in 0 .. 2:
        bl[b][k] = Inf.float32
        bh[b][k] = -Inf.float32
    let mid = cast[ptr UncheckedArray[float32]](s.mid[axis][0].addr)
    let lx = cast[ptr UncheckedArray[float32]](s.lo[0][0].addr)
    let ly = cast[ptr UncheckedArray[float32]](s.lo[1][0].addr)
    let lz = cast[ptr UncheckedArray[float32]](s.lo[2][0].addr)
    let hx = cast[ptr UncheckedArray[float32]](s.hi[0][0].addr)
    let hy = cast[ptr UncheckedArray[float32]](s.hi[1][0].addr)
    let hz = cast[ptr UncheckedArray[float32]](s.hi[2][0].addr)
    for i in first ..< last:
      let t = s.order[i]
      let b = clamp(int((mid[t] - clo[axis]) * scale), 0, BvhBins - 1)
      inc bc[b]
      if lx[t] < bl[b][0]: bl[b][0] = lx[t]
      if ly[t] < bl[b][1]: bl[b][1] = ly[t]
      if lz[t] < bl[b][2]: bl[b][2] = lz[t]
      if hx[t] > bh[b][0]: bh[b][0] = hx[t]
      if hy[t] > bh[b][1]: bh[b][1] = hy[t]
      if hz[t] > bh[b][2]: bh[b][2] = hz[t]
    proc area(lo, hi: array[3, float32]): float32 {.inline.} =
      let (x, y, z) = (max(hi[0] - lo[0], 0), max(hi[1] - lo[1], 0), max(hi[2] - lo[2], 0))
      x * y + y * z + z * x
    proc grow(lo, hi: var array[3, float32], blo, bhi: array[3, float32]) {.inline.} =
      for k in 0 .. 2:
        if blo[k] < lo[k]: lo[k] = blo[k]
        if bhi[k] > hi[k]: hi[k] = bhi[k]
    var rLo, rHi: array[BvhBins, array[3, float32]]
    var rCount: array[BvhBins, int32]
    var lo = bl[BvhBins - 1]
    var hi = bh[BvhBins - 1]
    var c = 0'i32
    for b in countdown(BvhBins - 1, 1):
      grow(lo, hi, bl[b], bh[b])
      c += bc[b]
      rLo[b] = lo
      rHi[b] = hi
      rCount[b] = c
    lo = bl[0]
    hi = bh[0]
    c = 0
    for b in 0 ..< BvhBins - 1:
      grow(lo, hi, bl[b], bh[b])
      c += bc[b]
      if c == 0 or rCount[b + 1] == 0: continue
      let cost = area(lo, hi) * c.float32 + area(rLo[b + 1], rHi[b + 1]) * rCount[b + 1].float32
      if cost < bestCost:
        bestCost = cost
        bestAxis = axis
        bestCut = b
        bestLo = [vec3(lo[0], lo[1], lo[2]), vec3(rLo[b + 1][0], rLo[b + 1][1], rLo[b + 1][2])]
        bestHi = [vec3(hi[0], hi[1], hi[2]), vec3(rHi[b + 1][0], rHi[b + 1][1], rHi[b + 1][2])]
  var split = -1
  if bestAxis >= 0 and depth < BvhStack div 4:
    let mid = cast[ptr UncheckedArray[float32]](s.mid[bestAxis][0].addr)
    let scale = BvhBins.float32 / (chi[bestAxis] - clo[bestAxis])
    var i = first
    var j = last - 1
    while i <= j:
      if clamp(int((mid[s.order[i]] - clo[bestAxis]) * scale), 0, BvhBins - 1) <= bestCut: inc i
      else:
        swap(s.order[i], s.order[j])
        dec j
    split = i
  if split <= first or split >= last:
    # Middles all alike, or deep already: halves in order (keeps the walk
    # shallow), their boxes worked out here.
    split = (first + last) div 2
    for h in 0 .. 1:
      let (a, b) = if h == 0: (first, split) else: (split, last)
      var lo = vec3(Inf.float32, Inf.float32, Inf.float32)
      var hi = -lo
      for i in a ..< b:
        let t = s.order[i]
        lo = min(lo, vec3(s.lo[0][t], s.lo[1][t], s.lo[2][t]))
        hi = max(hi, vec3(s.hi[0][t], s.hi[1][t], s.hi[2][t]))
      bestLo[h] = lo
      bestHi[h] = hi
  s.nodes[ni].count = 0
  s.buildNode(first, split, depth + 1, bestLo[0], bestHi[0])
  s.nodes[ni].first = s.nodes.len.int32
  s.buildNode(split, last, depth + 1, bestLo[1], bestHi[1])

proc buildBvh(g: Geometry, keep: proc(f: Face): bool {.nimcall.}): Bvh =
  ## A hierarchy of the triangles of the faces keep accepts (with at least 3
  ## corners), none of hidden pieces: binned surface area heuristic.
  var tris: seq[Tri]
  var face, fan: seq[int32]
  for fi, f in g.faces:
    if f.verts.len < 3 or not keep(f) or g.inHiddenPiece(f): continue
    let a = g.points[f.verts[0]]
    for k in 1 ..< f.verts.len - 1:
      let b = g.points[f.verts[k]]
      let c = g.points[f.verts[k + 1]]
      tris.add Tri(a: a, e1: b - a, e2: c - a)
      face.add fi.int32
      fan.add int32(k - 1)
  let n = tris.len
  if n == 0: return
  var s: BvhBuild
  for k in 0 .. 2:
    s.lo[k] = newSeq[float32](n)
    s.hi[k] = newSeq[float32](n)
    s.mid[k] = newSeq[float32](n)
  s.order = newSeq[int32](n)
  var blo = vec3(Inf.float32, Inf.float32, Inf.float32)
  var bhi = -blo
  for i, t in tris:
    let (b, c) = (t.a + t.e1, t.a + t.e2)
    let lo = min(t.a, min(b, c))
    let hi = max(t.a, max(b, c))
    blo = min(blo, lo)
    bhi = max(bhi, hi)
    for k in 0 .. 2:
      s.lo[k][i] = lo[k]
      s.hi[k][i] = hi[k]
      s.mid[k][i] = (lo[k] + hi[k]) * 0.5'f32
    s.order[i] = i.int32
  s.nodes = newSeqOfCap[BvhNode](2 * n div BvhLeaf + 1)
  s.buildNode(0, n, 0, blo, bhi)
  result.nodes = move s.nodes
  result.tris = newSeq[Tri](n)
  result.face = newSeq[int32](n)
  result.fan = newSeq[int32](n)
  for i, t in s.order:
    result.tris[i] = tris[t]
    result.face[i] = face[t]
    result.fan[i] = fan[t]

proc casterTopo(g: Geometry): seq[int32] =
  ## The faces the hierarchy holds (shadow casters with 3 corners or more, not
  ## hidden) and their corners' indices: when it's the same, only points moved.
  result = newSeqOfCap[int32](g.faces.len * 6)
  for fi, f in g.faces:
    if f.verts.len < 3 or not f.castsShadow or g.inHiddenPiece(f): continue
    result.add fi.int32
    result.add f.verts.len.int32
    for v in f.verts: result.add v

proc boxCost(b: Bvh): float32 =
  for n in b.nodes:
    let e = n.hi - n.lo
    result += e.x * e.y + e.y * e.z + e.z * e.x

proc refit(b: var Bvh, g: Geometry) =
  ## Moves the triangles to the points' places and fits the boxes around them
  ## again (same triangles, same tree).
  for i in 0 ..< b.tris.len:
    let f = g.faces[b.face[i]].addr
    let a = g.points[f.verts[0]]
    b.tris[i] = Tri(a: a, e1: g.points[f.verts[b.fan[i] + 1]] - a, e2: g.points[f.verts[b.fan[i] + 2]] - a)
  let slack = vec3(BvhSlack, BvhSlack, BvhSlack)
  for ni in countdown(b.nodes.len - 1, 0):     # children come after their parent
    let n = b.nodes[ni].addr
    if n.count > 0:
      var lo = b.tris[n.first].a
      var hi = lo
      for t in n.first ..< n.first + n.count:
        let tr = b.tris[t].addr
        for p in [tr.a, tr.a + tr.e1, tr.a + tr.e2]:
          lo = min(lo, p)
          hi = max(hi, p)
      n.lo = lo - slack
      n.hi = hi + slack
    else:
      n.lo = min(b.nodes[ni + 1].lo, b.nodes[n.first].lo)
      n.hi = max(b.nodes[ni + 1].hi, b.nodes[n.first].hi)

proc updateBvh(g: Geometry) =
  ## Brings bvhCache up to date with g: kept, refitted when only points moved
  ## (unless that made it much worse to walk), or built again.
  let topo = g.casterTopo
  if topo == bvhTopo and bvhCache.tris.len > 0:
    if g.points.len == bvhPoints.len and
       (g.points.len == 0 or equalMem(g.points[0].addr, bvhPoints[0].addr, g.points.len * sizeof(Vec3))):
      return
    bvhCache.refit(g)
    bvhPoints = g.points
    if bvhCache.boxCost <= 1.5'f32 * bvhBuiltCost: return
  bvhCache = buildBvh(g, castsShadow)
  bvhTopo = topo
  bvhPoints = g.points
  bvhBuiltCost = bvhCache.boxCost

proc onTri(t: ptr Tri, o, d: Vec3, tt: float32): bool {.inline.} =
  ## Whether the hit tt along d from o lies within the triangle's box. A ray
  ## all but parallel to a triangle can come out of hitTri hitting its plane
  ## anywhere (rounding): such a hit only counts on the triangle itself, so
  ## what a ray hits never depends on which boxes it was let into.
  const Pad = BvhSlack / 2
  let p = o + d * tt
  let (b, c) = (t.a + t.e1, t.a + t.e2)
  for i in 0 .. 2:
    if p[i] < min(t.a[i], min(b[i], c[i])) - Pad or p[i] > max(t.a[i], max(b[i], c[i])) + Pad: return false
  true

proc invDir(d: Vec3): Vec3 {.inline.} =
  ## 1/d for the box tests, a zero component made tiny (no 0 × ∞ there).
  for i in 0 .. 2:
    let c = if abs(d[i]) < 1e-20: (if d[i] < 0: -1e-20'f32 else: 1e-20'f32) else: d[i]
    result[i] = 1 / c

proc enterBox(n: ptr BvhNode, o, inv: Vec3, tmax: float32): float32 {.inline.} =
  ## Where the ray enters the node's box within tmax, or -1.
  var t0 = 0'f32
  var t1 = tmax
  for i in 0 .. 2:
    var a = (n.lo[i] - o[i]) * inv[i]
    var b = (n.hi[i] - o[i]) * inv[i]
    if a > b: swap(a, b)
    if a > t0: t0 = a
    if b < t1: t1 = b
  if t0 <= t1: t0 else: -1

proc blockedAlong(b: ptr Bvh, o, d: Vec3, len: float32): bool =
  ## Whether a triangle lies within len of o along the unit vector d (len may
  ## be infinite).
  if b.nodes.len == 0: return false
  let inv = invDir(d)
  var stack: array[BvhStack, int32]
  var sp = 1
  stack[0] = 0
  while sp > 0:
    dec sp
    let ni = stack[sp]
    let nd = b.nodes[ni].addr
    if nd.enterBox(o, inv, len) < 0: continue
    if nd.count > 0:
      for t in nd.first ..< nd.first + nd.count:
        let tt = b.tris[t].hitTri(o, d, len)
        if tt >= 0 and b.tris[t].addr.onTri(o, d, tt): return true
    else:
      stack[sp] = nd.first
      stack[sp + 1] = ni + 1
      sp += 2

proc blocked(b: ptr Bvh, o, target: Vec3): bool =
  ## Whether a triangle lies between o and target.
  var d = target - o
  let len = d.length
  if len < 1e-6: return false
  d /= len
  blockedAlong(b, o, d, len)

proc blockedPast(b: ptr Bvh, o, target: Vec3, fa, fb: int32, skip: seq[bool]): bool =
  ## Whether a triangle lies between o and target, those of faces fa and fb
  ## and of the faces skip marks left out.
  if b.nodes.len == 0: return false
  var d = target - o
  let len = d.length
  if len < 1e-6: return false
  d /= len
  let inv = invDir(d)
  var stack: array[BvhStack, int32]
  var sp = 1
  stack[0] = 0
  while sp > 0:
    dec sp
    let ni = stack[sp]
    let nd = b.nodes[ni].addr
    if nd.enterBox(o, inv, len) < 0: continue
    if nd.count > 0:
      for t in nd.first ..< nd.first + nd.count:
        let f = b.face[t]
        if f == fa or f == fb or skip[f]: continue
        let tt = b.tris[t].hitTri(o, d, len)
        if tt >= 0 and b.tris[t].addr.onTri(o, d, tt): return true
    else:
      stack[sp] = nd.first
      stack[sp + 1] = ni + 1
      sp += 2

proc nearestHit(b: ptr Bvh, o, d: Vec3, len: float32, u, v: var float32): int32 =
  ## The nearest triangle within len of o along the unit vector d (len may be
  ## infinite), either side, or -1; u, v: where on it (barycentric, toward e1
  ## and e2). Of triangles hit at exactly the same distance (faces touching),
  ## the first in the geometry's order, as the bake always took it: the walk's
  ## order doesn't matter, the faces' does (see matchFaces).
  result = -1
  if b.nodes.len == 0: return
  var nearest = len
  let inv = invDir(d)
  var stack: array[BvhStack, int32]
  var sp = 1
  stack[0] = 0
  while sp > 0:
    dec sp
    let ni = stack[sp]
    let nd = b.nodes[ni].addr
    if nd.enterBox(o, inv, nearest) < 0: continue
    if nd.count > 0:
      for ti in nd.first ..< nd.first + nd.count:
        let t = b.tris[ti].addr
        let p = cross(d, t.e2)
        let det = dot(t.e1, p)
        if abs(det) < 1e-9: continue
        let invDet = 1 / det
        let s = o - t.a
        let uu = dot(s, p) * invDet
        if uu < 0 or uu > 1: continue
        let q = cross(s, t.e1)
        let vv = dot(d, q) * invDet
        if vv < 0 or uu + vv > 1: continue
        let tt = dot(t.e2, q) * invDet
        if tt > 1e-4 and (tt < nearest or (tt == nearest and result >= 0 and
           (b.face[ti], b.fan[ti]) < (b.face[result], b.fan[result]))) and t.onTri(o, d, tt):
          nearest = tt
          result = ti
          u = uu
          v = vv
    else:
      # The nearer child is walked first (pushed last), so the farther one is
      # often skipped once something nearer is hit.
      let (c1, c2) = (ni + 1, nd.first)
      let t1 = b.nodes[c1].addr.enterBox(o, inv, nearest)
      let t2 = b.nodes[c2].addr.enterBox(o, inv, nearest)
      if t1 >= 0 and t2 >= 0:
        if t1 <= t2:
          stack[sp] = c2
          stack[sp + 1] = c1
        else:
          stack[sp] = c1
          stack[sp + 1] = c2
        sp += 2
      elif t1 >= 0:
        stack[sp] = c1
        inc sp
      elif t2 >= 0:
        stack[sp] = c2
        inc sp

const TouchSlack = 1e-3'f32   ## Hits this close along a ray count as the same spot (faces touching).

proc insideSolid(b: ptr Bvh, o, d: Vec3, len: float32): bool =
  ## Whether the nearest triangle within len of o, along the unit vector d, is
  ## one seen from behind. Where solids touch, the ray leaves one through its
  ## back face just where it enters the next through a front face: a back face
  ## at the nearest spot (within TouchSlack) is enough, whichever face comes
  ## first in the geometry. Taking the first one made a corner covered by a
  ## piece count as uncovered when an earlier piece touched that piece's far
  ## side (a group duplicated and flipped against itself: its copy's corners
  ## under the cover baked dark).
  if b.nodes.len == 0: return false
  var front, back = Inf.float32
  let inv = invDir(d)
  var stack: array[BvhStack, int32]
  var sp = 1
  stack[0] = 0
  while sp > 0:
    dec sp
    let ni = stack[sp]
    let nd = b.nodes[ni].addr
    let reach = min(len, min(front, back) + TouchSlack)
    if nd.enterBox(o, inv, reach) < 0: continue
    if nd.count > 0:
      for ti in nd.first ..< nd.first + nd.count:
        let t = b.tris[ti].addr
        let p = cross(d, t.e2)
        let det = dot(t.e1, p)
        if abs(det) < 1e-9: continue
        let invDet = 1 / det
        let s = o - t.a
        let uu = dot(s, p) * invDet
        if uu < 0 or uu > 1: continue
        let q = cross(s, t.e1)
        let vv = dot(d, q) * invDet
        if vv < 0 or uu + vv > 1: continue
        let tt = dot(t.e2, q) * invDet
        if tt <= 1e-4 or tt > len or not t.onTri(o, d, tt): continue
        if dot(cross(t.e1, t.e2), d) > 0: back = min(back, tt)
        else: front = min(front, tt)
    else:
      stack[sp] = ni + 1
      stack[sp + 1] = nd.first
      sp += 2
  back <= len and back <= front + TouchSlack

# --- which lights reach where ------------------------------------------------------------

proc reachBox(l: Light, pad: float32): (Vec3, Vec3) =
  ## A point or spot light's reach, pad further, with a little slack so that
  ## every spot its light reaches (rounding included) lies inside.
  let r = l.radius * 1.001'f32 + pad + 0.01'f32
  (l.pos - vec3(r, r, r), l.pos + vec3(r, r, r))

proc buildLightGrid(lights: openArray[Light], pad = 0'f32): LightGrid =
  ## A LightGrid of lights, each point and spot light reaching pad further than
  ## its radius.
  var lo = vec3(Inf.float32, Inf.float32, Inf.float32)
  var hi = -lo
  var any = false
  for k, l in lights:
    if l.kind == lkDirectional:
      result.always.add k.int32
    else:
      let (a, b) = l.reachBox(pad)
      lo = min(lo, a)
      hi = max(hi, b)
      any = true
  if not any: return
  let size = max(hi - lo, vec3(1, 1, 1))
  # Cells about half a typical light's reach across (each light lands in a few
  # dozen), none so small that there are more than about LightCells of them.
  var reach = 0'f64
  var count = 0
  for l in lights:
    if l.kind != lkDirectional:
      reach += (l.radius + pad).float64
      inc count
  result.cell = max(float32(max(cbrt(size.x.float64 * size.y.float64 * size.z.float64 / LightCells),
                                reach / count.float64 / 2)), 1'f32)
  for i in 0 .. 2: result.dims[i] = max(1'i32, int32(ceil(size[i] / result.cell)))
  while result.dims[0].int64 * result.dims[1] * result.dims[2] > 2 * LightCells:
    result.cell *= 1.25
    for i in 0 .. 2: result.dims[i] = max(1'i32, int32(ceil(size[i] / result.cell)))
  result.lo = lo
  result.hi = hi
  let n = result.dims[0].int * result.dims[1].int * result.dims[2].int
  let (dx, dy) = (result.dims[0].int, result.dims[1].int)
  proc idx(gr: LightGrid, v: float32, axis: int): int =
    clamp(int(floor((v - gr.lo[axis]) / gr.cell)), 0, gr.dims[axis] - 1)
  var counts = newSeq[int32](n)
  template eachCell(l: Light, body: untyped) =
    if l.kind != lkDirectional:
      let (a, b) = l.reachBox(pad)
      for z in result.idx(a.z, 2) .. result.idx(b.z, 2):
        for y in result.idx(a.y, 1) .. result.idx(b.y, 1):
          for x in result.idx(a.x, 0) .. result.idx(b.x, 0):
            let c {.inject.} = x + dx * (y + dy * z)
            body
  for l in lights:
    eachCell(l): inc counts[c]
  result.start = newSeq[int32](n + 1)
  for i in 0 ..< n: result.start[i + 1] = result.start[i] + counts[i]
  result.items = newSeq[int32](result.start[n])
  var fill = result.start
  for k, l in lights:
    eachCell(l):
      result.items[fill[c]] = k.int32
      inc fill[c]

iterator lightsNear(lg: ptr LightGrid, p: Vec3): int32 =
  ## The lights that can reach p (see LightGrid).
  if lg.start.len > 0 and p.x >= lg.lo.x and p.x <= lg.hi.x and p.y >= lg.lo.y and
     p.y <= lg.hi.y and p.z >= lg.lo.z and p.z <= lg.hi.z:
    var c = 0
    for axis in countdown(2, 0):
      c = c * lg.dims[axis] + clamp(int(floor((p[axis] - lg.lo[axis]) / lg.cell)), 0, lg.dims[axis] - 1)
    for k in lg.start[c] ..< lg.start[c + 1]: yield lg.items[k]
  for k in lg.always: yield k

proc shade(w: ptr Work, first, last: int) =
  let casters = w.bvh.tris.len > 0
  template buried(q, n: Vec3): bool =
    insideSolid(w.bvh, q + n * RayLift, n, BuriedDepth)
  for i in first ..< last:
    let n = w.nrm[i]
    let sn = if w.snrm != nil: w.snrm[i] else: n
    var sum = vec3(0, 0, 0)
    template gather(p: Vec3, share: float32) =
      for k in lightsNear(w.lgrid, p):
        let lt = w.lights[k].addr
        var l: Vec3                   # toward the light
        var fall = 1'f32
        if lt.kind in {lkPoint, lkSpot}:
          let toL = lt.pos - p
          let d2 = dot(toL, toL)
          if d2 >= lt.radius * lt.radius or d2 < 1e-8: continue
          if lt.face >= 0 and w.faceOf != nil and w.faceOf[i] == lt.face: continue
          if dot(lt.facing, toL) > 0: continue        # behind an emissive face
          l = toL / sqrt(d2)
          fall = 1 - d2 / (lt.radius * lt.radius)   # (1 - (d/r)²)², smooth to zero at the radius
          fall *= fall
          if lt.kind == lkSpot:
            let off = -dot(l, lt.dir)                # cosine of the angle off the spot's axis
            if off <= lt.cosOuter: continue
            if lt.cosInner > lt.cosOuter + 1e-6:
              let e = clamp((off - lt.cosOuter) / (lt.cosInner - lt.cosOuter), 0, 1)
              fall *= e * e * (3 - 2 * e)
        else:
          l = -lt.dir
        # How much arrives goes by the smooth normal; the shadow ray leaves the
        # face itself (on a two-sided face, the side the light is on).
        var nd = dot(sn, l)
        let side = if w.twoSided[i] and dot(n, l) < 0: -n else: n
        if w.twoSided[i]: nd = abs(nd)
        if nd <= 0: continue
        if lt.shadows and casters:
          let o = p + side * RayLift
          if lt.kind == lkDirectional:
            if blockedAlong(w.bvh, o, l, Inf.float32): continue
          elif blocked(w.bvh, o, lt.pos): continue
        sum += lt.color * (nd * fall * share)
        if w.slot[k] >= 0: w.outAnim[i * w.slots + w.slot[k]] += nd * fall * share
    let u = cross(n, if abs(n.x) < 0.7: vec3(1, 0, 0) else: vec3(0, 1, 0)).normalize
    let v = cross(n, u)
    if w.soft > 0 and casters:
      # The corner and the spots around it that nothing stands between: a
      # shadow's edge becomes a ramp, which corners can show; a hard one comes
      # out in steps. All around, whichever face it's on: faces meeting at a
      # corner have to agree on it.
      var spots: array[UncoverSpots + 1, Vec3]
      spots[0] = w.pos[i]
      var found = 1
      for s in 0 ..< UncoverSpots:
        let ang = s.float32 * 2 * PI / UncoverSpots
        let off = (u * cos(ang) + v * sin(ang)) * w.soft
        if blocked(w.bvh, w.pos[i] + n * RayLift, w.pos[i] + off + n * RayLift): continue
        if not buried(w.pos[i] + off, n):
          spots[found] = w.pos[i] + off
          inc found
      for s in 0 ..< found: gather(spots[s], 1 / found.float32)
    else:
      gather(w.pos[i], 1'f32)
    if w.outDark != nil: w.outDark[i] = sum == vec3(0, 0, 0)
    if w.probe != nil and w.probe[i]:
      w.outCovered[i] = sum == vec3(0, 0, 0) and casters and not w.twoSided[i] and buried(w.pos[i], n)
      w.outSum[i] = sum
      continue
    if sum == vec3(0, 0, 0) and casters and not w.twoSided[i] and buried(w.pos[i], n):
      # Beside it on its own face's side, not past a wall it's under: that's another room.
      for step in UncoverSteps:
        var spots: array[UncoverSpots, Vec3]
        var found = 0
        for s in 0 ..< UncoverSpots:
          let ang = s.float32 * 2 * PI / UncoverSpots
          let off = (u * cos(ang) + v * sin(ang)) * step
          if dot(off, w.toCenter[i]) < 0: continue
          if not buried(w.pos[i] + off, n):
            spots[found] = w.pos[i] + off
            inc found
        if found > 0:
          for s in 0 ..< found: gather(spots[s], 1 / found.float32)
          break
    w.outSum[i] = sum

proc shadeSlice(s: Slice) {.thread.} = shade(s.work, s.first, s.last)

# --- light bouncing ---------------------------------------------------------------------
#
# Indirect light: each corner gathers the light that the faces around it give
# back. Rays leave every colored corner over its half of space (cosine
# weighted, so each ray counts the same); where one first meets the front of a
# face (or either side of a two-sided one), that spot's light is the face's
# corners' light, mixed as the triangle there mixes its corners' colors. Each
# corner's rays come down to a short list of the corners they reach and how
# much (BounceRows), kept between bakes (only the corners a change of the
# geometry can reach trace their rays again), so moving a light only runs the
# bounces again: a pass gives every baked corner the sum of its list, each
# times its face's color, of the light the last pass left there.
#
# The ambient color doesn't bounce (it already stands for light from all
# around). Corners that override the lights give back their own color, less the
# ambient, and take in none. A buried corner gathers from the uncovered spots
# beside it, as its direct light does.

type
  Bounce* = object
    passes*: int          ## How many times light bounces: 0 = no indirect light.
    strength*: float32    ## Times the faces' colors.
    albedo*: seq[Vec3]    ## Per face: how much of each channel's light it gives back (0..1).

  BounceRows = object
    first: seq[int32]     ## Per colored corner, where its list begins in slot (one entry more).
    slot: seq[int32]      ## A colored corner the corner's rays reach...
    weight: seq[float32]  ## ...and the share of its light that arrives.

  TraceWork = object
    bvh: ptr Bvh
    pos, nrm, toCenter: ptr UncheckedArray[Vec3]       ## Per colored corner.
    twoSided: ptr UncheckedArray[bool]                 ## Per colored corner.
    faceTwo: ptr UncheckedArray[bool]                  ## Per face.
    faceBase, faceColored: ptr UncheckedArray[int32]   ## Per face: its first colored corner
                                                       ## (-1: none) and how many it has.
    dirs: ptr UncheckedArray[Vec3]                     ## BounceRays directions, z = out of the face.
    outBuried: ptr UncheckedArray[bool]                ## Per colored corner: buried (rays from beside it).

  TraceSlice = tuple[work: ptr TraceWork, first, last: int, rows: ptr BounceRows]

const BounceRays = 128      ## Rays per corner and side.

proc bounceDirs(): seq[Vec3] =
  ## Hammersley points spread over the disk and lifted onto the half sphere:
  ## cosine weighted, evenly, the same every bake (no noise between bakes).
  for i in 0 ..< BounceRays:
    var bits = i.uint32
    bits = (bits shl 16) or (bits shr 16)
    bits = ((bits and 0x55555555'u32) shl 1) or ((bits and 0xAAAAAAAA'u32) shr 1)
    bits = ((bits and 0x33333333'u32) shl 2) or ((bits and 0xCCCCCCCC'u32) shr 2)
    bits = ((bits and 0x0F0F0F0F'u32) shl 4) or ((bits and 0xF0F0F0F0'u32) shr 4)
    bits = ((bits and 0x00FF00FF'u32) shl 8) or ((bits and 0xFF00FF00'u32) shr 8)
    let e1 = (i.float32 + 0.5) / BounceRays.float32
    let e2 = bits.float32 / 4294967296'f32
    let r = sqrt(e1)
    let phi = 2 * PI.float32 * e2
    result.add vec3(r * cos(phi), r * sin(phi), sqrt(max(0'f32, 1 - e1)))

proc trace(w: ptr TraceWork, first, last: int, rows: ptr BounceRows) =
  ## Fills rows (first relative to the slice) for the colored corners first ..< last.
  template buried(q, n: Vec3): bool =
    insideSolid(w.bvh, q + n * RayLift, n, BuriedDepth)
  var list: seq[(int32, float32)]
  rows.first.add 0
  for i in first ..< last:
    list.setLen 0
    let n = w.nrm[i]
    let u = cross(n, if abs(n.x) < 0.7: vec3(1, 0, 0) else: vec3(0, 1, 0)).normalize
    let v = cross(n, u)
    var origins = @[w.pos[i]]
    let isBuried = not w.twoSided[i] and buried(w.pos[i], n)
    w.outBuried[i] = isBuried
    if isBuried:
      # As shade: beside it, on its own face's side.
      for step in UncoverSteps:
        var spots: seq[Vec3]
        for s in 0 ..< UncoverSpots:
          let ang = s.float32 * 2 * PI / UncoverSpots
          let off = (u * cos(ang) + v * sin(ang)) * step
          if dot(off, w.toCenter[i]) < 0: continue
          if not buried(w.pos[i] + off, n): spots.add w.pos[i] + off
        if spots.len > 0:
          origins = spots
          break
    let share = 1 / (BounceRays * origins.len).float32
    template add(slot: int32, amount: float32) =
      if amount > 0:
        var found = false
        for e in list.mitems:
          if e[0] == slot:
            e[1] += amount
            found = true
            break
        if not found: list.add (slot, amount)
    for side in (if w.twoSided[i]: @[1'f32, -1] else: @[1'f32]):
      for o in origins:
        let start = o + n * (side * RayLift)
        for k in 0 ..< BounceRays:
          let l = w.dirs[k]
          let d = u * l.x + v * l.y + n * (side * l.z)
          var hu, hv: float32
          let ti = nearestHit(w.bvh, start, d, Inf.float32, hu, hv)
          if ti < 0: continue
          let fi = w.bvh.face[ti]
          let t = w.bvh.tris[ti]
          if dot(cross(t.e1, t.e2), d) >= 0 and not w.faceTwo[fi]: continue   # its back: dark
          let base = w.faceBase[fi]
          if base < 0: continue
          let fan = w.bvh.fan[ti]
          let colored = w.faceColored[fi]
          if 0 < colored: add(base, share * (1 - hu - hv))
          if fan + 1 < colored: add(base + fan + 1, share * hu)
          if fan + 2 < colored: add(base + fan + 2, share * hv)
    for (s, a) in list:
      rows.slot.add s
      rows.weight.add a
    rows.first.add rows.slot.len.int32

proc traceSlice(s: TraceSlice) {.thread.} = trace(s.work, s.first, s.last, s.rows)

proc traceBounces(w: ptr TraceWork, corners: int): BounceRows =
  ## Every colored corner's list, on all cores.
  let threads = if corners < 1024: 1 else: clamp(countProcessors(), 1, 32)
  var parts = newSeq[BounceRows](threads)
  let per = (corners + threads - 1) div threads
  if threads == 1:
    trace(w, 0, corners, parts[0].addr)
  else:
    var ts = newSeq[Thread[TraceSlice]](threads)
    for t in 0 ..< threads:
      createThread(ts[t], traceSlice, (w, min(t * per, corners), min((t + 1) * per, corners), parts[t].addr))
    joinThreads(ts)
  result.first = newSeqOfCap[int32](corners + 1)
  result.first.add 0
  for p in parts:
    let base = result.slot.len.int32
    for k in 1 ..< p.first.len: result.first.add base + p.first[k]
    result.slot.add p.slot
    result.weight.add p.weight

proc rgb8(c: Vec3): array[3, uint8] =
  [uint8(clamp(c.x * 255, 0, 255)), uint8(clamp(c.y * 255, 0, 255)), uint8(clamp(c.z * 255, 0, 255))]

proc emissiveLights*(g: Geometry): seq[Light] =
  ## The point lights the emissive faces give: one just in front of each corner
  ## (and behind, for two-sided faces), with the face's color shared out among
  ## its corners, so a small panel lights its surroundings about as one light
  ## of that color would, and reaching its radius from each.
  for fi, f in g.faces:
    let l = f.light
    if not l.emissive or l.emitRadius <= 0 or l.emitColor == [0'u8, 0, 0] or not f.isLit or
       g.inHiddenPiece(f): continue
    let n = g.normal(f)
    if n.length < 0.5: continue
    let c = g.center(f)
    let col = vec3(l.emitColor[0].float32, l.emitColor[1].float32, l.emitColor[2].float32) /
              (255 * f.verts.len.float32)
    let sides = if (f.flags and gfTwoSided) != 0: @[n, -n] else: @[n]
    for v in f.verts:
      let p = g.points[v]
      let toC = c - p
      let dc = toC.length
      let q = if dc > 1e-6: p + toC * (min(EmitInset, dc * 0.25) / dc) else: p
      for s in sides:
        result.add Light(kind: lkPoint, pos: q + s * EmitLift, color: col, radius: l.emitRadius,
                         shadows: true, facing: s, face: fi.int32)

proc withEmissive(g: Geometry, lights: seq[Light]): seq[Light] =
  ## The placed lights (as not coming from a face) and the emissive faces',
  ## directions made unit vectors.
  result = lights
  for l in result.mitems: l.face = -1
  result.add g.emissiveLights
  for l in result.mitems:
    if l.kind != lkPoint: l.dir = if l.dir.length > 1e-6: l.dir.normalize else: vec3(0, -1, 0)

# --- incremental bakes --------------------------------------------------------------------
#
# A corner's light depends on its own face (its corners' positions, which give
# the corner's spot and normal, two-sidedness, whether it overrides the
# lights, its emissive light), on the lights, and on the shadow casters along
# its rays: to each light it reaches, and the short ones around it (soft
# shadows, burial tests, uncovered spots; all within nearReach of it). So
# after a change, a corner needs working out again only if its face changed,
# if it's within nearReach of a changed face, if a changed light reaches that
# close to it, or if a ray from it to a light passes within nearReach of a
# changed face. A bounce ray (any direction) from it passing within nearReach
# of a changed face likewise changes its bounce list.
#
# Faces are told apart by an exact record of everything above (FaceSigs), so
# moving, adding, removing or reordering faces is all seen; lights by an exact
# record of all their fields (LightSig). The lights are summed in the order of
# those records, not the order of the objects, so a light added elsewhere
# doesn't change a corner's sum by rounding: kept and new corners come out as
# a bake of everything would make them. Rays don't depend on how the grid is
# laid out (it's rebuilt for every change of shape): a ray meets the same
# triangles whatever cells they're filed in, and a directional light's ray
# runs to the end of the grid however big it is.

type
  LightSig = array[32, uint32]

  FaceSigs = object
    ## Per face the bake uses (colored or casting shadows), in face order: an
    ## exact record of what its corners' light depends on (see above), and
    ## where its corners are in the bake's lists.
    words: seq[uint32]
    first: seq[int32]               ## Per entry: where its words begin (one entry more).
    hash: seq[uint64]
    lo, hi: seq[Vec3]               ## Per entry: the box around its corners.
    shaded, shadedN: seq[int32]     ## Per entry: its first corner the lights color, how many
                                    ## (its light samples included, after its corners).
    colored, coloredN: seq[int32]   ## Per entry: its first colored corner (-1: none), how many.

  DirectCache = object
    ## The last bake's direct light, and what it came from.
    valid: bool
    soft: float32
    gridEmpty: bool
    faces: FaceSigs
    lights: seq[Light]              ## In sortedLights' order...
    sigs: seq[LightSig]             ## ...and their records.
    animSigs: seq[LightSig]         ## Per column of anim: its animated light's record.
    direct: seq[Vec3]               ## Per corner the lights color: their light (no ambient),
    dark: seq[bool]                 ## whether none reached it (Work.outDark), whether a solid
    covered: seq[bool]              ## covers it (light samples, Work.outCovered)...
    anim: seq[float32]              ## ...and, per animated light, how much of it arrives.
    fit: bool                       ## Faces had light samples (fitCorners).

  BounceCache = object
    ## The last bounce trace and the faces it was traced in.
    valid: bool
    faces: FaceSigs
    rows: BounceRows
    buried: seq[bool]               ## Per colored corner: TraceWork.outBuried.

  BakeStats* = object
    ## What the last bake worked out again (the rest it kept).
    corners*, shaded*: int          ## Corners the lights color, and how many were shaded.
    colored*, traced*: int          ## Colored corners, and how many traced their bounce rays.
    full*: bool                     ## Nothing was kept.

  BounceCheck = object
    pos, nrm: ptr UncheckedArray[Vec3]
    twoSided, buried: ptr UncheckedArray[bool]   ## buried: as the cache has it.
    entry, match: ptr UncheckedArray[int32]
    boxLo, boxHi: ptr UncheckedArray[Vec3]
    boxes: int
    dirs: ptr UncheckedArray[Vec3]
    hit: ptr UncheckedArray[bool]

  CheckSlice = tuple[work: ptr BounceCheck, first, last: int]

  FitJoin = object
    at, a, b: int32                  ## A corner's color in the middle of the edge from a to b...
    t: float32                       ## ...this far along it.

  FitCache = object
    ## What fitCorners works out from the faces alone, and the faces' record (FaceSigs.words).
    valid: bool
    words: seq[uint32]
    unk: seq[int32]                  ## Per corner entry: its color (-1: a light sample).
    rep: seq[int32]                  ## Per color: its first corner entry.
    joins: seq[FitJoin]              ## T-junctions.


const MaxBoxes = 16         ## Changed faces' boxes kept apart; more are merged.

var
  directCache: DirectCache
  bounceCache: BounceCache
  lastBake*: BakeStats
  fitCache: FitCache

proc forgetBakes*() =
  ## Drops what the bakes keep (a project closed): the next bake does everything.
  directCache = DirectCache()
  bounceCache = BounceCache()
  fitCache = FitCache()

proc nearReach(soft: float32): float32 =
  ## How far from a corner its light can depend on the geometry other than
  ## through its rays to the lights (soft-shadow and uncovered spots and their
  ## burial tests), with some slack.
  max(soft, UncoverSteps[^1]) + BuriedDepth + RayLift + 1

proc sig(l: Light): LightSig =
  var i = 0
  template put(v: uint32) =
    result[i] = v
    inc i
  template putf(v: float32) = put cast[uint32](v)
  template put3(v: Vec3) =
    putf v.x
    putf v.y
    putf v.z
  put l.kind.uint32
  put3 l.pos
  put3 l.dir
  put3 l.color
  putf l.radius
  putf l.cosOuter
  putf l.cosInner
  put l.shadows.uint32
  let a = l.anim
  put a.manual.uint32
  put a.mode.uint32
  put a.interp.uint32
  put a.color[0].uint32 or (a.color[1].uint32 shl 8) or (a.color[2].uint32 shl 16)
  putf a.period
  putf a.offset
  put a.seed
  putf a.unlit
  putf a.low
  putf a.high
  putf a.stability
  putf a.faultLen
  put3 l.other
  put3 l.facing
  assert i == result.len

proc cmpSig(a, b: LightSig): int =
  for i in 0 ..< a.len:
    if a[i] != b[i]: return (if a[i] < b[i]: -1 else: 1)

proc sortedLights(g: Geometry, lights: seq[Light]): (seq[Light], seq[LightSig], seq[int32]) =
  ## withEmissive's lights in the order of their records (kind first: the
  ## directional ones last, as LightGrid needs), the records, and each one's
  ## place in withEmissive's list.
  let all = g.withEmissive(lights)
  var sigs = newSeq[LightSig](all.len)
  for k, l in all: sigs[k] = l.sig
  var order = newSeq[int32](all.len)
  for k in 0 ..< all.len: order[k] = k.int32
  order.sort(proc(a, b: int32): int =
    result = cmpSig(sigs[a], sigs[b])
    if result == 0: result = cmp(a, b))
  var ls = newSeq[Light](all.len)
  var ss = newSeq[LightSig](all.len)
  for k, o in order:
    ls[k] = all[o]
    ss[k] = sigs[o]
  (ls, ss, order)

proc hashWords(w: openArray[uint32]): uint64 =
  result = 0x9E3779B97F4A7C15'u64
  for x in w:
    result = (result xor x.uint64) * 0xBF58476D1CE4E5B9'u64
    result = result xor (result shr 29)

proc addFace(fs: var FaceSigs, g: Geometry, f: Face, lit, casts: bool, smooth: openArray[Vec3] = []) =
  ## Adds f's record (its corner lists are set by the caller); smooth: its
  ## corners' smooth normals (smoothNormals), which its neighbours decide.
  let start = fs.words.len
  fs.words.add f.verts.len.uint32
  fs.words.add (if lit: 1'u32 else: 0) or (if casts: 2'u32 else: 0) or
               (if (f.flags and gfTwoSided) != 0: 4'u32 else: 0)
  if lit:
    let colored = min(f.colors.len, f.verts.len)
    fs.words.add colored.uint32
    var bits = 0'u32
    for k in 0 ..< colored:
      if f.animAt(k).manual: bits = bits or (1'u32 shl (k and 31))
      if (k and 31) == 31 or k == colored - 1:
        fs.words.add bits
        bits = 0
    let l = f.light
    if l.emissive and l.emitRadius > 0 and l.emitColor != [0'u8, 0, 0]:
      fs.words.add 1
      fs.words.add l.emitColor[0].uint32 or (l.emitColor[1].uint32 shl 8) or (l.emitColor[2].uint32 shl 16)
      fs.words.add cast[uint32](l.emitRadius)
    else:
      fs.words.add 0
  var lo = g.points[f.verts[0]]
  var hi = lo
  for v in f.verts:
    let p = g.points[v]
    lo = min(lo, p)
    hi = max(hi, p)
    fs.words.add cast[uint32](p.x)
    fs.words.add cast[uint32](p.y)
    fs.words.add cast[uint32](p.z)
  fs.words.add smooth.len.uint32
  for v in smooth:
    fs.words.add cast[uint32](v.x)
    fs.words.add cast[uint32](v.y)
    fs.words.add cast[uint32](v.z)
  fs.first.add fs.words.len.int32
  fs.hash.add hashWords(fs.words.toOpenArray(start, fs.words.len - 1))
  fs.lo.add lo
  fs.hi.add hi

proc entries(fs: FaceSigs): int = fs.hash.len

proc sameFace(a: FaceSigs, i: int, b: FaceSigs, j: int): bool =
  let (a0, a1, b0, b1) = (a.first[i], a.first[i + 1], b.first[j], b.first[j + 1])
  if a1 - a0 != b1 - b0: return false
  for k in 0 ..< int(a1 - a0):
    if a.words[a0 + k] != b.words[b0 + k]: return false
  true

proc matchFaces(old, cur: FaceSigs): (seq[int32], seq[bool]) =
  ## Each current entry's old entry with the same record and still in order
  ## (-1: none), each old entry matched once; and which old entries were
  ## matched.
  var match = newSeq[int32](cur.entries)
  var used = newSeq[bool](old.entries)
  var heads = initTable[uint64, int32](old.entries)
  var next = newSeq[int32](old.entries)
  for e in countdown(old.entries - 1, 0):
    next[e] = heads.getOrDefault(old.hash[e], -1)
    heads[old.hash[e]] = e.int32
  for e in 0 ..< cur.entries:
    # Faces mostly keep their place: try the same entry first.
    var o = -1'i32
    if e < old.entries and not used[e] and old.hash[e] == cur.hash[e] and sameFace(old, e, cur, e):
      o = e.int32
    else:
      o = heads.getOrDefault(cur.hash[e], -1)
      while o >= 0 and (used[o] or old.hash[o] != cur.hash[e] or not sameFace(old, o, cur, e)):
        o = next[o]
    match[e] = o
    if o >= 0: used[o] = true
  # Where faces touch, rays take the first in the geometry's order: a face
  # that moved in the order (not just shifted by others coming or going)
  # counts as changed. The kept ones are the longest run of matched faces
  # still in their old order.
  var tails: seq[int32]                 # per run length: the entry ending the best run so far
  var prev = newSeq[int32](cur.entries)
  for e in 0 ..< cur.entries:
    let o = match[e]
    if o < 0: continue
    var lo = 0
    var hi = tails.len
    while lo < hi:
      let m = (lo + hi) div 2
      if match[tails[m]] < o: lo = m + 1 else: hi = m
    prev[e] = if lo > 0: tails[lo - 1] else: -1
    if lo == tails.len: tails.add e.int32 else: tails[lo] = e.int32
  var keep = newSeq[bool](cur.entries)
  var e = if tails.len > 0: tails[^1] else: -1'i32
  while e >= 0:
    keep[e] = true
    e = prev[e]
  for e in 0 ..< cur.entries:
    if match[e] >= 0 and not keep[e]:
      used[match[e]] = false
      match[e] = -1
  (match, used)

proc changedBoxes(old, cur: FaceSigs, match: seq[int32], used: seq[bool]): seq[(Vec3, Vec3)] =
  ## The boxes around the faces that changed (new ones and gone ones); when
  ## there are many, fewer boxes around them.
  var boxes: seq[(Vec3, Vec3)]
  for e in 0 ..< cur.entries:
    if match[e] < 0: boxes.add (cur.lo[e], cur.hi[e])
  for o in 0 ..< old.entries:
    if not used[o]: boxes.add (old.lo[o], old.hi[o])
  # Boxes that overlap become one (a face moved: where it was and where it is).
  var merged = true
  while merged and boxes.len > 1:
    merged = false
    var i = 0
    while i < boxes.len:
      var j = i + 1
      while j < boxes.len:
        let (a, b) = (boxes[i], boxes[j])
        if a[0].x <= b[1].x and b[0].x <= a[1].x and a[0].y <= b[1].y and b[0].y <= a[1].y and
           a[0].z <= b[1].z and b[0].z <= a[1].z:
          boxes[i] = (min(a[0], b[0]), max(a[1], b[1]))
          boxes.del j
          merged = true
        else: inc j
      inc i
      if boxes.len > 4 * MaxBoxes: break     # many: the coarse merge below is cheaper
  if boxes.len > MaxBoxes:
    var merged: Table[(int, int, int), (Vec3, Vec3)]
    for (lo, hi) in boxes:
      let c = (lo + hi) * 0.5'f32
      let k = (int(floor(c.x / 256)), int(floor(c.y / 256)), int(floor(c.z / 256)))
      if k in merged:
        let m = merged[k]
        merged[k] = (min(m[0], lo), max(m[1], hi))
      else: merged[k] = (lo, hi)
    boxes.setLen 0
    for b in merged.values: boxes.add b
  if boxes.len > MaxBoxes:
    var u = boxes[0]
    for b in boxes: u = (min(u[0], b[0]), max(u[1], b[1]))
    boxes = @[u]
  boxes

proc inBox(p, lo, hi: Vec3): bool {.inline.} =
  p.x >= lo.x and p.x <= hi.x and p.y >= lo.y and p.y <= hi.y and p.z >= lo.z and p.z <= hi.z

proc padded(b: (Vec3, Vec3), pad: float32): (Vec3, Vec3) {.inline.} =
  (b[0] - vec3(pad, pad, pad), b[1] + vec3(pad, pad, pad))

proc canReach(l: ptr Light, q, n: Vec3, twoSided: bool, spread: float32): bool =
  ## Whether l could light any spot within spread of q, beside it on its face
  ## (its normal n): false only where it surely can't (out of its reach, behind
  ## the face, behind an emissive face's light, outside a spot's cone).
  const Slack = 0.05'f32
  let toL = if l.kind == lkDirectional: -l.dir else: l.pos - q
  if not twoSided and dot(n, toL) < (if l.kind == lkDirectional: 0'f32 else: -Slack): return false
  if l.kind == lkDirectional: return true
  let r = l.radius * 1.001'f32 + spread + Slack
  let d2 = toL.lengthSq
  if d2 >= r * r: return false
  if dot(l.facing, toL) > spread + Slack: return false
  if l.kind == lkSpot:
    let dist = sqrt(d2.float64)
    if dist > (spread + Slack).float64 + 1:
      let c = clamp(-dot(toL, l.dir).float64 / dist, -1, 1)
      let half = arcsin(min(1'f64, (spread + Slack).float64 / dist))
      if arccos(c) - half > arccos(clamp(l.cosOuter.float64, -1, 1)) + 1e-3: return false
  true

proc boxDistance(p, lo, hi: Vec3): float32 =
  max(max(lo - p, p - hi), vec3(0, 0, 0)).length

proc segHitsBox(o, d: Vec3, tmax: float32, lo, hi: Vec3): bool =
  ## Whether o + t·d, 0 <= t <= tmax (tmax may be infinite), meets the box.
  var t0 = 0'f32
  var t1 = tmax
  for i in 0 .. 2:
    if abs(d[i]) < 1e-12:
      if o[i] < lo[i] or o[i] > hi[i]: return false
    else:
      var a = (lo[i] - o[i]) / d[i]
      var b = (hi[i] - o[i]) / d[i]
      if a > b: swap(a, b)
      t0 = max(t0, a)
      t1 = min(t1, b)
      if t0 > t1: return false
  true

proc checkBounce(w: ptr BounceCheck, first, last: int) =
  ## Which colored corners first ..< last must trace their bounce rays again:
  ## their face changed, or one of their rays passes through a box.
  for c in first ..< last:
    if w.match[w.entry[c]] < 0:
      w.hit[c] = true
      continue
    let q = w.pos[c]
    let n = w.nrm[c]
    let u = cross(n, if abs(n.x) < 0.7: vec3(1, 0, 0) else: vec3(0, 1, 0)).normalize
    let v = cross(n, u)
    # Its burial test looks BuriedDepth out along its normal; a buried corner's
    # rays leave from beside it (as far as nearReach takes in).
    let near = BuriedDepth + RayLift + 1
    let pad = if w.buried[c]: nearReach(0) else: RayLift + 1
    block corner:
      for b in 0 ..< w.boxes:
        let (blo, bhi) = (w.boxLo[b], w.boxHi[b])
        if inBox(q, blo - vec3(near, near, near), bhi + vec3(near, near, near)):
          w.hit[c] = true
          break corner
        let (lo, hi) = padded((blo, bhi), pad)
        if inBox(q, lo, hi):
          w.hit[c] = true
          break corner
        # Rays leave toward the front only (both ways, two-sided).
        var front, back = false
        for k in 0 .. 7:
          let p = vec3(if (k and 1) != 0: hi.x else: lo.x, if (k and 2) != 0: hi.y else: lo.y,
                       if (k and 4) != 0: hi.z else: lo.z)
          if dot(p - q, n) >= 0: front = true else: back = true
        for side in [1'f32, -1]:
          if side > 0 and not front: continue
          if side < 0 and (not w.twoSided[c] or not back): continue
          for k in 0 ..< BounceRays:
            let l = w.dirs[k]
            if segHitsBox(q, u * l.x + v * l.y + n * (side * l.z), Inf.float32, lo, hi):
              w.hit[c] = true
              break corner

proc checkSlice(s: CheckSlice) {.thread.} = checkBounce(s.work, s.first, s.last)

type
  DirectCheck = object
    pos, nrm: ptr UncheckedArray[Vec3]
    twoSided, dark: ptr UncheckedArray[bool]   ## dark: as the cache has it.
    entry, match: ptr UncheckedArray[int32]
    boxes: ptr UncheckedArray[(Vec3, Vec3)]
    boxCount: int
    changed, cand: ptr UncheckedArray[Light]
    changedGrid, candGrid: ptr LightGrid
    litPad, reach, litSpread, darkSpread: float32
    hit: ptr UncheckedArray[bool]

  DirectSlice = tuple[work: ptr DirectCheck, first, last: int]

proc checkDirect(w: ptr DirectCheck, first, last: int) =
  ## Which corners first ..< last to shade again: their face changed, a box
  ## (padded by how far their light can depend on the geometry beside them)
  ## takes them in, a changed light could reach them, or one of their rays to
  ## a light passes through a box.
  for i in first ..< last:
    if w.match[w.entry[i]] < 0:
      w.hit[i] = true
      continue
    let q = w.pos[i]
    let dark = w.dark[i]
    let pad = if dark: w.reach else: w.litPad
    let spread = if dark: w.darkSpread else: w.litSpread
    block check:
      var near = Inf.float32        # how far the nearest padded box is
      for b in 0 ..< w.boxCount:
        let (lo, hi) = w.boxes[b].padded(pad)
        if inBox(q, lo, hi): break check
        near = min(near, boxDistance(q, lo, hi))
      for k in lightsNear(w.changedGrid, q):
        if canReach(w.changed[k].addr, q, w.nrm[i], w.twoSided[i], spread): break check
      for k in lightsNear(w.candGrid, q):
        let l = w.cand[k].addr
        # A ray to a point or spot light ends at it: a light nearer than every
        # box can't have one through a box.
        if l.kind != lkDirectional and (l.pos - q).length < near - 0.01'f32: continue
        if not canReach(l, q, w.nrm[i], w.twoSided[i], spread): continue
        for b in 0 ..< w.boxCount:
          let (lo, hi) = w.boxes[b].padded(pad)
          if (if l.kind == lkDirectional: segHitsBox(q, -l.dir, Inf.float32, lo, hi)
              else: segHitsBox(q, l.pos - q, 1, lo, hi)): break check
      continue
    w.hit[i] = true

proc directSlice(s: DirectSlice) {.thread.} = checkDirect(s.work, s.first, s.last)

type
  PassWork = object
    first, slot, cornerOf: ptr UncheckedArray[int32]
    weight: ptr UncheckedArray[float32]
    arrive, back, arriveAnim: ptr UncheckedArray[Vec3]   ## Per colored corner (and column).
    next, nextAnim: ptr UncheckedArray[Vec3]             ## Per colored corner (and column).
    total, animDelta: ptr UncheckedArray[Vec3]           ## Per corner the lights color (and column).
    slots: int

  PassSlice = tuple[work: ptr PassWork, first, last: int]

proc bouncePass(w: ptr PassWork, first, last: int) =
  ## One bounce for the corners the lights color, first ..< last: the light
  ## their lists bring them from the last pass's.
  let slots = w.slots
  for i in first ..< last:
    let c = w.cornerOf[i]
    var s = vec3(0, 0, 0)
    for e in w.first[c] ..< w.first[c + 1]:
      let sl = w.slot[e]
      let wt = w.weight[e]
      s += w.arrive[sl] * w.back[sl] * wt
      for j in 0 ..< slots:
        w.nextAnim[c * slots + j] += w.arriveAnim[sl * slots + j] * w.back[sl] * wt
    w.next[c] = s
    w.total[i] += s
    for j in 0 ..< slots: w.animDelta[i * slots + j] += w.nextAnim[c * slots + j]

proc passSlice(s: PassSlice) {.thread.} = bouncePass(s.work, s.first, s.last)

proc threadsFor(n: int): int =
  ## Threads for n corners' worth of rays: none to spare for a few.
  clamp(n div 64, 1, clamp(countProcessors(), 1, 32))

proc runShade(w: ptr Work, n: int) =
  let threads = threadsFor(n)
  if threads == 1:
    shade(w, 0, n)
  else:
    var ts = newSeq[Thread[Slice]](threads)
    let per = (n + threads - 1) div threads
    for t in 0 ..< threads:
      createThread(ts[t], shadeSlice, (w, min(t * per, n), min((t + 1) * per, n)))
    joinThreads(ts)

# --- fitting the corners to their faces --------------------------------------------------
#
# The game mixes a face's corner colors across it (two triangles per quad), so
# the light at four spots has to stand for the whole face: a lamp's pool in the
# middle of a wall doesn't show, and one corner in a thin shadow darkens a
# wedge across half the face. With fit on, every face larger than FitSpacing
# gets a grid of light samples (shaded with the corners, and kept between bakes
# with them), and the corners get the colors whose mix across the face comes
# closest to those samples (least squares, weighted by the area each sample
# stands for). Each corner's own light counts too, a little, which settles
# corners few samples reach.
#
# The driver decides which diagonal splits a quad (GL_QUADS), so a quad's
# samples are fitted through both splits: the colors look right either way.
# Faces with more than 4 corners are mixed as the quads Build cuts them into
# (geometry.daePieces).
#
# Corners in the same spot and plane (neighbouring faces of one floor) share
# one color, so the fit leaves no seam between the faces; not where something
# stands between their corners (a wall standing on the floor between two
# rooms). A corner in the middle of a neighbour's edge (a T-junction) is pulled
# toward what that edge shows there. Samples a solid covers (under a sign) are
# left out: nobody sees them. Each corner ends up within the lowest and highest
# light measured near it (its own spot and the samples nearer it than any other
# corner): a straight mix can't show a step (bright end, dim rest), and the
# best line through one would take the dim end darker than anything there.
#
# Corners that override the lights keep their colors; their faces aren't
# fitted. Animated lights' layers are fitted the same way.

const
  FitSpacing = 8'f32          ## Light samples on a fitted face are about this far apart...
  FitMaxSamples = 256         ## ...but no more than this many on one face.
  FitCornerShare = 0.25'f32   ## A fitted face's corner weighs this much of one sample's area.
  FitJoinWeight = 8'f32       ## A T-junction's corner follows its edge as strongly as this
                              ## many samples of FitSpacing² area.
  FitKeyScale = 256'f32       ## Corners in the same spot: positions equal to 1/this.
  FitSamePlane = 0.9999'f32   ## Corners in the same plane: normals' dot product above this.
  FitJoinCell = 2'f32         ## Grid cell for finding T-junctions.

type
  FitSample = object
    weight: float32                  ## The face area it stands for.
    rows: int32                      ## 1 (a triangle) or 2 (a quad: both diagonals)...
    k: array[2, array[3, int32]]     ## ...per row, the three face corners mixed...
    a: array[2, array[3, float32]]   ## ...and how much of each.

# --- smooth light ------------------------------------------------------------------------
#
# A face set to Smooth light (Face.light.smooth, degrees) takes its light as if
# the surface were curved, like ericw-tools' _phong and Blender's smooth
# shading: at each corner, the normals of the smoothed faces meeting there at
# up to the smaller of the two faces' angles are summed, each weighted by its
# face's angle at that corner, and the light's angle is worked out against that
# normal; inside the face, against the corners' normals mixed as its colors
# are. Shadows still come from the faces as they are (rays leave the face
# itself). Where smoothed faces share a corner, the fit gives them one color.
#
# A face pressed flat against a brush's side, back to back with it (where two
# brushes touch: the two halves of a cylinder cut in two, a half pillar's end
# on a wall), is no part of the surface: nobody sees it. Smoothed, its normal
# would bend its neighbours' (a cylinder's cut end is about 80 degrees from the
# segments beside it, within the default 89) and the fit would give a segment's
# corner the end's color, the two halves each the other's end: light on one
# side of the cut, dark on the other. So it isn't smoothed (flushCovered).

const
  CoverPlaneTol = 0.05'f32  ## A covering side: its plane this close to the face's corners...
  CoverEdgeTol = 0.01'f32   ## ...which are inside it, or this close outside.

proc flushCovered(g: Geometry, cand: seq[bool]): seq[bool] =
  ## Per face that cand marks (others: false): whether all of it lies on sides
  ## of brushes facing the other way, back to back with it. Not a two-sided face
  ## (seen from behind too). The covering sides: brushes' (closed solids) in
  ## shown pieces, none that lets what's behind it be seen or can go away
  ## (Transparent, Ghost, door frame, a script id, an object's), and Invisible
  ## ones only on a brush with a drawn side (a clip brush Invisible all round
  ## hides nothing).
  result = newSeq[bool](g.faces.len)
  var wanted = false
  for fi, f in g.faces:
    if cand[fi] and f.verts.len >= 3 and (f.flags and gfTwoSided) == 0:
      wanted = true
      break
  if not wanted: return
  proc solidSide(f: Face): bool =
    f.verts.len >= 3 and f.objectId == -1 and f.scriptId == 0 and
      (f.flags and (gfTransparent or gfGhost or gfDoorFrame)) == 0 and not f.texture.startsWith("_marker")
  var drawn = newSeq[bool](g.pieces.len)
  for f in g.faces:
    if f.piece >= 0 and f.piece < g.pieces.len and f.solidSide and (f.flags and gfInvisible) == 0:
      drawn[f.piece] = true
  # The planes by their normal and distance, rounded off the steps level
  # coordinates fall on (halves, 1/32ths); a side is filed under its back's
  # plane, which is the plane of the faces it covers.
  proc nKey(x: float32): int32 = int32(floor(x * 512 + 0.3183))
  proc dKey(d: float32): int32 = int32(floor(d * 8 + 0.3183))
  var sides = initTable[(int32, int32, int32, int32), seq[int32]]()
  for fi, f in g.faces:
    if f.piece < 0 or f.piece >= g.pieces.len or not f.solidSide: continue
    let pc = g.pieces[f.piece]
    if not pc.brush or pc.hidden or not drawn[f.piece]: continue
    let n = -g.normal(f)
    let d = dot(n, g.center(f))
    sides.mgetOrPut((nKey(n.x), nKey(n.y), nKey(n.z), dKey(d)), @[]).add fi.int32
  if sides.len == 0: return
  proc inside(g: Geometry, s: Face, sn: Vec3, p: Vec3): bool =
    ## p on side s (normal sn) and within it, give or take the tolerances.
    if abs(dot(sn, p - g.points[s.verts[0]])) > CoverPlaneTol: return false
    let m = s.verts.len
    for k in 0 ..< m:
      let a = g.points[s.verts[k]]
      let e = g.points[s.verts[(k + 1) mod m]] - a
      let l = e.length
      if l < 1e-6: continue
      # Inside a side turning counter-clockwise about sn: left of each edge.
      if dot(cross(e, p - a), sn) / l < -CoverEdgeTol: return false
    true
  var near: seq[int32]
  for fi, f in g.faces:
    if not cand[fi] or f.verts.len < 3 or (f.flags and gfTwoSided) != 0: continue
    let n = g.normal(f)
    let c = g.center(f)
    let d = dot(n, c)
    let dk = dKey(d)
    near.setLen 0
    for k in dk - 1 .. dk + 1:
      sides.withValue((nKey(n.x), nKey(n.y), nKey(n.z), k), list):
        for s in list[]:
          if g.faces[s].piece != f.piece: near.add s
    if near.len == 0: continue
    # Its middle and its corners (pulled in a little) each on one of them.
    var all = true
    for i in -1 ..< f.verts.len:
      let p = if i < 0: c else: g.points[f.verts[i]] + (c - g.points[f.verts[i]]) * 0.05
      var on = false
      for s in near:
        if g.inside(g.faces[s], -n, p):
          on = true
          break
      if not on:
        all = false
        break
    result[fi] = all

proc smoothNormals(g: Geometry, lit: seq[bool]): (seq[int32], seq[Vec3], seq[bool]) =
  ## Per face: where its corners' smooth normals begin in the second list (-1:
  ## not smoothed: Smooth light off, or flush on a brush's side); the third:
  ## per face, flush on a brush's side with Smooth light on (flushCovered).
  var base = newSeq[int32](g.faces.len)
  var fn = newSeq[Vec3](g.faces.len)
  var spots = initTable[(int32, int32, int32), seq[(int32, int32)]]()
  template keyOf(p: Vec3): (int32, int32, int32) =
    (int32(round(p.x * FitKeyScale)), int32(round(p.y * FitKeyScale)), int32(round(p.z * FitKeyScale)))
  var smoothed = newSeq[bool](g.faces.len)
  for fi, f in g.faces: smoothed[fi] = lit[fi] and f.light.smooth > 0 and f.verts.len >= 3
  let covered = g.flushCovered(smoothed)
  for fi in 0 ..< g.faces.len:
    if covered[fi]: smoothed[fi] = false
  for fi, f in g.faces:
    base[fi] = -1
    if not smoothed[fi]: continue
    fn[fi] = g.normal(f)
    for k, v in f.verts: spots.mgetOrPut(keyOf(g.points[v]), @[]).add (fi.int32, k.int32)
  var ns: seq[Vec3]
  for fi, f in g.faces:
    if not smoothed[fi]: continue
    base[fi] = ns.len.int32
    for k, v in f.verts:
      var sum = vec3(0, 0, 0)
      spots.withValue(keyOf(g.points[v]), list):
        for (fj, kj) in list[]:
          let fo = addr g.faces[fj]
          let lim = cos(degToRad(min(f.light.smooth, fo.light.smooth).float64)).float32
          if fj != fi and dot(fn[fi], fn[fj]) < lim - 1e-6: continue
          let m = fo.verts.len
          let p = g.points[fo.verts[kj]]
          let a = g.points[fo.verts[(kj + m - 1) mod m]] - p
          let b = g.points[fo.verts[(kj + 1) mod m]] - p
          let la = a.length
          let lb = b.length
          if la < 1e-6 or lb < 1e-6: continue
          sum += fn[fj] * arccos(clamp(dot(a, b) / (la * lb), -1, 1))
      ns.add(if sum.length > 1e-6: sum.normalize else: fn[fi])
  (base, ns, covered)

proc fittable(f: Face): bool =
  ## A lit face the fit may give samples: all its corners take the lights' light.
  if f.verts.len < 3 or f.colors.len < f.verts.len: return false
  for k in 0 ..< f.verts.len:
    if f.animAt(k).manual: return false
  true

proc cross2(a, b: Vec2): float32 {.inline.} = a.x * b.y - a.y * b.x

proc faceSamples(g: Geometry, f: Face, n: Vec3, pos: var seq[Vec3], samples: var seq[FitSample]) =
  ## Adds f's light samples (none on a face within FitSpacing across): a grid
  ## over the face about FitSpacing apart, CornerInset in from its edges.
  let nv = f.verts.len
  let o = g.points[f.verts[0]]
  let u = cross(n, if abs(n.x) < 0.7: vec3(1, 0, 0) else: vec3(0, 1, 0)).normalize
  let v = cross(n, u)
  var p2 = newSeq[Vec2](nv)
  var lo = vec2(Inf.float32, Inf.float32)
  var hi = -lo
  for k, vi in f.verts:
    let d = g.points[vi] - o
    p2[k] = vec2(dot(d, u), dot(d, v))
    lo = min(lo, p2[k])
    hi = max(hi, p2[k])
  let (w, h) = (hi.x - lo.x, hi.y - lo.y)
  if max(w, h) <= FitSpacing: return
  var area2 = 0'f32
  for k in 0 ..< nv: area2 += cross2(p2[k], p2[(k + 1) mod nv])
  let area = abs(area2) / 2
  if area < 1e-3: return
  let turn = if area2 > 0: 1'f32 else: -1'f32
  let s = max(FitSpacing, sqrt(area / FitMaxSamples.float32))
  # At least two rows across any side with room for them: one row down the
  # middle of a strip says nothing about its light from edge to edge, and the
  # fit could tip it (a neighbour's bright corner on one side, the other side
  # pushed dark to make up for it).
  let nx = max(if w >= 4 * CornerInset: 2 else: 1, int(ceil(w / s)))
  let ny = max(if h >= 4 * CornerInset: 2 else: 1, int(ceil(h / s)))
  let (cw, ch) = (w / nx.float32, h / ny.float32)
  let pieces = g.daePieces(f)
  proc bary(a, b, c, p: Vec2): array[3, float32] =
    let d = cross2(b - a, c - a)
    if abs(d) < 1e-9: return [-1'f32, -1, -1]
    let wa = cross2(b - p, c - p) / d
    let wb = cross2(c - p, a - p) / d
    [wa, wb, 1 - wa - wb]
  for iy in 0 ..< ny:
    for ix in 0 ..< nx:
      let p = vec2(lo.x + (ix.float32 + 0.5) * cw, lo.y + (iy.float32 + 0.5) * ch)
      var inside = true
      for k in 0 ..< nv:
        let e = p2[(k + 1) mod nv] - p2[k]
        if cross2(e, p - p2[k]) * turn < CornerInset * e.length:
          inside = false
          break
      if not inside: continue
      # The piece it's in (the one whose split the point is deepest inside), and
      # its triangles under each split.
      var smp = FitSample(weight: cw * ch)
      var best = -Inf.float32
      for piece in pieces:
        let splits = if piece.len == 3: @[@[[0, 1, 2]]]
                     else: @[@[[0, 1, 2], [0, 2, 3]], @[[0, 1, 3], [1, 2, 3]]]
        var cand = FitSample(weight: smp.weight, rows: splits.len.int32)
        var depth = Inf.float32
        for r, split in splits:
          var rowBest = -Inf.float32
          for tri in split:
            let b = bary(p2[piece[tri[0]]], p2[piece[tri[1]]], p2[piece[tri[2]]], p)
            let m = min(b[0], min(b[1], b[2]))
            if m > rowBest:
              rowBest = m
              var sum = 0'f32
              for j in 0 .. 2:
                cand.k[r][j] = piece[tri[j]].int32
                cand.a[r][j] = max(b[j], 0)
                sum += cand.a[r][j]
              for j in 0 .. 2: cand.a[r][j] /= max(sum, 1e-6)
          depth = min(depth, rowBest)
        if depth > best:
          best = depth
          smp = cand
      if best == -Inf.float32: continue
      pos.add o + u * p.x + v * p.y
      samples.add smp

proc fitCorners(g: Geometry, words: seq[uint32], at: seq[(int32, int32)], samples: seq[FitSample],
                pos, nrm: seq[Vec3], scos: seq[float32], two, covered, flush: seq[bool],
                direct: var seq[Vec3], anim: var seq[float32], slots: int) =
  ## Sets the lights' light (and the animated lights' amounts) at every corner
  ## entry of at to the fit of its faces' samples (see above). Entries: at[i]
  ## = (face, corner), or (face, -1 - its sample in samples); a face's corner
  ## entries come before its samples. words: the faces' record (FaceSigs), to
  ## tell whether fitCache is still theirs. scos: per entry, the cosine of its
  ## face's Smooth light angle (2: not smoothed). flush: per face, Smooth
  ## light on and flush on a brush's side (smoothNormals).
  let n = at.len
  let bvh = addr bvhCache
  let chans = 3 + slots
  # Each face's first corner entry (a fitted face has all its corners, in order).
  var firstEntry = newSeq[int32](g.faces.len)
  for e in firstEntry.mitems: e = -1
  for i in countdown(n - 1, 0):
    if at[i][1] >= 0: firstEntry[at[i][0]] = i.int32
  # --- what depends only on the faces (kept while they stay the same)
  template lift(i: int): Vec3 = pos[i] + nrm[i] * RayLift
  let fc = addr fitCache
  if not (fc.valid and fc.words == words):
    fc[] = FitCache(valid: true, words: words)
    # --- corners sharing a color: same spot, same plane, nothing between them
    var unk = newSeq[int32](n)
    var rep: seq[int32]
    var heads = initTable[(int32, int32, int32), seq[int32]]()
    template keyOf(p: Vec3): (int32, int32, int32) =
      (int32(round(p.x * FitKeyScale)), int32(round(p.y * FitKeyScale)), int32(round(p.z * FitKeyScale)))
    for i in 0 ..< n:
      unk[i] = -1
      let (fi, k) = at[i]
      if k < 0: continue
      let key = keyOf(g.points[g.faces[fi].verts[k]])
      var found = -1'i32
      heads.withValue(key, list):
        for u in list[]:
          let r = rep[u]
          # (the same plane, or smoothed faces within both their angles)
          let d = dot(nrm[r], nrm[i])
          if two[r] != two[i]: continue
          if d > FitSamePlane:
            if not blocked(bvh, lift(r), lift(i)):
              found = u
              break
          elif scos[r] <= 1 and scos[i] <= 1 and d >= max(scos[r], scos[i]) - 1e-6:
            # Two faces at an angle: at an outer corner, the line between
            # their lifted corners cuts behind them (by CornerInset times the
            # sine of half the angle: more than RayLift past about 11.5
            # degrees, a cylinder's segments) into the solid, through the two
            # faces and any brush sides touching inside it (where it's split
            # into brushes). Those don't stand between the corners; anything
            # else does (a wall ending at the spot).
            if not blockedPast(bvh, lift(r), lift(i), at[r][0], fi, flush):
              found = u
              break
      if found < 0:
        found = rep.len.int32
        rep.add i.int32
        heads.mgetOrPut(key, @[]).add found
      unk[i] = found
    fc.unk = move unk
    fc.rep = move rep
    let m = fc.rep.len
    # T-junctions: a corner inside a neighbour's edge in its plane follows that edge.
    # Each color is filed in the grid cells within 0.02 of it; each edge looks in
    # the cells it passes through.
    var cells = initTable[(int32, int32, int32), seq[int32]]()
    var unkPoint = newSeq[Vec3](m)
    for u in 0 ..< m:
      let (fi, k) = at[fc.rep[u]]
      let q = g.points[g.faces[fi].verts[k]]
      unkPoint[u] = q
      let a = (q - vec3(0.02, 0.02, 0.02)) / FitJoinCell
      let b = (q + vec3(0.02, 0.02, 0.02)) / FitJoinCell
      for cz in int32(floor(a.z)) .. int32(floor(b.z)):
        for cy in int32(floor(a.y)) .. int32(floor(b.y)):
          for cx in int32(floor(a.x)) .. int32(floor(b.x)):
            cells.mgetOrPut((cx, cy, cz), @[]).add u.int32
    for fi, f in g.faces:
      if firstEntry[fi] < 0: continue
      let nv = f.verts.len
      # Its corners' colors (-1: one that overrides the lights).
      var mine = newSeq[int32](nv)
      for k in 0 ..< nv: mine[k] = -1
      var e = firstEntry[fi].int
      while e < n and at[e][0] == fi and at[e][1] >= 0:
        mine[at[e][1]] = fc.unk[e]
        inc e
      let ctr = g.center(f)
      let fn = nrm[firstEntry[fi]]
      let ftwo = two[firstEntry[fi]]
      for k in 0 ..< nv:
        let (ua, ub) = (mine[k], mine[(k + 1) mod nv])
        if ua < 0 or ub < 0: continue
        let (pa, pb) = (g.points[f.verts[k]], g.points[f.verts[(k + 1) mod nv]])
        let d = pb - pa
        let l2 = dot(d, d)
        if l2 < 1e-6: continue
        # The cells from pa to pb, in order (3D DDA).
        var c = [int32(floor(pa.x / FitJoinCell)), int32(floor(pa.y / FitJoinCell)), int32(floor(pa.z / FitJoinCell))]
        let last = [int32(floor(pb.x / FitJoinCell)), int32(floor(pb.y / FitJoinCell)), int32(floor(pb.z / FitJoinCell))]
        var stepC: array[3, int32]
        var tMax, tDelta: array[3, float32]
        for ax in 0 .. 2:
          if d[ax] > 0:
            stepC[ax] = 1
            tMax[ax] = ((c[ax] + 1).float32 * FitJoinCell - pa[ax]) / d[ax]
            tDelta[ax] = FitJoinCell / d[ax]
          elif d[ax] < 0:
            stepC[ax] = -1
            tMax[ax] = (c[ax].float32 * FitJoinCell - pa[ax]) / d[ax]
            tDelta[ax] = -FitJoinCell / d[ax]
          else:
            tMax[ax] = Inf.float32
            tDelta[ax] = Inf.float32
        var steps = abs(last[0] - c[0]) + abs(last[1] - c[1]) + abs(last[2] - c[2])
        while true:
          cells.withValue((c[0], c[1], c[2]), list):
            for up in list[]:
              if up in mine: continue
              let r = fc.rep[up]
              if two[r] != ftwo or dot(nrm[r], fn) <= FitSamePlane: continue
              let t = dot(unkPoint[up] - pa, d) / l2
              if t <= 1e-3 or t >= 1 - 1e-3: continue
              let on = pa + d * t
              if (unkPoint[up] - on).length > 0.01: continue
              let toC = ctr - on
              let dc = toC.length
              let into = if dc > 1e-6: on + toC * (min(CornerInset, dc * 0.05) / dc) else: on
              if blocked(bvh, lift(r), into + fn * RayLift): continue
              fc.joins.add FitJoin(at: up, a: ua, b: ub, t: t)
          if steps <= 0: break
          dec steps
          let ax = if tMax[0] <= tMax[1] and tMax[0] <= tMax[2]: 0 elif tMax[1] <= tMax[2]: 1 else: 2
          c[ax] += stepC[ax]
          tMax[ax] += tDelta[ax]
  let unk = fc.unk
  let rep = fc.rep
  let m = rep.len
  if m == 0: return
  # --- the normal equations: diag + off (pairs, both ways), rhs per channel
  var diag = newSeq[float64](m)
  var off: seq[(int64, float64)]
  var rhs = newSeq[float64](m * chans)
  var lo = newSeq[float32](m * chans)
  var hi = newSeq[float32](m * chans)
  for c in 0 ..< m * chans:
    lo[c] = Inf.float32
    hi[c] = -Inf.float32
  template value(i, c: int): float32 =
    (if c < 3: direct[i][c] else: anim[i * slots + c - 3])
  template measured(u, i: int) =
    for c in 0 ..< chans:
      let y = value(i, c)
      lo[u * chans + c] = min(lo[u * chans + c], y)
      hi[u * chans + c] = max(hi[u * chans + c], y)
  # Corners: each its own light, weighted by its share of the face.
  var faceArea = newSeq[float32](g.faces.len)
  var faceSampled = newSeq[bool](g.faces.len)
  for i in 0 ..< n:
    if at[i][1] < 0: faceSampled[at[i][0]] = true
  for fi, f in g.faces:
    if firstEntry[fi] < 0: continue
    let nn = g.normal(f)
    var a = 0'f32
    let p0 = g.points[f.verts[0]]
    for k in 1 ..< f.verts.len - 1:
      a += dot(cross(g.points[f.verts[k]] - p0, g.points[f.verts[k + 1]] - p0), nn)
    faceArea[fi] = abs(a) / 2
  for i in 0 ..< n:
    let (fi, k) = at[i]
    if k < 0: continue
    let f = addr g.faces[fi]
    let wgt = max(if faceSampled[fi]: FitCornerShare * FitSpacing * FitSpacing
                  else: faceArea[fi] / f.verts.len.float32, 1e-3'f32).float64
    let u = unk[i]
    diag[u] += wgt
    for c in 0 ..< chans: rhs[u * chans + c] += wgt * value(i, c)
    measured(u, i)
  # Samples: per fitted face, its rows gathered into a small matrix first.
  var i = 0
  while i < n:
    let fi = at[i][0]
    var j = i
    while j < n and at[j][0] == fi: inc j
    if faceSampled[fi]:
      let nv = g.faces[fi].verts.len
      let base = firstEntry[fi]
      var local = newSeq[float64](nv * nv)
      for s in i ..< j:
        let k = at[s][1]
        if k >= 0 or covered[s]: continue
        let smp = addr samples[-1 - k]
        let wgt = smp.weight.float64 / smp.rows.float64
        for r in 0 ..< smp.rows:
          var near = 0                  # the corner it's nearest (the largest share)
          for x in 0 .. 2:
            let ax = smp.a[r][x].float64
            if ax > smp.a[r][near]: near = x
            if ax == 0: continue
            let ux = unk[base + smp.k[r][x]]
            for y in 0 .. 2:
              local[smp.k[r][x] * nv + smp.k[r][y]] += wgt * ax * smp.a[r][y].float64
            for c in 0 ..< chans: rhs[ux * chans + c] += wgt * ax * value(s, c)
          measured(unk[base + smp.k[r][near]], s)
      for x in 0 ..< nv:
        for y in 0 ..< nv:
          let val = local[x * nv + y]
          if val == 0: continue
          let (ux, uy) = (unk[base + x], unk[base + y])
          if ux == uy: diag[ux] += val
          else: off.add (ux.int64 * m + uy, val)
    i = j
  # T-junctions: each corner follows the edge it sits on.
  let tw = (FitJoinWeight * FitSpacing * FitSpacing).float64
  for j in fc.joins:
    let us = [j.at, j.a, j.b]
    let ws = [1'f64, -(1 - j.t).float64, -j.t.float64]
    for x in 0 .. 2:
      for y in 0 .. 2:
        let val = tw * ws[x] * ws[y]
        if us[x] == us[y]: diag[us[x]] += val
        else: off.add (us[x].int64 * m + us[y], val)
  # --- solve: conjugate gradients (Jacobi preconditioned), each patch of joined colors
  # on its own; a color joined to none is its rows' weighted mean.
  off.sort(proc(a, b: (int64, float64)): int = cmp(a[0], b[0]))
  var rowStart = newSeq[int32](m + 1)
  var col: seq[int32]
  var val: seq[float64]
  block:
    var q = 0
    for r in 0 ..< m:
      rowStart[r] = col.len.int32
      while q < off.len and off[q][0] div m == r:
        let c = int32(off[q][0] mod m)
        var s = 0'f64
        while q < off.len and off[q][0] div m == r and int32(off[q][0] mod m) == c:
          s += off[q][1]
          inc q
        col.add c
        val.add s
    rowStart[m] = col.len.int32
  # Patches: union-find over the joins, then each patch's colors in order.
  var parent = newSeq[int32](m)
  for r in 0 ..< m: parent[r] = r.int32
  proc root(parent: var seq[int32], r: int32): int32 =
    var r = r
    while parent[r] != r:
      parent[r] = parent[parent[r]]
      r = parent[r]
    r
  for r in 0 ..< m:
    for q in rowStart[r] ..< rowStart[r + 1]:
      let (a, b) = (parent.root(r.int32), parent.root(col[q]))
      if a != b: parent[max(a, b)] = min(a, b)
  var patchOf = initTable[int32, int32]()
  var patches: seq[seq[int32]]
  for r in 0 ..< m:
    if rowStart[r + 1] == rowStart[r]: continue
    let rt = parent.root(r.int32)
    var pi = patchOf.getOrDefault(rt, -1)
    if pi < 0:
      pi = patches.len.int32
      patchOf[rt] = pi
      patches.add @[]
    patches[pi].add r.int32
  var x = newSeq[float64](m)
  var res, z, p, ap: seq[float64]
  if patches.len > 0:
    res = newSeq[float64](m)
    z = newSeq[float64](m)
    p = newSeq[float64](m)
    ap = newSeq[float64](m)
  # Colors held at a bound: the rest of their patch is solved again around them.
  var held = newSeq[bool](m)
  for c in 0 ..< chans:
    template bound(r: int32): (float64, float64) =
      (lo[r * chans + c].float64, hi[r * chans + c].float64)
    for r in 0 ..< m: x[r] = clamp(rhs[r * chans + c] / diag[r], bound(r.int32)[0], bound(r.int32)[1])
    for patch in patches:
      var bn = 0'f64
      for r in patch: bn += rhs[r * chans + c] * rhs[r * chans + c]
      if bn == 0:
        for r in patch: x[r] = 0
        continue
      for r in patch: held[r] = false
      for pass in 0 .. 1:
        # (pass 1: only if pass 0 left colors past their bounds, which are held there)
        if pass == 1:
          var any = false
          for r in patch:
            let (a, b) = bound(r)
            if x[r] < a or x[r] > b:
              x[r] = clamp(x[r], a, b)
              held[r] = true
              any = true
          if not any: break
        template mul(v, outv: seq[float64]) =
          for r in patch:
            if held[r]: continue
            var s = diag[r] * v[r]
            for q in rowStart[r] ..< rowStart[r + 1]: s += val[q] * v[col[q]]
            outv[r] = s
        mul(x, ap)
        var rz = 0'f64
        for r in patch:
          if held[r]:
            res[r] = 0
            z[r] = 0
            p[r] = 0
            continue
          res[r] = rhs[r * chans + c] - ap[r]
          z[r] = res[r] / diag[r]
          p[r] = z[r]
          rz += res[r] * z[r]
        let tol = 1e-12 * bn
        for iter in 0 ..< 500:
          var rr = 0'f64
          for r in patch: rr += res[r] * res[r]
          if rr <= tol: break
          mul(p, ap)
          var pap = 0'f64
          for r in patch:
            if not held[r]: pap += p[r] * ap[r]
          if pap <= 0: break
          let alpha = rz / pap
          var rz2 = 0'f64
          for r in patch:
            if held[r]: continue
            x[r] += alpha * p[r]
            res[r] -= alpha * ap[r]
            z[r] = res[r] / diag[r]
            rz2 += res[r] * z[r]
          let beta = rz2 / rz
          rz = rz2
          for r in patch:
            if not held[r]: p[r] = z[r] + beta * p[r]
    for i in 0 ..< n:
      let u = unk[i]
      if u < 0: continue
      let y = clamp(x[u].float32, lo[u * chans + c], hi[u * chans + c])
      if c < 3: direct[i][c] = y
      else: anim[i * slots + c - 3] = y

proc sampleLight*(g: Geometry, lights: seq[Light], ambient: Vec3, pos, nrm: seq[Vec3], soft = 0'f32): seq[Vec3] =
  ## The light the bake would give points on surfaces facing nrm (before
  ## rounding to 0..255, not clamped).
  if pos.len == 0: return
  g.updateBvh()
  result = newSeq[Vec3](pos.len)
  var (pr, _, _) = g.sortedLights(lights)
  var lgrid = buildLightGrid(pr)
  var slot = newSeq[int32](pr.len + 1)
  for s in slot.mitems: s = -1
  var two = newSeq[bool](pos.len)
  var toCenter = newSeq[Vec3](pos.len)
  var outAnim = @[0'f32]
  var (p, n) = (pos, nrm)
  var w = Work(bvh: addr bvhCache, lgrid: addr lgrid, soft: soft,
               pos: cast[ptr UncheckedArray[Vec3]](p[0].addr),
               nrm: cast[ptr UncheckedArray[Vec3]](n[0].addr),
               toCenter: cast[ptr UncheckedArray[Vec3]](toCenter[0].addr),
               twoSided: cast[ptr UncheckedArray[bool]](two[0].addr),
               outSum: cast[ptr UncheckedArray[Vec3]](result[0].addr),
               slot: cast[ptr UncheckedArray[int32]](slot[0].addr),
               outAnim: cast[ptr UncheckedArray[float32]](outAnim[0].addr))
  if pr.len > 0: w.lights = cast[ptr UncheckedArray[Light]](pr[0].addr)
  shade(w.addr, 0, pos.len)
  for r in result.mitems: r += ambient

proc bakeLighting*(g: Geometry, lights: seq[Light], ambient: Vec3, soft = 0'f32,
                   bounce = Bounce(), full = false, fit = false): int =
  ## Sets every lit face corner's color to ambient (0..1) plus the lights'
  ## light (and, with bounce.passes, the light bouncing off the faces), and its
  ## light layers to the animated lights' (corners that override the lights
  ## keep theirs and get none); returns how many corners changed. Bumps
  ## g.version if any did. Works out again only the corners the changes since
  ## the last bake reach, unless full (lastBake tells how many). With fit, the
  ## lights' light at the corners is fitted to light samples across the faces
  ## (fitCorners).
  g.updateBvh()
  let gridEmpty = bvhCache.tris.len == 0
  lastBake = BakeStats()
  var faces = FaceSigs(first: @[0'i32])
  var pos, nrm, toCenter: seq[Vec3]
  var two: seq[bool]
  var at: seq[(int32, int32)]           # (face, corner) of each entry (corner -1 - n: light sample n)
  var cornerOf: seq[int32]              # each entry's colored corner (-1: a light sample)
  var probe: seq[bool]                  # each entry: a light sample
  var samples: seq[FitSample]
  var entryOf: seq[int32]               # each entry's face record
  # Every colored corner, overriding the lights or not (the bounces' rays reach them all).
  var allPos, allNrm, allToCenter: seq[Vec3]
  var allTwo: seq[bool]
  var allEntry: seq[int32]
  var faceBase = newSeq[int32](g.faces.len)
  var faceColored = newSeq[int32](g.faces.len)
  var faceTwo = newSeq[bool](g.faces.len)
  var litOf = newSeq[bool](g.faces.len)
  for fi, f in g.faces: litOf[fi] = f.isLit and not g.inHiddenPiece(f)
  let (smoothBase, smoothN, flushOf) = g.smoothNormals(litOf)
  var shadeNrm: seq[Vec3]               # each entry's smooth normal (its face's when not smoothed)
  var scos: seq[float32]                # each entry's face's Smooth light angle's cosine (2: off)
  for fi, f in g.faces:
    faceBase[fi] = -1
    faceTwo[fi] = (f.flags and gfTwoSided) != 0
    let hidden = g.inHiddenPiece(f)
    let lit = litOf[fi]
    let casts = f.castsShadow and not hidden
    if not lit and not casts: continue
    let e = faces.entries.int32
    let sb = smoothBase[fi]
    if sb >= 0: faces.addFace(g, f, lit, casts, smoothN.toOpenArray(sb, sb + f.verts.len - 1))
    else: faces.addFace(g, f, lit, casts)
    let sc = if sb >= 0: cos(degToRad(f.light.smooth.float64)).float32 else: 2'f32
    faces.shaded.add pos.len.int32
    faces.colored.add(if lit: allPos.len.int32 else: -1'i32)
    if lit:
      let n = g.normal(f)
      let c = g.center(f)
      faceBase[fi] = allPos.len.int32
      for k, v in f.verts:
        if k >= f.colors.len: break
        let p = g.points[v]
        let toC = c - p
        let dc = toC.length
        let q = if dc > 1e-6: p + toC * (min(CornerInset, dc * 0.05) / dc) else: p
        let all = allPos.len.int32
        allPos.add q
        allNrm.add n
        allToCenter.add toC
        allTwo.add faceTwo[fi]
        allEntry.add e
        inc faceColored[fi]
        if f.animAt(k).manual: continue
        pos.add q
        nrm.add n
        shadeNrm.add(if sb >= 0: smoothN[sb + k] else: n)
        scos.add sc
        toCenter.add toC
        two.add faceTwo[fi]
        at.add (fi.int32, k.int32)
        cornerOf.add all
        entryOf.add e
        probe.add false
      if fit and f.fittable:
        let first = pos.len
        g.faceSamples(f, n, pos, samples)
        for s in first ..< pos.len:
          let si = samples.len - (pos.len - s)
          nrm.add n
          if sb >= 0:
            # The corners' smooth normals, mixed as the sample's colors are.
            let smp = addr samples[si]
            var m = vec3(0, 0, 0)
            for r in 0 ..< smp.rows:
              for j in 0 .. 2: m += smoothN[sb + smp.k[r][j]] * smp.a[r][j]
            shadeNrm.add(if m.length > 1e-6: m.normalize else: n)
          else: shadeNrm.add n
          scos.add sc
          toCenter.add c - pos[s]
          two.add faceTwo[fi]
          at.add (fi.int32, int32(-1 - si))
          cornerOf.add -1
          entryOf.add e
          probe.add true
    faces.shadedN.add int32(pos.len - faces.shaded[e])
    faces.coloredN.add faceColored[fi]
  var layers = newSeq[seq[LightLayer]](g.faces.len)
  if pos.len == 0:
    for fi in 0 ..< g.faces.len:
      if g.faces[fi].lightAnims.len > 0:
        g.faces[fi].lightAnims.setLen 0
        inc result
    if result > 0: g.bump()
    return
  var (pr, sigs, order) = g.sortedLights(lights)
  var lgrid = buildLightGrid(pr)
  var faceOf = newSeq[int32](pos.len)
  for i, (fi, k) in at: faceOf[i] = fi
  # The animated lights' columns, in their order in the list given (layers come out in it).
  var slot = newSeq[int32](pr.len + 1)
  var animated: seq[int]
  for k, l in pr:
    slot[k] = -1
    if l.anim.mode != amNone and l.anim.period > 0 and l.other != l.color: animated.add k
  animated.sort(proc(a, b: int): int = cmp(order[a], order[b]))
  var animSigs: seq[LightSig]
  for j, k in animated:
    slot[k] = j.int32
    animSigs.add sigs[k]
  let slots = animated.len

  # --- direct light: which corners to shade again
  let dc = addr directCache
  let reach = nearReach(soft)
  var all = full or not dc.valid or dc.soft != soft or dc.gridEmpty != gridEmpty or dc.fit != fit
  var changedLights: seq[Light]
  if not all:
    var (i, j) = (0, 0)
    while i < dc.sigs.len or j < sigs.len:
      let d = if i >= dc.sigs.len: 1 elif j >= sigs.len: -1 else: cmpSig(dc.sigs[i], sigs[j])
      if d == 0:
        inc i
        inc j
      elif d < 0:
        changedLights.add dc.lights[i]
        inc i
      else:
        changedLights.add pr[j]
        inc j
    for l in changedLights:
      if l.kind == lkDirectional: all = true
  var todo: seq[int32]
  var oldOf: seq[int32]                 # each kept corner's place in the cache
  if all:
    todo = newSeq[int32](pos.len)
    for i in 0 ..< pos.len: todo[i] = i.int32
  else:
    let (match, used) = matchFaces(dc.faces, faces)
    let boxes = changedBoxes(dc.faces, faces, match, used)
    # How far a corner's light can depend on the geometry beside it (see
    # nearReach): a corner some light reached shades its own spot only (and,
    # with soft shadows, the spots around it); a dark one looks further.
    let litPad = (if soft > 0: soft + BuriedDepth else: 0'f32) + RayLift + 1
    let litSpread = soft
    let darkSpread = max(soft, UncoverSteps[^1])
    # The lights whose shadow rays could pass through a box...
    var cand: seq[Light]
    for l in pr:
      if not l.shadows: continue
      if l.kind == lkDirectional:
        cand.add l
        continue
      for (lo, hi) in boxes:
        # (its reach, plus a corner's spread and a box's pad, each up to reach)
        if boxDistance(l.pos, lo, hi) <= l.radius * 1.001'f32 + 2 * reach + 0.1'f32:
          cand.add l
          break
    # (A light can matter to a corner only within its radius and the corner's spread.)
    var candGrid = buildLightGrid(cand, darkSpread + 0.1'f32)
    var changedGrid = buildLightGrid(changedLights, darkSpread + 0.1'f32)
    oldOf = newSeq[int32](pos.len)
    var wasDark = newSeq[bool](pos.len)
    for i in 0 ..< pos.len:
      let e = entryOf[i]
      let o = match[e]
      if o >= 0:
        oldOf[i] = dc.faces.shaded[o] + (i.int32 - faces.shaded[e])
        wasDark[i] = dc.dark[oldOf[i]]
    var hit = newSeq[bool](pos.len)
    var boxList = boxes
    var cw = DirectCheck(pos: cast[ptr UncheckedArray[Vec3]](pos[0].addr),
                         nrm: cast[ptr UncheckedArray[Vec3]](shadeNrm[0].addr),
                         twoSided: cast[ptr UncheckedArray[bool]](two[0].addr),
                         dark: cast[ptr UncheckedArray[bool]](wasDark[0].addr),
                         entry: cast[ptr UncheckedArray[int32]](entryOf[0].addr),
                         match: cast[ptr UncheckedArray[int32]](match[0].unsafeAddr),
                         boxCount: boxList.len, changedGrid: changedGrid.addr, candGrid: candGrid.addr,
                         litPad: litPad, reach: reach, litSpread: litSpread, darkSpread: darkSpread,
                         hit: cast[ptr UncheckedArray[bool]](hit[0].addr))
    if boxList.len > 0: cw.boxes = cast[ptr UncheckedArray[(Vec3, Vec3)]](boxList[0].addr)
    if changedLights.len > 0: cw.changed = cast[ptr UncheckedArray[Light]](changedLights[0].addr)
    if cand.len > 0: cw.cand = cast[ptr UncheckedArray[Light]](cand[0].addr)
    let threads = threadsFor(pos.len div 16)
    if threads == 1:
      checkDirect(cw.addr, 0, pos.len)
    else:
      var ts = newSeq[Thread[DirectSlice]](threads)
      let per = (pos.len + threads - 1) div threads
      for t in 0 ..< threads:
        createThread(ts[t], directSlice, (cw.addr, min(t * per, pos.len), min((t + 1) * per, pos.len)))
      joinThreads(ts)
    for i in 0 ..< pos.len:
      if hit[i]: todo.add i.int32
  lastBake.corners = pos.len
  lastBake.shaded = todo.len
  lastBake.full = all

  # --- shade them
  let n = todo.len
  var sPos, sNrm, sTo: seq[Vec3]
  var sTwo: seq[bool]
  var sFace: seq[int32]
  var sProbe: seq[bool]
  var sSn: seq[Vec3]
  for i in todo:
    sPos.add pos[i]
    sNrm.add nrm[i]
    sSn.add shadeNrm[i]
    sTo.add toCenter[i]
    sTwo.add two[i]
    sFace.add faceOf[i]
    sProbe.add probe[i]
  var sOut = newSeq[Vec3](n)
  var sDark = newSeq[bool](n + 1)
  var sCovered = newSeq[bool](n + 1)
  var sAnim = newSeq[float32](n * slots + 1)
  if n > 0:
    var w = Work(bvh: addr bvhCache, lgrid: addr lgrid, soft: soft,
                 pos: cast[ptr UncheckedArray[Vec3]](sPos[0].addr),
                 nrm: cast[ptr UncheckedArray[Vec3]](sNrm[0].addr),
                 snrm: cast[ptr UncheckedArray[Vec3]](sSn[0].addr),
                 toCenter: cast[ptr UncheckedArray[Vec3]](sTo[0].addr),
                 twoSided: cast[ptr UncheckedArray[bool]](sTwo[0].addr),
                 faceOf: cast[ptr UncheckedArray[int32]](sFace[0].addr),
                 outSum: cast[ptr UncheckedArray[Vec3]](sOut[0].addr),
                 outDark: cast[ptr UncheckedArray[bool]](sDark[0].addr),
                 probe: cast[ptr UncheckedArray[bool]](sProbe[0].addr),
                 outCovered: cast[ptr UncheckedArray[bool]](sCovered[0].addr),
                 slot: cast[ptr UncheckedArray[int32]](slot[0].addr), slots: slots,
                 outAnim: cast[ptr UncheckedArray[float32]](sAnim[0].addr))
    if pr.len > 0: w.lights = cast[ptr UncheckedArray[Light]](pr[0].addr)
    runShade(w.addr, n)
  # Kept corners' animated-light columns: where the same light was.
  var oldColumn = newSeq[int32](slots)
  var columnUsed = newSeq[bool](dc.animSigs.len)
  for j in 0 ..< slots:
    oldColumn[j] = -1
    if all: continue
    for oj in 0 ..< dc.animSigs.len:
      if not columnUsed[oj] and cmpSig(dc.animSigs[oj], animSigs[j]) == 0:
        oldColumn[j] = oj.int32
        columnUsed[oj] = true
        break
  let oldSlots = dc.animSigs.len
  var direct = newSeq[Vec3](pos.len)
  var dark = newSeq[bool](pos.len)
  var covered = newSeq[bool](pos.len)
  var outAnim = newSeq[float32](pos.len * slots)
  var t = 0
  for i in 0 ..< pos.len:
    if t < n and todo[t] == i:
      direct[i] = sOut[t]
      dark[i] = sDark[t]
      covered[i] = sCovered[t]
      for j in 0 ..< slots: outAnim[i * slots + j] = sAnim[t * slots + j]
      inc t
    else:
      let o = oldOf[i]
      direct[i] = dc.direct[o]
      dark[i] = dc.dark[o]
      covered[i] = dc.covered[o]
      for j in 0 ..< slots:
        if oldColumn[j] >= 0: outAnim[i * slots + j] = dc.anim[o * oldSlots + oldColumn[j]]
  dc[] = DirectCache(valid: true, soft: soft, gridEmpty: gridEmpty, faces: faces, lights: pr,
                     sigs: sigs, animSigs: animSigs, direct: direct, dark: dark, covered: covered,
                     anim: outAnim, fit: fit)
  if fit:
    g.fitCorners(faces.words, at, samples, pos, nrm, scos, two, covered, flushOf, direct, outAnim, slots)
  if samples.len > 0:
    # From here on, only the corners.
    var keep = 0
    for i in 0 ..< pos.len:
      if at[i][1] < 0: continue
      at[keep] = at[i]
      cornerOf[keep] = cornerOf[i]
      direct[keep] = direct[i]
      for j in 0 ..< slots: outAnim[keep * slots + j] = outAnim[i * slots + j]
      inc keep
    at.setLen keep
    cornerOf.setLen keep
    direct.setLen keep
    outAnim.setLen keep * slots
    pos.setLen keep               # (only its length counts from here on)

  # Per corner and animated light: how its color moves with that light's
  # animation (the light's change, times how much of it arrives).
  var animDelta = newSeq[Vec3](pos.len * slots)
  for i in 0 ..< pos.len:
    for j, li in animated:
      let amount = outAnim[i * slots + j]
      if amount > 0: animDelta[i * slots + j] = (pr[li].other - pr[li].color) * amount
  var total = newSeq[Vec3](pos.len)
  for i in 0 ..< pos.len: total[i] = ambient + direct[i]
  if bounce.passes > 0 and not gridEmpty and bounce.albedo.len == g.faces.len:
    # --- bounce rays: which colored corners trace them again
    let bc = addr bounceCache
    let colored = allPos.len
    var dirs = bounceDirs()
    var traceAll = full or not bc.valid
    var tAll: seq[int32]
    var oldCol: seq[int32]              # each kept colored corner's place in the cache
    var newOfOld: seq[int32]            # each cached colored corner's place now (-1: gone)
    if not traceAll:
      let (match, used) = matchFaces(bc.faces, faces)
      let boxes = changedBoxes(bc.faces, faces, match, used)
      newOfOld = newSeq[int32](bc.rows.first.len - 1)
      for s in newOfOld.mitems: s = -1
      oldCol = newSeq[int32](colored)
      for e in 0 ..< faces.entries:
        let o = match[e]
        if o < 0 or faces.colored[e] < 0: continue
        for k in 0 ..< faces.coloredN[e]:
          newOfOld[bc.faces.colored[o] + k] = faces.colored[e] + k.int32
          oldCol[faces.colored[e] + k] = bc.faces.colored[o] + k.int32
      var hit = newSeq[bool](colored)
      var wasBuried = newSeq[bool](colored)
      for c in 0 ..< colored:
        if match[allEntry[c]] >= 0: wasBuried[c] = bc.buried[oldCol[c]]
      var boxLo, boxHi: seq[Vec3]
      for (lo, hi) in boxes:
        boxLo.add lo
        boxHi.add hi
      if colored > 0:
        var cw = BounceCheck(pos: cast[ptr UncheckedArray[Vec3]](allPos[0].addr),
                             nrm: cast[ptr UncheckedArray[Vec3]](allNrm[0].addr),
                             twoSided: cast[ptr UncheckedArray[bool]](allTwo[0].addr),
                             buried: cast[ptr UncheckedArray[bool]](wasBuried[0].addr),
                             entry: cast[ptr UncheckedArray[int32]](allEntry[0].addr),
                             match: cast[ptr UncheckedArray[int32]](match[0].unsafeAddr),
                             boxes: boxes.len, dirs: cast[ptr UncheckedArray[Vec3]](dirs[0].addr),
                             hit: cast[ptr UncheckedArray[bool]](hit[0].addr))
        if boxes.len > 0:
          cw.boxLo = cast[ptr UncheckedArray[Vec3]](boxLo[0].addr)
          cw.boxHi = cast[ptr UncheckedArray[Vec3]](boxHi[0].addr)
        let threads = if boxes.len == 0: 1 else: threadsFor(colored div 16)
        if threads == 1:
          checkBounce(cw.addr, 0, colored)
        else:
          var ts = newSeq[Thread[CheckSlice]](threads)
          let per = (colored + threads - 1) div threads
          for t in 0 ..< threads:
            createThread(ts[t], checkSlice, (cw.addr, min(t * per, colored), min((t + 1) * per, colored)))
          joinThreads(ts)
      for c in 0 ..< colored:
        if not hit[c]:
          # Every corner a kept list reaches is still there (a gone one would be in a box).
          let oc = oldCol[c]
          for e in bc.rows.first[oc] ..< bc.rows.first[oc + 1]:
            if newOfOld[bc.rows.slot[e]] < 0:
              hit[c] = true
              break
        if hit[c]: tAll.add c.int32
    else:
      tAll = newSeq[int32](colored)
      for c in 0 ..< colored: tAll[c] = c.int32
    lastBake.colored = colored
    lastBake.traced = tAll.len
    var fresh: BounceRows
    var freshBuried = newSeq[bool](tAll.len + 1)
    if tAll.len > 0:
      var tPos, tNrm, tTo: seq[Vec3]
      var tTwo: seq[bool]
      for c in tAll:
        tPos.add allPos[c]
        tNrm.add allNrm[c]
        tTo.add allToCenter[c]
        tTwo.add allTwo[c]
      var tw = TraceWork(bvh: addr bvhCache,
                         pos: cast[ptr UncheckedArray[Vec3]](tPos[0].addr),
                         nrm: cast[ptr UncheckedArray[Vec3]](tNrm[0].addr),
                         toCenter: cast[ptr UncheckedArray[Vec3]](tTo[0].addr),
                         twoSided: cast[ptr UncheckedArray[bool]](tTwo[0].addr),
                         faceTwo: cast[ptr UncheckedArray[bool]](faceTwo[0].addr),
                         faceBase: cast[ptr UncheckedArray[int32]](faceBase[0].addr),
                         faceColored: cast[ptr UncheckedArray[int32]](faceColored[0].addr),
                         dirs: cast[ptr UncheckedArray[Vec3]](dirs[0].addr),
                         outBuried: cast[ptr UncheckedArray[bool]](freshBuried[0].addr))
      fresh = traceBounces(tw.addr, tAll.len)
    var rows: BounceRows
    var buried = newSeq[bool](colored)
    rows.first = newSeqOfCap[int32](colored + 1)
    rows.first.add 0
    var t = 0
    for c in 0 ..< colored:
      if t < tAll.len and tAll[t] == c:
        for e in fresh.first[t] ..< fresh.first[t + 1]:
          rows.slot.add fresh.slot[e]
          rows.weight.add fresh.weight[e]
        buried[c] = freshBuried[t]
        inc t
      else:
        let oc = oldCol[c]
        for e in bc.rows.first[oc] ..< bc.rows.first[oc + 1]:
          rows.slot.add newOfOld[bc.rows.slot[e]]
          rows.weight.add bc.rows.weight[e]
        buried[c] = bc.buried[oc]
      rows.first.add rows.slot.len.int32
    bc[] = BounceCache(valid: true, faces: faces, rows: move rows, buried: buried)
    # What each colored corner gives back of the light arriving there.
    var back = newSeq[Vec3](colored)
    for fi in 0 ..< g.faces.len:
      if faceBase[fi] < 0: continue
      let a = clamp(bounce.albedo[fi], vec3(0, 0, 0), vec3(1, 1, 1)) * max(bounce.strength, 0)
      for k in 0 ..< faceColored[fi]: back[faceBase[fi] + k] = a
    # The light arriving at each colored corner: the lights' (no ambient) first...
    var arrive = newSeq[Vec3](colored)
    for fi in 0 ..< g.faces.len:
      if faceBase[fi] < 0: continue
      let f = g.faces[fi]
      for k in 0 ..< faceColored[fi]:
        if f.animAt(k).manual:
          let c = f.colors[k]
          arrive[faceBase[fi] + k] = max(vec3(c[0].float32, c[1].float32, c[2].float32) / 255 - ambient,
                                         vec3(0, 0, 0))
    for i in 0 ..< pos.len: arrive[cornerOf[i]] = direct[i]
    var arriveAnim = newSeq[Vec3](colored * slots)
    for i in 0 ..< pos.len:
      for j in 0 ..< slots:
        arriveAnim[cornerOf[i] * slots + j] = animDelta[i * slots + j]
    # ...then each pass's bounce, which only the baked corners take in (each
    # corner's sum on its own, so split across threads).
    for pass in 1 .. bounce.passes:
      var next = newSeq[Vec3](colored)
      var nextAnim = newSeq[Vec3](colored * slots + 1)
      arriveAnim.setLen colored * slots + 1
      var pw = PassWork(first: cast[ptr UncheckedArray[int32]](bc.rows.first[0].addr),
                        cornerOf: cast[ptr UncheckedArray[int32]](cornerOf[0].addr),
                        arrive: cast[ptr UncheckedArray[Vec3]](arrive[0].addr),
                        back: cast[ptr UncheckedArray[Vec3]](back[0].addr),
                        arriveAnim: cast[ptr UncheckedArray[Vec3]](arriveAnim[0].addr),
                        next: cast[ptr UncheckedArray[Vec3]](next[0].addr),
                        nextAnim: cast[ptr UncheckedArray[Vec3]](nextAnim[0].addr),
                        total: cast[ptr UncheckedArray[Vec3]](total[0].addr), slots: slots)
      if bc.rows.slot.len > 0:
        pw.slot = cast[ptr UncheckedArray[int32]](bc.rows.slot[0].addr)
        pw.weight = cast[ptr UncheckedArray[float32]](bc.rows.weight[0].addr)
      if animDelta.len > 0: pw.animDelta = cast[ptr UncheckedArray[Vec3]](animDelta[0].addr)
      let threads = threadsFor(bc.rows.slot.len div 512)
      if threads == 1:
        bouncePass(pw.addr, 0, pos.len)
      else:
        var ts = newSeq[Thread[PassSlice]](threads)
        let per = (pos.len + threads - 1) div threads
        for t in 0 ..< threads:
          createThread(ts[t], passSlice, (pw.addr, min(t * per, pos.len), min((t + 1) * per, pos.len)))
        joinThreads(ts)
      arrive = move next
      arriveAnim = move nextAnim
  for i, (fi, k) in at:
    let c = rgb8(total[i])
    var col = addr g.faces[fi].colors[k]
    if col[0] != c[0] or col[1] != c[1] or col[2] != c[2]:
      col[0] = c[0]
      col[1] = c[1]
      col[2] = c[2]
      inc result
    for j, li in animated:
      let delta = animDelta[i * slots + j]
      if delta == vec3(0, 0, 0): continue
      var m = pr[li].anim
      m.manual = false
      m.color = rgb8(total[i] + delta)
      if m.color != c: layers[fi].add LightLayer(corner: k, anim: m)
  for fi in 0 ..< g.faces.len:
    if g.faces[fi].lightAnims != layers[fi]:
      g.faces[fi].lightAnims = move layers[fi]
      inc result
  if result > 0: g.bump()

{.pop.}

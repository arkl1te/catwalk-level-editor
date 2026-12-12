## CSG Extrude subtract: a convex cutter taken out of other brushes, each
## sliced the way the cutter's faces would fill the space around it if pushed
## straight out along their normals. The cutter's straight sides (the faces
## all parallel to one axis, round it: a cylinder's, a box's walls) each take
## the wedge out from the axis between their corners, all the way through
## the brush, so the slices are a cylinder's own joints. Its other faces (the
## ends) take its outline pushed straight out past them. A cutter with no
## straight sides all round (a ramp, a pyramid) is mitered instead: each bit
## of the brush goes to the face it lies farthest out from.

import std/[math, strformat, algorithm, sequtils]
import vmath
import geometry, geomops, spinextrude

proc d64(p: Vec3): DVec3 = dvec3(p.x.float64, p.y.float64, p.z.float64)
proc f32(p: DVec3): Vec3 = vec3(p.x.float32, p.y.float32, p.z.float32)

proc unitPlane(n: DVec3, d: float64): Plane =
  let l = n.length
  Plane(n: f32(n / l), d: (d / l).float32)

proc beyond(pi, pj: Plane): Plane =
  ## Where pi's distance is at least pj's: the half-space past their bisector on pi's side.
  unitPlane(d64(pj.n) - d64(pi.n), pj.d.float64 - pi.d.float64)

type CutRegion = object
  planes: seq[Plane]   ## Besides the brush's own.
  kinds: seq[int]      ## Per plane: -1 a cut between pieces, else the cutter's face it lies on.

proc regions(cp: seq[Plane], polys: seq[(int, seq[Vec3])]): tuple[regions: seq[CutRegion], mitered: bool] =
  ## The cutter's outside, split among its faces (see the module's notes).
  # The axis the most faces are parallel to (world Y, X, Z first on a tie).
  var cands = @[dvec3(0, 1, 0), dvec3(1, 0, 0), dvec3(0, 0, 1)]
  for i in 0 ..< cp.len:
    for j in i + 1 ..< cp.len:
      let c = d64(cp[i].n).cross(d64(cp[j].n))
      if c.length > 1e-3: cands.add c.normalize
  var axis = dvec3(0, 0, 0)
  var ring: seq[int]
  for a in cands:
    var r: seq[int]
    for i, pl in cp:
      if abs(d64(pl.n).dot(a)) < 1e-3: r.add i
    if r.len > ring.len:
      ring = r
      axis = a
  var corners: seq[DVec3]
  var polyOf = newSeq[seq[DVec3]](cp.len)
  for (i, poly) in polys:
    for p in poly:
      corners.add d64(p)
      polyOf[i].add d64(p)
  var c = dvec3(0, 0, 0)
  for p in corners: c += p
  c /= corners.len.float64
  # The straight sides have to go all round the axis, each between two of its corners.
  var straight = ring.len >= 3 and cp.allIt(it.dist(f32(c)) < -1e-3)
  var e1 = if abs(axis.x) < 0.9: dvec3(1, 0, 0) else: dvec3(0, 1, 0)
  e1 = (e1 - axis * axis.dot(e1)).normalize
  let e2 = axis.cross(e1)
  proc angleOf(p: DVec3): float64 =
    let v = p - c
    arctan2(v.dot(e2), v.dot(e1))
  var spans: seq[tuple[lo, hi: float64, face: int]]
  if straight:
    for i in ring:
      if polyOf[i].len < 3:
        straight = false
        break
      var mid = dvec3(0, 0, 0)
      for p in polyOf[i]: mid += p
      let phi = angleOf(mid / polyOf[i].len.float64)
      var lo, hi = 0.0
      for p in polyOf[i]:
        let d = floorMod(angleOf(p) - phi + PI, 2 * PI) - PI
        lo = min(lo, d)
        hi = max(hi, d)
      spans.add (floorMod(phi + lo, 2 * PI), floorMod(phi + lo, 2 * PI) + (hi - lo), i)
    if straight:
      spans.sort(proc(x, y: tuple[lo, hi: float64, face: int]): int = cmp(x.lo, y.lo))
      var total = 0.0
      for k, s in spans:
        total += s.hi - s.lo
        let next = if k + 1 < spans.len: spans[k + 1].lo else: spans[0].lo + 2 * PI
        if abs(next - s.hi) > 1e-4 or s.hi - s.lo >= PI: straight = false
      if abs(total - 2 * PI) > 1e-3: straight = false
  proc cutAt(t: float64, back: bool): Plane =
    # Through the axis at angle t, facing out of the wedge on its side.
    var n = axis.cross(e1 * cos(t) + e2 * sin(t))
    if back: n = -n
    unitPlane(n, n.dot(c))
  if not straight:
    result.mitered = true
    for i, pi in cp:
      var r = CutRegion(planes: @[pi.flipped], kinds: @[i])
      for j, pj in cp:
        if j == i: continue
        r.planes.add beyond(pi, pj)
        r.kinds.add -1
      result.regions.add r
    return
  # The sides: their wedge, through the whole brush.
  for s in spans:
    result.regions.add CutRegion(planes: @[cutAt(s.lo, true), cutAt(s.hi, false), cp[s.face].flipped],
                                 kinds: @[-1, -1, s.face])
  # The ends: inside every side, past this end more than past the others.
  var inRing = newSeq[bool](cp.len)
  for i in ring: inRing[i] = true
  for i, pi in cp:
    if inRing[i]: continue
    var r = CutRegion(planes: @[pi.flipped], kinds: @[i])
    for j in ring:
      r.planes.add cp[j]
      r.kinds.add -1
    for j, pj in cp:
      if j == i or inRing[j]: continue
      r.planes.add beyond(pi, pj)
      r.kinds.add -1
    result.regions.add r

proc extrudeSubtract*(g: Geometry, cutter: int32, targets: seq[int32],
                      densityOf: proc(tex: string): float32,
                      into: Geometry): tuple[made, carved: seq[int32], mitered: bool, err: string] =
  ## The cutter (a convex brush, kept) taken out of each of the targets
  ## (convex brushes) it goes into, each sliced as the module's notes say.
  ## Faces on a target's sides keep its UVs and vertex colours, faces on the
  ## cutter's take its look (as CSG Subtract's cuts), the slices between
  ## pieces the target's first face's look and alignment. The pieces go into
  ## into (g, or an empty geometry for a preview), each in its target's
  ## group; carved lists the targets for the caller to remove; targets the
  ## cutter doesn't go into are left alone. All or nothing.
  proc fail(s: string): tuple[made, carved: seq[int32], mitered: bool, err: string] = (@[], @[], false, s)
  let byPiece = g.pieceFaces
  if cutter < 0 or cutter >= g.pieces.len: return fail("The selection changed")
  if not g.pieces[cutter].brush or not g.isConvexClosed(byPiece[cutter]):
    return fail(&"The cutter (piece {cutter}, selected first) has to be a convex brush: join its parts with CSG: Convex merge")
  let (cp, cf) = g.planesOf(byPiece[cutter])
  let cpolys = solidFromPlanes(cp)
  if volumeOf(cpolys) <= CarveVol: return fail("The cutter has no volume")
  let (regs, mitered) = regions(cp, cpolys)
  result.mitered = mitered
  var srcs: seq[CarveSrc]
  var csrc: seq[int]
  for fi in cf:
    csrc.add srcs.len
    srcs.add g.faceSrc(fi)
  type Plan = object
    group, coll: int32
    solids: seq[CarveSolid]
  var plans: seq[Plan]
  for pc in targets:
    if pc == cutter or pc < 0 or pc >= g.pieces.len: continue
    if not g.pieces[pc].brush or not g.isConvexClosed(byPiece[pc]):
      return fail(&"Piece {pc} isn't a convex brush: Extrude subtract slices brushes only")
    let (tp, tf) = g.planesOf(byPiece[pc])
    let all = volumeOf(tp)
    let taken = volumeOf(tp & cp)
    if taken <= CarveVol: continue
    var tsrc: seq[int]
    for fi in tf:
      tsrc.add srcs.len
      srcs.add g.faceSrc(fi)
    let cut = srcs.len
    srcs.add g.cutSrc(tf[0], densityOf)
    var plan = Plan(group: g.pieces[pc].group, coll: g.pieces[pc].coll)
    var kept = 0.0
    for r in regs:
      var s = CarveSolid(planes: tp & r.planes, src: tsrc)
      for k in r.kinds: s.src.add(if k < 0: cut else: csrc[k])
      let v = volumeOf(s.planes)
      if v <= CarveVol: continue
      if bent(s.planes):
        return fail(&"A piece of brush {pc} came out too thin to build: move the cutter a little")
      kept += v
      plan.solids.add s
    # Every bit of the brush either kept or taken, else a piece came out
    # broken (corners closer than solidFromPlanes keeps apart).
    if abs(all - taken - kept) > max(1.0, all * 1e-3):
      return fail(&"A piece of brush {pc} came out too thin to build: move the cutter a little")
    plans.add plan
    result.carved.add pc
  if result.carved.len == 0: return fail("The cutter doesn't go into any of the other selected brushes")
  # Nothing fails from here on.
  for plan in plans:
    result.made.add into.addCarved(plan.solids, srcs, densityOf, plan.group, plan.coll)

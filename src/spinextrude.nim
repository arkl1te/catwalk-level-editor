## Spin extrude: faces swept around an axis through an anchor point, in
## segments (Blender's Spin, built from brushes). Each segment is one convex
## brush: the face turned to the segment's start (its near cap, facing back)
## and to its end (its far cap), joined along the face's edges. Next segments
## share their caps, so the brushes meet without gaps.
##
## The face turns the way its front faces, so it sweeps out of the piece it
## belongs to. Corners on the axis stay put: a face with an edge on the axis
## makes wedges. Everything is worked out in float64 from the corners, never
## from planes (solidFromPlanes merges corners closer than 0.1, which dense
## segments near the axis are), and every segment is checked to be convex
## before anything is made.

import std/[math, strformat, sequtils, algorithm, sets]
import vmath
import geometry, geomops

const
  MaxSpinSegments* = 64
  MaxSpinRings* = 32
  MaxSpinAngle* = 360.0
  OnAxis = 0.01'f64     ## Corners this close to the axis are on it: they stay put.
  MinChord = 0.02'f64   ## Turned corners closer than this would weld into one.
  EdgeMatch = 0.01'f32  ## A neighbour face's corner this close to an edge end shares that end.

type
  SpinPart* = enum spNear, spFar, spSide
  SpinPoly* = object
    corners*: seq[DVec3]       ## Counter-clockwise seen from outside the segment.
    part*: SpinPart
    edge*: int                 ## spSide: swept from face corners edge .. edge + 1.
    src*: seq[int]             ## Each corner's face corner...
    turn*: seq[float64]        ## ...and how far it turned to get there (radians, signed).
    lift*: float64             ## How far its segment was raised along the axis (rise per step).
  SpinSolid* = seq[SpinPoly]
  SpinSweep* = object
    solids*: seq[SpinSolid]
    corners*: seq[DVec3]       ## The face's corners (repeated ones dropped).
    radius*: seq[float64]      ## Each one's distance from the axis.
    ahead*: seq[DVec3]         ## Which way each one sets off (unit; zero on the axis).
    up*: DVec3                 ## The axis (unit): the way rise lifts the segments.
    err*: string

proc newell(ps: openArray[DVec3]): DVec3 =
  for i in 0 ..< ps.len:
    let a = ps[i]
    let b = ps[(i + 1) mod ps.len]
    result.x += (a.y - b.y) * (a.z + b.z)
    result.y += (a.z - b.z) * (a.x + b.x)
    result.z += (a.x - b.x) * (a.y + b.y)

proc middle(ps: openArray[DVec3]): DVec3 =
  for p in ps: result += p
  result /= ps.len.float64

proc turned(p, anchor, u: DVec3, angle: float64): DVec3 =
  ## p turned about the line through anchor along the unit u (Rodrigues).
  let v = p - anchor
  let (c, s) = (cos(angle), sin(angle))
  anchor + v * c + u.cross(v) * s + u * (u.dot(v) * (1 - c))

proc spinSweep*(face: openArray[DVec3], anchor, axis: DVec3, angleDeg: float64,
                segments: int, rise = 0.0): SpinSweep =
  ## The segments of face (corners counter-clockwise seen from its front)
  ## turned angleDeg about the axis through anchor, or why it can't be done.
  ## rise: each segment is moved that much further along the axis than the
  ## one before (negative: back), as steps of a spiral or corner staircase;
  ## a move changes no segment's shape, so it can't make one fail.
  proc fail(s: string): SpinSweep = SpinSweep(err: s)
  if segments < 1 or segments > MaxSpinSegments:
    return fail(&"Segments must be 1 to {MaxSpinSegments}")
  if not (angleDeg > 0 and angleDeg <= MaxSpinAngle):
    return fail("The angle must be more than 0° and at most 360°")
  if angleDeg / segments.float64 >= 180:
    return fail("Each segment must turn less than 180°: add segments")
  var cs: seq[DVec3]
  for p in face:
    if cs.len == 0 or (p - cs[^1]).length > 1e-6: cs.add p
  while cs.len > 1 and (cs[0] - cs[^1]).length <= 1e-6: cs.setLen cs.len - 1
  let nn = newell(cs)
  if cs.len < 3 or nn.length < 1e-9: return fail("The face has no area")
  let n = nn.normalize
  if axis.length < 1e-9: return fail("The axis has no direction")
  let u = axis.normalize
  if abs(n.dot(u)) > 0.9999:
    return fail("The face is square to the axis, so it would only turn within its own plane: pick another axis")
  var extent = 0.0
  for p in cs: extent = max(extent, (p - anchor).length)
  # A small share of the size: tol for which way corners go, flat for faces.
  # Catwalk's corners carry float32 noise (1e-5 near the origin, 5e-4 at
  # 4096), which flat stays above, so a face that is flat but for that keeps
  # its quads; past it a face is twisted and split, and the segments come out
  # convex to within flat.
  let tol = max(1e-3, extent * 1e-5)
  let flat = max(1e-4, extent * 1e-6)
  # How fast each corner leaves the face's plane as it starts turning: the
  # face has to leave it forward everywhere (or backward everywhere, turning
  # the other way). Both ways means the axis runs through the face.
  var radius = newSeq[float64](cs.len)
  var speed = newSeq[float64](cs.len)
  var lo, hi = 0.0
  for k, p in cs:
    let v = p - anchor
    radius[k] = (v - u * u.dot(v)).length
    speed[k] = n.dot(u.cross(v))
    lo = min(lo, speed[k])
    hi = max(hi, speed[k])
  var sign = 1.0
  if hi > tol and lo >= -tol: sign = 1.0
  elif lo < -tol and hi <= tol: sign = -1.0
  elif hi <= tol and lo >= -tol:
    return fail("The face lies along the axis: turning doesn't move it")
  else:
    return fail("Part of the face would turn backward into the rest: put the anchor on an edge or corner " &
                "of the face, or off to its side")
  let delta = sign * angleDeg.degToRad / segments.float64
  var fixed = newSeq[bool](cs.len)
  var ahead = newSeq[DVec3](cs.len)
  for k in 0 ..< cs.len:
    if radius[k] < OnAxis:
      fixed[k] = true
    elif 2 * radius[k] * sin(abs(delta) / 2) < MinChord:
      return fail(&"A corner {radius[k]:.3f} from the axis would move less than {MinChord} a segment: " &
                  "use fewer segments, or put the anchor right on that corner")
    else:
      ahead[k] = (u.cross(cs[k] - anchor) * sign).normalize
  if fixed.allIt(it): return fail("The face lies on the axis")
  proc at(k: int, angle: float64): DVec3 =
    if fixed[k]: cs[k] else: turned(cs[k], anchor, u, angle)
  let m = cs.len
  for i in 0 ..< segments:
    let (ta, tb) = (delta * i.float64, delta * (i + 1).float64)
    var pa, pb: seq[DVec3]
    for k in 0 ..< m:
      pa.add at(k, ta)
      pb.add at(k, tb)
    var all = pa
    for k in 0 ..< m:
      if not fixed[k]: all.add pb[k]
    let centre = middle(all)
    var solid: SpinSolid
    var near = SpinPoly(part: spNear)
    for k in countdown(m - 1, 0):
      near.corners.add pa[k]
      near.src.add k
      near.turn.add ta
    solid.add near
    var far = SpinPoly(part: spFar, corners: pb)
    for k in 0 ..< m:
      far.src.add k
      far.turn.add tb
    solid.add far
    for k in 0 ..< m:
      let k1 = (k + 1) mod m
      if fixed[k] and fixed[k1]: continue      # an edge on the axis sweeps nothing
      var side = SpinPoly(part: spSide, edge: k)
      proc put(p: DVec3, c: int, t: float64) =
        side.corners.add p
        side.src.add c
        side.turn.add t
      put(pa[k], k, ta)
      put(pa[k1], k1, ta)
      if not fixed[k1]: put(pb[k1], k1, tb)
      if not fixed[k]: put(pb[k], k, tb)
      # Outward: away from the segment's middle (it's convex, checked below).
      let sn = newell(side.corners)
      if sn.length < 1e-9: continue
      if sn.dot(middle(side.corners) - centre) < 0:
        side.corners.reverse
        side.src.reverse
        side.turn.reverse
      if side.corners.len == 4:
        # Skew edges (not meeting the axis, not across or along it) sweep a
        # twisted quad: two triangles, split along the diagonal that bulges out.
        let pn = newell(side.corners).normalize
        let pc = middle(side.corners)
        if side.corners.anyIt(abs((it - pc).dot(pn)) > flat):
          proc tri(a, b, c: int): SpinPoly =
            SpinPoly(part: spSide, edge: k, corners: @[side.corners[a], side.corners[b], side.corners[c]],
                     src: @[side.src[a], side.src[b], side.src[c]],
                     turn: @[side.turn[a], side.turn[b], side.turn[c]])
          proc ahead(t: SpinPoly, p: DVec3): float64 =
            (p - t.corners[0]).dot(newell(t.corners).normalize)
          # Of the two diagonals, the one leaving the other corner behind.
          let (t0, t1) = (tri(0, 1, 2), tri(0, 2, 3))
          let (t2, t3) = (tri(0, 1, 3), tri(1, 2, 3))
          if ahead(t0, side.corners[3]) <= ahead(t2, side.corners[2]): (solid.add t0; solid.add t1)
          else: (solid.add t2; solid.add t3)
          continue
      solid.add side
    # Every face has the whole segment behind it, or the brush isn't convex.
    for poly in solid:
      let pn = newell(poly.corners).normalize
      let pc = middle(poly.corners)
      for p in all:
        if (p - pc).dot(pn) > 2 * flat:
          return fail("A segment wouldn't be convex: use more segments, or keep the face on one side of the axis")
    let back = newell(near.corners).normalize
    if not pb.anyIt((it - pa[0]).dot(back) < -tol):
      return fail("A segment would have no volume")
    if rise != 0:
      let lift = rise * i.float64
      for poly in solid.mitems:
        poly.lift = lift
        for c in poly.corners.mitems: c += u * lift
    result.solids.add solid
  result.corners = cs
  result.radius = radius
  result.ahead = ahead
  result.up = u

# --- brushes ---------------------------------------------------------------------------------

type SpinLook = object
  attr: FaceAttr
  map: UVMap          ## UVs and vertex colours, read at the corner each one came from.
  bent: bool          ## A side: its texture runs on around the turn...
  gu, gv: Vec3        ## ...by the map's UV gradients.
  fresh: bool         ## UVs mapped as new faces' are (attr's alignment), not from map.

proc d64(p: Vec3): DVec3 = dvec3(p.x.float64, p.y.float64, p.z.float64)
proc f32(p: DVec3): Vec3 = vec3(p.x.float32, p.y.float32, p.z.float32)

proc edgeNeighbour(g: Geometry, fi: int, p, q: Vec3, outward: Vec3): int =
  ## The face beside face fi across its edge p..q: one with corners at both
  ## ends, its own piece's first, facing most the way the edge points out of
  ## fi (a rail's top for its end face's top edge). -1 when there's none.
  result = -1
  let f = g.faces[fi]
  for pass in 0 .. 1:
    var best = 0.1'f32
    for h, nb in g.faces:
      if h == fi or nb.objectId != -1 or nb.verts.len < 3: continue
      if (pass == 0) != (nb.piece == f.piece): continue
      var hasP, hasQ = false
      for v in nb.verts:
        let c = g.points[v]
        if (c - p).length <= EdgeMatch: hasP = true
        if (c - q).length <= EdgeMatch: hasQ = true
      if not (hasP and hasQ): continue
      let d = g.normal(nb).dot(outward)
      if d > best:
        best = d
        result = h
    if result >= 0: return

type RingStrip* = object
  corners*: seq[DVec3]   ## Counter-clockwise as the face's.
  edge*: seq[int]        ## Per corner, the face's edge its edge to the next lies on (-1: a cut).

proc ringStrips*(face: openArray[DVec3], anchor, axis: DVec3, rings: int): tuple[strips: seq[RingStrip], err: string] =
  ## The face cut into rings strips across, evenly by distance out from the
  ## axis (along the way from the axis to the face's middle), so each turns
  ## into a ring of its own: more corners out along a spun floor for its
  ## light. rings 1: the face itself. Repeated corners dropped as spinSweep
  ## drops them.
  proc clean(st: var RingStrip) =
    # Corners on top of the next one go (the edge from the one kept is the next's).
    var i = 0
    while st.corners.len > 0 and i < st.corners.len:
      let j = (i + 1) mod st.corners.len
      if st.corners.len > 1 and (st.corners[i] - st.corners[j]).length <= 1e-6:
        st.corners.delete i
        st.edge.delete i
        if i >= st.corners.len: i = 0 else: discard
        if st.corners.len < 3: break
      else: inc i
  var whole = RingStrip()
  for k, p in face:
    whole.corners.add p
    whole.edge.add k
  if rings <= 1:
    whole.clean
    return (@[whole], "")
  if rings > MaxSpinRings: return (@[], &"Rings must be 1 to {MaxSpinRings}")
  if axis.length < 1e-9: return (@[], "The axis has no direction")
  let u = axis.normalize
  var mid = middle(face)
  let off = (mid - anchor) - u * u.dot(mid - anchor)
  if off.length < 1e-6:
    return (@[], "The face's middle is on the axis, so it has no way out from it to cut rings along")
  let r = off.normalize
  var lo = Inf
  var hi = -Inf
  for p in face:
    let t = (p - anchor).dot(r)
    lo = min(lo, t)
    hi = max(hi, t)
  if hi - lo < 1e-3:
    return (@[], "The face doesn't reach out from the axis, so it has no rings to cut: set Rings to 1")
  proc clip(st: RingStrip, c: float64, keepAbove: bool): RingStrip =
    # Sutherland-Hodgman against t = c, each corner keeping the edge it starts.
    let n = st.corners.len
    template f(p: DVec3): float64 = (if keepAbove: (p - anchor).dot(r) - c else: c - (p - anchor).dot(r))
    for i in 0 ..< n:
      let a = st.corners[i]
      let b = st.corners[(i + 1) mod n]
      let (fa, fb) = (f(a), f(b))
      let ina = fa >= 0
      let inb = fb >= 0
      if ina:
        result.corners.add a
        result.edge.add st.edge[i]
      if ina != inb:
        let x = a + (b - a) * (fa / (fa - fb))
        result.corners.add x
        result.edge.add(if ina: -1 else: st.edge[i])
  for j in 0 ..< rings:
    var st = whole
    if j > 0: st = st.clip(lo + (hi - lo) * j.float64 / rings.float64, true)
    if j < rings - 1: st = st.clip(lo + (hi - lo) * (j + 1).float64 / rings.float64, false)
    st.clean
    if st.corners.len >= 3: result.strips.add st

type SpinSeg* = tuple[face, seg: int]  ## A spun brush: which of the faces (its place in the list), which segment.

proc spinFacesSegs*(g: Geometry, faces: openArray[int], anchor, axis: Vec3, angleDeg: float64,
                    segments: int, densityOf: proc(tex: string): float32,
                    into: Geometry, rings: int, rise: float64,
                    segs: var seq[SpinSeg]): tuple[made: seq[int32], err: string] =
  ## Spins each of g's faces into brushes added to into (g itself, or an empty
  ## geometry for a preview); all or nothing. A segment's caps look like the
  ## face, turned with it; each side like the face beside the edge it was
  ## swept from (a rail's top, its sides), its texture carried on around the
  ## turn so the segments join without a seam. The brushes join the group of
  ## their face's piece. With rings, each face is first cut into that many
  ## strips out from the axis (ringStrips), each spun into a ring of its own;
  ## a strip's sides along the face's edges look like the face beside that
  ## edge, those along a cut like the face itself. rise lifts each segment
  ## that much more along the axis (spinSweep); the sides' textures go up
  ## with it, so a rail's side lines up from step to step.
  if faces.len == 0: return (@[], "Select the faces to spin (Shift+click)")
  type Plan = object
    sweep: SpinSweep
    cap: SpinLook
    sides: seq[SpinLook]
    group: int32
    face: int
  var plans: seq[Plan]
  for fj, fi in faces:
    if fi < 0 or fi >= g.faces.len: return (@[], "The selected faces changed")
    let f = g.faces[fi]
    let which = if faces.len > 1: &"Face {fi}: " else: ""
    if f.objectId != -1:
      return (@[], which & "it belongs to an object (furniture, a door, a console...); spin the level's own faces")
    if f.verts.len < 3: return (@[], which & "the face has no area")
    let fc = f.verts.mapIt(d64(g.points[it]))
    var cap: SpinLook
    cap.attr = attrOf(f)
    cap.attr.frame = g.texFrame(f, densityOf(f.texture))
    cap.map = g.uvMapOf(f)
    let group = if f.piece >= 0 and f.piece < g.pieces.len: g.pieces[f.piece].group else: 0'i32
    let n = d64(g.normal(f))
    # The look of each of the face's edges' sides.
    var edgeLooks: seq[SpinLook]
    for k in 0 ..< fc.len:
      let (p, q) = (fc[k], fc[(k + 1) mod fc.len])
      if (q - p).length <= 1e-6:
        edgeLooks.add SpinLook(attr: cap.attr, map: cap.map, fresh: true)
        continue
      let outward = (q - p).cross(n).normalize
      let nb = g.edgeNeighbour(fi, f32(p), f32(q), f32(outward))
      if nb < 0:
        # Nothing beside it: the face's own look and light, its texture
        # mapped as new faces' are (read from the face, it would only smear).
        edgeLooks.add SpinLook(attr: cap.attr, map: cap.map, fresh: true)
      else:
        var look = SpinLook(attr: attrOf(g.faces[nb]), map: g.uvMapOf(g.faces[nb]), bent: true)
        look.attr.frame = g.texFrame(g.faces[nb], densityOf(look.attr.texture))
        let (gu, gv) = look.map.gradients
        look.gu = gu
        look.gv = gv
        edgeLooks.add look
    let (strips, serr) = ringStrips(fc, d64(anchor), d64(axis), rings)
    if serr.len > 0: return (@[], which & serr)
    for st in strips:
      let sw = spinSweep(st.corners, d64(anchor), d64(axis), angleDeg, segments, rise)
      if sw.err.len > 0: return (@[], which & sw.err)
      if sw.corners.len != st.corners.len:
        return (@[], which & "a ring's corners came out on top of each other: use fewer rings")
      var plan = Plan(sweep: sw, cap: cap, group: group, face: fj)
      for k in 0 ..< st.corners.len:
        let e = st.edge[k]
        # Along a cut: inside the spun solid; the face's own look.
        plan.sides.add(if e >= 0: edgeLooks[e] else: SpinLook(attr: cap.attr, map: cap.map, fresh: true))
      plans.add plan
  # Nothing fails from here on.
  for plan in plans:
    let sw = plan.sweep
    for si, solid in sw.solids:
      segs.add (plan.face, si)
      let pc = into.pieces.len.int32
      into.pieces.add Piece(brush: true, group: plan.group)
      for poly in solid:
        let look = if poly.part == spSide: plan.sides[poly.edge] else: plan.cap
        let a = look.attr
        var f = Face(texture: a.texture, flags: a.flags, scriptId: a.scriptId, untint: a.untint,
                     light: a.light, model: a.model, objectId: -1, piece: pc)
        for j, p in poly.corners:
          f.verts.add into.points.len.int32
          into.points.add f32(p)
          # Where this corner started, on the face looked like.
          f.colors.add look.map.colorAt(f32(sw.corners[poly.src[j]]))
        if look.map.ok and not look.fresh:
          for j, p in poly.corners:
            let k = poly.src[j]
            var uv = look.map.mapUV(f32(sw.corners[k]))
            if look.bent and poly.part == spSide:
              # On along the way the corner went, as far as it went.
              let run = abs(poly.turn[j]) * sw.radius[k]
              let dir = f32(sw.ahead[k])
              uv += vec2(look.gu.dot(dir), look.gv.dot(dir)) * run.float32
              if poly.lift != 0:
                # And up (or down) as far as its step was raised.
                let up = f32(sw.up)
                uv += vec2(look.gu.dot(up), look.gv.dot(up)) * poly.lift.float32
            f.uvs.add uv
        else:
          into.mapNewFace(f, a, densityOf(a.texture))
        into.faces.add f
      result.made.add pc
  into.bump()

proc spinFaces*(g: Geometry, faces: openArray[int], anchor, axis: Vec3, angleDeg: float64,
                segments: int, densityOf: proc(tex: string): float32,
                into: Geometry, rings = 1, rise = 0.0): tuple[made: seq[int32], err: string] =
  ## spinFacesSegs, without the list of which face and segment each brush is.
  var segs: seq[SpinSeg]
  g.spinFacesSegs(faces, anchor, axis, angleDeg, segments, densityOf, into, rings, rise, segs)

# --- carving -----------------------------------------------------------------------------------
# (Also extrudesub.nim's.)

const CarveVol* = 0.05'f64  ## A solid smaller than this (cubic units) is none: float noise.

proc volumeOf*(polys: seq[(int, seq[Vec3])]): float64 =
  ## The volume of a convex solid as solidFromPlanes gives it (0 when flat).
  if polys.len < 4: return 0
  let o = d64(polys[0][1][0])
  for (_, poly) in polys:
    let a = d64(poly[0]) - o
    for k in 1 ..< poly.len - 1:
      result += a.dot((d64(poly[k]) - o).cross(d64(poly[k + 1]) - o)) / 6
  result = max(result, 0)

proc volumeOf*(planes: seq[Plane]): float64 = volumeOf(solidFromPlanes(planes))

proc bent*(planes: seq[Plane]): bool =
  ## The solid's corners stray off their faces' planes: corners closer than
  ## solidFromPlanes keeps apart were merged (a sliver), so its faces bend
  ## and the brush rebuilt from them overlaps its neighbours.
  for (i, poly) in solidFromPlanes(planes):
    for p in poly:
      if abs(planes[i].dist(p)) > 0.02: return true

proc planesOf*(g: Geometry, faces: seq[int]): tuple[planes: seq[Plane], faces: seq[int]] =
  ## A brush's planes, as brushPlanes gives them, and the face each came from.
  for fi in faces:
    let pl = g.facePlane(g.faces[fi])
    if result.planes.anyIt(it.n.dot(pl.n) > 0.9999 and abs(it.d - pl.d) < 0.01): continue
    result.planes.add pl
    result.faces.add fi

type
  CarveSrc* = object
    ## Where a carved face takes its look from.
    cut*: bool         ## A cut between pieces: the brush's look, mapped as new faces are.
    map*: UVMap        ## Else the face it lies on (the brush's own, or the cutter's),
    attr*: FaceAttr    ## its UVs and vertex colours read at each corner.
  CarveSolid* = object
    planes*: seq[Plane]
    src*: seq[int]     ## Per plane, its CarveSrc.
  CarvePlan = object
    group, coll: int32
    solids: seq[CarveSolid]

proc cutSrc*(g: Geometry, fi: int, densityOf: proc(tex: string): float32): CarveSrc =
  ## The look of cuts through a brush: its face fi's, mapped as new faces are with that face's alignment.
  var a = attrOf(g.faces[fi])
  a.frame = g.texFrame(g.faces[fi], densityOf(a.texture))
  CarveSrc(cut: true, attr: a)

proc faceSrc*(g: Geometry, fi: int): CarveSrc =
  ## The look of a face on face fi's plane: its UVs and vertex colours where it is.
  CarveSrc(map: g.uvMapOf(g.faces[fi]), attr: attrOf(g.faces[fi]))

proc addCarved*(into: Geometry, solids: seq[CarveSolid], srcs: seq[CarveSrc],
                densityOf: proc(tex: string): float32, group, coll: int32): seq[int32] =
  ## The solids as brushes in into, each face looking as its plane's CarveSrc says.
  for c in solids:
    let polys = solidFromPlanes(c.planes)
    let pc = into.pieces.len.int32
    into.pieces.add Piece(brush: true, group: group, coll: coll)
    for (i, poly) in polys:
      let s = srcs[c.src[i]]
      let a = s.attr
      var f = Face(texture: a.texture, flags: a.flags, scriptId: a.scriptId, untint: a.untint,
                   light: a.light, model: a.model, objectId: -1, piece: pc)
      for p in poly:
        f.verts.add into.points.len.int32
        into.points.add p
        f.colors.add(if s.map.cols.len > 0: s.map.colorAt(p) else: a.color)
      if not s.cut and s.map.ok:
        for p in poly: f.uvs.add s.map.mapUV(p)
      else:
        into.mapNewFace(f, a, densityOf(a.texture))
      into.faces.add f
    result.add pc
  into.bump()

proc spinCarve*(g: Geometry, faces: openArray[int], anchor, axis: Vec3, angleDeg: float64,
                segments: int, spun: Geometry, segs: openArray[SpinSeg],
                densityOf: proc(tex: string): float32,
                into: Geometry): tuple[made, targets: seq[int32], wedges: int, err: string] =
  ## Spin extrude's Carve: the spun brushes (spun, made by spinFacesSegs from
  ## the same faces, with segs) taken out of every brush of g they go into,
  ## along the spin's own cuts. Each such brush is first cut into wedges by
  ## flat cuts through the axis, one where each segment starts and ends (more
  ## where a gap would reach 180°, so every wedge stays convex), and each
  ## wedge loses only the segments that span it: their ends lie on the
  ## wedge's cuts, so only their other sides cut it, and every cut lies on
  ## the segment lines. That needs every face in a plane through the axis.
  ## Hidden, locked, non-brush and non-convex pieces, and the faces' own, are
  ## left alone. Faces on a brush's sides keep its UVs and vertex colours,
  ## faces on a spun brush's sides take that brush's look, the cuts between
  ## wedges the look and texture alignment of the brush's first face. The pieces go into into
  ## (g, or an empty geometry for a preview), each in its brush's group; the
  ## caller removes targets. All or nothing: into is untouched on an error.
  proc fail(s: string): tuple[made, targets: seq[int32], wedges: int, err: string] = (@[], @[], 0, s)
  if faces.len == 0: return fail("Select the faces to spin (Shift+click)")
  if axis.length < 1e-9: return fail("The axis has no direction")
  if segments < 1 or segs.len != spun.pieces.len: return fail("The spin changed")
  let ad = d64(anchor)
  let u = d64(axis).normalize
  var e1 = if abs(u.x) < 0.9: dvec3(1, 0, 0) else: dvec3(0, 1, 0)
  e1 = (e1 - u * u.dot(e1)).normalize
  let e2 = u.cross(e1)
  proc angleOf(p: DVec3): float64 =
    let v = p - ad
    arctan2(v.dot(e2), v.dot(e1))
  proc wrap(t: float64): float64 = floorMod(t, 2 * PI)
  let delta = angleDeg.degToRad / segments.float64
  # Each face lies in a half-plane out from the axis, at start, and turns sgn.
  var start, sgn: seq[float64]
  var own: HashSet[int32]
  for fi in faces:
    if fi < 0 or fi >= g.faces.len: return fail("The selected faces changed")
    let f = g.faces[fi]
    own.incl f.piece
    let which = if faces.len > 1: &"Face {fi}: " else: ""
    let cs = f.verts.mapIt(d64(g.points[it]))
    let nn = newell(cs)
    if cs.len < 3 or nn.length < 1e-9: return fail(which & "the face has no area")
    let n = nn.normalize
    let c = middle(cs)
    var extent = 0.0
    for p in cs: extent = max(extent, (p - ad).length)
    if abs(n.dot(u)) > 1e-4 or abs(n.dot(ad - c)) > max(0.01, extent * 1e-5):
      return fail(which & "Carve needs the anchor in the face's plane (on one of its edges or corners, " &
                  "or in line with them), so the segments end in flat cuts through the axis")
    let v = c - ad
    if (v - u * u.dot(v)).length < 1e-6: return fail(which & "the face's middle is on the axis")
    start.add angleOf(c)
    sgn.add(if n.dot(u.cross(v)) >= 0: 1.0 else: -1.0)
  proc spans(s: SpinSeg, t: float64): bool =
    ## Segment s spans angle t.
    let lo = start[s.face] + sgn[s.face] * s.seg.float64 * delta
    wrap(sgn[s.face] * (t - lo)) < delta
  # The cuts: every segment's ends, then more in gaps of 180° or over.
  var ends: seq[float64]
  for fj in 0 ..< faces.len:
    for k in 0 .. segments: ends.add wrap(start[fj] + sgn[fj] * k.float64 * delta)
  ends.sort
  var cuts: seq[float64]
  for t in ends:
    if cuts.len == 0 or t - cuts[^1] > 1e-9: cuts.add t
  while cuts.len > 1 and cuts[0] + 2 * PI - cuts[^1] <= 1e-9: cuts.setLen cuts.len - 1
  var wedges: seq[(float64, float64)]
  for i, a0 in cuts:
    let b0 = if i + 1 < cuts.len: cuts[i + 1] else: cuts[0] + 2 * PI
    let parts = if b0 - a0 > PI - 1e-3: int(ceil((b0 - a0) / (0.9 * PI))) else: 1
    for m in 0 ..< parts:
      wedges.add (a0 + (b0 - a0) * m.float64 / parts.float64, a0 + (b0 - a0) * (m + 1).float64 / parts.float64)
  proc cutPlane(t: float64, back: bool): Plane =
    # Through the axis at angle t, facing out of the wedge on its side.
    var n = u.cross(e1 * cos(t) + e2 * sin(t))
    if back: n = -n
    Plane(n: f32(n), d: n.dot(ad).float32)
  # The spun brushes, as planes, and their faces' looks.
  var srcs: seq[CarveSrc]
  let spunFaces = spun.pieceFaces
  var spunPl: seq[tuple[planes: seq[Plane], src: seq[int]]]
  for s in 0 ..< spun.pieces.len:
    let (pls, fs) = spun.planesOf(spunFaces[s])
    var src: seq[int]
    for fi in fs:
      src.add srcs.len
      srcs.add spun.faceSrc(fi)
    spunPl.add (pls, src)
  let byPiece = g.pieceFaces
  var plans: seq[CarvePlan]
  for pc in 0 ..< g.pieces.len:
    let pi = g.pieces[pc]
    if pc.int32 in own or pi.hidden or pi.locked or not pi.brush: continue
    if byPiece[pc].len < 4 or byPiece[pc].anyIt(g.faces[it].objectId != -1): continue
    if not g.isConvexClosed(byPiece[pc]): continue
    let (tp, tf) = g.planesOf(byPiece[pc])
    var hits: seq[int]
    for s in 0 ..< spunPl.len:
      if volumeOf(tp & spunPl[s].planes) > CarveVol: hits.add s
    if hits.len == 0: continue
    var tsrc: seq[int]
    for fi in tf:
      tsrc.add srcs.len
      srcs.add g.faceSrc(fi)
    let cutSrc = srcs.len
    srcs.add g.cutSrc(tf[0], densityOf)
    var plan = CarvePlan(group: pi.group, coll: pi.coll)
    for (a0, b0) in wedges:
      let whole = CarveSolid(planes: tp & @[cutPlane(a0, true), cutPlane(b0, false)],
                             src: tsrc & @[cutSrc, cutSrc])
      let all = volumeOf(whole.planes)
      if all <= CarveVol: continue
      let mid = (a0 + b0) / 2
      var cur = @[whole]
      var taken = 0.0
      for s in hits:
        if not spans(segs[s], mid): continue
        let (sp, ssrc) = spunPl[s]
        taken += volumeOf(whole.planes & sp)
        var next: seq[CarveSolid]
        for c in cur:
          if volumeOf(c.planes & sp) <= CarveVol:
            next.add c
            continue
          # As csgSubtract: outside each of the brush's planes in turn, inside the ones before.
          var inside: seq[Plane]
          var insideSrc: seq[int]
          for i, pl in sp:
            let part = CarveSolid(planes: c.planes & inside & @[pl.flipped],
                                  src: c.src & insideSrc & @[ssrc[i]])
            if volumeOf(part.planes) > CarveVol: next.add part
            inside.add pl
            insideSrc.add ssrc[i]
        cur = next
      var kept = 0.0
      for c in cur: kept += volumeOf(c.planes)
      # Every bit of the wedge either kept or taken, and no piece bent: else
      # one came out broken (corners closer than solidFromPlanes keeps apart).
      if abs(all - taken - kept) > max(1.0, all * 1e-3) or cur.anyIt(bent(it.planes)):
        return fail(&"A carved piece of brush {pc} came out too thin to build: use fewer segments, " &
                    "or move the anchor (or the spun faces overlap)")
      plan.solids.add cur
      inc result.wedges
    plans.add plan
    result.targets.add pc.int32
  # Nothing fails from here on.
  for plan in plans:
    result.made.add into.addCarved(plan.solids, srcs, densityOf, plan.group, plan.coll)

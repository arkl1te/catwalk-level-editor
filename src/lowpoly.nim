## Run > Add-Ons > High-to-Low Poly Converter: a model with fewer faces, written
## as a Wavefront OBJ (+ MTL, its textures copied next to it), which File >
## Import > Models (or the converter's Import toggle) takes.
##
## Simplification is quadric error edge collapse (Garland & Heckbert 1997) in
## its half-edge form: a corner moves onto a neighbor, so every corner left is
## one of the model's own, with its own texture coordinates and colors, and
## the textures stay where they were. Corners are "wedges" (a point plus its
## UV, normal, color and material); a collapse must take each wedge of the
## point that goes onto a wedge of the point it goes to along the faces they
## share, so UV seams, hard edges and material borders only ever shorten along
## themselves. Open borders do the same, and their edges and seams carry
## extra planes in the quadrics so they keep their shape. A collapse that
## would turn a face over (in space or in its texture), or join two parts of
## the surface (the link condition), is skipped.
##
## Round shapes (cylinders, pipes, tires, cones: anything turned round an
## axis) are found first (findGrids) and lose a whole column of sides or a
## whole ring at a time, so they stay round and their cells stay flat quads.

import std/[os, strutils, tables, heapqueue, math, sets, strformat, json, algorithm]
import vmath
import modelimport, jobs

# Hot loops: no stack or line traces (as lighting.nim; config.nims turns them on).
{.push stackTrace: off, lineTrace: off.}

type
  Quadric = array[10, float64]   ## a2 ab ac ad b2 bc bd c2 cd d2

  Wedge = object
    pos: int32
    uv: Vec2
    nrm: Vec3
    col: array[3, uint8]
    mat: int32

  Candidate = object
    cost: float64
    a, b: int32
    stamp: int32
    op: int32                    ## A round shape's column or ring (GridOp), -1 = the point a onto b.

  LowPolyResult* = object
    source*: string              ## The model it was made from.
    file*: string                ## The OBJ written.
    error*: string               ## Why it couldn't be made ("" = it was).
    before*, after*: int         ## Triangles.
    warnings*: seq[string]

const UvWeld = 1e-3'f32
  ## Corners of a round shape's point whose UVs are this close are one (about a
  ## texel of a 1024 picture; the gaps a face-by-face unwrap leaves are far less).

proc `<`(x, y: Candidate): bool = x.cost < y.cost

proc planeQuadric(n: DVec3, d, w: float64): Quadric =
  [n.x * n.x * w, n.x * n.y * w, n.x * n.z * w, n.x * d * w,
   n.y * n.y * w, n.y * n.z * w, n.y * d * w,
   n.z * n.z * w, n.z * d * w, d * d * w]

proc add(q: var Quadric, o: Quadric) =
  for k in 0 .. 9: q[k] += o[k]

proc error(q: Quadric, p: DVec3): float64 =
  let (x, y, z) = (p.x, p.y, p.z)
  q[0] * x * x + 2 * q[1] * x * y + 2 * q[2] * x * z + 2 * q[3] * x +
    q[4] * y * y + 2 * q[5] * y * z + 2 * q[6] * y +
    q[7] * z * z + 2 * q[8] * z + q[9]

proc d3(v: Vec3): DVec3 = dvec3(v.x.float64, v.y.float64, v.z.float64)

# --- round shapes -----------------------------------------------------------------------------------
# A cylinder, pipe, tire, cone or anything else turned round an axis is a grid:
# rings (points at one height and radius) by columns (points at one angle).
# Taken one corner at a time, such a shape goes lopsided and twisted; taken a
# whole column (or a whole ring) at a time it stays round, with fewer sides,
# and every cell stays a flat quad.

type
  Grid* = object
    axis*, center*: DVec3
    rings*, cols*: seq[int32]    ## Rings and columns still there (columns by angle).
    at*: seq[seq[int32]]         ## at[ring][column]: its point.
    others*: seq[int32]          ## The part's points in no ring (on the axis: a cone's tip, a cap's middle).
    epoch: int32
    live: bool

proc symEigen(m: array[3, array[3, float64]]): array[3, DVec3] =
  ## Eigenvectors of a symmetric 3x3 (Jacobi rotations).
  var a = m
  var v = [[1.0, 0, 0], [0.0, 1, 0], [0.0, 0, 1]]
  let scale = abs(a[0][0]) + abs(a[1][1]) + abs(a[2][2]) + 1e-300
  for sweep in 0 ..< 60:
    let off = a[0][1] * a[0][1] + a[0][2] * a[0][2] + a[1][2] * a[1][2]
    if off <= 1e-26 * scale * scale: break
    for (p, q) in [(0, 1), (0, 2), (1, 2)]:
      if a[p][q] == 0: continue
      let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
      let t = (if theta >= 0: 1.0 else: -1.0) / (abs(theta) + sqrt(theta * theta + 1))
      let c = 1 / sqrt(t * t + 1)
      let s = t * c
      var r = [[1.0, 0, 0], [0.0, 1, 0], [0.0, 0, 1]]
      r[p][p] = c
      r[q][q] = c
      r[p][q] = s
      r[q][p] = -s
      var ar, na, nv: array[3, array[3, float64]]
      for i in 0 .. 2:
        for j in 0 .. 2:
          for k in 0 .. 2:
            ar[i][j] += a[i][k] * r[k][j]
            nv[i][j] += v[i][k] * r[k][j]
      for i in 0 .. 2:
        for j in 0 .. 2:
          for k in 0 .. 2: na[i][j] += r[k][i] * ar[k][j]
      a = na
      v = nv
  for j in 0 .. 2: result[j] = dvec3(v[0][j], v[1][j], v[2][j])

proc gridOnAxis(points: seq[Vec3], pts: seq[int32], ftris: seq[array[3, int32]],
                a0, c0: DVec3, ext: float64): Grid =
  ## The grid pts make turned round the axis through c0 along a0, or one with
  ## no columns. The center is moved onto the line the faces' normals meet
  ## (an arc's middle is no point of it).
  let a = a0.normalize
  let u = (if abs(a.x) < 0.9: cross(a, dvec3(1, 0, 0)) else: cross(a, dvec3(0, 1, 0))).normalize
  let v = cross(a, u)
  var (m00, m01, m11, b0, b1) = (0.0, 0.0, 0.0, 0.0, 0.0)
  for t in ftris:
    let (p0, p1, p2) = (points[t[0]].d3, points[t[1]].d3, points[t[2]].d3)
    let cr = cross(p1 - p0, p2 - p0)
    let ar = cr.length
    if ar <= 0: continue
    let n = cr / ar
    let f = (p0 + p1 + p2) / 3 - c0
    # The normal's line in the plane across the axis: m . x = m . f.
    let (mx, my) = (-dot(n, v), dot(n, u))
    let mf = mx * dot(f, u) + my * dot(f, v)
    m00 += ar * mx * mx
    m01 += ar * mx * my
    m11 += ar * my * my
    b0 += ar * mx * mf
    b1 += ar * my * mf
  var c = c0
  let det = m00 * m11 - m01 * m01
  if det > 1e-9 * (m00 + m11) * (m00 + m11):
    c = c0 + u * ((b0 * m11 - b1 * m01) / det) + v * ((m00 * b1 - m01 * b0) / det)
  result = Grid(axis: a, center: c)
  let tol = ext * 1e-3
  var h, r, th = newSeq[float64](pts.len)
  for i, p in pts:
    let q = points[p].d3 - c
    h[i] = dot(q, a)
    r[i] = (q - a * h[i]).length
    th[i] = arctan2(dot(q, v), dot(q, u))
  # Rings: the same height, then the same radius.
  var cls = newSeq[int32](pts.len)
  var order = newSeq[int](pts.len)
  for i in 0 ..< pts.len: order[i] = i
  order.sort(proc(x, y: int): int = cmp(h[x], h[y]))
  var classes = 0'i32
  var s = 0
  while s < order.len:
    var e = s + 1
    while e < order.len and h[order[e]] - h[order[e - 1]] < tol: inc e
    var group = order[s ..< e]
    group.sort(proc(x, y: int): int = cmp(r[x], r[y]))
    for k, i in group:
      if k > 0 and r[i] - r[group[k - 1]] >= tol: inc classes
      cls[i] = classes
    inc classes
    s = e
  # Columns: the same angle (points on the axis have none).
  var col = newSeq[int32](pts.len)
  var byAngle: seq[int]
  for i in 0 ..< pts.len:
    col[i] = -1
    if r[i] > tol * 4: byAngle.add i
  if byAngle.len == 0: return
  byAngle.sort(proc(x, y: int): int = cmp(th[x], th[y]))
  var cols = 0'i32
  for k, i in byAngle:
    if k > 0:
      let j = byAngle[k - 1]
      if (th[i] - th[j]) * min(r[i], r[j]) >= tol: inc cols
    col[i] = cols
  inc cols
  let (first, last) = (byAngle[0], byAngle[^1])
  if cols > 1 and (th[first] + 2 * PI - th[last]) * min(r[first], r[last]) < tol:
    for i in byAngle:
      if col[i] == cols - 1: col[i] = 0
    dec cols
  if cols < 6: return
  # Rings with exactly one point in every column.
  var members = newSeq[seq[int]](classes)
  for i in 0 ..< pts.len: members[cls[i]].add i
  var gridPoints = 0
  for m in members:
    if m.len != cols: continue
    var row = newSeq[int32](cols)
    for c in 0 ..< cols: row[c] = -1
    var ok = true
    for i in m:
      if col[i] < 0 or row[col[i]] >= 0:
        ok = false
        break
      row[col[i]] = pts[i]
    if not ok: continue
    result.at.add row
    gridPoints += cols
  if gridPoints.float < pts.len.float * 0.75: return
  var inGrid: HashSet[int32]
  for row in result.at:
    for p in row: inGrid.incl p
  for p in pts:
    if p notin inGrid: result.others.add p
  for k in 0 ..< result.at.len: result.rings.add k.int32
  for c in 0 ..< cols: result.cols.add c.int32

proc findGrids*(points: seq[Vec3], ptris: seq[array[3, int32]]): seq[Grid] =
  ## The round shapes among the mesh's parts (points joined by triangles of
  ## point indices): each part tried on the axes its points and its faces'
  ## normals spread along.
  var parent = newSeq[int32](points.len)
  for i in 0 ..< points.len: parent[i] = i.int32
  proc root(x: int32): int32 =
    var x = x
    while parent[x] != x:
      parent[x] = parent[parent[x]]
      x = parent[x]
    x
  for t in ptris:
    for k in 1 .. 2:
      let (x, y) = (root(t[0]), root(t[k]))
      if x != y: parent[x] = y
  var partOf: Table[int32, int]
  var parts: seq[(seq[int32], seq[array[3, int32]])]
  for t in ptris:
    let r0 = root(t[0])
    var k = partOf.getOrDefault(r0, -1)
    if k < 0:
      k = parts.len
      partOf[r0] = k
      parts.add (@[], @[])
    parts[k][1].add t
  for i in 0 ..< points.len:
    let k = partOf.getOrDefault(root(i.int32), -1)
    if k >= 0: parts[k][0].add i.int32
  for (pts, ftris) in parts:
    if pts.len < 12: continue
    var c = dvec3(0, 0, 0)
    var lo = dvec3(Inf, Inf, Inf)
    var hi = dvec3(-Inf, -Inf, -Inf)
    for p in pts:
      let q = points[p].d3
      c += q
      for k in 0 .. 2:
        lo[k] = min(lo[k], q[k])
        hi[k] = max(hi[k], q[k])
    c /= pts.len.float64
    let ext = (hi - lo).length
    if ext <= 0: continue
    var cov, nt: array[3, array[3, float64]]
    for p in pts:
      let q = points[p].d3 - c
      for i in 0 .. 2:
        for j in 0 .. 2: cov[i][j] += q[i] * q[j]
    for t in ftris:
      let n = cross(points[t[1]].d3 - points[t[0]].d3, points[t[2]].d3 - points[t[0]].d3)
      let ar = n.length
      if ar <= 0: continue
      for i in 0 .. 2:
        for j in 0 .. 2: nt[i][j] += n[i] * n[j] / ar
    var axes: seq[DVec3]
    for e in @(symEigen(cov)) & @(symEigen(nt)):
      var dup = false
      for x in axes:
        if abs(dot(x, e)) > 0.9999: dup = true
      if not dup and e.length > 0.5: axes.add e
    var best = Grid()
    for ax in axes:
      let g = gridOnAxis(points, pts, ftris, ax, c, ext)
      if g.cols.len * g.rings.len > best.cols.len * best.rings.len: best = g
    if best.cols.len > 0:
      best.live = true
      result.add best

proc simplify*(m: Model, keep: float): Model =
  ## m with about keep (0..1) of its triangles left.
  result = Model(materials: m.materials, unit: m.unit)
  # Triangles of wedges; points welded.
  var lo = vec3(Inf.float32)
  var hi = vec3(-Inf.float32)
  for p in m.polys:
    for q in p.pos:
      lo = min(lo, q)
      hi = max(hi, q)
  let tol = max((hi - lo).length * 1e-6'f32, 1e-9'f32)
  var points: seq[Vec3]
  var pointOf: Table[(int, int, int), int32]
  var wedges: seq[Wedge]
  var wedgeOf: Table[(int32, int, int, int, int, int, int32, array[3, uint8]), int32]
  proc wedgeAt(p: ModelPoly, k: int): int32 =
    let q = p.pos[k]
    let key = (int(round(q.x / tol)), int(round(q.y / tol)), int(round(q.z / tol)))
    var pi = pointOf.getOrDefault(key, -1)
    if pi < 0:
      pi = points.len.int32
      pointOf[key] = pi
      points.add q
    let uv = if k < p.uv.len: p.uv[k] else: vec2(0, 0)
    let n = if p.nrm.len == p.pos.len: p.nrm[k] else: vec3(0, 0, 0)
    let c = if p.col.len == p.pos.len: p.col[k] else: [255'u8, 255, 255]
    let wk = (pi, int(round(uv.x * 1e5)), int(round(uv.y * 1e5)), int(round(n.x * 1e3)),
              int(round(n.y * 1e3)), int(round(n.z * 1e3)), p.mat.int32, c)
    result = wedgeOf.getOrDefault(wk, -1)
    if result < 0:
      result = wedges.len.int32
      wedgeOf[wk] = result
      wedges.add Wedge(pos: pi, uv: uv, nrm: n, col: c, mat: p.mat.int32)
  var tris: seq[array[3, int32]]
  for p in m.polys:
    if p.pos.len < 3: continue
    for t in triangulate(p.pos):
      let w = [p.wedgeAt(t[0]), p.wedgeAt(t[1]), p.wedgeAt(t[2])]
      if wedges[w[0]].pos == wedges[w[1]].pos or wedges[w[1]].pos == wedges[w[2]].pos or
         wedges[w[0]].pos == wedges[w[2]].pos: continue
      tris.add w
  let total = tris.len
  proc pt(t: array[3, int32], k: int): int32 = wedges[t[k]].pos

  # Round shapes (findGrids): their points move only a whole column or ring at a time.
  var ptris = newSeq[array[3, int32]](tris.len)
  for i, t in tris: ptris[i] = [t.pt(0), t.pt(1), t.pt(2)]
  var grids = findGrids(points, ptris)
  var gridOf = newSeq[int32](points.len)
  var inRoundPart = newSeq[bool](points.len)
  for i in 0 ..< points.len: gridOf[i] = -1
  for g, gr in grids:
    for row in gr.at:
      for p in row:
        gridOf[p] = g.int32
        inRoundPart[p] = true
    for p in gr.others: inRoundPart[p] = true
  # Corners of a round shape's point that are one in all but a hair of their
  # UVs, or (flat shading) in their normal, become one: otherwise every column
  # edge is a seam and no column could go.
  #   - UVs a hair apart (UvWeld): models whose faces were unwrapped one by one,
  #     such as a can's lid and bottom, meet that way at every corner.
  #   - A flat-shaded round shape has a corner per side face at each point,
  #     each with its face's normal. Those become one when less than 60 degrees
  #     apart in the rings (so the caps stay apart; any on the axis), and each
  #     face made of them gets its own flat normal back at the end.
  # The first corner's UV stays; a merge that would turn a face over (or make
  # it flat) in the texture is left out.
  var faceted = newSeq[bool](wedges.len)
  if grids.len > 0:
    var flat = newSeq[bool](wedges.len)
    var used = newSeq[bool](wedges.len)
    for w in 0 ..< wedges.len: flat[w] = wedges[w].nrm.length > 0.5
    for t in tris:
      for w in t: used[w] = true
      let n = cross(points[t.pt(1)] - points[t.pt(0)], points[t.pt(2)] - points[t.pt(0)])
      if n.length < 1e-12:
        for w in t: flat[w] = false
        continue
      let nn = n.normalize
      for w in t:
        if dot(wedges[w].nrm, nn) < 0.9995: flat[w] = false
    var at = newSeq[seq[int32]](points.len)
    for w in 0 ..< wedges.len:
      if used[w] and inRoundPart[wedges[w].pos]: at[wedges[w].pos].add w.int32
    var onto = newSeq[int32](wedges.len)
    for w in 0 ..< wedges.len: onto[w] = w.int32
    var merged = false
    for ws in at:
      for i in 1 ..< ws.len:
        for j in 0 ..< i:
          let (x, y) = (wedges[ws[i]], wedges[ws[j]])
          if onto[ws[j]] != ws[j] or x.col != y.col or x.mat != y.mat or (x.uv - y.uv).length > UvWeld:
            continue
          if (x.nrm - y.nrm).length <= 1e-3 or
             (flat[ws[i]] and flat[ws[j]] and (dot(x.nrm, y.nrm) > 0.5 or gridOf[x.pos] < 0)):
            onto[ws[i]] = ws[j]
            merged = true
            break
    if merged:
      proc uvArea(a, b, c: Vec2): float32 = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
      var again = true
      while again:
        again = false
        for t in tris:
          if onto[t[0]] == t[0] and onto[t[1]] == t[1] and onto[t[2]] == t[2]: continue
          let s0 = uvArea(wedges[t[0]].uv, wedges[t[1]].uv, wedges[t[2]].uv)
          let s1 = uvArea(wedges[onto[t[0]]].uv, wedges[onto[t[1]]].uv, wedges[onto[t[2]]].uv)
          if abs(s0) > 1e-12 and (s0 * s1 <= 0 or abs(s1) < abs(s0) * 0.5):
            for w in t: onto[w] = w
            again = true
      for t in tris.mitems:
        for w in t.mitems: w = onto[w]
      # Faces made of corners whose normals differed get their own flat normal.
      for w in 0 ..< wedges.len:
        if onto[w] != w and (wedges[w].nrm - wedges[onto[w]].nrm).length > 1e-3: faceted[onto[w]] = true
  let target = max(1, int(round(total.float * clamp(keep, 0, 1))))
  var alive = newSeq[bool](tris.len)
  for i in 0 ..< tris.len: alive[i] = true
  var aliveCount = tris.len
  var dead = newSeq[bool](points.len)
  var around = newSeq[seq[int32]](points.len)   # Each point's triangles (dead ones dropped lazily).
  for i, t in tris:
    for w in t: around[wedges[w].pos].add i.int32

  # Quadrics: each face's plane (area weighted), plus planes standing on the
  # open borders and seams.
  var quad = newSeq[Quadric](points.len)
  type EdgeUse = tuple[tri: int32, wa, wb: int32]
  var edges: Table[(int32, int32), seq[EdgeUse]]
  for i, t in tris:
    let (p0, p1, p2) = (points[t.pt(0)].d3, points[t.pt(1)].d3, points[t.pt(2)].d3)
    let c = cross(p1 - p0, p2 - p0)
    let area2 = c.length
    if area2 <= 0: continue
    let n = c / area2
    let q = planeQuadric(n, -dot(n, p0), area2 / 2)
    for k in 0 .. 2:
      quad[t.pt(k)].add q
      let (x, y) = (t[k], t[(k + 1) mod 3])
      let (a, b) = (wedges[x].pos, wedges[y].pos)
      let key = if a < b: (a, b) else: (b, a)
      edges.mgetOrPut(key, @[]).add (i.int32, (if a < b: x else: y), (if a < b: y else: x))
  for key, uses in edges:
    var open = uses.len == 1
    if uses.len == 2 and (uses[0].wa != uses[1].wa or uses[0].wb != uses[1].wb): open = true
    if not open: continue
    let (pa, pb) = (points[key[0]].d3, points[key[1]].d3)
    let e = pb - pa
    let len2 = dot(e, e)
    if len2 <= 0: continue
    for u in uses:
      let t = tris[u.tri]
      let fn = cross(points[t.pt(1)].d3 - points[t.pt(0)].d3, points[t.pt(2)].d3 - points[t.pt(0)].d3)
      let side = cross(e, fn)
      if side.length <= 0: continue
      let n = side / side.length
      let q = planeQuadric(n, -dot(n, pa), len2 * 10)
      quad[key[0]].add q
      quad[key[1]].add q

  proc liveTris(a: int32): seq[int32] =
    var keep: seq[int32]
    for t in around[a]:
      if alive[t]: keep.add t
    around[a] = keep
    keep

  proc neighbors(ts: seq[int32], a: int32): seq[int32] =
    for t in ts:
      for k in 0 .. 2:
        let p = tris[t].pt(k)
        if p != a and p notin result: result.add p

  proc turnsOver(before, after: array[3, int32]): bool =
    ## Whether a triangle of wedges turns over (or goes flat) in space or in the
    ## texture when its corners become after's.
    var p0, p1: array[3, Vec3]
    var uvb, uva: array[3, Vec2]
    for k in 0 .. 2:
      p0[k] = points[wedges[before[k]].pos]
      p1[k] = points[wedges[after[k]].pos]
      uvb[k] = wedges[before[k]].uv
      uva[k] = wedges[after[k]].uv
    let n0 = cross(p0[1] - p0[0], p0[2] - p0[0])
    let n1 = cross(p1[1] - p1[0], p1[2] - p1[0])
    if n1.length < 1e-12 or n0.length < 1e-12: return true
    if dot(n0.normalize, n1.normalize) < 0.2: return true
    let s0 = (uvb[1].x - uvb[0].x) * (uvb[2].y - uvb[0].y) - (uvb[2].x - uvb[0].x) * (uvb[1].y - uvb[0].y)
    let s1 = (uva[1].x - uva[0].x) * (uva[2].y - uva[0].y) - (uva[2].x - uva[0].x) * (uva[1].y - uva[0].y)
    abs(s0) > 1e-9 and s0 * s1 <= 0

  proc canCollapse(a, b: int32, ta: seq[int32], mapping: var seq[(int32, int32)], geometry = true): bool =
    ## Whether a can go onto b; mapping: a's wedges -> b's. geometry: also
    ## that no face turns over (a column or ring checks that once, as a whole).
    mapping.setLen 0
    var shared: seq[int32]
    for t in ta:
      if tris[t].pt(0) == b or tris[t].pt(1) == b or tris[t].pt(2) == b: shared.add t
    if shared.len notin 1 .. 2: return false
    # a on an open border (or a non-manifold edge) only moves along it.
    var count: CountTable[int32]
    for t in ta:
      for k in 0 .. 2:
        let p = tris[t].pt(k)
        if p != a: count.inc p
    var border = false
    for p, n in count:
      if n > 2: return false
      if n == 1: border = true
    if border and shared.len != 1: return false
    # Link condition: their common neighbors are the far corners of the shared faces.
    let nb = neighbors(liveTris(b), b)
    var common = 0
    for p, _ in count:
      if p in nb: inc common
    if common != shared.len: return false
    # Each wedge of a on the faces that stay must meet exactly one wedge of b on the shared faces.
    for t in shared:
      var wa, wb: int32 = -1
      for w in tris[t]:
        if wedges[w].pos == a: wa = w
        elif wedges[w].pos == b: wb = w
      var found = false
      for (x, y) in mapping:
        if x == wa:
          if y != wb: return false
          found = true
      if not found: mapping.add (wa, wb)
    for t in ta:
      if t in shared: continue
      let tr = tris[t]
      var wa: int32 = -1
      for w in tr:
        if wedges[w].pos == a: wa = w
      var wb: int32 = -1
      for (x, y) in mapping:
        if x == wa: wb = y
      if wb < 0: return false
      # Not turned over, in space or in the texture.
      if geometry:
        var after = tr
        for k in 0 .. 2:
          if tr[k] == wa: after[k] = wb
        if turnsOver(tr, after): return false
    true

  proc opTurnsOver(pairs: seq[(int32, int32)], maps: seq[seq[(int32, int32)]]): bool =
    ## Whether moving all of a column's (or ring's) points at once turns a face
    ## over. One at a time, a point of a thin strip would cross its neighbor
    ## that is about to move too.
    var posTo: Table[int32, int32]
    var wedgeTo: Table[int32, int32]
    for i, (a, b) in pairs:
      posTo[a] = b
      for (x, y) in maps[i]: wedgeTo[x] = y
    var seen: HashSet[int32]
    for (a, _) in pairs:
      for t in liveTris(a):
        if t in seen: continue
        seen.incl t
        let tr = tris[t]
        var after = tr
        for k in 0 .. 2:
          if wedges[tr[k]].pos in posTo:
            if tr[k] notin wedgeTo: return true
            after[k] = wedgeTo[tr[k]]
        let (p0, p1, p2) = (wedges[after[0]].pos, wedges[after[1]].pos, wedges[after[2]].pos)
        if p0 == p1 or p1 == p2 or p0 == p2: continue   # Gone with the column.
        if turnsOver(tr, after): return true
    false

  type GridOp = object
    grid, epoch, index: int32    ## index: the column (or ring) taken out.
    isCol: bool
    pairs: seq[(int32, int32)]   ## Each of its points and the point it goes onto.
  var ops: seq[GridOp]

  var heap: HeapQueue[Candidate]
  var stamp = newSeq[int32](points.len)
  var mapping: seq[(int32, int32)]
  proc consider(a: int32) =
    ## a's cheapest collapse it can make, into the heap.
    inc stamp[a]
    if dead[a] or gridOf[a] >= 0: return
    let ta = liveTris(a)
    if ta.len == 0: return
    var best = Candidate(cost: Inf, a: -1, op: -1)
    for b in neighbors(ta, a):
      var q = quad[a]
      q.add quad[b]
      let cost = max(0.0, q.error(points[b].d3))
      if cost < best.cost and canCollapse(a, b, ta, mapping):
        best = Candidate(cost: cost, a: a, b: b, stamp: stamp[a], op: -1)
    if best.a >= 0: heap.push best

  proc pushOp(op: GridOp) =
    ## op into the heap, at its points' mean cost (comparable with one corner's).
    var cost = 0.0
    for (a, b) in op.pairs:
      if a == b or dead[a] or dead[b]: return
      var q = quad[a]
      q.add quad[b]
      cost += max(0.0, q.error(points[b].d3))
    ops.add op
    heap.push Candidate(cost: cost / op.pairs.len.float64, a: -1, b: -1, op: int32(ops.len - 1))

  proc gridOps(g: int32) =
    ## Every column and ring g can lose now (the old ones go stale).
    inc grids[g].epoch
    let gr = grids[g]
    let (nc, nr) = (gr.cols.len, gr.rings.len)
    if nc > 3:
      for ci, c in gr.cols:
        for dir in [-1, 1]:
          let onto = gr.cols[(ci + dir + nc) mod nc]
          var op = GridOp(grid: g, epoch: gr.epoch, index: c, isCol: true)
          for k in gr.rings: op.pairs.add (gr.at[k][c], gr.at[k][onto])
          pushOp op
    if nr > 2:
      # A ring goes onto a ring it shares edges with (the shape's outline in any column).
      let c0 = gr.cols[0]
      for k in gr.rings:
        let a0 = gr.at[k][c0]
        let nb = neighbors(liveTris(a0), a0)
        for k2 in gr.rings:
          if k2 == k or gr.at[k2][c0] notin nb: continue
          var op = GridOp(grid: g, epoch: gr.epoch, index: k, isCol: false)
          for c in gr.cols: op.pairs.add (gr.at[k][c], gr.at[k2][c])
          pushOp op

  proc release(g: int32) =
    ## g's points go back to moving one at a time.
    grids[g].live = false
    inc grids[g].epoch
    for row in grids[g].at:
      for p in row:
        if gridOf[p] == g: gridOf[p] = -1
    for row in grids[g].at:
      for p in row: consider(p)

  proc collapse(a, b: int32, ta: seq[int32]) =
    ## a onto b (canCollapse has just filled mapping).
    for t in ta:
      let tr = tris[t]
      if tr.pt(0) == b or tr.pt(1) == b or tr.pt(2) == b:
        alive[t] = false
        dec aliveCount
        continue
      for k in 0 .. 2:
        if wedges[tr[k]].pos == a:
          for (x, y) in mapping:
            if x == tr[k]: tris[t][k] = y
      around[b].add t
    dead[a] = true
    quad[b].add quad[a]
    around[a].setLen 0

  for a in 0 ..< points.len: consider(a.int32)
  for g in 0 ..< grids.len: gridOps(g.int32)
  while aliveCount > target:
    if heap.len == 0:
      # Nothing left but corners of round shapes that can't lose a whole column
      # or ring: they go one at a time.
      var any = false
      for g in 0 ..< grids.len:
        if grids[g].live:
          release(g.int32)
          any = true
      if not any: break
      continue
    let c = heap.pop
    if c.op >= 0:
      let op = ops[c.op]
      let g = op.grid
      if not grids[g].live or op.epoch != grids[g].epoch: continue
      var ok = true
      var maps: seq[seq[(int32, int32)]]
      for (a, b) in op.pairs:
        if not canCollapse(a, b, liveTris(a), mapping, geometry = false):
          ok = false
          break
        maps.add mapping
      if not ok or opTurnsOver(op.pairs, maps): continue   # Tried again once the shape changes.
      for (a, b) in op.pairs:
        let ta = liveTris(a)
        if not canCollapse(a, b, ta, mapping, geometry = false):
          release(g)   # Half a column gone: the grid is no more.
          break
        collapse(a, b, ta)
      if grids[g].live:
        if op.isCol: grids[g].cols.delete grids[g].cols.find(op.index)
        else: grids[g].rings.delete grids[g].rings.find(op.index)
        gridOps(g)
      for (a, b) in op.pairs:
        if not dead[b]:
          for n in neighbors(liveTris(b), b): consider(n)
      continue
    if dead[c.a] or dead[c.b] or c.stamp != stamp[c.a]: continue
    let ta = liveTris(c.a)
    if not canCollapse(c.a, c.b, ta, mapping):
      consider(c.a)
      continue
    collapse(c.a, c.b, ta)
    let tb = liveTris(c.b)
    consider(c.b)
    for n in neighbors(tb, c.b): consider(n)

  # Pairs of triangles that make a flat, convex quad (by the import's own
  # test) become one face again: Oni draws and collides fewer faces.
  var paired = newSeq[int32](tris.len)
  for i in 0 ..< tris.len: paired[i] = -1
  var byEdge: Table[(int32, int32), int32]   # (wedge, next wedge) -> triangle
  for i, t in tris:
    if alive[i]:
      for k in 0 .. 2: byEdge[(t[k], t[(k + 1) mod 3])] = i.int32
  let toOni = m.unit * OniUnitsPerMeter
  var faces: seq[seq[int32]]
  for i, t in tris:
    if not alive[i] or paired[i] >= 0: continue
    var made = false
    for k in 0 .. 2:
      let (x, y, z) = (t[k], t[(k + 1) mod 3], t[(k + 2) mod 3])
      let j = byEdge.getOrDefault((y, x), -1)
      if j < 0 or j == i or paired[j] >= 0 or not alive[j]: continue
      if wedges[tris[j][0]].mat != wedges[x].mat: continue
      var far: int32 = -1
      for w in tris[j]:
        if w != x and w != y: far = w
      if far < 0: continue
      let quad = @[x, far, y, z]
      var ps: seq[Vec3]
      for w in quad: ps.add points[wedges[w].pos] * toOni
      if not flatConvex(ps): continue
      paired[i] = j.int32
      paired[j] = i.int32
      faces.add quad
      made = true
      break
    if not made: faces.add @[t[0], t[1], t[2]]
  for t in faces:
    var p = ModelPoly(mat: wedges[t[0]].mat)
    var withNrm = true
    var withCol = false
    for w in t:
      let wd = wedges[w]
      p.pos.add points[wd.pos]
      p.uv.add wd.uv
      p.nrm.add wd.nrm
      if wd.nrm.length < 0.5: withNrm = false
      p.col.add wd.col
      if wd.col != [255'u8, 255, 255]: withCol = true
    var facetedFace = false
    for w in t:
      if faceted[w]: facetedFace = true
    if facetedFace and withNrm:
      # Its own flat normal, turned the way its corners' normals were.
      var n = vec3(0)
      for k in 0 ..< p.pos.len:
        let (a, b) = (p.pos[k], p.pos[(k + 1) mod p.pos.len])
        n += vec3((a.y - b.y) * (a.z + b.z), (a.z - b.z) * (a.x + b.x), (a.x - b.x) * (a.y + b.y))
      var was = vec3(0)
      for q in p.nrm: was += q
      if n.length > 1e-12:
        n = n.normalize
        if dot(n, was) < 0: n = -n
        for k in 0 ..< p.nrm.len:
          if faceted[t[k]]: p.nrm[k] = n
    if not withNrm: p.nrm.setLen 0
    if not withCol: p.col.setLen 0
    result.polys.add p

proc triangleCount*(m: Model): int =
  ## As triangles (a quad is two).
  for p in m.polys: result += max(0, p.pos.len - 2)

proc writeObj*(m: Model, path, source: string, header = ""): seq[string] =
  ## m as path (.obj) and its .mtl, in meters; textures copied next to them
  ## (an existing file of the same name is kept unless it's the same picture).
  ## header: the OBJ's first comment ("" = the converter's). Returns warnings.
  let dir = path.parentDir
  createDir(dir)
  let base = path.splitFile.name
  var o = "# " & (if header.len > 0: header
                  else: source.extractFilename & " with fewer faces, by Catwalk's High-to-Low Poly Converter") & "\n"
  o.add "mtllib " & base & ".mtl\n"
  var mtl = "# Materials of " & base & ".obj\n"
  var matNames: seq[string]
  var used: HashSet[string]
  for i, mm in m.materials:
    var n = mm.name.replace(' ', '_')
    if n.len == 0: n = "material" & $i
    while n in used: n.add "_"
    used.incl n
    matNames.add n
    mtl.add &"\nnewmtl {n}\nKd {mm.color[0].float / 255:.4f} {mm.color[1].float / 255:.4f} {mm.color[2].float / 255:.4f}\n"
    if mm.image.len > 0 and fileExists(mm.image):
      var name = mm.imageName
      if name.len == 0 or name.startsWith("?"): name = mm.image.extractFilename
      let dst = dir / name
      if absolutePath(mm.image).normalizedPath != absolutePath(dst).normalizedPath:
        if not fileExists(dst): copyFile(mm.image, dst)
        elif readFile(dst) != readFile(mm.image):
          result.add "kept the " & name & " already next to it (not the model's own)"
      mtl.add "map_Kd " & name & "\n"
    elif mm.imageName.startsWith("?"):
      result.add "its texture " & mm.imageName[1 .. ^1] & " is missing"
  let s = m.unit
  var hasCol = false
  for p in m.polys:
    if p.col.len > 0: hasCol = true
  # Points, UVs and normals each written once, so the mesh stays joined.
  var vs, vts, vns: Table[string, int]
  var verts, uvs, nrms = ""
  proc index(t: var Table[string, int], line: string, into: var string): int =
    result = t.getOrDefault(line, 0)
    if result == 0:
      result = t.len + 1
      t[line] = result
      into.add line & "\n"
  var cur = -2
  var body = ""
  for p in m.polys:
    if p.mat != cur:
      cur = p.mat
      body.add(if cur >= 0 and cur < matNames.len: "usemtl " & matNames[cur] & "\n" else: "usemtl none\n")
    var f = "f"
    for k in 0 ..< p.pos.len:
      let q = p.pos[k] * s
      var v = &"v {q.x:.6f} {q.y:.6f} {q.z:.6f}"
      if hasCol:
        let c = if p.col.len > 0: p.col[k] else: [255'u8, 255, 255]
        v.add &" {c[0].float / 255:.4f} {c[1].float / 255:.4f} {c[2].float / 255:.4f}"
      let vi = vs.index(v, verts)
      let uv = if k < p.uv.len: p.uv[k] else: vec2(0, 0)
      let ti = vts.index(&"vt {uv.x:.6f} {1 - uv.y:.6f}", uvs)
      if p.nrm.len == p.pos.len:
        let n = p.nrm[k]
        let ni = vns.index(&"vn {n.x:.5f} {n.y:.5f} {n.z:.5f}", nrms)
        f.add &" {vi}/{ti}/{ni}"
      else:
        f.add &" {vi}/{ti}"
    body.add f & "\n"
  writeFile(path, o & verts & uvs & nrms & body)
  writeFile(dir / base & ".mtl", mtl)

proc lowPolyCli*(args: seq[string]): int =
  ## catwalk --lowpoly KEEP RESULT WORK SRC DST [SRC DST ...]: the converter's
  ## work, in its own process so the editor doesn't stop while it runs
  ## (lowPolyJob). RESULT gets {"results": [{"before", "after", "warnings"} or
  ## {"error"} per model]}, or {"error"}; it fails only when every model does.
  if args.len < 5 or (args.len - 3) mod 2 != 0:
    stderr.writeLine "usage: catwalk --lowpoly KEEP RESULT.json WORK SRC DST [SRC DST ...]"
    return 2
  let (resultFile, work) = (args[1], args[2])
  try:
    let keep = parseFloat(args[0])
    var results = newJArray()
    var failed = 0
    var firstError = ""
    var k = 3
    while k + 1 < args.len:
      let (src, dst) = (args[k], args[k + 1])
      k += 2
      try:
        if dirExists(work): removeDir(work)
        createDir(work)
        var model: Model
        try: model = readModel(src, work)
        except CatchableError as e: raise newException(ValueError, src.extractFilename & ": " & e.msg)
        let before = model.triangleCount
        if before == 0: raise newException(ValueError, src.extractFilename & " has no faces")
        let low = simplify(model, keep)
        let warnings = writeObj(low, dst, src)
        removeDir(work)
        results.add %*{"before": before, "after": low.triangleCount, "warnings": warnings}
        try: stdout.writeLine &"{src} -> {dst}: {before} -> {low.triangleCount} triangles"
        except IOError: discard
      except CatchableError as e:
        results.add %*{"error": e.msg}
        inc failed
        if firstError.len == 0: firstError = e.msg
        try: stderr.writeLine e.msg
        except IOError: discard
    if failed == results.len: writeFile(resultFile, $(%*{"error": firstError, "results": results}))
    else: writeFile(resultFile, $(%*{"results": results}))
    if failed == results.len: 1 else: 0
  except CatchableError as e:
    try: writeFile(resultFile, $(%*{"error": e.msg}))
    except CatchableError: discard
    try: stderr.writeLine e.msg
    except IOError: discard
    1

proc countTrianglesCli*(args: seq[string]): int =
  ## catwalk --count-triangles RESULT WORK FILE...: each model's triangles (a
  ## quad is two, as the converter counts them), for the converter's list of
  ## sources; in its own process so a big model doesn't stop the editor.
  ## Also each model's size in Oni units, for the Model Resizer's list.
  ## RESULT gets {"counts": {file: n}, "sizes": {file: [x, y, z]}, "errors": {file: why}}.
  if args.len < 3:
    stderr.writeLine "usage: catwalk --count-triangles RESULT.json WORK FILE..."
    return 2
  let (resultFile, work) = (args[0], args[1])
  var counts = newJObject()
  var sizes = newJObject()
  var errors = newJObject()
  for src in args[2 .. ^1]:
    try:
      if dirExists(work): removeDir(work)
      createDir(work)
      let m = readModel(src, work)
      counts[src] = %m.triangleCount
      let size = m.modelSize
      sizes[src] = %[size.x, size.y, size.z]
    except CatchableError as e:
      errors[src] = %e.msg
  try:
    if dirExists(work): removeDir(work)
  except OSError: discard
  try:
    writeFile(resultFile & ".part", $(%*{"counts": counts, "sizes": sizes, "errors": errors}))
    moveFile(resultFile & ".part", resultFile)
    0
  except CatchableError:
    1

proc readTriangleCounts*(resultFile: string, files: seq[string]): seq[(int, Vec3, string)] =
  ## countTrianglesCli's result for each of files: (triangles, size, "") or
  ## (0, zero, why).
  var j: JsonNode = nil
  try: j = parseFile(resultFile)
  except CatchableError: discard
  for f in files:
    if j != nil and j{"counts"}.hasKey(f):
      var size = vec3(0)
      let e = j{"sizes"}{f}.getElems
      if e.len == 3: size = vec3(e[0].getFloat.float32, e[1].getFloat.float32, e[2].getFloat.float32)
      result.add (j["counts"][f].getInt, size, "")
    else:
      let why = if j != nil: j{"errors"}{f}.getStr else: ""
      result.add (0, vec3(0), if why.len > 0: why else: "couldn't count them")

proc lowPolyJob*(files: seq[(string, string)], keep: float, logPath, work: string,
                 onDone: proc(rs: seq[LowPolyResult])): Job =
  ## Reads each (source, output) pair's source, keeps about keep (0..1) of its
  ## triangles and writes the output (.obj), in one catwalk --lowpoly process
  ## (lowPolyCli). A model that fails comes back with its error.
  let resultFile = work & ".json"
  let title = if files.len == 1: files[0][0].extractFilename else: $files.len & " models"
  var args: seq[string]
  for (src, dst) in files: args.add [src, dst]
  newJob("Converting " & title, logPath, @[
    command("Taking faces out of " & title, proc(): seq[string] =
      if fileExists(resultFile): removeFile(resultFile)
      @[getAppFilename(), "--lowpoly", $keep, resultFile, work] & args,
      explain = proc(output: string): string =
        try: parseFile(resultFile){"error"}.getStr
        except CatchableError: ""),
    action("Done", proc() =
      let j = parseFile(resultFile)
      removeFile(resultFile)
      let rs = j{"results"}.getElems
      if rs.len == 0 and j.hasKey("error"): raise newException(ValueError, j["error"].getStr)
      var done: seq[LowPolyResult]
      for i, x in rs:
        if i >= files.len: break
        var r = LowPolyResult(source: files[i][0], file: files[i][1], before: x{"before"}.getInt,
                              after: x{"after"}.getInt, error: x{"error"}.getStr)
        for w in x{"warnings"}.getElems: r.warnings.add w.getStr
        done.add r
      onDone(done))])

{.pop.}

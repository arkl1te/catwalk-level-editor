## The Inward Faces add-on (Run > Add-Ons > Inward Faces, and a choice of File >
## Import > TrenchBroom map and of Import Models): faces nobody can see,
## because the space just in front of them is inside a solid, get the
## Invisible flag (still collide, aren't drawn) or are removed. Typical ones:
## the sides where two brushes touch, a brush's faces buried in another, a
## model's parts sunk into each other.
##
## Solids are what hides a face for good:
## - brushes (Piece.brush, closed and convex): exact. The face is cut by each
##   brush near it; what lies in or on the brush with the brush in front of it
##   (not on one of its sides facing the way the face does) is hidden, and the
##   face is inward when nothing else is left.
## - closed meshes (any other faces that, joined at their edges, enclose a
##   space with every edge used once each way): what the brushes leave is
##   sampled, every Spacing units and along its edges, and is hidden when each
##   sample's front is inside one (a ray's crossings, the majority of three).
## Faces that don't hide what's behind them don't make solids: Invisible,
## Transparent, Ghost and door frame faces, faces with a script id (scripts
## can hide them), objects' faces (doors move) and hidden pieces' (they aren't
## built). A face is never hidden by its own piece or mesh.
##
## A brush with Invisible sides is still a solid while one of its sides is
## drawn: an Invisible side is one nobody looks through (the bottom of a
## floor over the void, a wall's back, the sides an earlier run hid: the
## segments of a spin extrude hide each other's ends). One that is Invisible
## all round (clip and blocker brushes) is a solid only while each of its
## sides is hidden by the others (settle).

import std/[math, tables, sets, sequtils, strutils, os, strformat, algorithm]
import vmath
import geometry, geomops, modelimport, lowpoly, jobs

type
  InwardAction* = enum
    iaInvisible = "invisible"    ## The Invisible flag: not drawn, still collides.
    iaRemove = "remove"          ## Removed.

  InwardFileResult* = object
    ## A model file the add-on wrote without its inward faces (Files only).
    source*: string
    file*: string                ## The OBJ written.
    error*: string               ## Why it couldn't be ("" = it was).
    removed*, polygons*: int     ## Polygons taken out, of how many.
    warnings*: seq[string]

  Solid = object
    lo, hi: Vec3
    piece: int32                 ## Brush: its piece; mesh: -1.
    mesh: int32                  ## Mesh: its number (faces' meshOf); brush: -1.
    planes: seq[Plane]           ## Brush: its sides...
    clip: seq[Plane]             ## ...and bevels: what a face is cut by (bevels).
    tris: seq[array[3, Vec3]]    ## Mesh.
    cells: Table[(int32, int32), seq[int32]]   ## Mesh: triangles by X/Z cell.
    cell: float32
    unseen: seq[int]             ## Brush Invisible all round: its sides...
    off: bool                    ## ...one of which isn't hidden: not a solid.

  Finder = object
    solids: seq[Solid]
    meshOf: seq[int32]           ## Per face: its closed mesh, -1 = none.
    grid: Table[(int32, int32, int32), seq[int32]]   ## Solids by cell.
    gcell: float32

const
  Tol = 0.002'f32        ## How near a brush's side counts as on it (float noise).
  Probe = 0.05'f32       ## How far in front of a face its front is looked at.
  MinDepth = 0.01'f32    ## How far inside a closed mesh or brush a sample's front has to be.
  MinArea = 1e-3'f32     ## Faces with less area are left alone.
  MinWidth = 0.005'f32   ## Thinner bits of a face are float noise: wider ones are seen
                         ## (a 0.02-wide strip along a seam showed as a dashed line).
                         ## Over twice Tol: cutting along a brush's grown side leaves
                         ## Tol-wide strips where two solids meet.
  Parallel = 0.9999'f32  ## A brush's side this near the face's direction is its plane (0.8°).
  Spacing = 1.0'f32      ## Oni units between samples against closed meshes.
  MaxSteps = 24          ## At most this many samples along a triangle's side.
  MaxFrags = 4000        ## A face cut into more bits than this is kept (seen): a ground
                         ## under a thousand brushes took seconds.

proc blocksSight(f: Face): bool =
  ## Whether a face can be a side of a solid that hides what's in it.
  f.verts.len >= 3 and f.objectId == -1 and f.scriptId == 0 and
    (f.flags and (gfInvisible or gfTransparent or gfGhost or gfDoorFrame)) == 0 and
    not f.texture.startsWith("_marker")

proc invisibleSide(f: Face): bool =
  ## An Invisible face that would otherwise block sight: its brush still hides
  ## what's in it when the face is hidden itself (in another solid).
  f.verts.len >= 3 and f.objectId == -1 and f.scriptId == 0 and
    (f.flags and gfInvisible) != 0 and (f.flags and (gfTransparent or gfGhost or gfDoorFrame)) == 0 and
    not f.texture.startsWith("_marker")

proc candidate*(g: Geometry, f: Face): bool =
  ## Faces the add-on looks at: the level's own (objects' move with them), not
  ## room links or markers, not in hidden pieces.
  f.verts.len >= 3 and f.objectId == -1 and
    (f.flags and (gfGhost or gfDoorFrame)) == 0 and not f.texture.startsWith("_marker") and
    not (f.piece >= 0 and f.piece < g.pieces.len and g.pieces[f.piece].hidden)

proc clipKeep(poly: seq[Vec3], pl: Plane, front: bool): seq[Vec3] =
  ## The part of poly behind pl (front: in front of it), on it included.
  let n = poly.len
  for k in 0 ..< n:
    let (a, b) = (poly[k], poly[(k + 1) mod n])
    var (da, db) = (pl.dist(a), pl.dist(b))
    if front: (da, db) = (-da, -db)
    if da <= 1e-4: result.add a
    if (da < -1e-4 and db > 1e-4) or (da > 1e-4 and db < -1e-4):
      result.add a + (b - a) * (da / (da - db))

proc area(poly: seq[Vec3]): float32 =
  if poly.len < 3: return 0
  var s = vec3(0, 0, 0)
  for k in 1 ..< poly.len - 1: s += (poly[k] - poly[0]).cross(poly[k + 1] - poly[0])
  s.length / 2

proc thin(poly: seq[Vec3]): bool =
  ## Narrower than MinWidth all along (its area over half its outline).
  if poly.len < 3: return true
  var outline = 0'f32
  for k in 0 ..< poly.len: outline += (poly[(k + 1) mod poly.len] - poly[k]).length
  outline <= 0 or 2 * area(poly) / outline < MinWidth

proc center(poly: seq[Vec3]): Vec3 =
  for p in poly: result += p
  result /= poly.len.float32

proc bounds(pts: seq[Vec3]): (Vec3, Vec3) =
  var (lo, hi) = (vec3(Inf.float32), vec3(-Inf.float32))
  for p in pts:
    lo = min(lo, p)
    hi = max(hi, p)
  (lo, hi)

proc ekey(g: Geometry, v: int32): (int32, int32, int32) =
  ## A corner by where it is (faces needn't share their points).
  let p = g.points[v]
  (int32(round(p.x * 64)), int32(round(p.y * 64)), int32(round(p.z * 64)))

proc bevels(g: Geometry, faces: seq[int], planes: seq[Plane]): seq[Plane] =
  ## A brush's sides, then a plane along each of its sharp edges (sides
  ## meeting at under 60°), facing out between the two: cut by the sides
  ## grown by Tol, such an edge moves out by Tol / sin(half its angle) (a
  ## spin's wedges reached 0.04 past the axis); the bevel keeps it within Tol
  ## (Quake's bevel planes).
  result = planes
  var byEdge: Table[((int32, int32, int32), (int32, int32, int32)), Vec3]
  for fi in faces:
    let f = g.faces[fi]
    let n = g.normal(f)
    for k in 0 ..< f.verts.len:
      let v = f.verts[k]
      let (kp, kq) = (g.ekey(v), g.ekey(f.verts[(k + 1) mod f.verts.len]))
      if kp == kq: continue
      let key = if kp < kq: (kp, kq) else: (kq, kp)
      if key notin byEdge:
        byEdge[key] = n
        continue
      let m = byEdge[key]
      if n.dot(m) >= -0.5: continue
      let b = n + m
      if b.length < 1e-4: continue
      let bn = b.normalize
      result.add Plane(n: bn, d: bn.dot(g.points[v]))

proc depth(planes: seq[Plane], p: Vec3): float32 =
  result = Inf.float32
  for pl in planes: result = min(result, -pl.dist(p))

proc crossings(s: Solid, p: Vec3, up: bool): int =
  ## Triangles a vertical ray from p (up or down) goes through.
  let c = s.cells.getOrDefault((int32(floor(p.x / s.cell)), int32(floor(p.z / s.cell))))
  for ti in c:
    let t = s.tris[ti]
    let (a, b, d) = (t[0], t[1], t[2])
    let den = (b.x - a.x) * (d.z - a.z) - (d.x - a.x) * (b.z - a.z)
    if abs(den) < 1e-9: continue
    let u = ((p.x - a.x) * (d.z - a.z) - (d.x - a.x) * (p.z - a.z)) / den
    let v = ((b.x - a.x) * (p.z - a.z) - (p.x - a.x) * (b.z - a.z)) / den
    if u < 0 or v < 0 or u + v > 1: continue
    let y = a.y + u * (b.y - a.y) + v * (d.y - a.y)
    if (up and y > p.y) or (not up and y < p.y): inc result

proc insideMesh(s: Solid, p: Vec3): bool =
  ## Inside the closed mesh: most of three rays, nudged off its edges, cross
  ## it an odd number of times.
  if p.x < s.lo.x or p.y < s.lo.y or p.z < s.lo.z or p.x > s.hi.x or p.y > s.hi.y or p.z > s.hi.z:
    return false
  var odd = 0
  if s.crossings(p + vec3(1.37e-3, 0, 2.11e-3), true) mod 2 == 1: inc odd
  if s.crossings(p + vec3(-1.93e-3, 0, 0.71e-3), false) mod 2 == 1: inc odd
  if s.crossings(p + vec3(0.53e-3, 0, -1.67e-3), true) mod 2 == 1: inc odd
  odd >= 2

proc gkey(f: Finder, p: Vec3): (int32, int32, int32) =
  (int32(floor(p.x / f.gcell)), int32(floor(p.y / f.gcell)), int32(floor(p.z / f.gcell)))

proc near(f: Finder, lo, hi: Vec3): seq[int32] =
  ## Solids whose boxes may reach the box lo..hi.
  let (a, b) = (f.gkey(lo - vec3(Tol)), f.gkey(hi + vec3(Tol)))
  var seen: HashSet[int32]
  for x in a[0] .. b[0]:
    for y in a[1] .. b[1]:
      for z in a[2] .. b[2]:
        for si in f.grid.getOrDefault((x, y, z)):
          if si in seen or f.solids[si].off: continue
          seen.incl si
          template s: untyped = f.solids[si]
          if s.lo.x <= hi.x + Tol and s.lo.y <= hi.y + Tol and s.lo.z <= hi.z + Tol and
             s.hi.x >= lo.x - Tol and s.hi.y >= lo.y - Tol and s.hi.z >= lo.z - Tol:
            result.add si

proc finder(g: Geometry): Finder =
  ## The level's solids: its brushes, and its other faces' closed meshes.
  result.meshOf = newSeq[int32](g.faces.len)
  for m in result.meshOf.mitems: m = -1
  var byPiece = newSeq[seq[int]](g.pieces.len)
  for fi, f in g.faces:
    if f.piece >= 0 and f.piece < g.pieces.len: byPiece[f.piece].add fi
  var loose: seq[int]       # Sight-blocking faces not in a whole brush.
  for pc, faces in byPiece:
    if faces.len == 0 or g.pieces[pc].hidden: continue
    let whole = faces.allIt(g.faces[it].blocksSight or g.faces[it].invisibleSide)
    if g.pieces[pc].brush and whole and g.isConvexClosed(faces):
      var pts: seq[Vec3]
      for fi in faces:
        for v in g.faces[fi].verts: pts.add g.points[v]
      let (lo, hi) = bounds(pts)
      let drawn = faces.anyIt(g.faces[it].blocksSight)
      let planes = g.brushPlanes(faces)[0]
      result.solids.add Solid(lo: lo, hi: hi, piece: pc.int32, mesh: -1, planes: planes,
                              clip: g.bevels(faces, planes),
                              unseen: (if drawn: @[] else: faces))
    else:
      for fi in faces:
        if g.faces[fi].blocksSight: loose.add fi
  # Closed meshes: the loose faces joined at their edges. Where more than two
  # faces meet at an edge (solids touching there), each is joined to the one
  # next to it around the edge that closes the same solid. A group is closed
  # when every face of it is joined at every edge.
  type K = (int32, int32, int32)
  var edgeFaces: Table[(K, K), seq[int]]
  for fi in loose:
    let vs = g.faces[fi].verts
    for k in 0 ..< vs.len:
      let (p, q) = (g.ekey(vs[k]), g.ekey(vs[(k + 1) mod vs.len]))
      if p != q: edgeFaces.mgetOrPut((p, q), @[]).add fi
  var parent = initTable[int, int]()
  for fi in loose: parent[fi] = fi
  proc root(x: int): int =
    result = x
    while parent[result] != result: result = parent[result]
    var y = x
    while parent[y] != result:
      let nx = parent[y]
      parent[y] = result
      y = nx
  proc join(x, y: int) =
    let (r1, r2) = (root(x), root(y))
    if r1 != r2: parent[r2] = r1
  var joins = initTable[int, int]()    # Per face: edges it's joined at.
  for fi in loose: joins[fi] = 0
  proc corner(k: K): Vec3 = vec3(k[0].float32 / 64, k[1].float32 / 64, k[2].float32 / 64)
  for (e, fwd) in edgeFaces.pairs:
    if e[0] > e[1]: continue            # Each edge once, from its lower end.
    let bwd = edgeFaces.getOrDefault((e[1], e[0]))
    if fwd.len != bwd.len: continue     # Open, or a T-junction: no solid there.
    if fwd.len == 1:
      join(fwd[0], bwd[0])
      inc joins[fwd[0]]
      inc joins[bwd[0]]
      continue
    # Around the edge: each face's angle, and whether its front turns the
    # way the angle grows (it closes the space before it) or back.
    let (p0, p1) = (corner(e[0]), corner(e[1]))
    let axis = (p1 - p0).normalize
    let u0 = if abs(axis.x) < 0.9: vec3(1, 0, 0) else: vec3(0, 1, 0)
    let u = (u0 - axis * u0.dot(axis)).normalize
    let v = axis.cross(u)
    var around: seq[(float32, bool, int)]
    for fi in fwd & bwd:
      let c = center(g.faces[fi].verts.mapIt(g.points[it]))
      var d = c - p0
      d = d - axis * d.dot(axis)
      if d.length < 1e-6: continue
      d = d.normalize
      let closes = g.normal(g.faces[fi]).dot(axis.cross(d)) > 0
      around.add (arctan2(d.dot(v), d.dot(u)), closes, fi)
    if around.len != fwd.len + bwd.len: continue
    around.sort(proc(x, y: (float32, bool, int)): int =
      if abs(x[0] - y[0]) > 1e-3: cmp(x[0], y[0])
      else: cmp(not x[1], not y[1]))   # At one angle, the closing one first.
    for i in 0 ..< around.len:
      let (x, y) = (around[i], around[(i + 1) mod around.len])
      # The space between them is inside: x opens it, y closes it.
      if not x[1] and y[1]:
        join(x[2], y[2])
        inc joins[x[2]]
        inc joins[y[2]]
  var groups: Table[int, seq[int]]
  for fi in loose: groups.mgetOrPut(root(fi), @[]).add fi
  var open: HashSet[int]
  for fi in loose:
    if joins[fi] < g.faces[fi].verts.len: open.incl root(fi)
  for r, faces in groups.pairs:
    if r in open or faces.len < 4: continue
    var s = Solid(piece: -1, mesh: result.solids.len.int32)
    var pts: seq[Vec3]
    for fi in faces:
      let vs = g.faces[fi].verts
      for k in 1 ..< vs.len - 1:
        s.tris.add [g.points[vs[0]], g.points[vs[k]], g.points[vs[k + 1]]]
      for v in vs: pts.add g.points[v]
    (s.lo, s.hi) = bounds(pts)
    let ext = max(s.hi.x - s.lo.x, s.hi.z - s.lo.z)
    s.cell = max(1'f32, ext / max(1'f32, sqrt(s.tris.len.float32)))
    for ti, t in s.tris:
      let (lo, hi) = bounds(@[t[0], t[1], t[2]])
      for x in int32(floor(lo.x / s.cell)) .. int32(floor(hi.x / s.cell)):
        for z in int32(floor(lo.z / s.cell)) .. int32(floor(hi.z / s.cell)):
          s.cells.mgetOrPut((x, z), @[]).add ti.int32
    for fi in faces: result.meshOf[fi] = s.mesh
    result.solids.add s
  # Solids by cell of a grid about as fine as the level's pieces are big.
  var (lo, hi) = (vec3(Inf.float32), vec3(-Inf.float32))
  for s in result.solids:
    lo = min(lo, s.lo)
    hi = max(hi, s.hi)
  let ext = if result.solids.len > 0: max(hi.x - lo.x, max(hi.y - lo.y, hi.z - lo.z)) else: 1
  result.gcell = max(8'f32, ext / 48)
  for si, s in result.solids:
    let (a, b) = (result.gkey(s.lo), result.gkey(s.hi))
    for x in a[0] .. b[0]:
      for y in a[1] .. b[1]:
        for z in a[2] .. b[2]:
          result.grid.mgetOrPut((x, y, z), @[]).add si.int32

proc samples(poly: seq[Vec3]): seq[Vec3] =
  ## Points over poly, Spacing apart, its corners and sides included (pulled
  ## in a little, off the sides it shares with its neighbours).
  let c = center(poly)
  for k in 1 ..< poly.len - 1:
    let (a, b, d) = (poly[0], poly[k], poly[k + 1])
    let longest = max((b - a).length, max((d - b).length, (a - d).length))
    let n = clamp(int(ceil(longest / Spacing)), 1, MaxSteps)
    for i in 0 .. n:
      for j in 0 .. n - i:
        var p = a + (b - a) * (i.float32 / n.float32) + (d - a) * (j.float32 / n.float32)
        p = p + (c - p) * 0.01
        result.add p

proc inFront(planes: seq[Plane], poly: seq[Vec3], n: Vec3): bool =
  ## Whether a convex solid holding poly (in it or on its sides) lies in front
  ## of it: always, unless poly lies on one of its sides that faces the way
  ## poly does (the solid behind it, back to back). Exact, however thin the
  ## solid is (a spin's wedges are next to nothing at the axis: a sliver there
  ## is within Tol of the far side too, which is only turned a few degrees,
  ## so only a side as good as parallel counts).
  for pl in planes:
    if pl.n.dot(n) > Parallel and poly.allIt(pl.dist(it) >= -2 * Tol): return false
  true

proc covered(fd: Finder, near: seq[int32], piece, own: int32, q: Vec3, minDepth: float32): bool =
  ## Whether q is inside one of the near solids other than the face's own
  ## (brushes: at least minDepth in).
  for si in near:
    if fd.solids[si].planes.len > 0:
      if fd.solids[si].piece != piece and depth(fd.solids[si].planes, q) >= minDepth: return true
    elif fd.solids[si].mesh != own and fd.solids[si].insideMesh(q): return true

proc hidden(fd: Finder, g: Geometry, fi: int): bool =
  ## Whether face fi is inward: all of it has a solid just in front.
  let f = g.faces[fi]
  let poly = f.verts.mapIt(g.points[it])
  if area(poly) < MinArea: return false
  let n = g.normal(f)
  if n.length < 0.5: return false
  let (lo, hi) = bounds(poly)
  let near = fd.near(lo, hi)
  if near.len == 0: return false
  let own = fd.meshOf[fi]
  # Seen at its middle or near a corner: no need to cut it up. (On a
  # brush's side counts here: where two brushes meet, it's on both.)
  let c = center(poly)
  if not fd.covered(near, f.piece, own, c + n * Probe, -Probe):
    return false
  for p in poly:
    if not fd.covered(near, f.piece, own, p + (c - p) * 0.05 + n * Probe, -Probe): return false
  # What the brushes leave of it.
  var frags = @[poly]
  for si in near:
    template s: untyped = fd.solids[si]
    if s.planes.len == 0 or s.piece == f.piece: continue
    var next: seq[seq[Vec3]]
    for fr in frags:
      var inside = fr
      for pl in s.clip:
        let grown = Plane(n: pl.n, d: pl.d + Tol)
        let outside = clipKeep(inside, grown, front = true)
        if not thin(outside): next.add outside
        inside = clipKeep(inside, grown, front = false)
        if inside.len < 3: break
      if not thin(inside) and not inFront(s.planes, inside, n):
        next.add inside
    frags = next
    if frags.len == 0: return true
    if frags.len > MaxFrags: return false
  # The rest: every sample's front inside a closed mesh or a brush.
  var meshes = false
  for si in near:
    if fd.solids[si].planes.len == 0 and fd.solids[si].mesh != own: meshes = true
  if not meshes: return false
  for fr in frags:
    for p in samples(fr):
      if not fd.covered(near, f.piece, own, p + n * Probe, MinDepth): return false
  true

proc settle(fd: var Finder, g: Geometry) =
  ## Brushes Invisible all round (clip and blocker brushes, or ones an
  ## earlier run hid on every side) stay solids while each of their sides is
  ## hidden by the other solids: a brush buried among others still closes the
  ## space it fills. Starting from all, one with a side that isn't hidden
  ## stops being one, until none changes.
  var changed = true
  var rounds = 0
  while changed and rounds < 64:
    changed = false
    inc rounds
    for si in 0 ..< fd.solids.len:
      if fd.solids[si].off or fd.solids[si].unseen.len == 0: continue
      for fi in fd.solids[si].unseen:
        if not fd.hidden(g, fi):
          fd.solids[si].off = true
          changed = true
          break
  # One that went later may have hidden a side checked before it went.
  if rounds >= 64:
    for s in fd.solids.mitems:
      if s.unseen.len > 0: s.off = true

type InwardCheck* = ref object
  ## The level's solids, made once, and the answers so far: ask isInward
  ## about any face of the geometry it was made from.
  g: Geometry
  fd: Finder
  known: Table[int, bool]

proc inwardCheck*(g: Geometry): InwardCheck =
  result = InwardCheck(g: g, fd: finder(g))
  result.fd.settle(g)

proc isInward*(c: InwardCheck, fi: int): bool =
  ## Whether face fi is one the add-on looks at and nobody can see.
  if fi < 0 or fi >= c.g.faces.len: return false
  if fi in c.known: return c.known[fi]
  result = c.g.candidate(c.g.faces[fi]) and c.fd.hidden(c.g, fi)
  c.known[fi] = result

proc touchedFaces*(g: Geometry, pieces: openArray[int32]): seq[int] =
  ## The faces of pieces (brushes) and the other faces of the level that have
  ## some of themselves in or on one of those brushes: the ones the brushes
  ## can have hidden (a spin's segments, the faces they were turned from, the
  ## end of a rail one meets).
  let ps = toHashSet(pieces)
  var byPiece: Table[int32, seq[int]]
  for fi, f in g.faces:
    if f.piece in ps: byPiece.mgetOrPut(f.piece, @[]).add fi
  var brushes: seq[(seq[Plane], Vec3, Vec3)]
  for pc, faces in byPiece:
    result.add faces
    if pc < 0 or pc >= g.pieces.len or not g.pieces[pc].brush: continue
    var pts: seq[Vec3]
    for fi in faces:
      for v in g.faces[fi].verts: pts.add g.points[v]
    let (lo, hi) = bounds(pts)
    brushes.add (g.bevels(faces, g.brushPlanes(faces)[0]), lo - vec3(Tol), hi + vec3(Tol))
  for fi, f in g.faces:
    if f.piece in ps or f.verts.len < 3: continue
    let poly = f.verts.mapIt(g.points[it])
    let (lo, hi) = bounds(poly)
    for (planes, blo, bhi) in brushes:
      if hi.x < blo.x or hi.y < blo.y or hi.z < blo.z or lo.x > bhi.x or lo.y > bhi.y or lo.z > bhi.z:
        continue
      var inside = poly
      for pl in planes:
        inside = clipKeep(inside, Plane(n: pl.n, d: pl.d + Tol), front = false)
        if inside.len < 3: break
      if inside.len >= 3 and not thin(inside):
        result.add fi
        break

proc findInwardFaces*(g: Geometry, faces: seq[int]): seq[int] =
  ## Of faces, the ones nobody can see (see the top of the file).
  let c = inwardCheck(g)
  for fi in faces:
    if c.isInward(fi): result.add fi

proc applyInward*(g: Geometry, faces: seq[int], action: InwardAction): int =
  ## Does action to faces; returns how many it changed. Removing faces leaves
  ## their pieces' numbers as they were (empty pieces go on the next compact)
  ## and makes their pieces stop being brushes: a brush missing a side is
  ## open. Invisible ones stay brushes.
  case action
  of iaInvisible:
    for fi in faces:
      if (g.faces[fi].flags and gfInvisible) == 0:
        g.faces[fi].flags = g.faces[fi].flags or gfInvisible
        inc result
  of iaRemove:
    let gone = toHashSet(faces)
    var keep: seq[Face]
    for i, f in g.faces:
      if i in gone:
        if f.piece >= 0 and f.piece < g.pieces.len: g.pieces[f.piece].brush = false
      else: keep.add f
    result = g.faces.len - keep.len
    g.faces = keep
  if result > 0: g.bump()

proc inwardModelFaces*(g: Geometry): seq[int] =
  ## An imported model's inward faces: hidden by its own closed parts.
  findInwardFaces(g, toSeq(0 ..< g.faces.len))

proc withoutInwardPolys*(m: Model): (Model, int) =
  ## m without its inward polygons (each looked at as its triangles: inward
  ## when all of them are), in Oni units for the look (Probe, Spacing); and
  ## how many went.
  let s = m.unit * OniUnitsPerMeter
  let g = Geometry(pieces: @[Piece()])
  var polyOf: seq[int]
  for pi, p in m.polys:
    let ps = p.pos.mapIt(it * s)
    if ps.len < 3: continue
    for t in triangulate(ps):
      var f = Face(objectId: -1, piece: 0)
      for c in t:
        f.verts.add g.points.len.int32
        g.points.add ps[c]
      g.faces.add f
      polyOf.add pi
  var tris = newSeq[int](m.polys.len)
  for pi in polyOf: inc tris[pi]
  var gone = newSeq[int](m.polys.len)
  for fi in inwardModelFaces(g): inc gone[polyOf[fi]]
  result[0] = m
  result[0].polys.setLen 0
  for pi, p in m.polys:
    if tris[pi] > 0 and gone[pi] == tris[pi]: inc result[1]
    else: result[0].polys.add p

proc inwardFilesJob*(files: seq[(string, string)], logPath, work: string,
                     onDone: proc(rs: seq[InwardFileResult])): Job =
  ## Import Models' Inward Faces with Files only: each (source, output) pair's
  ## source written to output (.obj) without its inward polygons. A model that
  ## fails comes back with its error.
  let title = if files.len == 1: files[0][0].extractFilename else: $files.len & " models"
  var rs: seq[InwardFileResult]
  newJob("Inward Faces of " & title, logPath, @[
    action("Taking inward faces out of " & title, proc() =
      for i, (src, dst) in files:
        var r = InwardFileResult(source: src, file: dst)
        try:
          let w = work / $i
          if dirExists(w): removeDir(w)
          createDir(w)
          let m = readModel(src, w)
          let (kept, removed) = withoutInwardPolys(m)
          r.polygons = m.polys.len
          r.removed = removed
          r.warnings = writeObj(kept, dst, src,
            &"{src.extractFilename} without its inward faces, by Catwalk's Inward Faces")
        except CatchableError as e: r.error = src.extractFilename & ": " & e.msg
        rs.add r
      try: removeDir(work)
      except CatchableError: discard),
    action("Done", proc() = onDone(rs))])

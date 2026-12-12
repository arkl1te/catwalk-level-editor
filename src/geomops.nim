## Geometry editing operations behind Catwalk's tools: transforms, box brushes,
## convex solids from planes, CSG, clipping, extrusion and texture projection.
## A "brush" is a piece whose faces bound a closed convex solid; any piece can be
## moved, clipped and vertex-edited, but CSG needs brushes.

import std/[math, tables, sets, algorithm, sequtils, strutils]
import vmath
import geometry, camera

type
  Plane* = object
    n*: Vec3      ## Outward normal (unit).
    d*: float32   ## n·p = d on the plane; inside where n·p < d.

  TexFrame* = object
    ## A face's texture mapping as projectFaceUVs builds it: uv = R(rot) ·
    ## [[1/scale.x, shear], [0, 1/scale.y]] · q + offset, q being the face's
    ## points on its paraxial axes in texture repeats at the texture's density.
    ## So World align is shift 0, scale 1, rotation 0; scale 2 is a texture
    ## twice as big; a negative scale is a flip. Shear only carries along.
    ok*: bool
    shift*: array[2, float]   ## Offset in repeats, wrapped to [0, 1).
    scale*: array[2, float]
    rot*: float               ## Degrees, in (-90, 90] when derived.
    shear: float
    offset: array[2, float]   ## Exact offset.

  FaceAttr* = object
    texture*: string
    flags*: uint32
    scriptId*: int32
    color*: array[4, uint8]
    untint*: array[3, uint8]  ## Face.untint: 255 minus the tint (zero = untinted).
    light*: FaceLight         ## Face.light: its unlit factor and emissive light.
    frame*: TexFrame          ## Mapping new faces get (World align when not ok).
    model*: string            ## Face.model: faces cut or rebuilt from a model's faces keep it.

  Side* = enum sideFront, sideBack, sideBoth

const Eps = 0.01'f32

proc pkey*(p: Vec3): string =
  $int(round(p.x * 16)) & "," & $int(round(p.y * 16)) & "," & $int(round(p.z * 16))

proc plane*(n: Vec3, p: Vec3): Plane = Plane(n: n, d: n.dot(p))
proc dist*(pl: Plane, p: Vec3): float32 = pl.n.dot(p) - pl.d
proc flipped*(pl: Plane): Plane = Plane(n: -pl.n, d: -pl.d)

proc facePlane*(g: Geometry, f: Face): Plane =
  let n = g.normal(f)
  plane(n, g.center(f))

proc defaultAttr*(texture: string): FaceAttr =
  FaceAttr(texture: texture, color: [200'u8, 200, 200, 255])

proc attrOf*(f: Face): FaceAttr =
  FaceAttr(texture: f.texture, flags: f.flags, scriptId: f.scriptId, untint: f.untint, light: f.light,
           model: f.model, color: (if f.colors.len > 0: f.colors[0] else: [200'u8, 200, 200, 255]))

# --- texture projection -------------------------------------------------------------------

proc paraxial*(n: Vec3): (Vec3, Vec3) =
  ## World axes a face's texture follows (Quake-style): floors use X/Z, walls the
  ## two horizontal/vertical axes closest to their plane. V points down on walls.
  let a = vec3(abs(n.x), abs(n.y), abs(n.z))
  if a.y >= a.x and a.y >= a.z: (vec3(1, 0, 0), vec3(0, 0, 1))
  elif a.x >= a.z: (vec3(0, 0, 1), vec3(0, -1, 0))
  else: (vec3(1, 0, 0), vec3(0, -1, 0))

proc textureDensity*(g: Geometry, texture: string): float32 =
  ## World units per texture repeat, measured on existing faces with this
  ## texture (median), so new faces match the level. 64 when unknown.
  var samples: seq[float32]
  for f in g.faces:
    if f.texture != texture or f.verts.len < 3 or f.uvs.len != f.verts.len: continue
    # Faces whose UVs are squashed to a point or a line say nothing about the
    # texture's size (their edges give near-zero UV lengths, so huge densities).
    var uvArea, uvPerim = 0'f32
    for k in 0 ..< f.uvs.len:
      let (a, b) = (f.uvs[k], f.uvs[(k + 1) mod f.uvs.len])
      uvArea += a.x * b.y - b.x * a.y
      uvPerim += (b - a).length
    if abs(uvArea) * 0.5 < 1e-4 * uvPerim * uvPerim: continue
    for k in 0 ..< f.verts.len:
      let j = (k + 1) mod f.verts.len
      let w = (g.points[f.verts[j]] - g.points[f.verts[k]]).length
      let t = (f.uvs[j] - f.uvs[k]).length
      if w > 1 and t > 1e-4: samples.add w / t
    if samples.len > 400: break
  if samples.len == 0: return 64
  samples.sort
  samples[samples.len div 2]

proc projectFaceUVs*(g: Geometry, f: var Face, density: float32, offset = vec2(0, 0),
                     scale = vec2(1, 1), rotation = 0'f32) =
  ## World-aligned UVs for a face.
  let (ua, va) = paraxial(g.normal(f))
  let r = rotation.float64.degToRad
  let (c, s) = (cos(r).float32, sin(r).float32)
  f.uvs.setLen f.verts.len
  for k, v in f.verts:
    let p = g.points[v]
    var u = p.dot(ua) / (density * scale.x)
    var w = p.dot(va) / (density * scale.y)
    (u, w) = (u * c - w * s, u * s + w * c)
    f.uvs[k] = vec2(u, w) + offset

proc projectUVs*(g: Geometry, fi: int, density: float32, offset = vec2(0, 0),
                 scale = vec2(1, 1), rotation = 0'f32) =
  g.projectFaceUVs(g.faces[fi], density, offset, scale, rotation)

proc transformUVs*(g: Geometry, fi: int, offset = vec2(0, 0), scale = vec2(1, 1), rotation = 0'f32) =
  ## Edits the UVs a face already has: scale and rotate about their center, then shift.
  var f = addr g.faces[fi]
  if f.uvs.len == 0: return
  var c = vec2(0, 0)
  for uv in f.uvs: c += uv
  c /= f.uvs.len.float32
  let r = rotation.float64.degToRad
  let (cs, sn) = (cos(r).float32, sin(r).float32)
  for uv in f.uvs.mitems:
    var d = (uv - c)
    d = vec2(d.x / scale.x, d.y / scale.y)
    d = vec2(d.x * cs - d.y * sn, d.x * sn + d.y * cs)
    uv = c + d + offset

proc tidy(x: float): float =
  ## Snaps float noise off whole numbers (and -0 to 0).
  result = (if abs(x - round(x)) < 1e-4: round(x) else: x) + 0.0

proc texFrameMatrix(t: TexFrame): array[4, float] =
  ## [a11, a12, a21, a22].
  let r = t.rot.degToRad
  let (c, s) = (cos(r), sin(r))
  let (m11, m12, m22) = (1 / t.scale[0], t.shear, 1 / t.scale[1])
  [c * m11, c * m12 - s * m22, s * m11, s * m12 + c * m22]

proc texQ(g: Geometry, f: Face, density: float32): seq[array[2, float]] =
  let (ua, va) = paraxial(g.normal(f))
  for v in f.verts:
    let p = g.points[v]
    result.add [p.dot(ua).float / density, p.dot(va).float / density]

proc texFrame*(g: Geometry, f: Face, density: float32): TexFrame =
  ## Fits the face's UVs (least squares, so imported non-affine UVs work too).
  if f.verts.len < 3 or f.uvs.len != f.verts.len: return
  let q = g.texQ(f, density)
  let n = q.len.float
  var qm, um: array[2, float]
  for k in 0 ..< q.len:
    for i in 0 .. 1: qm[i] += q[k][i] / n
    um[0] += f.uvs[k].x.float / n
    um[1] += f.uvs[k].y.float / n
  var sxx: array[2, array[2, float]]
  var sux: array[2, array[2, float]]
  for k in 0 ..< q.len:
    let dq = [q[k][0] - qm[0], q[k][1] - qm[1]]
    let du = [f.uvs[k].x.float - um[0], f.uvs[k].y.float - um[1]]
    for i in 0 .. 1:
      for j in 0 .. 1:
        sxx[i][j] += dq[i] * dq[j]
        sux[i][j] += du[i] * dq[j]
  let det = sxx[0][0] * sxx[1][1] - sxx[0][1] * sxx[1][0]
  if sxx[0][0] * sxx[1][1] <= 0 or abs(det) < 1e-9 * sxx[0][0] * sxx[1][1]: return
  let inv = [[sxx[1][1] / det, -sxx[0][1] / det], [-sxx[1][0] / det, sxx[0][0] / det]]
  var m: array[2, array[2, float]]
  for i in 0 .. 1:
    for j in 0 .. 1:
      m[i][j] = sux[i][0] * inv[0][j] + sux[i][1] * inv[1][j]
  let len1 = hypot(m[0][0], m[1][0])
  if len1 < 1e-9: return
  var th = arctan2(m[1][0], m[0][0])
  let (c, s) = (cos(th), sin(th))
  var shear = c * m[0][1] + s * m[1][1]
  var iy = -s * m[0][1] + c * m[1][1]
  if abs(iy) < 1e-9: return
  var sx = 1 / len1
  var sy = 1 / iy
  # The same mapping turned half a turn with both scales negated: show the
  # one nearer zero rotation, so a flipped U reads as scale -1, not 180°.
  var deg = th.radToDeg
  if deg > 90 or deg <= -90:
    deg = (if deg > 90: deg - 180 else: deg + 180)
    sx = -sx
    sy = -sy
    shear = -shear
  result.ok = true
  result.rot = tidy(deg)
  result.scale = [tidy(sx), tidy(sy)]
  result.shear = shear
  for i in 0 .. 1:
    result.offset[i] = um[i] - (m[i][0] * qm[0] + m[i][1] * qm[1])
    var w = result.offset[i] - floor(result.offset[i])
    if w > 1 - 1e-4 or w < 1e-4: w = 0
    result.shift[i] = w + 0.0

proc texFrame*(g: Geometry, fi: int, density: float32): TexFrame =
  g.texFrame(g.faces[fi], density)

proc uvAffine(g: Geometry, f: Face): (bool, array[2, array[3, float]]) =
  ## The face's UVs as an affine map of its plane's points: uv[i] = m[i][0]·q0 +
  ## m[i][1]·q1 + m[i][2], q being a point on the face's paraxial axes (least
  ## squares, as texFrame).
  if f.verts.len < 3 or f.uvs.len != f.verts.len: return
  let q = g.texQ(f, 1)
  let n = q.len.float
  var qm, um: array[2, float]
  for k in 0 ..< q.len:
    for i in 0 .. 1: qm[i] += q[k][i] / n
    um[0] += f.uvs[k].x.float / n
    um[1] += f.uvs[k].y.float / n
  var sxx, sux: array[2, array[2, float]]
  for k in 0 ..< q.len:
    let dq = [q[k][0] - qm[0], q[k][1] - qm[1]]
    let du = [f.uvs[k].x.float - um[0], f.uvs[k].y.float - um[1]]
    for i in 0 .. 1:
      for j in 0 .. 1:
        sxx[i][j] += dq[i] * dq[j]
        sux[i][j] += du[i] * dq[j]
  let det = sxx[0][0] * sxx[1][1] - sxx[0][1] * sxx[1][0]
  if sxx[0][0] * sxx[1][1] <= 0 or abs(det) < 1e-9 * sxx[0][0] * sxx[1][1]: return
  let inv = [[sxx[1][1] / det, -sxx[0][1] / det], [-sxx[1][0] / det, sxx[0][0] / det]]
  var m: array[2, array[3, float]]
  for i in 0 .. 1:
    for j in 0 .. 1:
      m[i][j] = sux[i][0] * inv[0][j] + sux[i][1] * inv[1][j]
    m[i][2] = um[i] - (m[i][0] * qm[0] + m[i][1] * qm[1])
  (true, m)

proc uvSpan*(g: Geometry, faces: openArray[int], first: int): (bool, array[2, float]) =
  ## How far faces' corners reach along the texture's U and V, in repeats, all
  ## measured with face first's mapping: its own UVs for its corners, the
  ## affine map they make for the other faces' (meant for faces on its plane).
  let f0 = g.faces[first]
  if f0.uvs.len != f0.verts.len or f0.uvs.len == 0: return
  var lo = [Inf.float, Inf]
  var hi = [-Inf.float, -Inf]
  proc grow(u, v: float) =
    lo = [min(lo[0], u), min(lo[1], v)]
    hi = [max(hi[0], u), max(hi[1], v)]
  for uv in f0.uvs: grow(uv.x.float, uv.y.float)
  var map: (bool, array[2, array[3, float]])
  var mapped = false
  let (ua, va) = paraxial(g.normal(f0))
  for fi in faces:
    if fi == first: continue
    if not mapped:
      map = g.uvAffine(f0)
      mapped = true
      if not map[0]: return
    let m = map[1]
    for v in g.faces[fi].verts:
      let p = g.points[v]
      let q = [p.dot(ua).float, p.dot(va).float]
      grow(m[0][0] * q[0] + m[0][1] * q[1] + m[0][2], m[1][0] * q[0] + m[1][1] * q[1] + m[1][2])
  (true, [hi[0] - lo[0], hi[1] - lo[1]])

proc touchingOnPlane*(g: Geometry, first: int, among: openArray[int]): seq[int] =
  ## Face first and the faces of among that lie on its plane, facing the same
  ## way, and touch it or one another (a shared corner, or a corner on another's
  ## edge, as at T-junctions): first comes first.
  const Eps = 0.01'f32
  let pl = g.facePlane(g.faces[first])
  var cand: seq[int]
  for fi in among:
    if fi == first or fi notin 0 .. g.faces.high: continue
    let f = g.faces[fi]
    if f.verts.len < 3 or g.normal(f).dot(pl.n) < 0.999: continue
    if f.verts.anyIt(abs(pl.dist(g.points[it])) > Eps): continue
    cand.add fi
  proc touches(a, b: Face): bool =
    for va in a.verts:
      let p = g.points[va]
      for k in 0 ..< b.verts.len:
        let (s, e) = (g.points[b.verts[k]], g.points[b.verts[(k + 1) mod b.verts.len]])
        let d = e - s
        let l2 = d.dot(d)
        let t = if l2 > 0: clamp((p - s).dot(d) / l2, 0, 1) else: 0
        if (s + d * t - p).length <= Eps: return true
  result = @[first]
  var done = newSeq[bool](cand.len)
  var i = 0
  while i < result.len:
    let f = g.faces[result[i]]
    for k, fi in cand:
      if not done[k] and (touches(f, g.faces[fi]) or touches(g.faces[fi], f)):
        done[k] = true
        result.add fi
    inc i

proc setTexFrame*(f: var Face, old, t: TexFrame): TexFrame =
  ## Remaps the face's UVs from frame old to frame t: uv' = A'·A⁻¹·(uv − o) + o',
  ## which keeps whatever the fit didn't capture. t.shift sets the offset's
  ## fraction, keeping its whole repeats. Returns the face's new frame.
  result = t
  for i in 0 .. 1:
    result.offset[i] = old.offset[i] + (t.shift[i] - old.shift[i])
  let a = old.texFrameMatrix
  let b = t.texFrameMatrix
  let det = a[0] * a[3] - a[1] * a[2]
  if abs(det) < 1e-12: return
  let ai = [a[3] / det, -a[1] / det, -a[2] / det, a[0] / det]
  let m = [b[0] * ai[0] + b[1] * ai[2], b[0] * ai[1] + b[1] * ai[3],
           b[2] * ai[0] + b[3] * ai[2], b[2] * ai[1] + b[3] * ai[3]]
  for uv in f.uvs.mitems:
    let d = [uv.x.float - old.offset[0], uv.y.float - old.offset[1]]
    uv = vec2(float32(m[0] * d[0] + m[1] * d[1] + result.offset[0]),
              float32(m[2] * d[0] + m[3] * d[1] + result.offset[1]))

proc setTexFrame*(g: Geometry, fi: int, old, t: TexFrame): TexFrame =
  g.faces[fi].setTexFrame(old, t)

proc retexture*(g: Geometry, fi: int, texture: string, density: proc(tex: string): float32) =
  ## Gives face fi another texture with the same shift, scale and rotation as
  ## the Face tab shows them, since those are relative to each texture's density.
  let oldDensity = density(g.faces[fi].texture)
  let keep = g.texFrame(fi, oldDensity)
  g.faces[fi].texture = texture
  let d = density(texture)
  let cur = g.texFrame(fi, d)
  if keep.ok and cur.ok: discard g.setTexFrame(fi, cur, keep)
  else:
    # No mapping to carry over (the UVs are squashed to a point or a line, so
    # rescaling them would keep them squashed): World align instead.
    g.projectUVs(fi, d)

# --- the Face tab's UV view: a face's mapping on its own plane ----------------------------

type
  UvAffine* = object
    ## A face's UVs as an affine function of the points on its plane: uv = m·p + o,
    ## p being faceCoords (world units along faceAxes' right and up). Fitted by
    ## least squares, so imported UVs that aren't quite affine work too.
    ok*: bool                 ## False: too few corners, or UVs squashed to a point or line.
    m*: array[4, float]       ## [m11, m12, m21, m22]
    o*: array[2, float]

proc faceAxes*(n: Vec3): (Vec3, Vec3) =
  ## Right and up of a view looking at a face's front (TrenchBroom's
  ## computeCameraAxesForFaceNormal, with Y up instead of Z): walls have Y up,
  ## floors -Z up, ceilings +Z, with X to the right.
  let right = if abs(n.y) < 0.99999: normalize(vec3(0, 1, 0).cross(n)) else: vec3(1, 0, 0)
  (right, normalize(n.cross(right)))

proc faceCoords*(p: Vec3, axes: (Vec3, Vec3)): array[2, float] =
  [p.dot(axes[0]).float, p.dot(axes[1]).float]

proc fitUvAffine*(g: Geometry, f: Face, axes: (Vec3, Vec3)): UvAffine =
  if f.verts.len < 3 or f.uvs.len != f.verts.len: return
  let n = f.verts.len.float
  var pm, um: array[2, float]
  var ps: seq[array[2, float]]
  for k, v in f.verts:
    let q = faceCoords(g.points[v], axes)
    ps.add q
    for i in 0 .. 1: pm[i] += q[i] / n
    um[0] += f.uvs[k].x.float / n
    um[1] += f.uvs[k].y.float / n
  var spp, sup: array[2, array[2, float]]
  for k in 0 ..< ps.len:
    let dp = [ps[k][0] - pm[0], ps[k][1] - pm[1]]
    let du = [f.uvs[k].x.float - um[0], f.uvs[k].y.float - um[1]]
    for i in 0 .. 1:
      for j in 0 .. 1:
        spp[i][j] += dp[i] * dp[j]
        sup[i][j] += du[i] * dp[j]
  let det = spp[0][0] * spp[1][1] - spp[0][1] * spp[1][0]
  if spp[0][0] * spp[1][1] <= 0 or abs(det) < 1e-9 * spp[0][0] * spp[1][1]: return
  let inv = [[spp[1][1] / det, -spp[0][1] / det], [-spp[1][0] / det, spp[0][0] / det]]
  for i in 0 .. 1:
    for j in 0 .. 1:
      result.m[i * 2 + j] = sup[i][0] * inv[0][j] + sup[i][1] * inv[1][j]
  for i in 0 .. 1:
    result.o[i] = um[i] - (result.m[i * 2] * pm[0] + result.m[i * 2 + 1] * pm[1])
  # A singular m (UVs on a line) has no inverse: nothing to scale or turn.
  let md = result.m[0] * result.m[3] - result.m[1] * result.m[2]
  var rows = 0.0
  for x in result.m: rows += x * x
  result.ok = rows > 0 and abs(md) > 1e-9 * rows

proc lin*(m: array[4, float], d: array[2, float]): array[2, float] =
  [m[0] * d[0] + m[1] * d[1], m[2] * d[0] + m[3] * d[1]]

proc apply*(a: UvAffine, p: array[2, float]): array[2, float] =
  let d = lin(a.m, p)
  [d[0] + a.o[0], d[1] + a.o[1]]

proc inverseM*(m: array[4, float]): array[4, float] =
  let det = m[0] * m[3] - m[1] * m[2]
  if det == 0: return [0.0, 0, 0, 0]
  [m[3] / det, -m[1] / det, -m[2] / det, m[0] / det]

proc mulM*(a, b: array[4, float]): array[4, float] =
  [a[0] * b[0] + a[1] * b[2], a[0] * b[1] + a[1] * b[3],
   a[2] * b[0] + a[3] * b[2], a[2] * b[1] + a[3] * b[3]]

proc unapply*(a: UvAffine, uv: array[2, float]): array[2, float] =
  ## The point on the plane (faceCoords) with these UVs (a.ok only).
  lin(inverseM(a.m), [uv[0] - a.o[0], uv[1] - a.o[1]])

proc mapUvs*(f: var Face, start: seq[Vec2], t: array[4, float], pivot: array[2, float],
             shift = [0.0, 0.0]) =
  ## The face's UVs from start through t about pivot, then shifted:
  ## uv = t·(uv0 − pivot) + pivot + shift. Keeps whatever isn't affine in them.
  if start.len != f.uvs.len: return
  for k, uv in start:
    let d = lin(t, [uv.x.float - pivot[0], uv.y.float - pivot[1]])
    f.uvs[k] = vec2(float32(d[0] + pivot[0] + shift[0]), float32(d[1] + pivot[1] + shift[1]))

proc rotationM*(deg: float): array[4, float] =
  let r = deg.degToRad
  [cos(r), -sin(r), sin(r), cos(r)]

proc turnUvs*(g: Geometry, fi: int, deg: float): bool =
  ## Turns the texture on face fi by deg (counter-clockwise from the face's
  ## front) about the face's middle, rigidly in the world. False when its UVs
  ## are squashed to a point or a line.
  let f = g.faces[fi]
  let axes = faceAxes(g.normal(f))
  let a = g.fitUvAffine(f, axes)
  if not a.ok: return false
  var lo = [Inf, Inf]
  var hi = [-Inf, -Inf]
  for v in f.verts:
    let q = faceCoords(g.points[v], axes)
    for i in 0 .. 1:
      lo[i] = min(lo[i], q[i])
      hi[i] = max(hi[i], q[i])
  let c = a.apply([(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2])
  # A texture point at p goes to R(deg)·p: the UVs at p are those R(-deg) of it.
  let t = mulM(mulM(a.m, rotationM(-deg)), inverseM(a.m))
  let start = f.uvs
  g.faces[fi].mapUvs(start, t, c)
  true

proc parallelAxes*(n: Vec3): (Vec3, Vec3) =
  ## TrenchBroom's Valve-format UV reset (ParallelUvCoordSystem's
  ## computeInitialAxes, with Y up): U along the face's plane, horizontal
  ## unless the face is mostly a floor or ceiling, V down it. Unlike World
  ## align, a slope's texture isn't stretched.
  let a = vec3(abs(n.x), abs(n.y), abs(n.z))
  let u = if a.y >= a.x and a.y >= a.z: normalize(vec3(0, 0, -1).cross(n))
          else: normalize(vec3(0, 1, 0).cross(n))
  (u, normalize(u.cross(n)))

proc faceAlignUVs*(g: Geometry, fi: int, density: float32) =
  ## Face align: UVs projected straight onto the face's own plane, at the
  ## texture's usual size, shift 0.
  var f = addr g.faces[fi]
  let (ua, va) = parallelAxes(g.normal(f[]))
  f.uvs.setLen f.verts.len
  for k, v in f.verts:
    let p = g.points[v]
    f.uvs[k] = vec2(p.dot(ua) / density, p.dot(va) / density)

proc mapNewFace*(g: Geometry, f: var Face, attr: FaceAttr, density: float32) =
  ## UVs for a new face: World align, then attr's mapping (shift, scale,
  ## rotation) when it has one, so the face looks like the one attr came from.
  g.projectFaceUVs(f, density)
  if attr.frame.ok:
    let old = g.texFrame(f, density)
    if old.ok: discard f.setTexFrame(old, attr.frame)

# --- building pieces -------------------------------------------------------------------------

proc addPolygon(g: Geometry, poly: seq[Vec3], attr: FaceAttr, piece: int32,
                density: float32): int =
  var f = Face(texture: attr.texture, flags: attr.flags, scriptId: attr.scriptId,
               untint: attr.untint, light: attr.light, model: attr.model, objectId: -1, piece: piece)
  for p in poly:
    f.verts.add g.points.len.int32
    g.points.add p
    f.colors.add attr.color
  g.mapNewFace(f, attr, density)
  g.faces.add f
  result = g.faces.high

proc solidFromPlanes*(planes: seq[Plane]): seq[(int, seq[Vec3])] =
  ## Corners of the convex solid bounded by planes, per plane (CCW seen from
  ## outside). Planes that don't touch the solid are left out.
  ## A corner has to be inside every plane within Eps: where faces meet at a
  ## shallow angle (a round pipe's sides), the sides one apart cross just
  ## outside the one between them, 0.08 out on a 32-sided pipe of radius 4,
  ## which a looser test took for corners on that side. Corners closer than
  ## Eps * 10 are one, and it lies on every plane that made any of them.
  ## Corners are solved in float64: thousands of units from the origin,
  ## float32 put ones where faces meet at a shallow angle 0.5 off.
  var pts: seq[Vec3]
  var owners: seq[seq[int]]
  let n = planes.len
  var ns: seq[DVec3]
  for pl in planes: ns.add dvec3(pl.n.x, pl.n.y, pl.n.z)
  for i in 0 ..< n:
    for j in i + 1 ..< n:
      for k in j + 1 ..< n:
        let det = ns[i].dot(ns[j].cross(ns[k]))
        if abs(det) < 1e-6: continue
        let p64 = (ns[j].cross(ns[k]) * planes[i].d.float64 + ns[k].cross(ns[i]) * planes[j].d.float64 +
                   ns[i].cross(ns[j]) * planes[k].d.float64) / det
        let p = vec3(p64.x.float32, p64.y.float32, p64.z.float32)
        var inside = true
        for pl in planes:
          if pl.dist(p) > Eps:
            inside = false
            break
        if not inside: continue
        var dup = -1
        for q in 0 ..< pts.len:
          if (pts[q] - p).length < Eps * 10:
            dup = q
            break
        if dup < 0:
          pts.add p
          owners.add @[i, j, k]
        else:
          for m in [i, j, k]:
            if m notin owners[dup]: owners[dup].add m
  var made: seq[int]
  for i, pl in planes:
    var on: seq[Vec3]
    for q, p in pts:
      if i in owners[q] or abs(pl.dist(p)) < Eps: on.add p
    if on.len < 3: continue
    # The same side twice (a subtracted brush flush with the minuend's side,
    # two intersected brushes sharing one): one face, the first plane's, so it
    # keeps the attributes listed first. Two faces there drew over each other
    # and a texture copy only reached one of them.
    var twice = false
    for j in made:
      if planes[j].n.dot(pl.n) > 0.999 and on.allIt(abs(planes[j].dist(it)) < Eps):
        twice = true
        break
    if twice: continue
    made.add i
    var c = vec3(0, 0, 0)
    for p in on: c += p
    c /= on.len.float32
    let u = (on[0] - c).normalize
    let v = pl.n.cross(u)
    on.sort(proc(a, b: Vec3): int =
      cmp(arctan2((a - c).dot(v), (a - c).dot(u)), arctan2((b - c).dot(v), (b - c).dot(u))))
    result.add (i, on)

proc addSolid*(g: Geometry, planes: seq[Plane], attrs: seq[FaceAttr],
               densityOf: proc(tex: string): float32, group = 0'i32): int32 =
  ## Adds a brush bounded by planes; attrs[i] textures the face on planes[i].
  ## Returns the new piece, or -1 if the planes enclose nothing.
  let polys = solidFromPlanes(planes)
  if polys.len < 4: return -1
  result = g.pieces.len.int32
  g.pieces.add Piece(brush: true, group: group)
  for (i, poly) in polys:
    discard g.addPolygon(poly, attrs[i], result, densityOf(attrs[i].texture))
  g.bump()

proc boxPlanes*(lo, hi: Vec3): seq[Plane] =
  @[plane(vec3(1, 0, 0), hi), plane(vec3(-1, 0, 0), lo), plane(vec3(0, 1, 0), hi),
    plane(vec3(0, -1, 0), lo), plane(vec3(0, 0, 1), hi), plane(vec3(0, 0, -1), lo)]

proc addBox*(g: Geometry, lo, hi: Vec3, attr: FaceAttr,
             densityOf: proc(tex: string): float32): int32 =
  var attrs: seq[FaceAttr]
  for _ in 0 .. 5: attrs.add attr
  g.addSolid(boxPlanes(min(lo, hi), max(lo, hi)), attrs, densityOf)

# --- cylinders (TrenchBroom's BrushBuilder::createCylinder / createHollowCylinder) --------------

type
  CircleMode* = enum
    ## TrenchBroom's CircleShape: EdgeAlignedCircle, VertexAlignedCircle, ScalableCircle.
    cmEdgeAligned = "Align edge to bounding box"
    cmVertexAligned = "Align vertices to bounding box"
    cmScalable = "Scalable circle shape"

  CircleShape* = object
    mode*: CircleMode
    sides*: int       ## Edge and vertex aligned: the number of sides (3..96).
    precision*: int   ## Scalable: 0..3, for 12, 24, 48 or 96 sides.

const ScalableSides* = [12, 24, 48, 96]

proc sidesToPrecision*(sides: int): int =
  ## TrenchBroom's numSidesToPrecision (switching to the scalable circle).
  int(max(0.0, ceil(log2(sides.float64 / 12.0))))

proc precisionToSides*(precision: int): int =
  ## TrenchBroom's precisionToNumSides (switching from the scalable circle).
  int(pow(2.0, precision.float64) * 12)

proc convertCircle*(c: CircleShape, mode: CircleMode): CircleShape =
  ## TrenchBroom's convertCircleShape: edge and vertex aligned keep the sides;
  ## to and from scalable go through the precision.
  result = c
  result.mode = mode
  if mode == cmScalable and c.mode != cmScalable: result.precision = sidesToPrecision(c.sides)
  elif mode != cmScalable and c.mode == cmScalable: result.sides = precisionToSides(c.precision)

# TrenchBroom is Z-up. Its views show X right and Y up from the top and Z up
# from the front; Catwalk's top view shows X right and -Z up, its front view Y up.
# So TrenchBroom's (x, y, z) is Oni's (x, -z, y): the shapes are worked out in
# TrenchBroom's frame and come out looking as they do there.
proc tbOfOni(p: DVec3): DVec3 = dvec3(p.x, -p.z, p.y)
proc oniOfTb(p: DVec3): DVec3 = dvec3(p.x, p.z, -p.y)

proc tbAxis(oniAxis: int): int =
  ## Catwalk's X, Y (up), Z to TrenchBroom's x, z (up), y.
  case oniAxis
  of 0: 0
  of 2: 1
  else: 2

proc fromXY(axis: int, p: DVec3): DVec3 =
  ## rotation_matrix(Z, axis), the inverse of toXYMatrix's turn, without its
  ## float noise (the corners come out on the box exactly).
  case axis
  of 0: dvec3(p.z, p.y, -p.x)
  of 1: dvec3(p.x, p.z, -p.y)
  else: p

proc toXYMatrix(axis: int): array[3, array[3, float64]] =
  ## TrenchBroom's rotation_matrix(vec3d::axis(axis), {0, 0, 1}) as vm works it
  ## out (quat(from, to), then the quaternion's matrix), rows first. Turning by a
  ## quarter leaves ~1e-16 where 0 and 1 belong; boundsXY keeps that noise, as it
  ## decides which corner a wedge goes to when two are equally near.
  var frm = [0.0, 0.0, 0.0]
  frm[axis] = 1
  let to = [0.0, 0.0, 1.0]
  let cosA = frm[0] * to[0] + frm[1] * to[1] + frm[2] * to[2]
  var x, y, z, w: float64
  if abs(cosA - 1) <= 1e-12:
    # `from` and `to` are equal: set_rotation({0, 0, 1}, 0).
    (x, y, z, w) = (0.0 * sin(0.0), 0.0 * sin(0.0), 1.0 * sin(0.0), cos(0.0))
  else:
    var ax = [frm[1] * to[2] - frm[2] * to[1], frm[2] * to[0] - frm[0] * to[2],
              frm[0] * to[1] - frm[1] * to[0]]
    let len = sqrt(ax[0] * ax[0] + ax[1] * ax[1] + ax[2] * ax[2])
    for i in 0 .. 2: ax[i] = ax[i] / len
    let angle = arccos(cosA)
    w = cos(angle / 2.0)
    let sn = sin(angle / 2.0)
    (x, y, z) = (ax[0] * sn, ax[1] * sn, ax[2] * sn)
  let (x2, y2, z2) = (x * x, y * y, z * z)
  [[1 - 2 * (y2 + z2), 2 * (x * y - z * w), 2 * (x * z + y * w)],
   [2 * (x * y + z * w), 1 - 2 * (x2 + z2), 2 * (y * z - x * w)],
   [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x2 + y2)]]

proc boundsXY(lo, hi: Vec3, axis: int): (DVec3, DVec3) =
  ## bounds.transform(toXY), in TrenchBroom's frame: the box around the turned
  ## corners, each summed as vm's matrix times vector does.
  let m = toXYMatrix(axis)
  var mn = dvec3(Inf, Inf, Inf)
  var mx = dvec3(-Inf, -Inf, -Inf)
  for k in 0 .. 7:
    let c = tbOfOni(dvec3((if (k and 1) != 0: hi.x else: lo.x).float64,
                          (if (k and 2) != 0: hi.y else: lo.y).float64,
                          (if (k and 4) != 0: hi.z else: lo.z).float64))
    for i in 0 .. 2:
      var q = 0.0
      q += m[i][0] * c.x
      q += m[i][1] * c.y
      q += m[i][2] * c.z
      q += 0.0 * 1.0
      mn[i] = min(mn[i], q)
      mx[i] = max(mx[i], q)
  (mn, mx)

proc fitUnit(v, mn, size: DVec2): DVec2 =
  ## translation(min) * scaling(size) * translation(0.5) * scaling(0.5) * v, as
  ## vm multiplies it out: size * 0.5 * v + (size * 0.5 + min).
  dvec2(size.x * 0.5 * v.x + (size.x * 0.5 + mn.x), size.y * 0.5 * v.y + (size.y * 0.5 + mn.y))

proc edgeAlignedCircle(numSides: int, mn, mx: DVec2): seq[DVec2] =
  let size = mx - mn
  for i in 0 ..< numSides:
    let angle = (i.float64 + 0.5) * 2 * PI / numSides.float64 - PI / 2
    let a = PI / numSides.float64   # Half angle
    let ca = cos(a)
    result.add fitUnit(dvec2(cos(angle) / ca, sin(angle) / ca), mn, size)

proc vertexAlignedCircle(numSides: int, mn, mx: DVec2): seq[DVec2] =
  let size = mx - mn
  for i in 0 ..< numSides:
    let angle = i.float64 * 2 * PI / numSides.float64 - PI / 2
    result.add fitUnit(dvec2(cos(angle), sin(angle)), mn, size)

proc scalableCircle(precision: int, mn, mx: DVec2): seq[DVec2] =
  ## CZG's grid-friendly circle: 12 corners, each pass clips every corner off
  ## (twice the corners). A box that isn't square stretches the right and the
  ## top half instead of scaling, so the corners stay on the grid.
  var vertices = @[
    dvec2(-0.25, 1.00), dvec2(-0.75, 0.75), dvec2(-1.00, 0.25), dvec2(-1.00, -0.25),
    dvec2(-0.75, -0.75), dvec2(-0.25, -1.00), dvec2(0.25, -1.00), dvec2(0.75, -0.75),
    dvec2(1.00, -0.25), dvec2(1.00, 0.25), dvec2(0.75, 0.75), dvec2(0.25, 1.00)]
  for _ in 0 ..< precision:
    let previous = vertices
    vertices.setLen 0
    let count = previous.len
    for j in 0 ..< count:
      let prev = previous[(j + count - 1) mod count]
      let cur = previous[j]
      let next = previous[(j + 1) mod count]
      vertices.add prev + (cur - prev) * 0.75
      vertices.add cur + (next - cur) * 0.25
  let size = mx - mn
  let minSize = min(size.x, size.y)
  let offset = dvec2(max(size.x - size.y, 0.0), max(size.y - size.x, 0.0))
  for v in vertices.mitems:
    # scaling(square) * translation(0.5) * scaling(0.5) * v, as vm multiplies it out.
    v = dvec2(minSize * 0.5 * v.x + minSize * 0.5, minSize * 0.5 * v.y + minSize * 0.5)
    if v.x > minSize / 2: v = dvec2(v.x + offset.x, v.y)
    if v.y > minSize / 2: v = dvec2(v.x, v.y + offset.y)
    v = v + mn
  vertices

proc makeCircle(c: CircleShape, mn, mx: DVec2): seq[DVec2] =
  case c.mode
  of cmEdgeAligned: edgeAlignedCircle(c.sides, mn, mx)
  of cmVertexAligned: vertexAlignedCircle(c.sides, mn, mx)
  of cmScalable: scalableCircle(c.precision, mn, mx)

proc verticesForWedges(outer: seq[DVec2], mn, mx: DVec2): seq[DVec2] =
  ## The box is too thin for an inner circle: the wedges meet at four corners
  ## (one if the box is square, two pairs otherwise); each outer corner goes
  ## to the nearest (TrenchBroom's makeVerticesForWedges).
  let offset = min(mx.x - mn.x, mx.y - mn.y) / 2
  let corners = [dvec2(mn.x + offset, mn.y + offset), dvec2(mn.x + offset, mx.y - offset),
                 dvec2(mx.x - offset, mn.y + offset), dvec2(mx.x - offset, mx.y - offset)]
  for v in outer:
    var best = corners[0]
    for c in corners[1 .. ^1]:
      if (v - c).lengthSq < (v - best).lengthSq: best = c
    result.add best

proc innerCircle(outer: seq[DVec2], thickness: float64, c: CircleShape,
                 mn, mx: DVec2): (seq[DVec2], string) =
  ## TrenchBroom's makeHollowCylinderInnerCircle: the scalable circle again,
  ## thickness in from the box; the others each side moved thickness inward
  ## and the moved sides crossed. An error text when two of them don't cross.
  if mx.x - mn.x <= thickness * 2 or mx.y - mn.y <= thickness * 2:
    return (verticesForWedges(outer, mn, mx), "")
  if c.mode == cmScalable:
    let delta = dvec2(thickness, thickness)
    return (scalableCircle(c.precision, mn + delta, mx - delta), "")
  let n = outer.len
  var pts, dirs: seq[DVec2]
  for i in 0 ..< n:
    let p1 = outer[i]
    let p2 = outer[(i + 1) mod n]
    let d = (p2 - p1).normalize
    pts.add p1 + dvec2(-d.y, d.x) * thickness
    dirs.add d
  var res: seq[DVec2]
  for i in 0 ..< n:
    let j = (i + n - 1) mod n
    # vm::intersect_line_line(l1 = line j, l2 = line i): the distance along l1.
    let det = dirs[i].x * dirs[j].y - dirs[j].x * dirs[i].y
    if abs(det) < 1e-12: return (@[], "Failed to intersect lines")
    let r = pts[i] - pts[j]
    let t = (dirs[i].x * r.y - r.x * dirs[i].y) / det
    res.add pts[j] + dirs[j] * t
  (res, "")

proc convexHull2(points: seq[DVec2], eps: float64): seq[DVec2] =
  ## The corners of the points' convex hull, counter-clockwise. Points within
  ## eps are one, and a corner within eps of the line between its neighbours
  ## is left out, as TrenchBroom's Polyhedron treats points within its plane
  ## epsilon of a face. Fewer than three when the points span no area.
  var pts: seq[DVec2]
  for p in points:
    var dup = false
    for q in pts:
      if (p - q).length <= eps:
        dup = true
        break
    if not dup: pts.add p
  if pts.len < 3: return pts
  # Andrew's monotone chain, exact: with a tolerance, noise in the x order
  # (-2 sorting before -1.9999999999999998) made it drop a true corner.
  pts.sort(proc(a, b: DVec2): int = (if a.x != b.x: cmp(a.x, b.x) else: cmp(a.y, b.y)))
  proc turn(o, a, b: DVec2): float64 = (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
  var lower, upper: seq[DVec2]
  for p in pts:
    while lower.len >= 2 and turn(lower[^2], lower[^1], p) <= 0: lower.setLen lower.len - 1
    lower.add p
  for i in countdown(pts.high, 0):
    let p = pts[i]
    while upper.len >= 2 and turn(upper[^2], upper[^1], p) <= 0: upper.setLen upper.len - 1
    upper.add p
  result = lower[0 ..< lower.len - 1] & upper[0 ..< upper.len - 1]
  # Then corners not more than eps outside the line between their neighbours go.
  var k = 0
  while result.len >= 3 and k < result.len:
    let n = result.len
    let (o, a, b) = (result[(k + n - 1) mod n], result[k], result[(k + 1) mod n])
    let ob = b - o
    let len = ob.length
    if len > eps and ((a.x - o.x) * ob.y - (a.y - o.y) * ob.x) / len > eps: inc k
    else:
      result.delete k
      k = 0

type SolidPolys* = seq[seq[Vec3]]
  ## One brush as its faces, each a polygon counter-clockwise seen from outside.

proc cylinderSolids*(lo, hi: Vec3, axis: int, circle: CircleShape, hollow: bool,
                     thickness: float64, fan = false): (seq[SolidPolys], string) =
  ## The brushes of TrenchBroom's Cylinder shape filling lo..hi, around Oni's
  ## axis (0 X, 1 Y, 2 Z): one brush, or with hollow one wedge per side, the
  ## wall thickness thick. The text says why there are none (TrenchBroom's
  ## error). Each brush is the prism over a convex polygon (TrenchBroom: the
  ## hull of its corners), so its faces come straight from the corners, in
  ## float64: solved from planes, a dense or flat cylinder's corners (closer
  ## than solidFromPlanes' 0.1) would merge.
  ## fan: a solid cylinder's two ends are triangle fans, one triangle per side
  ## around the middle of the box (Blender's Triangle Fan cap fill), not one
  ## face each. Still a brush: tools that rebuild a brush from its planes
  ## (brushPlanes merges coplanar faces) make each end one face again.
  let ax = tbAxis(axis)
  let (mn3, mx3) = boundsXY(lo, hi, ax)
  let (mn, mx) = (dvec2(mn3.x, mn3.y), dvec2(mx3.x, mx3.y))
  proc oni(v: DVec2, z: float64): DVec3 = oniOfTb(fromXY(ax, dvec3(v.x, v.y, z)))
  proc f32(v: DVec3): Vec3 = vec3(v.x.float32, v.y.float32, v.z.float32)
  proc prism(corners: seq[DVec2], fan = false): SolidPolys =
    ## The prism from mn3.z to mx3.z over the corners' hull; empty if it is flat.
    ## TrenchBroom's computePlaneEpsilon: 0.0001, or a tenth of the corners'
    ## largest extent times that.
    var extent = mx3.z - mn3.z
    for p in corners:
      for q in corners: extent = max(extent, max(abs(p.x - q.x), abs(p.y - q.y)))
    let ring = convexHull2(corners, max(extent / 10 * 0.0001, 0.0001))
    if ring.len < 3 or mx3.z - mn3.z <= 0: return
    var c2 = dvec2(0, 0)
    for v in ring: c2 += v
    c2 /= ring.len.float64
    let centre = oni(c2, (mn3.z + mx3.z) / 2)
    proc face(ps: seq[DVec3]): seq[Vec3] =
      # The turns are rotations, so the hull's order holds; checked anyway.
      var n = dvec3(0, 0, 0)
      var c = dvec3(0, 0, 0)
      for k in 0 ..< ps.len:
        n += ps[k].cross(ps[(k + 1) mod ps.len])
        c += ps[k]
      c /= ps.len.float64
      let flip = n.dot(c - centre) < 0
      for k in 0 ..< ps.len: result.add f32(ps[if flip: ps.high - k else: k])
    if fan:
      let mid = (mn + mx) / 2
      for z in [mn3.z, mx3.z]:
        for k in 0 ..< ring.len:
          result.add face(@[oni(mid, z), oni(ring[k], z), oni(ring[(k + 1) mod ring.len], z)])
    else:
      var bottom, top: seq[DVec3]
      for k in countdown(ring.high, 0): bottom.add oni(ring[k], mn3.z)
      for v in ring: top.add oni(v, mx3.z)
      result.add face(bottom)
      result.add face(top)
    for k in 0 ..< ring.len:
      let (p, q) = (ring[k], ring[(k + 1) mod ring.len])
      result.add face(@[oni(p, mn3.z), oni(q, mn3.z), oni(q, mx3.z), oni(p, mx3.z)])
  let outer = makeCircle(circle, mn, mx)
  if not hollow:
    let solid = prism(outer, fan)
    if solid.len == 0: return (@[], "The box is flat: no cylinder fits in it")
    return (@[solid], "")
  let (inner, err) = innerCircle(outer, thickness, circle, mn, mx)
  if err.len > 0: return (@[], err)
  var solids: seq[SolidPolys]
  let n = outer.len
  for i in 0 ..< n:
    let wedge = prism(@[outer[i], inner[i], outer[(i + 1) mod n], inner[(i + 1) mod n]])
    if wedge.len == 0:
      return (@[], "A wedge of the hollow cylinder is flat: try another thickness or number of sides")
    solids.add wedge
  (solids, "")

proc addPolys*(g: Geometry, polys: SolidPolys, attr: FaceAttr,
               densityOf: proc(tex: string): float32, group = 0'i32): int32 =
  ## Adds a brush with these faces (each counter-clockwise from outside), all
  ## textured as attr. Returns the new piece, or -1 if they can't close a solid.
  if polys.len < 4: return -1
  result = g.pieces.len.int32
  g.pieces.add Piece(brush: true, group: group)
  for poly in polys:
    discard g.addPolygon(poly, attr, result, densityOf(attr.texture))
  g.bump()

proc addSurface*(g: Geometry, poly: seq[Vec3], attr: FaceAttr,
                 densityOf: proc(tex: string): float32): int32 =
  ## Adds one face (counter-clockwise from its front) as a piece of its own
  ## that isn't a brush, as imported level faces are. Returns the new piece.
  if poly.len < 3: return -1
  result = g.pieces.len.int32
  g.pieces.add Piece(brush: false)
  discard g.addPolygon(poly, attr, result, densityOf(attr.texture))
  g.bump()

type StairsShape* = object
  ## Stairs as Oni needs them, as Bungie built theirs (level 1's warehouse):
  ## characters can't climb a step. Any vertical face they collide with stops
  ## them however low it is (BFW_Physics pushes the velocity back off every
  ## face plane the sphere tree touches), and nothing lifts them over it; the
  ## floor finder (Oni_Character.c FindGroundCollision) only moves them onto
  ## floors under their feet. So they walk up a ramp from the bottom of the
  ## first riser, and the steps are only seen: their treads, risers and backs
  ## don't collide with characters (objects still land on them).
  ## The ramp reaches the top RampTop before the end and a flat cap carries on
  ## from there: a wall under the top edge (a landing's front) caught the feet
  ## at a 32° ramp ending on the edge (tested in the game), the feet sphere
  ## (radius 4) meeting the edge while they were still below it.
  steps*: seq[SolidPolys]      ## One column brush per step, from the bottom to its tread.
  stepFlags*: seq[seq[uint32]] ## Flags each step face gets on top of the new faces' own.
  walk*: seq[seq[Vec3]]        ## The ramp, then the cap; counter-clockwise from above.
  walkFlags*: seq[uint32]
  tooSteep*: bool              ## The ramp would be no floor: solid steps, no ramp.

const
  RampTop* = 4'f32
    ## The radius of player characters' lowest collision sphere (AI ones: 3).
  StepFlags* = gfNoCharacterCollision
  RampFlags* = gfStairs or gfInvisible or gfNoObjectCollision
    ## Stairs: OniSplit keeps the ramp out of the AI grids' walls and takes
    ## character collision from low faces just above it (the game ignores
    ## the flag). Invisible: drawn by the steps. No object collision: weapons
    ## and objects fall onto the treads instead.
  CapFlags* = gfInvisible or gfNoObjectCollision
  MinRampNormalY* = 0.51'f32
    ## Characters stand on faces whose normal points up more than 0.5
    ## (ONcMinFloorNormalY, 60°); anything steeper is a wall to them. In the
    ## game a 59° ramp (0.514) was climbed, slowly: running speed along the
    ## climb times the cosine squared.

proc stairsShape*(lo, hi: Vec3, steps, along: int, up: bool): StairsShape =
  ## steps column brushes filling lo..hi, climbing along axis along (0 X,
  ## 2 Z) toward + when up, and the faces characters walk on.
  let n = clamp(steps, 1, 64)
  let len = hi[along] - lo[along]
  let h = hi.y - lo.y
  let side = 2 - along
  for i in 0 ..< n:
    var l = lo
    var u = hi
    u.y = lo.y + h * (i + 1).float32 / n.float32
    if up:
      l[along] = lo[along] + len * i.float32 / n.float32
      u[along] = lo[along] + len * (i + 1).float32 / n.float32
    else:
      l[along] = hi[along] - len * (i + 1).float32 / n.float32
      u[along] = hi[along] - len * i.float32 / n.float32
    var polys: SolidPolys
    var flags: seq[uint32]
    for (_, poly) in solidFromPlanes(boxPlanes(l, u)):
      var nn = vec3(0, 0, 0)
      for k in 0 ..< poly.len: nn += poly[k].cross(poly[(k + 1) mod poly.len])
      # The tread, the riser and the back; the sides and the bottom stay solid.
      let f = if nn.y > 0.5 * nn.length or abs(nn[along]) > 0.5 * nn.length: StepFlags else: 0'u32
      polys.add poly
      flags.add f
    result.steps.add polys
    result.stepFlags.add flags
  let flat = min(RampTop, len / 2)
  if (len - flat) / sqrt((len - flat) ^ 2 + h ^ 2) < MinRampNormalY:
    # Too steep to walk: steps characters collide with (they can jump them).
    result.tooSteep = true
    for f in result.stepFlags.mitems:
      for x in f.mitems: x = 0
    return
  let (s, e) = if up: (lo[along], hi[along]) else: (hi[along], lo[along])
  let m = if up: e - flat else: e + flat
  proc at(a, c, y: float32): Vec3 =
    result[along] = a
    result[side] = c
    result.y = y
  proc upward(q: seq[Vec3]): seq[Vec3] =
    result = q
    if (q[1] - q[0]).cross(q[2] - q[0]).y < 0: result.reverse
  result.walk.add upward(@[at(s, lo[side], lo.y), at(s, hi[side], lo.y), at(m, hi[side], hi.y), at(m, lo[side], hi.y)])
  result.walk.add upward(@[at(m, lo[side], hi.y), at(m, hi[side], hi.y), at(e, hi[side], hi.y), at(e, lo[side], hi.y)])
  result.walkFlags = @[RampFlags, CapFlags]

proc brushPlanes*(g: Geometry, faces: seq[int]): (seq[Plane], seq[FaceAttr]) =
  ## Planes of a brush piece (one per face, coplanar faces merged).
  for fi in faces:
    let pl = g.facePlane(g.faces[fi])
    var dup = false
    for q in result[0]:
      if q.n.dot(pl.n) > 0.9999 and abs(q.d - pl.d) < Eps:
        dup = true
        break
    if not dup:
      result[0].add pl
      result[1].add attrOf(g.faces[fi])

proc cutFace*(g: Geometry, fi: int, pl: Plane): int =
  ## Cuts face fi in two along pl, with the same look on both parts (new
  ## corners take their UVs and colors between their edge's ends). fi keeps
  ## the part behind pl and the other is added at the end; returns its index,
  ## or -1 when pl doesn't cross the face. The piece stops being a brush: a
  ## brush is rebuilt from its planes, which would merge the parts again.
  result = -1
  let f = g.faces[fi]
  let n = f.verts.len
  var side = newSeq[float32](n)
  var (behind, ahead) = (false, false)
  for k in 0 ..< n:
    side[k] = pl.dist(g.points[f.verts[k]])
    if side[k] < -Eps: behind = true
    if side[k] > Eps: ahead = true
  if not (behind and ahead): return
  var parts: array[2, Face]
  for p in parts.mitems:
    p = f
    p.verts.setLen 0
    p.uvs.setLen 0
    p.colors.setLen 0
    p.anims.setLen 0
    p.lightAnims.setLen 0
  proc keep(p: var Face, k: int) =
    p.verts.add f.verts[k]
    p.uvs.add f.uvs[k]
    p.colors.add f.colors[k]
    p.anims.add f.animAt(k)
    for l in f.lightAnims:
      if l.corner == k: p.lightAnims.add LightLayer(corner: p.verts.high.int32, anim: l.anim)
  for k in 0 ..< n:
    let next = (k + 1) mod n
    if side[k] <= Eps: parts[0].keep(k)
    if side[k] >= -Eps: parts[1].keep(k)
    if (side[k] < -Eps and side[next] > Eps) or (side[k] > Eps and side[next] < -Eps):
      let t = side[k] / (side[k] - side[next])
      let v = g.points.len.int32
      g.points.add g.points[f.verts[k]] + (g.points[f.verts[next]] - g.points[f.verts[k]]) * t
      var color: array[4, uint8]
      for c in 0 .. 3:
        color[c] = uint8(f.colors[k][c].float32 + (f.colors[next][c].float32 - f.colors[k][c].float32) * t)
      for p in parts.mitems:
        p.verts.add v
        p.uvs.add f.uvs[k] + (f.uvs[next] - f.uvs[k]) * t
        p.colors.add color
        p.anims.add f.animAt(if t < 0.5: k else: next)
  if not f.hasCornerData:
    for p in parts.mitems: p.anims.setLen 0
  g.faces[fi] = parts[0]
  g.faces.add parts[1]
  g.pieces[f.piece].brush = false
  result = g.faces.high

proc areaOf(poly: seq[Vec3]): float32 =
  if poly.len < 3: return 0
  var s = vec3(0, 0, 0)
  for k in 1 ..< poly.len - 1: s += (poly[k] - poly[0]).cross(poly[k + 1] - poly[0])
  s.length / 2

proc brushOpen*(g: Geometry, faces: seq[int]): bool =
  ## A brush piece that lost a face (deleted before removeFaces un-brushed such
  ## pieces, 2026-12-11): its planes enclose nothing, or a solid with far more
  ## surface than its faces (the gone face's plane cut a corner off). A side
  ## split into several faces adds up the same. Brushes a rebuild only trims a
  ## little (slivers of imported pieces) aren't open.
  var have = 0'f32
  for fi in faces:
    var poly: seq[Vec3]
    for v in g.faces[fi].verts: poly.add g.points[v]
    have += areaOf(poly)
  let polys = solidFromPlanes(g.brushPlanes(faces)[0])
  if polys.len < 4: return true
  var want = 0'f32
  for (_, poly) in polys: want += areaOf(poly)
  want > have * 1.25 + 1

proc isConvexClosed*(g: Geometry, faces: seq[int]): bool =
  ## Every corner lies behind every face plane.
  if faces.len < 4: return false
  var pts: seq[Vec3]
  for fi in faces:
    for v in g.faces[fi].verts: pts.add g.points[v]
  for fi in faces:
    let pl = g.facePlane(g.faces[fi])
    for p in pts:
      if pl.dist(p) > 0.5: return false
  true

# --- selection-level edits --------------------------------------------------------------------

proc removePieces*(g: Geometry, pieces: HashSet[int32]) =
  var keep: seq[Face]
  for f in g.faces:
    if f.piece notin pieces: keep.add f
  g.faces = keep
  g.compact()

proc partialPieces*(g: Geometry, faces: HashSet[int]): HashSet[int32] =
  ## The pieces with some of their faces among faces, and some not. A brush
  ## split that way doesn't close on either side: its planes would enclose
  ## nothing, or fill the gap back in, so neither part is a brush.
  var (inSet, outSet) = (initHashSet[int32](), initHashSet[int32]())
  for i, f in g.faces:
    if f.piece < 0 or f.piece >= g.pieces.len: continue
    if i in faces: inSet.incl f.piece
    else: outSet.incl f.piece
  inSet * outSet

proc removeFaces*(g: Geometry, faces: HashSet[int]) =
  ## A brush left with some of its faces stops being one (partialPieces).
  var keep: seq[Face]
  for pc in g.partialPieces(faces): g.pieces[pc].brush = false
  for i, f in g.faces:
    if i notin faces: keep.add f
  g.faces = keep
  g.compact()

proc detachPoints*(g: Geometry, faces: HashSet[int]) =
  ## Gives the given faces their own copies of points they share with other
  ## faces, so moving them leaves the rest alone.
  var other = newSeq[bool](g.points.len)
  for i, f in g.faces:
    if i notin faces:
      for v in f.verts: other[v] = true
  var copy: Table[int32, int32]
  for i in faces:
    for v in g.faces[i].verts.mitems:
      if other[v]:
        if v notin copy:
          copy[v] = g.points.len.int32
          g.points.add g.points[v]
        v = copy[v]

proc separatePieces*(g: Geometry, pieces: seq[int32]): seq[int32] =
  ## Takes the pieces apart: every face (objects' stay) becomes a piece of its
  ## own, in the same group, with its own points. Returns all the pieces.
  for pc in pieces:
    result.add pc
    g.pieces[pc].brush = false
    var first = true
    for fi in 0 ..< g.faces.len:
      if g.faces[fi].piece != pc or g.faces[fi].objectId != -1: continue
      if not first:
        g.pieces.add Piece(group: g.pieces[pc].group, coll: g.pieces[pc].coll)
        g.faces[fi].piece = g.pieces.high.int32
        result.add g.pieces.high.int32
      first = false
      g.detachPoints([fi].toHashSet)
  g.bump()

proc separateFaces*(g: Geometry, faces: seq[int]): int32 =
  ## Moves the faces into one new piece of their own, with their own points,
  ## in the first's group. The pieces they leave stop being brushes.
  g.pieces.add Piece(group: g.pieces[g.faces[faces[0]].piece].group,
                    coll: g.pieces[g.faces[faces[0]].piece].coll)
  result = g.pieces.high.int32
  for fi in faces:
    g.pieces[g.faces[fi].piece].brush = false
    g.faces[fi].piece = result
  g.detachPoints(faces.toHashSet)
  g.bump()

proc pointsOf*(g: Geometry, faces: HashSet[int]): HashSet[int32] =
  for i in faces:
    for v in g.faces[i].verts: result.incl v

proc movePoints*(g: Geometry, pts: HashSet[int32], d: Vec3) =
  for v in pts: g.points[v] += d
  g.bump()

proc transformPoints*(g: Geometry, pts: HashSet[int32], fn: proc(p: Vec3): Vec3) =
  for v in pts: g.points[v] = fn(g.points[v])
  g.bump()

proc rotateAxis*(p, pivot, axis: Vec3, deg: float32): Vec3 =
  let a = deg.float64.degToRad
  let (c, s) = (cos(a).float32, sin(a).float32)
  let v = p - pivot
  let k = axis.normalize
  pivot + v * c + k.cross(v) * s + k * (k.dot(v) * (1 - c))

proc reverseWinding*(g: Geometry, faces: HashSet[int]) =
  ## After a mirror, faces must be turned back around.
  for i in faces:
    var f = addr g.faces[i]
    f.verts.reverse
    f.uvs.reverse
    f.colors.reverse
    if f.anims.len > 0:
      f.anims.setLen f.verts.len
      f.anims.reverse
    for l in f.lightAnims.mitems: l.corner = f.verts.high.int32 - l.corner

proc duplicateFaces*(g: Geometry, faces: seq[int], offset: Vec3): seq[int] =
  ## Copies the faces (with their own points) into new pieces. Returns the new faces.
  ## A copy of only some of a brush's faces isn't a brush (partialPieces).
  var pieceMap: Table[int32, int32]
  var pointMap: Table[int32, int32]
  let partial = g.partialPieces(faces.toHashSet)
  for fi in faces:
    var f = g.faces[fi]
    if f.piece notin pieceMap:
      pieceMap[f.piece] = g.pieces.len.int32
      g.pieces.add Piece(brush: g.pieces[f.piece].brush and f.piece notin partial, group: g.pieces[f.piece].group,
                        coll: g.pieces[f.piece].coll)
    f.piece = pieceMap[f.piece]
    f.objectId = -1
    for v in f.verts.mitems:
      if v notin pointMap:
        pointMap[v] = g.points.len.int32
        g.points.add g.points[v] + offset
      v = pointMap[v]
    g.faces.add f
    result.add g.faces.high
  g.bump()

# --- clipping ----------------------------------------------------------------------------

proc clipPolygon(g: Geometry, f: Face, pl: Plane, keepFront: bool): Face =
  ## The part of f on one side of pl, with UVs and colors interpolated on cuts.
  ## Corners within Eps of the plane count as on it: they stay as they are, and
  ## no cut point is made next to them (that left slivers and doubled corners).
  result = f
  result.verts.setLen 0
  result.uvs.setLen 0
  result.colors.setLen 0
  result.anims.setLen 0
  result.lightAnims.setLen 0   # until the next bake
  let n = f.verts.len
  for k in 0 ..< n:
    let j = (k + 1) mod n
    let (a, b) = (g.points[f.verts[k]], g.points[f.verts[j]])
    var (da, db) = (pl.dist(a), pl.dist(b))
    if keepFront: (da, db) = (-da, -db)   # keep where dist <= 0
    if da <= Eps:
      result.verts.add f.verts[k]
      result.uvs.add f.uvs[k]
      result.colors.add f.colors[k]
      if f.anims.len > 0: result.anims.add f.animAt(k)
    if (da < -Eps and db > Eps) or (da > Eps and db < -Eps):
      let t = da / (da - db)
      result.verts.add g.points.len.int32
      g.points.add a + (b - a) * t
      result.uvs.add f.uvs[k] + (f.uvs[j] - f.uvs[k]) * t
      var c: array[4, uint8]
      for ch in 0 .. 3:
        c[ch] = uint8(f.colors[k][ch].float32 + (f.colors[j][ch].float32 - f.colors[k][ch].float32) * t)
      result.colors.add c
      if f.anims.len > 0: result.anims.add f.animAt(if t < 0.5: k else: j)

proc onPlane(g: Geometry, f: Face, pl: Plane): bool =
  for v in f.verts:
    if abs(pl.dist(g.points[v])) > Eps: return false
  true

proc capPolygon(g: Geometry, faces: seq[Face], pl: Plane, n: Vec3): seq[Vec3] =
  ## A cut brush's section by pl, from its cut faces: their corners on the
  ## plane, in order around n (CCW seen from outside). Taking the cut faces' own
  ## corners puts the cap's edges exactly on theirs, so the brush stays closed.
  var on: seq[Vec3]
  for f in faces:
    for v in f.verts:
      let p = g.points[v]
      if abs(pl.dist(p)) > Eps: continue
      var dup = false
      for q in on:
        if (q - p).length <= Eps:
          dup = true
          break
      if not dup: on.add p
  if on.len < 3: return
  var c = vec3(0, 0, 0)
  for p in on: c += p
  c /= on.len.float32
  var far = on[0]
  for p in on:
    if (p - c).length > (far - c).length: far = p
  if (far - c).length < Eps: return
  let u = (far - c).normalize
  let v = n.cross(u)
  on.sort(proc(a, b: Vec3): int =
    cmp(arctan2((a - c).dot(v), (a - c).dot(u)), arctan2((b - c).dot(v), (b - c).dot(u))))
  var area = 0'f32
  for k in 1 ..< on.len - 1: area += (on[k] - on[0]).cross(on[k + 1] - on[0]).dot(n)
  if area * 0.5 < Eps: return
  on

proc closestFace(g: Geometry, fs: seq[int], n: Vec3): int =
  ## TrenchBroom's ClipTool::setFaceAttributes: the face whose normal is
  ## closest to n, which a cap copies (texture, flags, alignment).
  result = fs[0]
  var bestD = Inf.float32
  for fi in fs:
    let d = (g.normal(g.faces[fi]) - n).lengthSq
    if d < bestD: (result, bestD) = (fi, d)

proc clipPieces*(g: Geometry, pieces: HashSet[int32], pl: Plane, side: Side,
                 densityOf: proc(tex: string): float32) =
  ## Cuts the pieces by pl ("front" = where the normal points), like
  ## TrenchBroom's clip tool: each kept side becomes a piece of its own, and
  ## brushes are closed again with a cap. A piece the plane misses stays whole
  ## on its side and is left out of the other.
  let byPiece = g.pieceFaces
  let firstNew = g.points.len
  var faces: seq[Face]
  for f in g.faces:
    if f.piece notin pieces: faces.add f
  for pc in toSeq(pieces).sorted:
    let fs = byPiece[pc]
    if fs.len == 0: continue
    var front, back = false
    for fi in fs:
      for v in g.faces[fi].verts:
        let d = pl.dist(g.points[v])
        if d > Eps: front = true
        elif d < -Eps: back = true
    if not front and not back:
      # Flat on the plane: the side its faces face away from.
      for fi in fs:
        let s = g.normal(g.faces[fi]).dot(pl.n)
        if s < 0: front = true
        elif s > 0: back = true
    let (brush, group, coll) = (g.pieces[pc].brush, g.pieces[pc].group, g.pieces[pc].coll)
    for keepFront in [true, false]:
      if (keepFront and side == sideBack) or (not keepFront and side == sideFront): continue
      if not (if keepFront: front else: back): continue
      let cut = if keepFront: back else: front
      let target = g.pieces.len.int32
      g.pieces.add Piece(brush: brush, group: group, coll: coll)
      var kept: seq[Face]
      var flat = false
      for fi in fs:
        var c = g.faces[fi]
        if cut:
          if g.onPlane(c, pl):
            # A face on the plane bounds the side it faces away from.
            let s = g.normal(c).dot(pl.n)
            if (keepFront and s > 0) or (not keepFront and s < 0): continue
            flat = true
          else:
            c = g.clipPolygon(c, pl, keepFront)
        if c.verts.len >= 3:
          c.piece = target
          kept.add c
      if cut and brush and not flat:
        let n = if keepFront: -pl.n else: pl.n
        let poly = g.capPolygon(kept, pl, n)
        if poly.len >= 3:
          let like = g.faces[g.closestFace(fs, n)]
          var attr = attrOf(like)
          attr.frame = g.texFrame(like, densityOf(like.texture))
          var f = Face(texture: attr.texture, flags: attr.flags, scriptId: attr.scriptId,
                       untint: attr.untint, light: attr.light, model: attr.model, objectId: like.objectId, piece: target)
          for p in poly:
            f.verts.add g.points.len.int32
            g.points.add p
            f.colors.add attr.color
          g.mapNewFace(f, attr, densityOf(attr.texture))
          kept.add f
      faces.add kept
  g.faces = faces
  g.weldFrom(firstNew, 0.01)

# --- CSG ---------------------------------------------------------------------------------

proc solidOf(g: Geometry, byPiece: seq[seq[int]], pc: int32): (seq[Plane], seq[FaceAttr]) =
  g.brushPlanes(byPiece[pc])

proc csgSubtract*(g: Geometry, minuends: seq[int32], subtrahends: seq[int32],
                  densityOf: proc(tex: string): float32): int =
  ## Each minuend brush minus every subtrahend brush, as convex pieces. The
  ## subtrahends are kept. Returns the number of brushes made.
  let byPiece = g.pieceFaces
  let group = if minuends.len > 0: g.pieces[minuends[0]].group else: 0'i32
  var current: seq[(seq[Plane], seq[FaceAttr])]
  for m in minuends: current.add g.solidOf(byPiece, m)
  for s in subtrahends:
    let (bp, ba) = g.solidOf(byPiece, s)
    var next: seq[(seq[Plane], seq[FaceAttr])]
    for (ap, aa) in current:
      # Quick reject: no overlap at all.
      var overlap = ap & bp
      if solidFromPlanes(overlap).len < 4:
        next.add (ap, aa)
        continue
      var inside: seq[Plane]
      var insideAttr: seq[FaceAttr]
      for i, pl in bp:
        var planes = ap & inside
        planes.add pl.flipped
        var attrs = aa & insideAttr
        attrs.add ba[i]
        if solidFromPlanes(planes).len >= 4: next.add (planes, attrs)
        inside.add pl
        insideAttr.add ba[i]
    current = next
  g.removePieces(toHashSet(minuends))
  for (planes, attrs) in current:
    if g.addSolid(planes, attrs, densityOf, group) >= 0: inc result

# --- subtracting from surfaces -------------------------------------------------------------

const
  SubtractDepth = 0.05'f32    ## How far a face has to reach into the brush to be cut.
  ## Faces that can't stand for a solid's side: the openings they leave aren't closed.
  NotSolidFlags = gfGhost or gfDoorFrame or gfInvisible or gfTwoSided or gfTransparent or
                  gfStairs or gfStairsUp or gfStairsDown or gfNoCollision

type CutTrace = object
  ## Where a cut face met one of the brush's planes: a segment on that plane,
  ## and the face's normal along the plane (pointing out of the solid it bounds).
  a, b, n: Vec3
  piece: int32

proc clipPoints(poly: seq[Vec3], pl: Plane, keepFront: bool): seq[Vec3] =
  ## clipPolygon on bare corners.
  let n = poly.len
  for k in 0 ..< n:
    let (a, b) = (poly[k], poly[(k + 1) mod n])
    var (da, db) = (pl.dist(a), pl.dist(b))
    if keepFront: (da, db) = (-da, -db)
    if da <= Eps: result.add a
    if (da < -Eps and db > Eps) or (da > Eps and db < -Eps):
      result.add a + (b - a) * (da / (da - db))

proc centerOf(poly: seq[Vec3]): Vec3 =
  for p in poly: result += p
  result /= poly.len.float32

proc cornersOf(g: Geometry, f: Face): seq[Vec3] = f.verts.mapIt(g.points[it])

proc insideDepth(planes: seq[Plane], p: Vec3): float32 =
  ## How far p is inside the convex solid (negative outside).
  result = Inf.float32
  for pl in planes: result = min(result, -pl.dist(p))

proc rayHit(c, d, n: Vec3, traces: seq[CutTrace]): (int, int32) =
  ## The nearest trace a ray from c along d (both on the plane with normal n)
  ## crosses: 1 when it meets the trace's back (c is on the solid side), -1
  ## its front, 0 none; and that trace's piece.
  var best = Inf.float32
  for t in traces:
    let e = t.b - t.a
    let den = d.cross(e).dot(n)
    if abs(den) < 1e-6: continue
    let w = t.a - c
    let s = w.cross(e).dot(n) / den
    let u = w.cross(d).dot(n) / den
    if s <= 1e-3 or u < -1e-3 or u > 1 + 1e-3 or s >= best: continue
    best = s
    result = ((if d.dot(t.n) > 0: 1 else: -1), t.piece)

proc joinedOutline(a, b: seq[Vec3], n: Vec3): seq[Vec3]

proc subtractSurfaces*(g: Geometry, faces: seq[int], subtrahends: seq[int32],
                       densityOf: proc(tex: string): float32): (int, int) =
  ## Cuts the subtrahend brushes out of faces of any kind (imported level
  ## geometry, open or concave pieces): a face reaching into a brush loses the
  ## part inside it and keeps the rest, in its piece, with its look (UVs and
  ## colors carried over). Faces that only touch a brush or lie on its surface
  ## (the floor it stands on) are left whole. Where cut faces enclose a solid
  ## (the two sides of a wall), the brush's surface closes the opening with a
  ## face that takes the brush face's look, as subtracting brushes does, in
  ## the piece of the face it closes; never where a face already covers it.
  ## The subtrahends are kept. Piece numbers stay valid. Returns (faces cut,
  ## faces added).
  let byPiece = g.pieceFaces
  let skip = toHashSet(subtrahends)
  let firstNew = g.points.len.int32
  var work = faces
  var drop: HashSet[int]
  var touched: HashSet[int]
  for s in subtrahends:
    let (bp, _) = g.brushPlanes(byPiece[s])
    let polys = solidFromPlanes(bp)
    if polys.len < 4: continue
    var lo = vec3(Inf.float32)
    var hi = vec3(-Inf.float32)
    for (_, poly) in polys:
      for p in poly:
        lo = min(lo, p)
        hi = max(hi, p)
    proc nearBox(pts: seq[Vec3]): bool =
      var (l, h) = (vec3(Inf.float32), vec3(-Inf.float32))
      for p in pts:
        l = min(l, p)
        h = max(h, p)
      h.x >= lo.x - Eps and h.y >= lo.y - Eps and h.z >= lo.z - Eps and
        l.x <= hi.x + Eps and l.y <= hi.y + Eps and l.z <= hi.z + Eps
    var traces = newSeq[seq[CutTrace]](bp.len)
    var next: seq[int]
    for fi in work:
      if fi in drop: continue
      let pts = g.cornersOf(g.faces[fi])
      if pts.len < 3 or not nearBox(pts):
        next.add fi
        continue
      var inside = pts
      for pl in bp:
        inside = clipPoints(inside, pl, keepFront = false)
        if inside.len < 3: break
      # Only a face reaching into the brush: one lying on its surface or
      # touching it from outside is neither cut nor split.
      if inside.len < 3 or areaOf(inside) < 0.01 or
         insideDepth(bp, centerOf(inside)) < SubtractDepth:
        next.add fi
        continue
      var f = g.faces[fi]
      f.uvs.setLen f.verts.len
      while f.colors.len < f.verts.len: f.colors.add [200'u8, 200, 200, 255]
      f.colors.setLen f.verts.len
      if (f.flags and NotSolidFlags) == 0:
        let fn = g.normal(f)
        for i, pl in bp:
          var on: seq[Vec3]
          for p in inside:
            if abs(pl.dist(p)) <= 0.02: on.add p
          if on.len < 2: continue
          var (a, b, far) = (on[0], on[1], -1'f32)
          for x in 0 ..< on.len:
            for y in x + 1 ..< on.len:
              let d = (on[x] - on[y]).length
              if d > far: (a, b, far) = (on[x], on[y], d)
          let along = fn - pl.n * fn.dot(pl.n)
          if far < Eps or along.length < 1e-3: continue
          traces[i].add CutTrace(a: a, b: b, n: along.normalize, piece: f.piece)
      var rest = f
      var first = true
      for pl in bp:
        let part = g.clipPolygon(rest, pl, keepFront = true)
        rest = g.clipPolygon(rest, pl, keepFront = false)
        if part.verts.len >= 3 and areaOf(g.cornersOf(part)) > 1e-3:
          if first:
            g.faces[fi] = part
            next.add fi
            touched.incl fi
            first = false
          else:
            g.faces.add part
            next.add g.faces.high
            touched.incl g.faces.high
        if rest.verts.len < 3: break
      if first: drop.incl fi
      g.pieces[f.piece].brush = false
      inc result[0]
    # Close the openings: per brush face, the parts its traces enclose.
    for pi in 0 ..< polys.len:
      let (i, poly) = polys[pi]
      if traces[i].len == 0: continue
      let pl = bp[i]
      let capN = -pl.n
      # Faces already lying there, facing the same way, cover their part.
      var covers: seq[(seq[Vec3], Vec3)]
      for fi in 0 ..< g.faces.len:
        let cf = g.faces[fi]
        if fi in drop or cf.piece in skip or cf.objectId != -1 or
           (cf.flags and NotSolidFlags) != 0 or cf.texture.startsWith("_marker"): continue
        let pts = g.cornersOf(cf)
        if pts.len < 3 or not nearBox(pts): continue
        if pts.anyIt(abs(pl.dist(it)) > SubtractDepth): continue
        let n = g.normal(g.faces[fi])
        if n.dot(capN) > 0.9: covers.add (pts, n)
      var cells = @[poly]
      proc split(cut: Plane) =
        var nextCells: seq[seq[Vec3]]
        for c in cells:
          for keepFront in [true, false]:
            let part = clipPoints(c, cut, keepFront)
            if part.len >= 3 and areaOf(part) > 1e-4: nextCells.add part
        cells = nextCells
      for t in traces[i]: split(plane(t.n, t.a))
      for (pts, n) in covers:
        for k in 0 ..< pts.len:
          let e = pts[(k + 1) mod pts.len] - pts[k]
          if e.length > Eps: split(plane(e.cross(pl.n).normalize, pts[k]))
      var dirs: seq[Vec3]
      for t in traces[i]:
        for d in [t.n, -t.n]:
          if not dirs.anyIt(it.dot(d) > 0.9999): dirs.add d
      var like = -1
      for fi in byPiece[s]:
        let fp = g.facePlane(g.faces[fi])
        if fp.n.dot(pl.n) > 0.9999 and abs(fp.d - pl.d) < Eps * 10:
          like = fi
          break
      if like < 0: continue
      # Cells not parted by a cut face are inside or outside alike: group
      # them, so a region the rays can't judge on its own (bounded by the
      # brush's edges as much as by cut faces) goes with the rest of its solid.
      var group = toSeq(0 ..< cells.len)
      proc root(x: int): int =
        result = x
        while group[result] != result: result = group[result]
      proc parted(p, q: Vec3): bool =
        ## Whether cut faces cover all of the segment p-q.
        let d = q - p
        let len = d.length
        var spans: seq[(float32, float32)]
        for t in traces[i]:
          var (ta, tb) = ((t.a - p).dot(d) / len, (t.b - p).dot(d) / len)
          if ((t.a - p) - d * (ta / len)).length > 0.02 or
             ((t.b - p) - d * (tb / len)).length > 0.02: continue
          if ta > tb: swap(ta, tb)
          if tb > Eps and ta < len - Eps: spans.add (ta, tb)
        spans.sort(proc(x, y: (float32, float32)): int = cmp(x[0], y[0]))
        var reach = 0'f32
        for (x, y) in spans:
          if x > reach + Eps: return false
          reach = max(reach, y)
          if reach >= len - Eps: return true
        false
      for x in 0 ..< cells.len:
        for y in x + 1 ..< cells.len:
          if root(x) == root(y): continue
          let (cx, cy) = (cells[x], cells[y])
          block shared:
            for k in 0 ..< cx.len:
              let (p, q) = (cx[k], cx[(k + 1) mod cx.len])
              let e = q - p
              let len = e.length
              if len < Eps: continue
              let u = e / len
              for m in 0 ..< cy.len:
                let (r, w) = (cy[m], cy[(m + 1) mod cy.len])
                # Neighbours run along a shared edge the opposite way.
                if (w - r).length < Eps or (w - r).normalize.dot(u) > -0.9999: continue
                if ((r - p) - u * (r - p).dot(u)).length > 0.02 or
                   ((w - p) - u * (w - p).dot(u)).length > 0.02: continue
                let lo = max(0'f32, min((r - p).dot(u), (w - p).dot(u)))
                let hi = min(len, max((r - p).dot(u), (w - p).dot(u)))
                if hi - lo < Eps: continue
                if not parted(p + u * lo, p + u * hi):
                  group[root(y)] = root(x)
                  break shared
      # Inside a solid: some line through a cell meets the backs of cut faces
      # both ways; outside: some way meets a front. A group is inside when
      # one of its cells is and none is outside.
      var (insideHit, outsideHit) = (newSeq[bool](cells.len), newSeq[bool](cells.len))
      var pieceOf = newSeq[int32](cells.len)
      for x, cell in cells:
        let c = centerOf(cell)
        let r = root(x)
        for d in dirs:
          let (h1, p1) = rayHit(c, d, pl.n, traces[i])
          let (h2, _) = rayHit(c, -d, pl.n, traces[i])
          if h1 < 0 or h2 < 0: outsideHit[r] = true
          if h1 > 0 and h2 > 0 and not insideHit[r]:
            insideHit[r] = true
            pieceOf[r] = p1
      # The cells to close, joined where they make one convex face.
      var parts: seq[(seq[Vec3], int32)]
      for x, cell in cells:
        let r = root(x)
        if not insideHit[r] or outsideHit[r] or areaOf(cell) < 0.01: continue
        let c = centerOf(cell)
        var covered = false
        for (pts, n) in covers:
          var all = true
          for k in 0 ..< pts.len:
            if (pts[(k + 1) mod pts.len] - pts[k]).cross(c - pts[k]).dot(n) < -1e-3:
              all = false
              break
          if all:
            covered = true
            break
        if not covered: parts.add (cell, pieceOf[r])
      var joined = true
      while joined:
        joined = false
        block search:
          for x in 0 ..< parts.len:
            for y in x + 1 ..< parts.len:
              if parts[x][1] != parts[y][1]: continue
              let both = joinedOutline(parts[x][0], parts[y][0], pl.n)
              if both.len == 0: continue
              parts[x][0] = both
              parts.delete y
              joined = true
              break search
      for (cell, piece) in parts:
        let src = g.faces[like]
        var attr = attrOf(src)
        attr.frame = g.texFrame(src, densityOf(src.texture))
        var f = Face(texture: attr.texture, flags: attr.flags, scriptId: attr.scriptId,
                     untint: attr.untint, light: attr.light, model: attr.model, objectId: -1, piece: piece)
        for k in countdown(cell.high, 0):
          f.verts.add g.points.len.int32
          g.points.add cell[k]
          f.colors.add attr.color
        g.mapNewFace(f, attr, densityOf(attr.texture))
        g.faces.add f
        g.pieces[piece].brush = false
        next.add g.faces.high
        touched.incl g.faces.high
        inc result[1]
    work = next
  # Corners the cuts made twice (once per neighbouring part) become one again.
  # Only new corners move onto others: the old ones stay shared as they were.
  var at: Table[(int, int, int), int32]
  proc key(p: Vec3): (int, int, int) =
    (int(round(p.x * 256)), int(round(p.y * 256)), int(round(p.z * 256)))
  for fi in touched:
    for v in g.faces[fi].verts:
      if v < firstNew: discard at.mgetOrPut(key(g.points[v]), v)
  for fi in touched:
    var f = addr g.faces[fi]
    for v in f.verts.mitems:
      if v >= firstNew: v = at.mgetOrPut(key(g.points[v]), v)
    var k = 0
    while k < f.verts.len and f.verts.len > 3:
      let j = (k + 1) mod f.verts.len
      if f.verts[k] == f.verts[j]:
        f.verts.delete j
        f.uvs.delete j
        f.colors.delete j
        if j < f.anims.len: f.anims.delete j
      else: inc k
  var kept: seq[Face]
  for fi, f in g.faces:
    if fi notin drop: kept.add f
  g.faces = kept
  g.compact(keepPieces = true)

proc csgIntersect*(g: Geometry, pieces: seq[int32], densityOf: proc(tex: string): float32): bool =
  let byPiece = g.pieceFaces
  var planes: seq[Plane]
  var attrs: seq[FaceAttr]
  for pc in pieces:
    let (p, a) = g.solidOf(byPiece, pc)
    planes.add p
    attrs.add a
  if solidFromPlanes(planes).len < 4: return false
  let group = if pieces.len > 0: g.pieces[pieces[0]].group else: 0'i32
  g.removePieces(toHashSet(pieces))
  g.addSolid(planes, attrs, densityOf, group) >= 0

proc uniquePoints*(pts: seq[Vec3]): seq[Vec3] =
  for p in pts:
    var dup = false
    for q in result:
      if (q - p).length < Eps:
        dup = true
        break
    if not dup: result.add p

proc hullPlanes*(points: seq[Vec3]): seq[Plane] =
  ## Planes of the convex hull of the points (every plane through three of
  ## them with all of them behind it). Empty when they span no volume.
  ## Corners are float32, so ones that should line up are a few 1e-5 off
  ## (-74.6249771 for -74.625). Three corners on one long edge then still
  ## make a triangle, whose plane can face any way around that edge and still
  ## pass the Eps test: so a triangle has to stand at least Eps off its longest
  ## side. Even then one face gives many planes, a little tilted against each
  ## other and touching different corners of it (d and the angle can't tell
  ## them apart: far from the origin a tiny tilt moves d a lot, and on a thin
  ## face the noise tilts one by a degree). Two faces of a convex solid share
  ## at most an edge, so planes facing the same way that share three corners
  ## off one line are one face: it takes the plane touching the most corners,
  ## then the one through the largest triangle (the one the noise tilts least).
  let pts = uniquePoints(points)
  if pts.len < 4 or pts.len > 400: return
  type Cand = object
    pl: Plane
    area: float32
    on: seq[int]
  var cands: seq[Cand]
  var byCorners: Table[seq[int], int]
  for i in 0 ..< pts.len:
    for j in i + 1 ..< pts.len:
      for k in j + 1 ..< pts.len:
        let n0 = (pts[j] - pts[i]).cross(pts[k] - pts[i])
        let longest = max((pts[j] - pts[i]).length,
                          max((pts[k] - pts[i]).length, (pts[k] - pts[j]).length))
        let area = n0.length
        if area < Eps * longest: continue
        var pl = plane(n0 / area, pts[i])
        var front, back = 0
        var on: seq[int]
        for m, p in pts:
          let d = pl.dist(p)
          if d > Eps: inc front
          elif d < -Eps: inc back
          else: on.add m
        if front > 0 and back > 0: continue
        if front > 0: pl = pl.flipped
        let c = byCorners.getOrDefault(on, -1)
        if c < 0:
          byCorners[on] = cands.len
          cands.add Cand(pl: pl, area: area, on: on)
        elif area > cands[c].area:
          cands[c].pl = pl
          cands[c].area = area
  cands.sort(proc(a, b: Cand): int =
    if a.on.len != b.on.len: cmp(b.on.len, a.on.len) else: cmp(b.area, a.area))
  proc sharesTriangle(a, b: seq[int]): bool =
    ## Three of the corners both touch, standing at least Eps off one line.
    var common: seq[Vec3]
    for m in a:
      if m in b: common.add pts[m]
    if common.len < 3: return false
    var far = 1
    for k in 2 ..< common.len:
      if (common[k] - common[0]).length > (common[far] - common[0]).length: far = k
    let axis = common[far] - common[0]
    let len = axis.length
    if len < Eps: return false
    for p in common:
      if (p - common[0]).cross(axis).length / len >= Eps: return true
    false
  var kept: seq[Cand]
  for c in cands:
    var dup = false
    for q in kept:
      if q.pl.n.dot(c.pl.n) > 0.999 and sharesTriangle(q.on, c.on):
        dup = true
        break
    if not dup:
      kept.add c
      result.add c.pl
  if solidFromPlanes(result).len < 4: result.setLen 0

# --- rebuilding brushes, keeping their texturing ------------------------------------------

type UVMap* = object
  ## How one face maps world points to UVs (affine in its plane), so a rebuilt
  ## face on the same plane keeps the texture where it was.
  ok*: bool
  n*: Vec3
  p0*, e1*, e2*: Vec3
  uv0*, d1*, d2*: Vec2
  attr*: FaceAttr
  poly*: seq[Vec3]               ## The face's corners and their vertex colors, so a
  cols*: seq[array[4, uint8]]    ## rebuilt face keeps its baked light (colorAt)
  anims*: seq[CornerAnim]        ## and the animation of corners that stay (animAt).
  polyN*: Vec3

proc uvMapOnly(g: Geometry, f: Face): UVMap

proc uvMapOf*(g: Geometry, f: Face): UVMap =
  result = g.uvMapOnly(f)
  result.polyN = g.normal(f)
  if f.colors.len == f.verts.len:
    for v in f.verts: result.poly.add g.points[v]
    result.cols = f.colors
    if f.anims.len > 0:
      for k in 0 ..< f.verts.len: result.anims.add f.animAt(k)

proc animAt*(m: UVMap, p: Vec3): CornerAnim =
  ## The animation of the old face's corner at p, if it had one there.
  for k, q in m.poly:
    if k < m.anims.len and (q - p).length < 0.01: return m.anims[k]

proc colorAt*(m: UVMap, p: Vec3): array[4, uint8] =
  ## The vertex color of the old face at p, projected onto its plane: linear
  ## over the face's triangle fan inside it, the nearest edge point's outside.
  if m.poly.len < 3: return m.attr.color
  let n = m.polyN
  let q = p - n * (p - m.poly[0]).dot(n)
  proc mixc(a, b, c: array[4, uint8], wa, wb, wc: float32): array[4, uint8] =
    for ch in 0 .. 3:
      result[ch] = uint8(clamp(round(a[ch].float32 * wa + b[ch].float32 * wb + c[ch].float32 * wc), 0, 255))
  for k in 1 ..< m.poly.len - 1:
    let (a, b, c) = (m.poly[0], m.poly[k], m.poly[k + 1])
    let area = (b - a).cross(c - a).dot(n)
    if abs(area) < 1e-6: continue
    let wa = (b - q).cross(c - q).dot(n) / area
    let wb = (c - q).cross(a - q).dot(n) / area
    let wc = 1 - wa - wb
    if wa >= -1e-4 and wb >= -1e-4 and wc >= -1e-4:
      return mixc(m.cols[0], m.cols[k], m.cols[k + 1], wa, wb, wc)
  var best = Inf.float32
  for k in 0 ..< m.poly.len:
    let j = (k + 1) mod m.poly.len
    let e = m.poly[j] - m.poly[k]
    let t = if e.dot(e) < 1e-9: 0'f32 else: clamp((q - m.poly[k]).dot(e) / e.dot(e), 0, 1)
    let d = (m.poly[k] + e * t - q).length
    if d < best:
      best = d
      result = mixc(m.cols[k], m.cols[j], m.cols[j], 1 - t, t, 0)

proc uvMapOnly(g: Geometry, f: Face): UVMap =
  result.attr = attrOf(f)
  result.n = g.normal(f)
  if f.verts.len < 3 or f.uvs.len != f.verts.len: return
  let p0 = g.points[f.verts[0]]
  # The corner farthest from the first edge's line makes the best-conditioned basis.
  var best = -1
  var bestArea = 1e-3'f32
  let e1 = g.points[f.verts[1]] - p0
  for k in 2 ..< f.verts.len:
    let a = e1.cross(g.points[f.verts[k]] - p0).length
    if a > bestArea:
      bestArea = a
      best = k
  if best < 0: return
  result = UVMap(ok: true, n: result.n, attr: result.attr, p0: p0, e1: e1,
                 e2: g.points[f.verts[best]] - p0, uv0: f.uvs[0],
                 d1: f.uvs[1] - f.uvs[0], d2: f.uvs[best] - f.uvs[0])

proc mapUV*(m: UVMap, p: Vec3): Vec2 =
  let d = p - m.p0
  let (a11, a12, a22) = (m.e1.dot(m.e1), m.e1.dot(m.e2), m.e2.dot(m.e2))
  let (b1, b2) = (d.dot(m.e1), d.dot(m.e2))
  let det = a11 * a22 - a12 * a12
  if abs(det) < 1e-9: return m.uv0
  let s = (b1 * a22 - b2 * a12) / det
  let t = (a11 * b2 - a12 * b1) / det
  m.uv0 + m.d1 * s + m.d2 * t

proc rotateAbout(v, u: Vec3, c, s: float32): Vec3 =
  ## Rodrigues: v turned about the unit axis u by the angle with cosine c, sine s.
  v * c + u.cross(v) * s + u * (u.dot(v) * (1 - c))

proc wrapUVMap*(m: UVMap, src, dst: Plane): UVMap =
  ## TrenchBroom's rotation wrap (Valve format, Alt+Shift): the map folded about
  ## the line where the two planes meet, so the texture runs on across that edge
  ## unbroken. Parallel or opposite planes have no such line: m is returned as is.
  let axis = src.n.cross(dst.n)
  let s = axis.length
  if not m.ok or s < 1e-4: return m
  let u = axis / s
  let c = src.n.dot(dst.n)
  # A point on both planes (n·p = d for each).
  let q = (dst.n.cross(axis) * src.d + axis.cross(src.n) * dst.d) / (s * s)
  result = m
  result.n = dst.n
  result.p0 = q + rotateAbout(m.p0 - q, u, c, s)
  result.e1 = rotateAbout(m.e1, u, c, s)
  result.e2 = rotateAbout(m.e2, u, c, s)

proc moved*(m: UVMap, d: Vec3): UVMap =
  ## The map carried along by d: the texture rides with it.
  result = m
  result.p0 = m.p0 + d

proc moved*(pl: Plane, d: Vec3): Plane = Plane(n: pl.n, d: pl.d + pl.n.dot(d))

proc turned*(m: UVMap, axis, pivot: Vec3, c, s: float32): UVMap =
  ## The map turned in its plane about pivot (axis: the unit normal) by the
  ## angle with cosine c, sine s: the texture turns with it.
  result = m
  result.p0 = pivot + rotateAbout(m.p0 - pivot, axis, c, s)
  result.e1 = rotateAbout(m.e1, axis, c, s)
  result.e2 = rotateAbout(m.e2, axis, c, s)

proc gradients*(m: UVMap): (Vec3, Vec3) =
  ## The in-plane vectors gu, gv with uv(p) = uv0 + (gu·(p-p0), gv·(p-p0)).
  let (a11, a12, a22) = (m.e1.dot(m.e1), m.e1.dot(m.e2), m.e2.dot(m.e2))
  let det = a11 * a22 - a12 * a12
  if abs(det) < 1e-9: return
  let f1 = (m.e1 * a22 - m.e2 * a12) / det
  let f2 = (m.e2 * a11 - m.e1 * a12) / det
  (f1 * m.d1.x + f2 * m.d2.x, f1 * m.d1.y + f2 * m.d2.y)

proc projectUVMap*(m: UVMap, src, dst: Plane, at: Vec3): UVMap =
  ## TrenchBroom's projection wrap (plain Alt+click, BrushFace::
  ## copyUvCoordSystemFromFace with ParallelUvCoordSystem::
  ## updateNormalWithProjection): the map onto a face at an angle keeps its
  ## scale and turns only in 90° steps, the cube side of the texture axes
  ## closest to the new face, then shifts so the texture meets the source's
  ## along the line the two planes share, at the point of it nearest at (the
  ## new face's center, as in TB). Parallel or opposite planes: m as is.
  let axis = src.n.cross(dst.n)
  let s = axis.length
  if not m.ok or s < 1e-4: return m
  let (gu, gv) = m.gradients
  if gu.length < 1e-9 or gv.length < 1e-9: return m
  # The texture axes' normal, made to point the source's way, so the chosen
  # turn folds the texture over onto the new face (TB picks by the same dot).
  let side = (if gu.cross(gv).dot(src.n) < 0: -1'f32 else: 1'f32)
  var cands = @[(gu, gv)]
  for ax in [gu.normalize, gv.normalize]:
    for sn in [1'f32, -1'f32]:
      cands.add (rotateAbout(gu, ax, 0, sn), rotateAbout(gv, ax, 0, sn))
  var best = 0
  var bestDot = -2'f32
  for i, (u, v) in cands:
    let d = (u.cross(v).normalize * side).dot(dst.n)
    if d > bestDot:
      bestDot = d
      best = i
  let (nu, nv) = cands[best]
  # A point on both planes, then the one on that line nearest at: there the
  # new map shows what the old one does.
  let u = axis / s
  let q = (dst.n.cross(axis) * src.d + axis.cross(src.n) * dst.d) / (s * s)
  let r = q + u * (at - q).dot(u)
  let want = m.mapUV(r)
  # An orthonormal basis of the new plane for the map's edges.
  let t1 = u
  let t2 = dst.n.cross(t1)
  result = m
  result.n = dst.n
  result.p0 = r
  result.e1 = t1
  result.e2 = t2
  result.uv0 = want
  result.d1 = vec2(nu.dot(t1), nv.dot(t1))
  result.d2 = vec2(nu.dot(t2), nv.dot(t2))

proc segDist(a0, a1, b0, b1: Vec3): float32 =
  ## Shortest distance between segments a0-a1 and b0-b1.
  let (d1, d2, r) = (a1 - a0, b1 - b0, a0 - b0)
  let (aa, ee, ff) = (d1.dot(d1), d2.dot(d2), d2.dot(r))
  var s, t: float32
  if aa < 1e-12 and ee < 1e-12: return r.length
  if aa < 1e-12:
    t = clamp(ff / ee, 0, 1)
  else:
    let c = d1.dot(r)
    if ee < 1e-12:
      s = clamp(-c / aa, 0, 1)
    else:
      let b = d1.dot(d2)
      let den = aa * ee - b * b
      s = (if den > 1e-12: clamp((b * ff - c * ee) / den, 0, 1) else: 0)
      t = (b * s + ff) / ee
      if t < 0:
        t = 0
        s = clamp(-c / aa, 0, 1)
      elif t > 1:
        t = 1
        s = clamp((b - c) / aa, 0, 1)
  ((a0 + d1 * s) - (b0 + d2 * t)).length

proc facesTouch*(g: Geometry, a, b: Face, eps = 0.02'f32): bool =
  ## The two faces meet: an edge of one comes within eps of an edge of the other.
  for i in 0 ..< a.verts.len:
    let (a0, a1) = (g.points[a.verts[i]], g.points[a.verts[(i + 1) mod a.verts.len]])
    for j in 0 ..< b.verts.len:
      let (b0, b1) = (g.points[b.verts[j]], g.points[b.verts[(j + 1) mod b.verts.len]])
      if segDist(a0, a1, b0, b1) <= eps: return true

proc sharedEdge*(g: Geometry, a, b: Face, eps = 0.02'f32): (bool, Vec3, Vec3) =
  ## Where an edge of a runs along an edge of b (both ends of b's within eps of
  ## a's line, overlapping by more than eps): the ends of the longest such stretch.
  var best = eps
  for i in 0 ..< a.verts.len:
    let a0 = g.points[a.verts[i]]
    let ea = g.points[a.verts[(i + 1) mod a.verts.len]] - a0
    let la = ea.length
    if la <= eps: continue
    let u = ea / la
    for j in 0 ..< b.verts.len:
      let d0 = g.points[b.verts[j]] - a0
      let d1 = g.points[b.verts[(j + 1) mod b.verts.len]] - a0
      if (d0 - u * d0.dot(u)).length > eps or (d1 - u * d1.dot(u)).length > eps: continue
      let lo = max(0'f32, min(d0.dot(u), d1.dot(u)))
      let hi = min(la, max(d0.dot(u), d1.dot(u)))
      if hi - lo > best:
        best = hi - lo
        result = (true, a0 + u * lo, a0 + u * hi)

proc edgeOutward*(g: Geometry, f: Face, p, q: Vec3): Vec3 =
  ## The unit direction in f's plane across its edge p-q, away from f (zero
  ## for a degenerate edge).
  let o = (q - p).cross(g.normal(f))
  if o.length < 1e-6: return
  result = o.normalize
  if result.dot((p + q) * 0.5'f32 - g.center(f)) < 0: result = -result

proc oppositeEntry*(g: Geometry, f: Face, p, q: Vec3): Vec3 =
  ## Straight into f over its far side from the edge p-q (unit, in f's plane).
  ## On a quad that is the edge touching
  ## neither p nor q; on a triangle only an edge as long as p-q (a slice of a
  ## fan), not the long side of a triangulated rectangle; on more corners the
  ## edge facing most away. Zero when there's no such edge.
  let n = f.verts.len
  if n < 3: return
  let exitLen = (q - p).length
  let o = g.edgeOutward(f, p, q)
  var best = -0.01'f32
  for k in 0 ..< n:
    let (a, b) = (g.points[f.verts[k]], g.points[f.verts[(k + 1) mod n]])
    let len = (b - a).length
    if len < 0.02: continue
    let touches = min([(a - p).length, (a - q).length, (b - p).length, (b - q).length]) < 0.02
    if n == 4 and touches: continue
    if n == 3 and abs(len - exitLen) > 0.02'f32 * exitLen: continue
    let e = g.edgeOutward(f, a, b)
    if e.length > 0.5 and e.dot(o) < best:
      best = e.dot(o)
      result = -e

proc stripThrough*(g: Geometry, f: Face, p, q: Vec3): Vec3 =
  ## The way a strip of faces runs through f from its edge p-q (unit, in f's
  ## plane): halfway between straight in over that edge and straight out over
  ## the far side (oppositeEntry), which on a slice of a ring is along its
  ## chord; straight in when f has no far side.
  let inward = -g.edgeOutward(f, p, q)
  let outFar = -g.oppositeEntry(f, p, q)
  let d = inward + outFar
  if outFar.length < 0.5 or d.length < 1e-3: inward else: d.normalize

proc turnAngle(a, b, n: Vec3): float32 =
  ## The angle from a to b about the unit n; none from 90° up (that sharp a
  ## turn is a corner of a grid of faces, not a curve) or when either is missing.
  if a.length < 1e-3 or b.length < 1e-3: return 0
  let (u, v) = (a.normalize, b.normalize)
  let c = u.dot(v)
  if c <= 0.01: return 0
  arctan2(n.dot(u.cross(v)), c)

proc wrapAcross*(g: Geometry, m: UVMap, sf, tf: Face, p, q, dir: Vec3): (UVMap, Vec3) =
  ## Alt+Shift+drag from face sf (alignment m, the strip running dir through
  ## it, zero when not known) on to tf over their shared edge p-q, so the
  ## texture follows a curve: m turned in sf's plane about the edge's middle
  ## by as much as the strip turns, from its way through sf to the edge and
  ## from the edge to its way through tf (stripThrough); on a ring that keeps
  ## a border of the texture on the same side all round. Gives that map (still
  ## on sf's plane: wrapUVMap folds it onto tf) and the way through tf. The
  ## inner edge of a triangulated flat piece turns nothing.
  let (sp, dp) = (g.facePlane(sf), g.facePlane(tf))
  if sf.piece == tf.piece and min(sf.verts.len, tf.verts.len) == 3 and
     sp.n.dot(dp.n) > 0.999 and abs(sp.d - dp.d) < 0.05:
    return (m, dir)
  let (n, n2) = (g.normal(sf), g.normal(tf))
  var d0 = if dir.length > 0.5: dir else: -g.stripThrough(sf, p, q)
  d0 = d0 - n * d0.dot(n)
  let d1 = g.stripThrough(tf, p, q)
  # The second half is about tf's normal; the fold onto tf's plane carries a
  # turn about sf's normal into the same turn about tf's, so the two add up.
  let a = turnAngle(d0, g.edgeOutward(sf, p, q), n) + turnAngle(-g.edgeOutward(tf, p, q), d1, n2)
  result = (m, d1)
  if abs(a) > 1e-6: result[0] = m.turned(n, (p + q) * 0.5'f32, cos(a), sin(a))

proc pieceUVMaps*(g: Geometry, faces: seq[int]): seq[UVMap] =
  for fi in faces: result.add g.uvMapOf(g.faces[fi])

proc bestMap(maps: seq[UVMap], n: Vec3): int =
  ## The original face whose normal is closest to n.
  result = -1
  var best = -2'f32
  for i, m in maps:
    let d = m.n.dot(n)
    if d > best:
      best = d
      result = i

proc replacePiece*(g: Geometry, pc: int32, planes: seq[Plane], maps: seq[UVMap],
                   densityOf: proc(tex: string): float32, fallback = defaultAttr("NONE")): bool =
  ## Rebuilds piece pc as the convex solid bounded by planes. Each new face
  ## takes the texture, flags and UV mapping of the old face facing the same
  ## way (the mapping is kept exactly when the face stays on its plane or
  ## moves along it). Returns false, changing nothing, when the planes enclose
  ## no volume.
  let polys = solidFromPlanes(planes)
  if polys.len < 4: return false
  let firstNew = g.points.len
  var keep: seq[Face]
  for f in g.faces:
    if f.piece != pc: keep.add f
  g.faces = keep
  g.pieces[pc].brush = true
  for (i, poly) in polys:
    let k = bestMap(maps, planes[i].n)
    let m = if k >= 0: maps[k] else: UVMap(attr: fallback)
    var f = Face(texture: m.attr.texture, flags: m.attr.flags, scriptId: m.attr.scriptId,
                 untint: m.attr.untint, light: m.attr.light, model: m.attr.model, objectId: -1, piece: pc)
    for p in poly:
      f.verts.add g.points.len.int32
      g.points.add p
      f.colors.add m.colorAt(p)
      let an = m.animAt(p)
      if an.mode != amNone: f.setAnim(f.verts.high, an)
    if m.ok and m.n.dot(planes[i].n) > 0.999:
      for p in poly: f.uvs.add m.mapUV(p)
    else:
      g.mapNewFace(f, m.attr, densityOf(m.attr.texture))
    g.faces.add f
  g.weldFrom(firstNew, 0.01)
  true

proc rehullPiece*(g: Geometry, pc: int32, points: seq[Vec3], maps: seq[UVMap],
                  densityOf: proc(tex: string): float32): bool =
  ## Rebuilds piece pc as the convex hull of points (vertex editing a brush).
  let planes = hullPlanes(points)
  if planes.len == 0: return false
  g.replacePiece(pc, planes, maps, densityOf)

proc addHull*(g: Geometry, points: seq[Vec3], attr: FaceAttr,
              densityOf: proc(tex: string): float32, maps: seq[UVMap] = @[]): int32 =
  ## A new brush: the convex hull of points. -1 when they span no volume.
  let planes = hullPlanes(points)
  if planes.len == 0: return -1
  result = g.pieces.len.int32
  g.pieces.add Piece(brush: true)
  if not g.replacePiece(result, planes, maps, densityOf, attr):
    g.pieces.setLen result
    return -1

proc polyArea(g: Geometry, f: Face): float32 =
  if f.verts.len < 3: return 0
  let a = g.points[f.verts[0]]
  var c = vec3(0, 0, 0)
  for k in 1 ..< f.verts.len - 1:
    c += (g.points[f.verts[k]] - a).cross(g.points[f.verts[k + 1]] - a)
  c.length * 0.5

proc hullLike*(g: Geometry, points: seq[Vec3], src: seq[int], densityOf: proc(tex: string): float32,
               remove = initHashSet[int32](), group = 0'i32): int32 =
  ## A new brush, the convex hull of points, whose faces look like the src
  ## faces (TrenchBroom's Brush::cloneFaceAttributesFrom): each takes the
  ## largest src face on its plane (facing the same way, else the other way:
  ## cloneInvertedFaceAttributesFrom), whose mapping and vertex colors run on
  ## across it unbroken; else the src face whose center is nearest its plane,
  ## its alignment projected (WrapStyle::Projection). The remove pieces go.
  ## -1, changing nothing, when the points span no volume.
  if src.len == 0: return -1
  let planes = hullPlanes(points)
  if planes.len == 0: return -1
  let polys = solidFromPlanes(planes)
  if polys.len < 4: return -1
  # Everything taken from the old faces before they go (compact renumbers points).
  var maps: seq[UVMap]
  var srcPlanes: seq[Plane]
  var areas: seq[float32]
  var centers: seq[Vec3]
  var looks: seq[FaceAttr]
  for fi in src:
    let f = g.faces[fi]
    maps.add g.uvMapOf(f)
    srcPlanes.add g.facePlane(f)
    areas.add g.polyArea(f)
    centers.add g.center(f)
    var attr = attrOf(f)
    attr.frame = g.texFrame(f, densityOf(f.texture))
    looks.add attr
  if remove.len > 0: g.removePieces(remove)
  let firstNew = g.points.len
  let pc = g.pieces.len.int32
  g.pieces.add Piece(brush: true, group: group)
  for (i, poly) in polys:
    let pl = planes[i]
    var coplanar: seq[int]
    for k, sp in srcPlanes:
      if sp.n.dot(pl.n) > 0.9999 and abs(sp.d - pl.d) < Eps * 10: coplanar.add k
    if coplanar.len == 0:
      # Facing the other way (a face built against it, like a floor under it).
      for k, sp in srcPlanes:
        if sp.n.dot(pl.n) < -0.9999 and abs(sp.d + pl.d) < Eps * 10: coplanar.add k
    var best = -1
    if coplanar.len > 0:
      for k in coplanar:
        if best < 0 or areas[k] > areas[best]: best = k
    else:
      var bestD = Inf.float32
      for k, c in centers:
        let d = abs(pl.dist(c))
        if d < bestD: (best, bestD) = (k, d)
    let attr = looks[best]
    var f = Face(texture: attr.texture, flags: attr.flags, scriptId: attr.scriptId,
                 untint: attr.untint, light: attr.light, model: attr.model, objectId: -1, piece: pc)
    for p in poly:
      f.verts.add g.points.len.int32
      g.points.add p
      if coplanar.len > 0:
        # Each corner keeps the light of the old face it came from.
        var m = best
        for k in coplanar:
          for q in maps[k].poly:
            if (q - p).length < 0.01: m = k
        f.colors.add maps[m].colorAt(p)
        let an = maps[m].animAt(p)
        if an.mode != amNone: f.setAnim(f.verts.high, an)
      else:
        f.colors.add attr.color
    if coplanar.len > 0 and maps[best].ok:
      for p in poly: f.uvs.add maps[best].mapUV(p)
    else:
      g.mapNewFace(f, attr, densityOf(attr.texture))
    g.faces.add f
  g.weldFrom(firstNew, 0.01)
  pc

proc csgMerge*(g: Geometry, pieces: seq[int32], densityOf: proc(tex: string): float32): bool =
  ## Convex hull of the pieces' corners, as one brush that looks like them.
  let byPiece = g.pieceFaces
  var pts: seq[Vec3]
  var src: seq[int]
  for pc in pieces:
    for fi in byPiece[pc]:
      src.add fi
      for v in g.faces[fi].verts: pts.add g.points[v]
  if src.len == 0: return false
  g.hullLike(pts, src, densityOf, toHashSet(pieces), g.pieces[pieces[0]].group) >= 0

proc csgHollow*(g: Geometry, pieces: seq[int32], thickness: float32,
                densityOf: proc(tex: string): float32): int =
  ## Replaces each brush with walls of the given thickness along its faces.
  let byPiece = g.pieceFaces
  var solids: seq[(seq[Plane], seq[FaceAttr])]
  for pc in pieces: solids.add g.solidOf(byPiece, pc)
  let group = if pieces.len > 0: g.pieces[pieces[0]].group else: 0'i32
  g.removePieces(toHashSet(pieces))
  for (planes, attrs) in solids:
    for i, pl in planes:
      var walls = planes
      walls.add Plane(n: -pl.n, d: -(pl.d - thickness))
      var a = attrs
      a.add attrs[i]
      if g.addSolid(walls, a, densityOf, group) >= 0: inc result

# --- extrusion -------------------------------------------------------------------------------

proc extrudeFaces*(g: Geometry, faces: HashSet[int], dist: float32) =
  ## Moves faces along their own normals (brush face drag / face tool push).
  var moves: Table[int32, Vec3]
  for fi in faces:
    let n = g.normal(g.faces[fi])
    for v in g.faces[fi].verts:
      moves[v] = moves.getOrDefault(v) + n * dist
  for v, d in moves:
    # A corner shared by two pushed faces moves along both normals.
    g.points[v] += d
  g.bump()

# --- picking ------------------------------------------------------------------------------

proc pickFace*(g: Geometry, r: Ray, visible: proc(fi: int): bool): (int, float32) =
  result = (-1, Inf.float32)
  for i, f in g.faces:
    if f.verts.len < 3 or not visible(i): continue
    let a = g.points[f.verts[0]]
    for k in 1 ..< f.verts.len - 1:
      let t = r.rayTriangle(a, g.points[f.verts[k]], g.points[f.verts[k + 1]])
      if t >= 0 and t < result[1]:
        result = (i, t)

# --- object-owned geometry --------------------------------------------------------------------

proc objectMatrix*(pos, rotDeg: Vec3): Mat4 =
  ## Oni object pose: rotate X, then Y, then Z (degrees), then translate.
  ## Oni's angles turn counterclockwise (right-handed); vmath's rotateX/Y/Z turn
  ## clockwise, hence the negated angles.
  let rx = rotateX(-rotDeg.x.float32.degToRad)
  let ry = rotateY(-rotDeg.y.float32.degToRad)
  let rz = rotateZ(-rotDeg.z.float32.degToRad)
  translate(pos) * rz * ry * rx

proc objectRotation*(ex, ey, ez: Vec3): Vec3 =
  ## The rotation objectMatrix would build for the basis (local X, Y, Z in
  ## world space), in degrees; at ±90° about Y the X angle is taken as 0.
  let sy = clamp(-ex.z.float64, -1.0, 1.0)
  var x, z: float64
  var y = arcsin(sy)
  if abs(sy) < 0.999999:
    x = arctan2(ey.z.float64, ez.z.float64)
    z = arctan2(ex.y.float64, ex.x.float64)
  else:
    z = arctan2(-ey.x.float64, ey.y.float64)
  # (x, y, z) and (x + 180°, 180° - y, z + 180°) are the same turn; keep the
  # one with less X and Z, so a mirrored yaw reads as a yaw.
  proc wrap(r: float64): float64 = r - 2 * PI * round(r / (2 * PI))
  let (x2, y2, z2) = (wrap(x + PI), wrap(PI - y), wrap(z + PI))
  if abs(x2) + abs(z2) < abs(x) + abs(z) - 1e-6: (x, y, z) = (x2, y2, z2)
  # These are objectMatrix's own angles (objectRotation(axes of objectMatrix(r)) = r).
  proc deg(r: float64): float32 = (round(r.radToDeg * 10000) / 10000).float32 + 0
  vec3(deg(x), deg(y), deg(z))

proc turnRotation*(rotDeg, axis: Vec3, deg: float32): Vec3 =
  ## rotDeg after turning the object deg about a world axis (not its own), the
  ## same way rotateAxis turns points.
  let m = objectMatrix(vec3(0, 0, 0), rotDeg)
  let o = vec3(0, 0, 0)
  objectRotation(rotateAxis(m * vec3(1, 0, 0), o, axis, deg),
                 rotateAxis(m * vec3(0, 1, 0), o, axis, deg),
                 rotateAxis(m * vec3(0, 0, 1), o, axis, deg))

proc moveObjectGeometry*(g: Geometry, objectId: int32, oldPos, oldRot, newPos, newRot: Vec3) =
  ## Moves the faces linked to an object along with it.
  let m = objectMatrix(newPos, newRot) * objectMatrix(oldPos, oldRot).inverse
  var pts: HashSet[int32]
  for f in g.faces:
    if f.objectId == objectId:
      for v in f.verts: pts.incl v
  for v in pts: g.points[v] = m * g.points[v]
  g.bump()

proc scaleObjectGeometry*(g: Geometry, objectId: int32, pos, rot, oldScale, newScale: Vec3) =
  ## Rescales the faces linked to an object along its own axes, about its
  ## position. UVs stay, so textures stretch with the mesh.
  let ratio = vec3(newScale.x / oldScale.x, newScale.y / oldScale.y, newScale.z / oldScale.z)
  let o = objectMatrix(pos, rot)
  let m = o * scale(ratio) * o.inverse
  var pts: HashSet[int32]
  for f in g.faces:
    if f.objectId == objectId:
      for v in f.verts: pts.incl v
  for v in pts: g.points[v] = m * g.points[v]
  g.bump()

proc objectFaces*(g: Geometry, objectId: int32): seq[int] =
  for i, f in g.faces:
    if f.objectId == objectId: result.add i

proc joinEnds*(g: Geometry, a, b: seq[int]): string =
  ## Joins two meshes end to end, the way StalwartXL's pipes (furniture 108 +
  ## 109, 110 + 111) are joined: each mesh's end facing the other (its outermost
  ## corners along the line between their centers) slides along that line onto
  ## the plane halfway between them, and corners that then coincide become
  ## shared. UVs stay, so the texture stretches with the mesh, as in the game.
  ## Returns why it can't, or "" when joined.
  proc center(g: Geometry, fs: seq[int]): Vec3 =
    var lo = vec3(Inf.float32)
    var hi = vec3(-Inf.float32)
    for fi in fs:
      for v in g.faces[fi].verts:
        lo = min(lo, g.points[v])
        hi = max(hi, g.points[v])
    (lo + hi) / 2
  var d = g.center(b) - g.center(a)
  if d.length < Eps: return "the two have the same center"
  d = d.normalize
  # Nearly along an axis: exactly along it, so an end stays square to the axis.
  if abs(d.x) >= 0.95: d = vec3(sgn(d.x).float32, 0, 0)
  elif abs(d.y) >= 0.95: d = vec3(0, sgn(d.y).float32, 0)
  elif abs(d.z) >= 0.95: d = vec3(0, 0, sgn(d.z).float32)
  var all = toHashSet(a)
  for fi in b: all.incl fi
  # Only these two stretch; anything else touching their ends stays put.
  g.detachPoints(all)
  let pa = g.pointsOf(toHashSet(a))
  let pb = g.pointsOf(toHashSet(b))
  if (pa * pb).len > 0: return "they're already joined"
  # A's end is its far side along d, B's its near side (s = -1 looks along -d).
  # Returns the end's corners, how far out it is and how far the next corners are.
  proc ends(g: Geometry, pts: HashSet[int32], s: float32): (seq[int32], float32, float32) =
    var e: seq[int32]
    var hi = -Inf.float32
    var inner = -Inf.float32
    for v in pts: hi = max(hi, s * g.points[v].dot(d))
    for v in pts:
      let p = s * g.points[v].dot(d)
      if p >= hi - Eps: e.add v
      else: inner = max(inner, p)
    (e, hi, inner)
  let (endA, outA, innerA) = g.ends(pa, 1)
  let (endB, outBn, innerBn) = g.ends(pb, -1)
  let outB = -outBn
  let innerB = -innerBn
  let m = (outA + outB) / 2
  if m <= innerA + Eps or m >= innerB - Eps:
    return "an end would have to pass through the rest of its mesh"
  for v in endA: g.points[v] += d * (m - g.points[v].dot(d))
  for v in endB: g.points[v] += d * (m - g.points[v].dot(d))
  # Share the corners that met.
  var remap: Table[int32, int32]
  for v in endB:
    for u in endA:
      if (g.points[v] - g.points[u]).length <= Eps:
        remap[v] = u
        break
  for fi in b:
    for v in g.faces[fi].verts.mitems:
      if v in remap: v = remap[v]
  g.compact()
  ""

# --- bridging edge loops (Blender's Bridge Edge Loops) ---------------------------------------------

type
  PosKey = (int32, int32, int32)

  BridgeLoop = object
    ## A closed loop of corners, running the way the faces kept along it run
    ## (so a new face along an edge runs the other way, as their neighbor).
    pts: seq[int32]
    owner: seq[int]    ## Per edge pts[i] -> pts[i+1]: the face kept along it, -1 = none...
    taken: seq[int]    ## ...and the face removed along it, -1 = none: the look when none is kept.

proc posKey(p: Vec3): PosKey =
  ## A corner by where it is (faces needn't share their points).
  (int32(round(p.x * 64)), int32(round(p.y * 64)), int32(round(p.z * 64)))

proc outlineLoops(g: Geometry, faces: seq[int]): seq[(seq[int32], seq[int])] =
  ## The outline of faces: their edges no other of them runs back along (by
  ## position), chained into closed loops, each edge the way its face runs it,
  ## with that face.
  var have: HashSet[(PosKey, PosKey)]
  for fi in faces:
    let f = g.faces[fi]
    for k in 0 ..< f.verts.len:
      have.incl (posKey(g.points[f.verts[k]]), posKey(g.points[f.verts[(k + 1) mod f.verts.len]]))
  type E = tuple[u: int32, ku, kv: PosKey, face: int]
  var edges: seq[E]
  var fromKey: Table[PosKey, seq[int]]
  for fi in faces:
    let f = g.faces[fi]
    for k in 0 ..< f.verts.len:
      let u = f.verts[k]
      let ku = posKey(g.points[u])
      let kv = posKey(g.points[f.verts[(k + 1) mod f.verts.len]])
      if ku == kv or (kv, ku) in have: continue
      fromKey.mgetOrPut(ku, @[]).add edges.len
      edges.add (u, ku, kv, fi)
  var used = newSeq[bool](edges.len)
  for e0 in 0 ..< edges.len:
    if used[e0]: continue
    var pts: seq[int32]
    var fs: seq[int]
    var e = e0
    var closed = false
    while true:
      used[e] = true
      pts.add edges[e].u
      fs.add edges[e].face
      if edges[e].kv == edges[e0].ku:
        closed = true
        break
      var next = -1
      for c in fromKey.getOrDefault(edges[e].kv):
        if not used[c]:
          next = c
          break
      if next < 0: break
      e = next
    if closed and pts.len >= 3: result.add (pts, fs)

proc loopCenter(g: Geometry, pts: seq[int32]): Vec3 =
  for v in pts: result += g.points[v]
  result /= pts.len.float32

proc loopLength(g: Geometry, pts: seq[int32]): float32 =
  for i in 0 ..< pts.len: result += (g.points[pts[(i + 1) mod pts.len]] - g.points[pts[i]]).length

proc meshEndLoop(g: Geometry, fs: seq[int], d: Vec3): (BridgeLoop, seq[int]) =
  ## The open end of a mesh that faces along d (its outline loop farthest that
  ## way, past the mesh's middle). A closed mesh is opened there first: the
  ## faces on its far half facing along d are removed (returned). No loop: none.
  var (lo, hi) = (Inf.float32, -Inf.float32)
  for fi in fs:
    for v in g.faces[fi].verts:
      lo = min(lo, g.points[v].dot(d))
      hi = max(hi, g.points[v].dot(d))
  let mid = (lo + hi) / 2
  proc farthest(g: Geometry, loops: seq[(seq[int32], seq[int])]): int =
    result = -1
    var best = mid - Eps
    for k, (pts, _) in loops:
      let c = g.loopCenter(pts).dot(d)
      if c >= best:
        best = c
        result = k
  var loops = g.outlineLoops(fs)
  var k = g.farthest(loops)
  var caps: seq[int]
  if k < 0:
    for fi in fs:
      let f = g.faces[fi]
      if g.normal(f).dot(d) > 0.5 and g.center(f).dot(d) > mid: caps.add fi
    if caps.len == 0: return
    let capSet = caps.toHashSet
    loops = g.outlineLoops(fs.filterIt(it notin capSet))
    k = g.farthest(loops)
    if k < 0: return
  let (pts, owners) = loops[k]
  (BridgeLoop(pts: pts, owner: owners, taken: newSeqWith(pts.len, -1)), caps)

proc bridgeFacesOf(g: Geometry, la, lb: BridgeLoop, piece: int32): seq[Face] =
  ## The faces joining loop la to loop lb, one per pair of edges: quads when
  ## the loops have as many corners (a bent one as two triangles), else
  ## triangles spread along both by length. They look like the face along
  ## la's edge (lb's when la has none), its texture folded on across that
  ## edge, and take each side's corner colors.
  let n = la.pts.len
  let m = lb.pts.len
  # lb the other way round (B'), so both loops turn the same way: the edge
  # B'k -> B'k+1 is lb's edge m-2-k reversed.
  var bp = newSeq[int32](m)
  var bOwner, bTaken, bCorner = newSeq[int](m)
  for k in 0 ..< m:
    bp[k] = lb.pts[m - 1 - k]
    let e = (2 * m - 2 - k) mod m
    bOwner[k] = lb.owner[e]
    bTaken[k] = lb.taken[e]
    bCorner[k] = (m - 1 - k)   # lb's edge starting at that corner.
  let ca = g.loopCenter(la.pts)
  let cb = g.loopCenter(bp)
  # Line the loops up: the turn of B' that sits best on A (each around its center).
  var shift = 0
  if n == m:
    var best = Inf.float32
    for s in 0 ..< m:
      var sum = 0'f32
      for i in 0 ..< n:
        sum += ((g.points[la.pts[i]] - ca) - (g.points[bp[(i + s) mod m]] - cb)).lengthSq
      if sum < best:
        best = sum
        shift = s
  else:
    var best = Inf.float32
    for s in 0 ..< m:
      let dd = ((g.points[la.pts[0]] - ca) - (g.points[bp[s]] - cb)).lengthSq
      if dd < best:
        best = dd
        shift = s
  proc bIdx(k: int): int = (k + shift) mod m
  proc lookA(i: int): int =
    let i = i mod n
    if la.owner[i] >= 0: la.owner[i] elif la.taken[i] >= 0: la.taken[i] else: -1
  proc lookB(k: int): int =
    let k = bIdx(k)
    if bOwner[k] >= 0: bOwner[k] elif bTaken[k] >= 0: bTaken[k] else: -1
  proc colorSource(isA: bool, i: int): int =
    if isA:
      let i = i mod n
      if la.owner[i] >= 0: la.owner[i] else: la.taken[i]
    else:
      let e = lb.owner[bCorner[bIdx(i)]]
      if e >= 0: e else: lb.taken[bCorner[bIdx(i)]]
  type Corner = tuple[v: int32, isA: bool, i: int]
  proc make(g: Geometry, cs: seq[Corner], segA: int, segB: int): Face =
    var src = lookA(segA)
    if src < 0: src = lookB(segB)
    let s = g.faces[src]
    result = Face(texture: s.texture, flags: s.flags, scriptId: s.scriptId, untint: s.untint,
                  light: s.light, model: s.model, objectId: -1, piece: piece)
    for c in cs: result.verts.add c.v
    let pl = plane(g.normal(result), g.center(result))
    let uvm = wrapUVMap(g.uvMapOf(s), g.facePlane(s), pl)
    for c in cs:
      result.uvs.add uvm.mapUV(g.points[c.v])
      let cf = colorSource(c.isA, c.i)
      result.colors.add(if cf >= 0: g.uvMapOf(g.faces[cf]).colorAt(g.points[c.v]) else: attrOf(s).color)
  proc area(g: Geometry, cs: seq[Corner]): float32 =
    for k in 1 ..< cs.len - 1:
      result += (g.points[cs[k].v] - g.points[cs[0].v]).cross(g.points[cs[k + 1].v] - g.points[cs[0].v]).length / 2
  proc addTri(g: Geometry, res: var seq[Face], cs: seq[Corner], segA, segB: int) =
    if g.area(cs) > 1e-4: res.add g.make(cs, segA, segB)
  proc a(i: int): Corner = (la.pts[i mod n], true, i mod n)
  proc b(k: int): Corner = (bp[bIdx(k)], false, k mod m)
  if n == m:
    for i in 0 ..< n:
      let quad = @[a(i + 1), a(i), b(i), b(i + 1)]
      let pq = quad.mapIt(g.points[it.v])
      let nq = (pq[1] - pq[0]).cross(pq[2] - pq[0]) + (pq[2] - pq[0]).cross(pq[3] - pq[0])
      let flat = nq.length > 1e-6 and abs((pq[3] - pq[0]).dot(nq.normalize)) <= Eps
      if flat and g.area(quad) > 1e-4: result.add g.make(quad, i, i)
      else:
        g.addTri(result, @[a(i + 1), a(i), b(i)], i, i)
        g.addTri(result, @[a(i + 1), b(i), b(i + 1)], i, i)
  else:
    # Walk both loops by the share of their length reached, a triangle a step.
    proc fractions(g: Geometry, pts: seq[int32], start: int): seq[float32] =
      let total = max(g.loopLength(pts), 1e-6)
      result.add 0
      var s = 0'f32
      for k in 0 ..< pts.len:
        let p = g.points[pts[(start + k) mod pts.len]]
        let q = g.points[pts[(start + k + 1) mod pts.len]]
        s += (q - p).length
        result.add s / total
    let ta = g.fractions(la.pts, 0)
    let tb = g.fractions(bp, shift)
    var (i, j) = (0, 0)
    while i < n or j < m:
      if j == m or (i < n and ta[i + 1] <= tb[j + 1]):
        g.addTri(result, @[a(i + 1), a(i), b(j)], i, j)
        inc i
      else:
        g.addTri(result, @[a(i), b(j), b(j + 1)], i, j)
        inc j

proc finishBridge(g: Geometry, pairs: seq[(BridgeLoop, BridgeLoop)], remove: HashSet[int]): (string, seq[int]) =
  ## Removes the faces in remove and adds the faces bridging each pair, each
  ## pair's as a new piece of its own, in the group of its look. Returns the
  ## new faces.
  for (la, lb) in pairs:
    var ka: HashSet[PosKey]
    for v in la.pts: ka.incl posKey(g.points[v])
    for v in lb.pts:
      if posKey(g.points[v]) in ka: return ("they're already joined", @[])
  let piecesBefore = g.pieces.len
  var made: seq[Face]
  for (la, lb) in pairs:
    var lookFace = -1
    for f in la.owner & la.taken & lb.owner & lb.taken:
      if f >= 0:
        lookFace = f
        break
    let from0 = if lookFace >= 0: g.faces[lookFace].piece else: -1'i32
    g.pieces.add(if from0 >= 0 and from0 < piecesBefore:
                   Piece(group: g.pieces[from0].group, coll: g.pieces[from0].coll) else: Piece())
    let fs = g.bridgeFacesOf(la, lb, g.pieces.high.int32)
    if fs.len == 0:
      g.pieces.setLen(piecesBefore)
      return ("two of the loops are on top of each other", @[])
    made.add fs
  for pc in g.partialPieces(remove): g.pieces[pc].brush = false
  var faces: seq[Face]
  for i, f in g.faces:
    if i notin remove: faces.add f
  let first = faces.len
  faces.add made
  g.faces = faces
  g.compact(keepPieces = true)
  ("", toSeq(first ..< g.faces.len))

proc bridgeMeshes*(g: Geometry, a, b: seq[int]): (string, seq[int]) =
  ## Bridge loop on two meshes: each one's open end facing the other (a closed
  ## mesh's end is opened first: its faces there facing the other go) joined
  ## to the other's by new faces. Nothing moves. Returns why it can't, or ""
  ## and the new faces.
  proc mid(g: Geometry, fs: seq[int]): Vec3 =
    var lo = vec3(Inf.float32)
    var hi = vec3(-Inf.float32)
    for fi in fs:
      for v in g.faces[fi].verts:
        lo = min(lo, g.points[v])
        hi = max(hi, g.points[v])
    (lo + hi) / 2
  var d = g.mid(b) - g.mid(a)
  if d.length < Eps: return ("the two have the same center", @[])
  d = d.normalize
  let (la, capsA) = g.meshEndLoop(a, d)
  let (lb, capsB) = g.meshEndLoop(b, -d)
  if la.pts.len < 3 or lb.pts.len < 3: return ("one of them has no end facing the other", @[])
  g.finishBridge(@[(la, lb)], (capsA & capsB).toHashSet)

proc bridgeFaces*(g: Geometry, faces: seq[int]): (string, seq[int]) =
  ## Bridge loop on the selected faces, each its own loop: every face is paired
  ## with the selected face facing it (opposite ways, each in front of the
  ## other, the one most straight across first), both are removed and new faces
  ## join their outlines, quads when they have as many corners. Faces next to
  ## each other give walls next to each other, so each pair is a segment of
  ## its own (a new piece). Returns why it can't, or "" and the new faces.
  if faces.len < 2 or faces.len mod 2 != 0:
    return ("select faces in pairs that face each other (" & $faces.len & " selected)", @[])
  let remove = faces.toHashSet
  var ns, cs: seq[Vec3]
  for fi in faces:
    ns.add g.normal(g.faces[fi])
    cs.add g.center(g.faces[fi])
  # Every pair that faces each other, by how far off straight across it is.
  var cands: seq[(float32, int, int)]
  for i in 0 ..< faces.len:
    for j in i + 1 ..< faces.len:
      if ns[i].dot(ns[j]) > -0.5: continue
      let d = cs[j] - cs[i]
      let along = d.dot(ns[i])
      if along <= Eps or -d.dot(ns[j]) <= Eps: continue
      let off = (d - ns[i] * along).length
      let corners = abs(g.faces[faces[i]].verts.len - g.faces[faces[j]].verts.len).float32
      cands.add (off + corners * 1000 + along * 1e-3'f32, i, j)
  cands.sort(proc(x, y: (float32, int, int)): int = cmp(x[0], y[0]))
  var partner = newSeqWith(faces.len, -1)
  for (_, i, j) in cands:
    if partner[i] < 0 and partner[j] < 0:
      partner[i] = j
      partner[j] = i
  let alone = partner.countIt(it < 0)
  if alone > 0:
    return ($alone & " of the selected faces have no selected face facing them", @[])
  # The faces kept, by their edges: a new face along an outline edge is their neighbor.
  var keptEdge: Table[(PosKey, PosKey), int]
  for i, f in g.faces:
    if i in remove: continue
    for c in 0 ..< f.verts.len:
      keptEdge[(posKey(g.points[f.verts[c]]), posKey(g.points[f.verts[(c + 1) mod f.verts.len]]))] = i
  proc loopOf(g: Geometry, fi: int): BridgeLoop =
    ## The face's outline turned round: the way the faces kept beside it run.
    let f = g.faces[fi]
    let n = f.verts.len
    result = BridgeLoop(pts: newSeq[int32](n), owner: newSeq[int](n), taken: newSeqWith(n, fi))
    for k in 0 ..< n: result.pts[k] = f.verts[n - 1 - k]
    for k in 0 ..< n:
      let e = (posKey(g.points[result.pts[k]]), posKey(g.points[result.pts[(k + 1) mod n]]))
      result.owner[k] = keptEdge.getOrDefault(e, -1)
    # Use the kept faces' own points, so the new faces stay joined to them.
    for k in 0 ..< n:
      let key = posKey(g.points[result.pts[k]])
      block found:
        for o in [result.owner[k], result.owner[(k + n - 1) mod n]]:
          if o < 0: continue
          for v in g.faces[o].verts:
            if posKey(g.points[v]) == key:
              result.pts[k] = v
              break found
  var pairs: seq[(BridgeLoop, BridgeLoop)]
  for i in 0 ..< faces.len:
    if i < partner[i]:
      # The lower-numbered face's side leads (its look comes first).
      pairs.add (g.loopOf(faces[i]), g.loopOf(faces[partner[i]]))
  g.finishBridge(pairs, remove)

proc extendFace*(g: Geometry, fi: int, p, q, along: Vec3): int =
  ## A new face on fi's plane, from fi's edge p..q (corners in fi's order) out
  ## by along, looking like fi: its texture runs on across the edge and the
  ## edge's corners keep their colors. Returns its index, or -1 without that
  ## edge. The piece stops being a brush, whose faces come from its planes.
  result = -1
  let f = g.faces[fi]
  for k in 0 ..< f.verts.len:
    let next = (k + 1) mod f.verts.len
    if pkey(g.points[f.verts[k]]) != pkey(p) or pkey(g.points[f.verts[next]]) != pkey(q): continue
    let map = g.uvMapOf(f)
    var n = Face(texture: f.texture, flags: f.flags, scriptId: f.scriptId, untint: f.untint, light: f.light,
                 model: f.model, objectId: f.objectId, piece: f.piece)
    let far = g.points.len.int32
    g.points.add q + along
    g.points.add p + along
    n.verts = @[f.verts[next], f.verts[k], far + 1, far]
    n.colors = @[f.colors[next], f.colors[k], f.colors[k], f.colors[next]]
    for v in n.verts: n.uvs.add map.mapUV(g.points[v])
    g.faces.add n
    g.pieces[f.piece].brush = false
    return g.faces.high

proc clipFaces*(g: Geometry, faces: seq[int], pl: Plane, side: Side): seq[int] =
  ## The clip tool on faces: cuts them by pl ("front" = where the normal
  ## points) and keeps side's parts. Faces the plane misses stay when they're
  ## on that side, or lie flat on it, and go when not. Returns what's left of
  ## them. Pieces that lose a face stop being brushes, like cut ones.
  var kept: seq[int]
  var drop: HashSet[int]
  proc place(fi: int, isFront: bool) =
    if side == sideBoth or isFront == (side == sideFront): kept.add fi
    else:
      drop.incl fi
      g.pieces[g.faces[fi].piece].brush = false
  for fi in faces:
    if g.faces[fi].objectId != -1:
      kept.add fi
      continue
    var (ahead, behind) = (false, false)
    for v in g.faces[fi].verts:
      let d = pl.dist(g.points[v])
      if d > Eps: ahead = true
      elif d < -Eps: behind = true
    if ahead and behind:
      let made = g.cutFace(fi, pl)
      place(fi, false)
      place(made, true)
    elif ahead or behind: place(fi, ahead)
    else: kept.add fi
  var faceList: seq[Face]
  var newIndex = newSeq[int](g.faces.len)
  for i, f in g.faces:
    newIndex[i] = faceList.len
    if i notin drop: faceList.add f
  g.faces = faceList
  g.compact(keepPieces = true)
  g.bump()
  kept.mapIt(newIndex[it])

# --- joining faces on one plane ------------------------------------------------------------------

proc joinedOutline(a, b: seq[Vec3], n: Vec3): seq[Vec3] =
  ## The corners of the two convex polygons a and b (same plane, same winding)
  ## as one, or nothing unless they share part of an edge, don't overlap and
  ## make one convex polygon.
  proc pieces(poly, other: seq[Vec3]): seq[(Vec3, Vec3)] =
    ## poly's edges, cut at the corners of other that lie on them.
    for k in 0 ..< poly.len:
      let (p, q) = (poly[k], poly[(k + 1) mod poly.len])
      let d = q - p
      let len = d.length
      if len < Eps: continue
      var ts = @[0'f32, len]
      for c in other:
        let t = (c - p).dot(d) / len
        if t > Eps and t < len - Eps and ((c - p) - d * (t / len)).length < Eps: ts.add t
      ts.sort
      for i in 0 ..< ts.high:
        if ts[i + 1] - ts[i] > Eps: result.add (p + d * (ts[i] / len), p + d * (ts[i + 1] / len))
  proc area(poly: seq[Vec3]): float32 =
    var sum = vec3(0, 0, 0)
    for k in 1 ..< poly.len - 1: sum += (poly[k] - poly[0]).cross(poly[k + 1] - poly[0])
    sum.length / 2
  let (ea, eb) = (pieces(a, b), pieces(b, a))
  var next: Table[string, Vec3]
  var shared = false
  proc rest(mine, theirs: seq[(Vec3, Vec3)]): bool =
    for (p, q) in mine:
      var gone = false
      for (r, s) in theirs:
        if pkey(p) == pkey(s) and pkey(q) == pkey(r): gone = true
      if gone: shared = true
      elif pkey(p) in next: return false   # Two ways on: the polygons only touch at a corner.
      else: next[pkey(p)] = q
    true
  if not rest(ea, eb) or not rest(eb, ea) or not shared or next.len == 0: return
  # One loop, through every outline edge.
  var loop: seq[Vec3]
  let first = (if pkey(ea[0][0]) in next: ea[0][0] else: eb[0][0])
  var at = first
  for _ in 0 ..< next.len:
    if pkey(at) notin next: return
    loop.add at
    at = next[pkey(at)]
    if pkey(at) == pkey(first): break
  if pkey(at) != pkey(first) or loop.len != next.len: return
  # Corners on straight edges go; every turn has to go the same way.
  for k in 0 ..< loop.len:
    let (p, c, q) = (loop[(k + loop.len - 1) mod loop.len], loop[k], loop[(k + 1) mod loop.len])
    let turn = (c - p).normalize.cross((q - c).normalize).dot(n)
    if turn < -1e-3: return @[]
    if turn > 1e-3: result.add c
  if result.len < 3 or abs(area(result) - area(a) - area(b)) > 0.5:
    result.setLen 0

proc joinFaces*(g: Geometry, faces: seq[int]): seq[int] =
  ## Joins faces lying on one plane, facing the same way, with the same flags,
  ## script id and tint, wherever they make a convex polygon; returns the joined
  ## faces' indices, empty when none could join. Each takes the look of its
  ## largest face, whose mapping runs on across it. Corners keep their colors.
  ## Pieces that gave up a face to another piece stop being brushes: a brush is
  ## rebuilt from its planes, which would bring the face back.
  type Part = object
    pts: seq[Vec3]
    members: seq[int]
  var parts: seq[Part]
  for fi in faces:
    parts.add Part(pts: g.faces[fi].verts.mapIt(g.points[it]), members: @[fi])
  let n = g.normal(g.faces[faces[0]])
  var joined = true
  while joined:
    joined = false
    block search:
      for i in 0 ..< parts.len:
        for j in i + 1 ..< parts.len:
          let (fa, fb) = (g.faces[parts[i].members[0]], g.faces[parts[j].members[0]])
          if fa.flags != fb.flags or fa.scriptId != fb.scriptId or fa.untint != fb.untint or
             fa.light != fb.light: continue
          let pts = joinedOutline(parts[i].pts, parts[j].pts, n)
          if pts.len == 0: continue
          parts[i].pts = pts
          parts[i].members.add parts[j].members
          parts.delete j
          joined = true
          break search
  var drop: HashSet[int]
  var kept: seq[int]
  for part in parts:
    if part.members.len < 2: continue
    var base = part.members[0]
    for fi in part.members:
      if g.polyArea(g.faces[fi]) > g.polyArea(g.faces[base]): base = fi
    let map = g.uvMapOf(g.faces[base])
    var f = g.faces[base]
    let anims = part.members.anyIt(g.faces[it].hasCornerData)
    f.verts.setLen 0
    f.uvs.setLen 0
    f.colors.setLen 0
    f.anims.setLen 0
    f.lightAnims.setLen 0
    for p in part.pts:
      block corner:
        for fi in part.members:
          let src = g.faces[fi]
          for k, v in src.verts:
            if pkey(g.points[v]) == pkey(p):
              f.verts.add v
              f.uvs.add map.mapUV(p)
              f.colors.add src.colors[k]
              if anims: f.anims.add src.animAt(k)
              break corner
    g.faces[base] = f
    kept.add base
    for fi in part.members:
      if fi != base: drop.incl fi
      if g.faces[fi].piece != f.piece or part.members.anyIt(g.faces[it].piece != f.piece):
        g.pieces[g.faces[fi].piece].brush = false
  if kept.len == 0: return
  var faceList: seq[Face]
  var newIndex = newSeq[int](g.faces.len)
  for i, f in g.faces:
    newIndex[i] = faceList.len
    if i notin drop: faceList.add f
  g.faces = faceList
  g.compact(keepPieces = true)
  g.bump()
  kept.mapIt(newIndex[it])


## The map views: layout (with draggable dividers), rendering of overlays
## (objects, selection, tool feedback, grids, labels), camera navigation, the
## editing tools and their mouse and keyboard input.
##
## Input follows TrenchBroom's tool chain: a left press is a click until the
## mouse moves 2 pixels, then a drag; drags shorter than 0.1 s are dropped.
## With no modal tool active, a click selects, a drag on the selection moves
## it (Ctrl held at the press duplicates; pressed mid-drag, it puts the
## grabbed piece, object or handle on the grid, the rest moving as much), Shift+drag on a selected brush's face extrudes it (and the selection's faces on its plane),
## Ctrl+drag paints a selection, Ctrl+Shift+drag with faces selected cuts them from the nearest edge,
## and a drag anywhere else with nothing selected
## draws a new brush. Modal tools (brush, vertex/edge/face, clip, rotate,
## scale) switch the moving, extruding and drawing off while they are active.

import std/[strutils, strformat, math, tables, sets, algorithm, sequtils, times, hashes]
import silky, vmath, bumpy, pixie
import theme, ui, menutree
import levelobjects, camera, render, geometry, geomops, appstate, presets, library, objtemplates, sky, project
import screenshot
import spinextrude, extrudesub, texfilter
from inwardfaces import inwardCheck, isInward
from music import hasSoundCache
from particlesim import hasParticleCache

const
  DragThreshold = 2'f32     ## Pixels a press moves before it becomes a drag.
  MinDragTime = 0.1         ## Shorter drags are accidental and undone.
  HandleRadius = 7'f32
  RotateRingPx = 64'f32     ## Rotate tool ring radius on screen.
  GizmoArrowPx = 72'f32     ## Translation gizmo arrow length on screen.
  GizmoSquareFrom = 0.2'f32   ## Plane squares span this much of an arrow's length...
  GizmoSquareTo = 0.5'f32     ## ...along both of their axes.
  HandleCol = [247'u8, 230, 59, 255]   ## TrenchBroom's handle color (render/Colors/Handle).
  LockedEdgeCol = [33'u8, 77, 255, 255]   ## TrenchBroom's locked edges (render/Colors/Locked edges):
                                         ## objects outside the open group.
  LockedFaceTint = vec4(0.85, 0.85, 1, 1)  ## TrenchBroom's locked faces: their models.

type
  Mods* = tuple[c, s, al: bool]

proc mods*(a: App): Mods = (a.window.ctrl, a.window.shiftDown, a.window.alt)
proc none(m: Mods): bool = not (m.c or m.s or m.al)
proc only(m: Mods, c = false, s = false, al = false): bool = m.c == c and m.s == s and m.al == al

proc pm*(r, g, b: int, a = 255): ColorRGBX =
  ## Premultiplied UI color.
  rgbx(uint8(r * a div 255), uint8(g * a div 255), uint8(b * a div 255), uint8(a))

# --- layout -------------------------------------------------------------------------------

proc splitFractions(a: App): (float32, float32) =
  (clamp(if a.splitX > 0: a.splitX else: 0.55'f32, 0.1, 0.9),
   clamp(if a.splitY > 0: a.splitY else: 0.5'f32, 0.1, 0.9))

proc layoutViews*(a: App, area: Rect) =
  for i in 0 .. 3: a.views[i].rect = rect(0, 0, 0, 0)
  if a.maximized >= 0:
    a.views[a.maximized].rect = area
    return
  let (sx, sy) = a.splitFractions
  let lw = floor(area.w * sx)
  let th = floor(area.h * sy)
  let h2 = SplitW / 2
  case a.layout
  of pl1: a.views[0].rect = area
  of pl2:
    a.views[0].rect = rect(area.x, area.y, lw - h2, area.h)
    a.views[1].rect = rect(area.x + lw + h2, area.y, area.w - lw - h2, area.h)
  of pl3:
    a.views[0].rect = rect(area.x, area.y, lw - h2, area.h)
    a.views[1].rect = rect(area.x + lw + h2, area.y, area.w - lw - h2, th - h2)
    a.views[2].rect = rect(area.x + lw + h2, area.y + th + h2, area.w - lw - h2, area.h - th - h2)
  of pl4:
    a.views[0].rect = rect(area.x, area.y, lw - h2, th - h2)
    a.views[1].rect = rect(area.x + lw + h2, area.y, area.w - lw - h2, th - h2)
    a.views[2].rect = rect(area.x, area.y + th + h2, lw - h2, area.h - th - h2)
    a.views[3].rect = rect(area.x + lw + h2, area.y + th + h2, area.w - lw - h2, area.h - th - h2)

proc viewDividers*(a: App, area: Rect): seq[tuple[id: string, r: Rect, vertical: bool]] =
  ## The draggable gaps between panes. vertical: a vertical bar dragged sideways.
  if a.maximized >= 0 or a.layout == pl1: return
  let (sx, sy) = a.splitFractions
  let lw = floor(area.w * sx)
  let th = floor(area.h * sy)
  result.add ("view.x", rect(area.x + lw - SplitW / 2, area.y, SplitW, area.h), true)
  case a.layout
  of pl3: result.add ("view.y", rect(area.x + lw + SplitW / 2, area.y + th - SplitW / 2,
                                      area.w - lw - SplitW / 2, SplitW), false)
  of pl4: result.add ("view.y", rect(area.x, area.y + th - SplitW / 2, area.w, SplitW), false)
  else: discard

proc viewAt*(a: App, p: Vec2): int =
  for i in 0 .. 3:
    if a.views[i].rect.w > 1 and p.inside(a.views[i].viewBody): return i
  -1

proc is3D(a: App, vi: int): bool = a.views[vi].cam.kind == vk3D

proc toScreen(a: App, vi: int, p: Vec3): (bool, Vec2) =
  let v = a.views[vi]
  let b = v.viewBody
  let (ok, q) = v.cam.project(p, b.w, b.h)
  (ok, q + b.xy)

proc segToScreen(a: App, vi: int, p, q: Vec3): (bool, Vec2, Vec2) =
  ## A world segment to screen, cut at the 3D camera's near plane and then to
  ## its view (8 px over each side, so a thick line's ends stay hidden): the
  ## part that shows, false when none does. Its middle is the shown part's.
  let v = a.views[vi]
  let b = v.viewBody
  let (ok, p0, q0) = v.cam.projectSegment(p, q, b.w, b.h)
  if not ok: return
  let (s, e) = (p0 + b.xy, q0 + b.xy)
  # Liang–Barsky against the view, grown by 8.
  let d = e - s
  var (t0, t1) = (0'f32, 1'f32)
  for (dk, lo, hi, sk) in [(d.x, b.x - 8, b.x + b.w + 8, s.x), (d.y, b.y - 8, b.y + b.h + 8, s.y)]:
    if abs(dk) < 1e-9:
      if sk < lo or sk > hi: return
    else:
      var ta = (lo - sk) / dk
      var tb = (hi - sk) / dk
      if ta > tb: swap(ta, tb)
      t0 = max(t0, ta)
      t1 = min(t1, tb)
  if not (t0 < t1): return   # (NaN too)
  (true, s + d * t0, s + d * t1)

proc axisName(v: Vec3): string =
  if abs(v.x) > 0.5: "X" elif abs(v.y) > 0.5: "Y" else: "Z"

proc axisIndex(v: Vec3): int =
  if abs(v.x) >= abs(v.y) and abs(v.x) >= abs(v.z): 0
  elif abs(v.y) >= abs(v.z): 1
  else: 2

proc axisColor(i: int): array[4, uint8] =
  case i
  of 0: rgba(235, 80, 70)
  of 1: rgba(110, 210, 90)
  else: rgba(80, 140, 255)

proc toUi(c: array[4, uint8]): ColorRGBX = pm(c[0].int, c[1].int, c[2].int, c[3].int)

# --- picking --------------------------------------------------------------------------------

type Cand* = object
  ## Something under the mouse: an object (possibly through geometry it owns)
  ## or a geometry piece, with the face hit and its distance.
  obj*: LevelObject
  piece*: int32
  face*: int
  t*: float32
  area*: float32
  point*: Vec3


proc found*(c: Cand): bool = c.obj != nil or c.piece >= 0
proc noCand(): Cand = Cand(piece: -1, face: -1, t: Inf.float32)

proc projectedArea(a: App, vi: int, lo, hi: Vec3): float32 =
  let ax = a.views[vi].cam.kind.axes
  let d = hi - lo
  abs(d.dot(ax.right)) * abs(d.dot(ax.up))

proc candidates*(a: App, vi: int, mouse: Vec2): seq[Cand] =
  ## Everything under the mouse, nearest first (none outside a 2D view's slice).
  if a.proj == nil: return
  let r = a.pickRay(vi, mouse)
  let far = a.pickFar(vi, r)
  var byObj: Table[LevelObject, int]
  for o in a.objects:
    if not a.viewPickable(o): continue
    let decal = o.isDecal
    let (lo, hi) = if decal: a.decalBounds(o) else: o.pickBox
    let t = if decal: a.decalPickRay(o, r, thick = not a.is3D(vi)) else: o.pickRay(r, (lo, hi))
    if t >= 0 and t <= far:
      byObj[o] = result.len
      result.add Cand(obj: o, piece: -1, face: -1, t: t, area: a.projectedArea(vi, lo, hi))
  if a.geometryVisible:
    var byPiece: Table[int32, int]
    let hittable = a.facePickable(vi, r)
    # Only the faces of pieces whose bounds the ray goes through.
    let hit = a.piecesHit(r)
    var faces: seq[int]
    for pc, h in hit:
      if h: faces.add a.facesOfPiece(pc.int32)
    faces.sort()   # as the faces come: the nearest wins ties as before
    for i in faces:
      let f = a.geo.faces[i]
      if f.verts.len < 3 or not hittable(i): continue
      let p0 = a.geo.points[f.verts[0]]
      var t = Inf.float32
      for k in 1 ..< f.verts.len - 1:
        let tt = r.rayTriangle(p0, a.geo.points[f.verts[k]], a.geo.points[f.verts[k + 1]])
        if tt >= 0 and tt < t: t = tt
      if t == Inf.float32 or t > far: continue
      let owner = a.ownerOf(f.objectId)
      if owner != nil:
        if not a.pickable(owner): continue
        if owner in byObj:
          let k = byObj[owner]
          if t < result[k].t:
            result[k].t = t
            result[k].face = i
        else:
          byObj[owner] = result.len
          let (lo, hi) = owner.pickBox
          result.add Cand(obj: owner, piece: -1, face: i, t: t, area: a.projectedArea(vi, lo, hi))
      elif a.geometryEditable:
        if f.piece in byPiece:
          let k = byPiece[f.piece]
          if t < result[k].t:
            result[k].t = t
            result[k].face = i
        else:
          byPiece[f.piece] = result.len
          result.add Cand(piece: f.piece, face: i, t: t)
    # Pieces' areas (for 2D picking) from their bounds.
    if not a.is3D(vi) and byPiece.len > 0:
      var lo = newSeq[Vec3](result.len)
      var hi = newSeq[Vec3](result.len)
      for k in 0 ..< result.len:
        lo[k] = vec3(Inf.float32)
        hi[k] = vec3(-Inf.float32)
      for pc, k in byPiece:
        for fi in a.facesOfPiece(pc):
          for v in a.geo.faces[fi].verts:
            lo[k] = min(lo[k], a.geo.points[v])
            hi[k] = max(hi[k], a.geo.points[v])
      for pc, k in byPiece: result[k].area = a.projectedArea(vi, lo[k], hi[k])
  for c in result.mitems: c.point = r.origin + r.dir * c.t
  result.sort(proc(x, y: Cand): int = cmp(x.t, y.t))

proc pickOf(a: App, vi: int, cs: seq[Cand]): Cand =
  ## pick's choice among candidates cs.
  if cs.len == 0: return noCand()
  if a.is3D(vi): return cs[0]
  result = cs[0]
  for c in cs:
    if c.area < result.area - 0.01: result = c

proc pick*(a: App, vi: int, mouse: Vec2): Cand =
  ## TrenchBroom's choice: the nearest thing in 3D; in 2D the thing with the
  ## smallest area on the view plane, so occluded objects stay clickable.
  a.pickOf(vi, a.candidates(vi, mouse))

proc faceUnder*(a: App, vi: int, mouse: Vec2, locked = false): (int, Vec3) =
  ## Frontmost editable geometry face under the mouse (faces, not objects).
  ## locked: any visible face, locked ones too (outside the open group, or on
  ## a locked Geometry layer), for the clip tool, as in TrenchBroom.
  result = (-1, vec3(0, 0, 0))
  if not (if locked: a.geometryVisible else: a.geometryEditable): return
  let r = a.pickRay(vi, mouse)
  let (fi, t) = a.geo.pickFace(r, a.facePickable(vi, r, locked))
  if fi >= 0 and t <= a.pickFar(vi, r): result = (fi, r.origin + r.dir * t)

proc isSelected(a: App, c: Cand): bool =
  if c.obj != nil: c.obj.selected else: c.piece in a.selPieces

proc selectedUnder(a: App, vi: int, mouse: Vec2): Cand =
  ## What a drag moves: the picked thing if it's selected, else the nearest
  ## selected thing under the mouse, even behind or inside something else
  ## (TrenchBroom's move tool takes the first selected hit).
  let cs = a.candidates(vi, mouse)
  let p = a.pickOf(vi, cs)
  if p.found and a.isSelected(p): return p
  for c in cs:
    if a.isSelected(c): return c
  noCand()

var hoverMemo: tuple[frame, view: int, mouse: Vec2, found: bool]

proc hoveringSelection(a: App, vi: int): bool =
  ## Whether the mouse is over something selected in view vi, for the
  ## overlays (worked out once a frame: both ask). Not while the camera
  ## moves: flying, orbiting or panning isn't hovering.
  if a.drag.kind in {dkLook, dkOrbit, dkPan}: return false
  let m = a.ui.mouse
  if hoverMemo.frame == a.frameNo and hoverMemo.view == vi and hoverMemo.mouse == m:
    return hoverMemo.found
  let found = a.selectedUnder(vi, m).found
  hoverMemo = (a.frameNo, vi, m, found)
  found

# --- selection helpers ------------------------------------------------------------------------

proc selectCand(a: App, c: Cand, on = true) =
  # A thing in a closed group selects the outermost closed group (TrenchBroom's
  # findOutermostClosedGroupOrNode).
  let gid = if c.obj != nil: a.objGroup(c.obj) elif c.piece >= 0: a.pieceGroup(c.piece) else: 0'i32
  let unit = a.unitOf(gid)
  if unit != 0:
    a.selectGroup(unit, on)
    return
  if c.obj != nil: c.obj.selected = on
  elif c.piece >= 0:
    if on: a.selPieces.incl c.piece else: a.selPieces.excl c.piece

proc hasNodeSelection*(a: App): bool = a.selPieces.len > 0 or a.selection.len > 0

proc convertToFaces(a: App) =
  ## Selected pieces become their faces (objects are dropped).
  if a.geo != nil:
    for i, f in a.geo.faces:
      if f.piece in a.selPieces: a.selFaces.incl i
  a.selPieces.clear()
  for o in a.objects: o.selected = false

proc worldPieces(a: App): HashSet[int32] =
  if a.geo == nil: return
  for f in a.geo.faces:
    if f.objectId == -1 and not a.geo.pieces[f.piece].hidden and not a.pieceLocked(f.piece):
      result.incl f.piece

proc updateLastSelection*(a: App) =
  ## New brushes in 2D views take their depth from the latest selection.
  let (ok, lo, hi) = a.selectionBounds
  if ok: a.lastSel = (true, lo, hi)

proc referenceBounds*(a: App): (Vec3, Vec3) =
  if a.lastSel.ok: (a.lastSel.lo, a.lastSel.hi)
  else: (vec3(a.focus2D.x, 0, a.focus2D.z), vec3(a.focus2D.x, a.brushHeight.float32, a.focus2D.z))

proc onReference*(a: App, vi: int, o: LevelObject, p, refLo, refHi: Vec3): Vec3 =
  ## p moved along 2D view vi's depth to where object o, put there, sits on
  ## the far side of the box refLo..refHi (the latest selection: its bottom in
  ## the Top view) with its own box flush against it, as TrenchBroom's
  ## CreateEntityTool places a point entity in a 2D view. The depth isn't
  ## snapped, as there, so objects placed one after another stay level. When
  ## the view's slice would hide all of it, into the slice.
  let k = a.views[vi].cam.kind
  if k == vk3D: return p
  let t = k.axes.toViewer
  let (lo, hi) = o.pickBox
  let farOff = min(k.depth(lo), k.depth(hi)) - k.depth(o.pos)
  let far = min(k.depth(refLo), k.depth(refHi))
  result = p - t * (k.depth(p) - (far - farOff))
  let d = result - o.pos
  result = result + a.intoSlice(vi, lo + d, hi + d)

proc referenceBounds(a: App, vi: int): (Vec3, Vec3) =
  ## The depth a brush drawn in 2D view vi takes: referenceBounds, moved
  ## into the view's slice when that would hide all of it.
  let (lo, hi) = a.referenceBounds
  let d = a.intoSlice(vi, lo, hi)
  (lo + d, hi + d)

# --- handles (vertex / edge / face tools) ---------------------------------------------------

type Handle* = object
  id*: string
  pos*: Vec3
  corners*: seq[Vec3]    ## Positions the handle moves.

proc handleId(tool: Tool, corners: seq[Vec3]): string =
  case tool
  of toolVertex: "v" & pkey(corners[0])
  of toolEdge:
    let (k1, k2) = (pkey(corners[0]), pkey(corners[1]))
    "e" & min(k1, k2) & "|" & max(k1, k2)
  else:
    var ks = corners.mapIt(pkey(it))
    ks.sort
    "f" & ks.join("|")

var handleCache: tuple[frame, version, sel: int, tool: Tool, hs: seq[Handle]]

proc handles*(a: App): seq[Handle] =
  ## Handles of the selected pieces (and faces). Corners at the same position
  ## share one handle, so pieces that touch are edited together.
  if a.geo == nil or a.tool notin {toolVertex, toolEdge, toolFace}: return
  let selKey = a.selPieces.len * 100003 + a.selFaces.len
  if handleCache.frame == a.frameNo and handleCache.version == a.geo.version and
     handleCache.sel == selKey and handleCache.tool == a.tool:
    return handleCache.hs
  var seen: HashSet[string]
  for fi in a.selectedFaceSet:
    let f = a.geo.faces[fi]
    let ps = f.verts.mapIt(a.geo.points[it])
    case a.tool
    of toolVertex:
      for p in ps:
        let id = handleId(toolVertex, @[p])
        if id notin seen:
          seen.incl id
          result.add Handle(id: id, pos: p, corners: @[p])
    of toolEdge:
      for k in 0 ..< ps.len:
        let c = @[ps[k], ps[(k + 1) mod ps.len]]
        let id = handleId(toolEdge, c)
        if id notin seen:
          seen.incl id
          result.add Handle(id: id, pos: (c[0] + c[1]) / 2, corners: c)
    else:
      let id = handleId(toolFace, ps)
      if id notin seen:
        seen.incl id
        var c = vec3(0, 0, 0)
        for p in ps: c += p
        result.add Handle(id: id, pos: c / ps.len.float32, corners: ps)
  handleCache = (a.frameNo, a.geo.version, selKey, a.tool, result)

proc handleSliced(a: App, vi: int, h: Handle): bool =
  ## All of what handle h moves (its corner, edge or face) lies outside view
  ## vi's slice: hidden there, as the view cuts the rest of a brush.
  if h.corners.len == 0 or not a.isSliced(vi): return false
  var (lo, hi) = (h.corners[0], h.corners[0])
  for c in h.corners:
    lo = min(lo, c)
    hi = max(hi, c)
  a.slicedBox(vi, lo, hi)

proc handleAt*(a: App, vi: int, mouse: Vec2): string =
  ## The handle under the mouse; none a 2D view's slice hides.
  var best = HandleRadius
  for h in a.handles:
    if a.handleSliced(vi, h): continue
    let (ok, p) = a.toScreen(vi, h.pos)
    if not ok: continue
    let d = (p - mouse).length
    if d < best:
      best = d
      result = h.id

proc handleById(a: App, id: string): Handle =
  for h in a.handles:
    if h.id == id: return h

proc selectedCornerKeys*(a: App): HashSet[string] =
  for h in a.handles:
    if h.id in a.selHandles:
      for c in h.corners: result.incl pkey(c)

proc pointsAtKeys(a: App, faces: HashSet[int], keys: HashSet[string]): HashSet[int32] =
  for fi in faces:
    for v in a.geo.faces[fi].verts:
      if pkey(a.geo.points[v]) in keys: result.incl v

# --- tool geometry: clip plane, rotate and scale handles ---------------------------------------

proc colinear(p, q, r: Vec3): bool =
  let (u, v) = (q - p, r - p)
  u.cross(v).length <= 1e-4 * max(u.length * v.length, 1e-6)

proc clipHelpVector(a: App): Vec3 =
  ## TrenchBroom's PointClipStrategy::computeHelpVector: the axis most of the
  ## points' help vectors run along; a tie goes to the vertical axis, else to X.
  ## Counted in TrenchBroom's axis order (its Z is Catwalk's Y).
  const tbOrder = [0, 2, 1]
  var counts: array[6, int]
  for p in a.clipPoints:
    for h in p.help:
      let k = axisIndex(h)
      let t = tbOrder.find(k)
      inc counts[if h[k] > 0: t else: t + 3]
  var first = 0
  for i in 1 .. 5:
    if counts[i] > counts[first]: first = i
  var next = -1
  for i in first + 1 .. 5:
    if next < 0 or counts[i] > counts[next]: next = i
  if next < 0 or counts[first] > counts[next]: result[tbOrder[first mod 3]] = 1
  elif first mod 3 == 2 or next mod 3 == 2: result = vec3(0, 1, 0)
  else: result = vec3(1, 0, 0)

proc clipThirdPoint(a: App): (bool, Vec3) =
  ## With two points, the plane's third: 128 units from the second along the
  ## help vector, so the cut runs straight along a face's or view's axis.
  if a.clipPoints.len != 2: return
  let p = a.clipPoints[1].pos + a.clipHelpVector * 128
  if colinear(a.clipPoints[0].pos, a.clipPoints[1].pos, p): return
  (true, p)

proc rawClipPlane(a: App): (bool, Plane, seq[Vec3]) =
  ## The plane the points or the double-clicked face give, before the Lock
  ## tilt toggles, and the corners (or points) it was made from.
  if a.clipFace.len >= 3:
    var n = vec3(0, 0, 0)
    var c = vec3(0, 0, 0)
    for i, p in a.clipFace:
      let q = a.clipFace[(i + 1) mod a.clipFace.len]
      n.x += (p.y - q.y) * (p.z + q.z)
      n.y += (p.z - q.z) * (p.x + q.x)
      n.z += (p.x - q.x) * (p.y + q.y)
      c += p
    if n.length < 1e-6: return
    return (true, plane(-n.normalize, c / a.clipFace.len.float32), a.clipFace)
  var pts: seq[Vec3]
  for p in a.clipPoints: pts.add p.pos
  let given = pts
  let (ok3, p3) = a.clipThirdPoint
  if ok3: pts.add p3
  if pts.len < 3: return
  let n = (pts[1] - pts[0]).cross(pts[2] - pts[0])
  if n.length < 1e-6: return
  (true, plane(n.normalize, pts[0]), given)

proc clipLockedNormal(a: App, n: Vec3): (bool, Vec3) =
  ## n with its part along each Lock tilt axis dropped.
  var m = n
  for k in 0 .. 2:
    if a.clipAxisLock[k]: m[k] = 0
  if m.length < 1e-4: return
  (true, m.normalize)

proc clipEndWay(m: Vec3): Vec3 =
  ## The way from the start edge to the end edge: the straightened normal,
  ## turned so its largest part is positive (start = the lower X, Y or Z end),
  ## whichever side Keep front is on.
  let k = axisIndex(m)
  if m[k] < 0: -m else: m

proc clipPivot(a: App, m: Vec3, pts: seq[Vec3]): int =
  ## The corner (or point) the straightened cut goes through: the farthest
  ## toward the start or the end edge, so the whole face lies on one side.
  let w = clipEndWay(m)
  result = 0
  for i, p in pts:
    let (d, best) = (w.dot(p), w.dot(pts[result]))
    if (a.clipAtEnd and d > best) or (not a.clipAtEnd and d < best): result = i

proc clipPlane*(a: App): (bool, Plane) =
  ## The plane to cut along. Its normal points to what Keep front keeps:
  ## TrenchBroom's front brushes, which lie behind its clip face (for a
  ## double-clicked face, behind that face). The Lock tilt X/Y/Z toggles drop
  ## the normal's part along each toggled world axis, so the cut runs
  ## parallel to it (Y alone = an upright cut, X and Z = a level one), through
  ## the start or end edge of the face or points (clipEndWay).
  let (ok, pl, pts) = a.rawClipPlane
  if not ok: return
  if not a.clipAxisLock.anyIt(it): return (true, pl)
  let (okm, m) = a.clipLockedNormal(pl.n)
  if not okm: return
  (true, plane(m, pts[a.clipPivot(m, pts)]))

proc clipPivotEdge*(a: App): (bool, Vec3, Vec3) =
  ## With Lock tilt on, the edge the straightened cut goes through, to draw:
  ## the face's edge farthest toward the chosen end (a lone point for points).
  if not a.clipAxisLock.anyIt(it): return
  let (ok, pl, pts) = a.rawClipPlane
  if not ok: return
  let (okm, m) = a.clipLockedNormal(pl.n)
  if not okm: return
  let k = a.clipPivot(m, pts)
  if a.clipFace.len < 3: return (true, pts[k], pts[k])
  # Of the pivot corner's two edges, the one that runs least toward the other
  # end, i.e. along the end itself.
  let w = clipEndWay(m)
  let (prev, next) = (pts[(k + pts.len - 1) mod pts.len], pts[(k + 1) mod pts.len])
  let o = if abs(w.dot(prev - pts[k])) <= abs(w.dot(next - pts[k])): prev else: next
  (true, pts[k], o)

proc clipLockedFlat*(a: App): bool =
  ## There is a plane, but the toggles leave nothing of it: its normal runs
  ## only along toggled axes (a level face with Y on).
  a.rawClipPlane[0] and not a.clipPlane[0]

proc resetClip*(a: App) =
  a.clipPoints.setLen 0
  a.clipFace.setLen 0

proc resetRotateCenter*(a: App) =
  let (ok, c) = a.selectionCenter
  if ok: a.rotCenter = c
  a.rotCenterText = &"{a.rotCenter.x:g} {a.rotCenter.y:g} {a.rotCenter.z:g}"

proc gizmoAxes*(a: App): array[3, Vec3] =
  ## The axes the translation gizmo and the rotate rings use: the world's, or
  ## with local axes on, the first selected object's own (geometry has none).
  result = [vec3(1, 0, 0), vec3(0, 1, 0), vec3(0, 0, 1)]
  if not a.gizmoLocal: return
  let sel = a.selection
  if sel.len == 0: return
  let m = objectMatrix(vec3(0, 0, 0), sel[0].rot)
  for k in 0 .. 2: result[k] = (m * result[k]).normalize

proc ringRadius(a: App, vi: int): float32 =
  ## World radius of the rotate ring so it is RotateRingPx on screen.
  let cam = a.views[vi].cam
  if cam.kind != vk3D: return RotateRingPx / max(cam.zoom, 1e-4)
  let b = a.views[vi].viewBody
  let d = max((a.rotCenter - cam.pos).dot(cam.forward), 1)
  RotateRingPx * 2 * d * tan(cam.fovY / 2) / max(b.h, 1)

proc ringPoints(a: App, vi: int, axis: int): seq[Vec3] =
  let r = a.ringRadius(vi)
  let axes = a.gizmoAxes
  let (u, v) = (axes[(axis + 1) mod 3], axes[(axis + 2) mod 3])
  for k in 0 .. 64:
    let t = k.float32 / 64 * 2 * PI
    result.add a.rotCenter + (u * cos(t) + v * sin(t)) * r

proc segDist(p, a, b: Vec2): float32 =
  let d = b - a
  let l2 = d.dot(d)
  if l2 < 1e-6: return (p - a).length
  let t = clamp((p - a).dot(d) / l2, 0, 1)
  (p - (a + d * t)).length

proc rotateHandleAt(a: App, vi: int, m: Vec2): string =
  ## "center", "ring0".."ring2" or "". None where a slice hides the whole selection.
  if a.selectionSliced(vi): return
  let (ok, c) = a.toScreen(vi, a.rotCenter)
  if not ok: return
  if (m - c).length < 8: return "center"
  let cam = a.views[vi].cam
  if cam.kind != vk3D:
    if abs((m - c).length - RotateRingPx) < 6: return "ring" & $axisIndex(cam.kind.axes.toViewer)
    return
  var best = 6'f32
  for axis in 0 .. 2:
    let pts = a.ringPoints(vi, axis)
    for k in 0 ..< pts.len - 1:
      let (ok1, p1) = a.toScreen(vi, pts[k])
      let (ok2, p2) = a.toScreen(vi, pts[k + 1])
      if ok1 and ok2:
        let d = segDist(m, p1, p2)
        if d < best:
          best = d
          result = "ring" & $axis

proc scaleHandles(a: App, vi: int): seq[tuple[sides: Vec3, pos: Vec3]] =
  ## Corners, edge middles and side middles of the selection bounds. 2D views
  ## only get the ones on their view plane; none where a slice hides it all.
  let (ok, lo, hi) = a.selectionBounds
  if not ok or a.slicedBox(vi, lo, hi): return
  let c = (lo + hi) / 2
  let half = (hi - lo) / 2
  let cam = a.views[vi].cam
  let depth = if cam.kind == vk3D: -1 else: axisIndex(cam.kind.axes.toViewer)
  for x in -1 .. 1:
    for y in -1 .. 1:
      for z in -1 .. 1:
        let s = vec3(x.float32, y.float32, z.float32)
        if s == vec3(0, 0, 0): continue
        if depth >= 0 and s[depth] != 0: continue
        result.add (s, c + vec3(s.x * half.x, s.y * half.y, s.z * half.z))

proc scaleHandleAt(a: App, vi: int, m: Vec2): (bool, Vec3) =
  var best = 8'f32
  for (s, p) in a.scaleHandles(vi):
    let (ok, q) = a.toScreen(vi, p)
    if not ok: continue
    let d = (q - m).length
    if d < best:
      best = d
      result = (true, s)
  if result[0] or a.is3D(vi): return
  # 2D: anywhere along a side of the box works too.
  let (ok, lo, hi) = a.selectionBounds
  if not ok or a.slicedBox(vi, lo, hi): return
  let ax = a.views[vi].cam.kind.axes
  let (r, u) = (axisIndex(ax.right), axisIndex(ax.up))
  let (o1, p1) = a.toScreen(vi, lo)
  let (o2, p2) = a.toScreen(vi, hi)
  if not (o1 and o2): return
  let (x0, x1) = (min(p1.x, p2.x), max(p1.x, p2.x))
  let (y0, y1) = (min(p1.y, p2.y), max(p1.y, p2.y))
  if m.y >= y0 and m.y <= y1:
    if abs(m.x - x0) < 5: (result[0], result[1][r]) = (true, (if p1.x < p2.x: -1'f32 else: 1'f32))
    elif abs(m.x - x1) < 5: (result[0], result[1][r]) = (true, (if p1.x < p2.x: 1'f32 else: -1'f32))
  if m.x >= x0 and m.x <= x1:
    if abs(m.y - y0) < 5: (result[0], result[1][u]) = (true, (if p1.y < p2.y: -1'f32 else: 1'f32))
    elif abs(m.y - y1) < 5: (result[0], result[1][u]) = (true, (if p1.y < p2.y: 1'f32 else: -1'f32))

# --- translation gizmo ---------------------------------------------------------------------------
# Selected entities get X/Y/Z arrows (with no modal tool). Dragging one moves
# the selection along that axis only: the world's, or the object's own with
# local axes on (gizmoAxes).

proc gizmoShown*(a: App): bool =
  a.tool == toolSelect and a.selection.len > 0 and
    a.drag.kind in {dkNone, dkGizmo, dkMove, dkLook, dkOrbit, dkPan, dkIgnore}

proc gizmoCenter*(a: App): Vec3 =
  ## Middle of the selected entities' boxes.
  let sel = a.selection
  for o in sel:
    let (lo, hi) = o.pickBox
    result += (lo + hi) / 2
  if sel.len > 0: result = result / sel.len.float32

proc gizmoLength(a: App, vi: int, c: Vec3): float32 =
  ## World length of an arrow so it is GizmoArrowPx on screen.
  let cam = a.views[vi].cam
  if cam.kind != vk3D: return GizmoArrowPx / max(cam.zoom, 1e-4)
  let b = a.views[vi].viewBody
  let d = max((c - cam.pos).dot(cam.forward), 1)
  GizmoArrowPx * 2 * d * tan(cam.fovY / 2) / max(b.h, 1)

proc gizmoArrows(a: App, vi: int): seq[tuple[axis: int, base, tip: Vec2]] =
  ## The arrows on screen. One pointing (nearly) at the viewer is left out;
  ## all of them where a slice hides the whole selection.
  if a.selectionSliced(vi): return
  let c = a.gizmoCenter
  let (ok, p) = a.toScreen(vi, c)
  if not ok: return
  let l = a.gizmoLength(vi, c)
  let axes = a.gizmoAxes
  for axis in 0 .. 2:
    let (ok2, q) = a.toScreen(vi, c + axes[axis] * l)
    if ok2 and (q - p).length > GizmoArrowPx * 0.2: result.add (axis, p, q)

proc gizmoSquares(a: App, vi: int): seq[tuple[normal: int, quad: array[4, Vec2]]] =
  ## The squares between each pair of arrows, by the axis their plane faces.
  ## One seen (nearly) edge-on is left out; all where a slice hides the selection.
  if a.selectionSliced(vi): return
  let c = a.gizmoCenter
  let l = a.gizmoLength(vi, c)
  let axes = a.gizmoAxes
  for n in 0 .. 2:
    let (u, v) = (axes[(n + 1) mod 3], axes[(n + 2) mod 3])
    let (s0, s1) = (l * GizmoSquareFrom, l * GizmoSquareTo)
    var quad: array[4, Vec2]
    var ok = true
    for k, (du, dv) in [(s0, s0), (s1, s0), (s1, s1), (s0, s1)]:
      let (okk, q) = a.toScreen(vi, c + u * du + v * dv)
      ok = ok and okk
      quad[k] = q
    if not ok: continue
    let d1 = quad[2] - quad[0]
    let d2 = quad[3] - quad[1]
    let area = abs(d1.x * d2.y - d1.y * d2.x) / 2
    let side = (s1 - s0) / l * GizmoArrowPx
    if area > side * side * 0.15: result.add (n, quad)

proc insideQuad(m: Vec2, q: array[4, Vec2]): bool =
  var pos, neg = false
  for k in 0 .. 3:
    let e = q[(k + 1) mod 4] - q[k]
    let cr = e.x * (m.y - q[k].y) - e.y * (m.x - q[k].x)
    if cr > 0: pos = true
    if cr < 0: neg = true
  not (pos and neg)

proc gizmoAt(a: App, vi: int, m: Vec2): string =
  ## "axis0".."axis2" (an arrow), "plane0".."plane2" (a square, by its
  ## plane's normal axis) or "".
  if not a.gizmoShown: return
  for (n, quad) in a.gizmoSquares(vi):
    if m.insideQuad(quad): return "plane" & $n
  var best = 7'f32
  for (axis, p, q) in a.gizmoArrows(vi):
    let d = segDist(m, p + (q - p) * 0.15, q)
    if d < best:
      best = d
      result = "axis" & $axis

proc alongAxis(r: Ray, origin, e: Vec3): (bool, float32) =
  ## Where the line origin + e*s comes closest to the ray, as s.
  let w0 = origin - r.origin
  let b = e.dot(r.dir)
  let denom = 1 - b * b
  if denom < 1e-6: return (false, 0)
  (true, (b * r.dir.dot(w0) - e.dot(w0)) / denom)

# --- furniture scale gizmo -----------------------------------------------------------------------
# The Scale tool on furniture alone: a handle along each of the (first) object's
# own axes, with a box for a head, and a square in the middle. Dragging a handle
# scales along that axis (Shift: all three), the square all three. Each object
# scales about its own position (setScale).

const
  ScaleSnap = 0.05'f32   ## Scale steps while snapping to the grid.

proc objScaleShown*(a: App): bool =
  ## Whether the Scale tool shows the furniture scale gizmo instead of the
  ## bounds' handles: only objects that scale are selected.
  if a.tool != toolScale or a.selPieces.len > 0 or a.selFaces.len > 0: return false
  if a.drag.kind notin {dkNone, dkScaleObj, dkLook, dkOrbit, dkPan, dkIgnore}: return false
  let sel = a.selection
  sel.len > 0 and sel.allIt(it.canScale)

proc objScaleCenter(a: App): Vec3 =
  let sel = a.selection
  for o in sel: result += o.pos
  if sel.len > 0: result = result / sel.len.float32

proc objScaleAxes(a: App): array[3, Vec3] =
  ## The first selected object's own X, Y and Z in the world. Furniture can't
  ## shear, so this gizmo stays on them whether the gizmo axes are world or local.
  let sel = a.selection
  let m = objectMatrix(vec3(0, 0, 0), if sel.len > 0: sel[0].rot else: vec3(0, 0, 0))
  for k in 0 .. 2:
    var e = vec3(0, 0, 0)
    e[k] = 1
    result[k] = (m * e).normalize

proc objScaleHandles(a: App, vi: int): seq[tuple[axis: int, base, tip: Vec2]] =
  ## The handles on screen; one pointing (nearly) at the viewer is left out,
  ## all of them where a slice hides the whole selection.
  if a.selectionSliced(vi): return
  let c = a.objScaleCenter
  let (ok, p) = a.toScreen(vi, c)
  if not ok: return
  let l = a.gizmoLength(vi, c)
  let axes = a.objScaleAxes
  for k in 0 .. 2:
    let (ok2, q) = a.toScreen(vi, c + axes[k] * l)
    if ok2 and (q - p).length > GizmoArrowPx * 0.2: result.add (k, p, q)

proc objScaleAt(a: App, vi: int, m: Vec2): string =
  ## "scale0".."scale2" (a handle), "scaleAll" (the middle square) or "".
  if not a.objScaleShown or a.selectionSliced(vi): return
  let (ok, c) = a.toScreen(vi, a.objScaleCenter)
  if ok and abs(m.x - c.x) <= 8 and abs(m.y - c.y) <= 8: return "scaleAll"
  var best = 8'f32
  for (axis, p, q) in a.objScaleHandles(vi):
    let d = min(segDist(m, p + (q - p) * 0.2, q), (m - q).length)
    if d < best:
      best = d
      result = "scale" & $axis

# --- volume handles -------------------------------------------------------------------------------
# A selected sound's Box or trigger volume gets a handle in the middle of each
# face, like the face tool's. Dragging one moves that face along its axis.

proc boxHandles(a: App, vi: int): seq[tuple[obj: LevelObject, face: int, pos: Vec3]] =
  ## face = axis * 2 + 0 (the Min side) or 1 (the Max side), in the volume's
  ## own axes. 2D views leave out the two faces they see head-on, and a
  ## volume their slice hides all of.
  if a.tool != toolSelect: return
  let cam = a.views[vi].cam
  var toViewer = vec3(0, 0, 0)
  if cam.kind != vk3D: toViewer[axisIndex(cam.kind.axes.toViewer)] = 1
  for o in a.selection:
    if o.tag notin ["SNDG", "TRGV"] or not a.visible(o): continue
    let (has, lo, hi) = o.volumeRange
    if not has: continue
    let turn = o.volumeTurn
    if a.isSliced(vi):
      var (wlo, whi) = (vec3(Inf.float32), vec3(-Inf.float32))
      for k in 0 .. 7:
        let w = o.pos + turn * vec3(if (k and 1) == 0: lo.x else: hi.x, if (k and 2) == 0: lo.y else: hi.y,
                                    if (k and 4) == 0: lo.z else: hi.z)
        wlo = min(wlo, w)
        whi = max(whi, w)
      if a.slicedBox(vi, wlo, whi): continue
    let c = (lo + hi) / 2
    for f in 0 .. 5:
      let ax = f div 2
      var e = vec3(0, 0, 0)
      e[ax] = 1
      if abs((turn * e).dot(toViewer)) > 0.999: continue
      var p = c
      p[ax] = if f mod 2 == 0: lo[ax] else: hi[ax]
      result.add (o, f, o.pos + turn * p)

proc keepVolumeRatio(a: App, o: LevelObject, start: (Vec3, Vec3), lo, hi: var Vec3) =
  ## A volume resized by its handles, with its field's ratio locked (the
  ## Entity tab's lock): a trigger volume's Size keeps its proportions, the
  ## other sides growing about their middle; a sound's Box Min or Max scales
  ## as a whole when one of its values changed. The axis that changed most leads.
  let (lo0, hi0) = start
  proc lead(a0, a1: Vec3, rel: bool): int =
    result = -1
    var best = 1e-6'f32
    for k in 0 .. 2:
      let d = if rel: (if abs(a0[k]) > 1e-6: abs(a1[k] / a0[k] - 1) else: 0'f32) else: abs(a1[k] - a0[k])
      if d > best: (best, result) = (d, k)
  case o.tag
  of "TRGV":
    if not a.ratioLocked("TRGV OSD/Size"): return
    let (s0, s1) = (hi0 - lo0, hi - lo)
    let k = lead(s0, s1, true)
    if k < 0: return
    let s = keepRatio(s0, k, s1[k], 0, 100000)
    for j in 0 .. 2:
      if j == k: continue
      let c = (lo0[j] + hi0[j]) / 2
      (lo[j], hi[j]) = (c - s[j] / 2, c + s[j] / 2)
  of "SNDG":
    if a.ratioLocked("SNDG OSD/Box/Min"):
      let k = lead(lo0, lo, false)
      if k >= 0: lo = keepRatio(lo0, k, lo[k], -100000, 100000)
    if a.ratioLocked("SNDG OSD/Box/Max"):
      let k = lead(hi0, hi, false)
      if k >= 0: hi = keepRatio(hi0, k, hi[k], -100000, 100000)
  else: discard

proc boxHandleAt(a: App, vi: int, m: Vec2): int =
  ## Index into boxHandles of the handle under the mouse, or -1.
  result = -1
  var best = HandleRadius
  for k, h in a.boxHandles(vi):
    let (ok, q) = a.toScreen(vi, h.pos)
    if not ok: continue
    let d = (q - m).length
    if d < best:
      best = d
      result = k

proc pruneBoxFaces(a: App) =
  ## Drops selected face handles whose object isn't selected and shown any more.
  a.selBoxFaces.keepItIf(it.obj.selected and a.visible(it.obj))

proc boxFaceSelected(a: App, o: LevelObject, f: int): bool = (obj: o, face: f) in a.selBoxFaces

# --- rectangle selection --------------------------------------------------------------------------
# With entities selected, a drag from empty space (or from something not
# selected) draws a rectangle, like the vertex tool's lasso. Whichever it
# touches first, volume face handles or entities, is what it selects.

proc selRect(a: App, m: Vec2): Rect =
  let b = a.views[a.drag.view].viewBody
  let p0 = a.drag.startMouse
  let lo = max(vec2(min(p0.x, m.x), min(p0.y, m.y)), b.xy)
  let hi = min(vec2(max(p0.x, m.x), max(p0.y, m.y)), b.xy + b.wh)
  rect(lo.x, lo.y, max(hi.x - lo.x, 0), max(hi.y - lo.y, 0))

proc rectBoxFaces(a: App, r: Rect): seq[tuple[obj: LevelObject, face: int]] =
  for (o, f, p) in a.boxHandles(a.drag.view):
    let (ok, q) = a.toScreen(a.drag.view, p)
    if ok and q.inside(r): result.add (o, f)

proc rectObjects(a: App, r: Rect): seq[LevelObject] =
  ## Entities whose pick box, on screen, overlaps r (not those wholly in
  ## front of the view's slice).
  for o in a.objects:
    if not a.viewPickable(o): continue
    let (lo, hi) = if o.isDecal: a.decalBounds(o) else: o.pickBox
    if a.slicedBox(a.drag.view, lo, hi): continue
    var (slo, shi) = (vec2(Inf.float32), vec2(-Inf.float32))
    var any = false
    for k in 0 .. 7:
      let c = vec3(if (k and 1) == 0: lo.x else: hi.x, if (k and 2) == 0: lo.y else: hi.y,
                   if (k and 4) == 0: lo.z else: hi.z)
      let (ok, q) = a.toScreen(a.drag.view, c)
      if not ok: continue
      any = true
      slo = min(slo, q)
      shi = max(shi, q)
    if any and slo.x <= r.x + r.w and shi.x >= r.x and slo.y <= r.y + r.h and shi.y >= r.y:
      result.add o

# --- extrusion targets ---------------------------------------------------------------------------

proc raySegClosest(r: Ray, p, q: Vec3): (float32, Vec3, Vec3) =
  ## Shortest distance between the ray and the segment p..q (world units), with
  ## the ray's point and the segment's point that are that far apart.
  let d = q - p
  let w0 = p - r.origin
  let (aa, b, dd, e) = (d.dot(d), d.dot(r.dir), d.dot(w0), r.dir.dot(w0))
  let denom = aa - b * b
  var s = if aa < 1e-9 or denom < 1e-9: 0'f32 else: clamp((b * e - dd) / denom, 0, 1)
  var t = e + s * b
  if t < 0:
    t = 0
    s = if aa < 1e-9: 0'f32 else: clamp(-dd / aa, 0, 1)
  let (onRay, onSeg) = (r.origin + r.dir * t, p + d * s)
  ((onSeg - onRay).length, onRay, onSeg)

type ExtrudePick* = object
  ## What a Shift+drag on a selected piece grabs (TrenchBroom's ExtrudeHitData):
  ## the face it moves, the point on the mouse ray it starts from, and how the
  ## mouse ray picks the drag distance from there. line: the point on the line
  ## through it along the face's normal nearest the ray (a face under the mouse
  ## in 3D); else where the ray meets the plane through it with normal plane,
  ## measured along the face's normal (a horizon edge: the face in front of the
  ## edge in 3D, the view direction in 2D).
  face*: int
  point*: Vec3
  line*: bool
  plane*: Vec3

proc extrudePickAt*(a: App, vi: int, m: Vec2): ExtrudePick =
  ## The selected piece's face Shift+drag would move: the one under the mouse,
  ## else the hidden face behind the horizon edge nearest the mouse ray, however
  ## far (TrenchBroom's ExtrudeTool). A horizon edge joins a face seen from the
  ## front and one that isn't; in 2D views, where the mouse is over the selection,
  ## only an edge within a few pixels counts, as the mouse there moves the piece.
  ## Nothing outside a 2D view's slice counts.
  result.face = -1
  if a.geo == nil or a.selPieces.len == 0: return
  let cam = a.views[vi].cam
  let r = a.pickRay(vi, m)
  let far = a.pickFar(vi, r)
  var cands: seq[int]
  for i, f in a.geo.faces:
    if f.piece in a.selPieces and f.objectId == -1 and f.verts.len >= 3: cands.add i
  if cands.len == 0 or cands.len > 4000: return
  var over = false
  var bestT = Inf.float32
  for fi in cands:
    let f = a.geo.faces[fi]
    let p0 = a.geo.points[f.verts[0]]
    for k in 1 ..< f.verts.len - 1:
      let t = r.rayTriangle(p0, a.geo.points[f.verts[k]], a.geo.points[f.verts[k + 1]])
      if t >= 0 and t <= far and t < bestT:
        bestT = t
        result.face = fi
  if result.face >= 0:
    if cam.kind == vk3D:
      result.point = r.origin + r.dir * bestT
      result.line = true
      return
    over = true
    result.face = -1
  # Each piece's edges with the faces on them (matched by position: faces may not share points).
  var edges: Table[(int32, string, string), seq[int]]
  var ends: Table[(int32, string, string), (Vec3, Vec3)]
  for fi in cands:
    let f = a.geo.faces[fi]
    for k in 0 ..< f.verts.len:
      let (p, q) = (a.geo.points[f.verts[k]], a.geo.points[f.verts[(k + 1) mod f.verts.len]])
      let (kp, kq) = (pkey(p), pkey(q))
      if kp == kq: continue
      let key = if kp < kq: (f.piece, kp, kq) else: (f.piece, kq, kp)
      edges.mgetOrPut(key, @[]).add fi
      ends[key] = (p, q)
  var dots: Table[int, float32]
  for fi in cands: dots[fi] = a.geo.normal(a.geo.faces[fi]).dot(r.dir)
  var best = Inf.float32
  for key, fs in edges:
    # The face to drag: the hidden one of a horizon pair, or, at an edge only one
    # face has, that face when it isn't seen from the front. ref: the pair's
    # other face, seen from the front.
    var (drag, refFace) = (-1, -1)
    if fs.len == 1:
      let dt = dots[fs[0]]
      if (cam.kind == vk3D and dt >= 0) or (cam.kind != vk3D and abs(dt) < 0.9): drag = fs[0]
    else:
      for i in 0 ..< fs.len:
        for j in i + 1 ..< fs.len:
          let (di, dj) = (dots[fs[i]], dots[fs[j]])
          if (di < 0) != (dj < 0):
            (drag, refFace) = (if di > dj: (fs[i], fs[j]) else: (fs[j], fs[i]))
    if drag < 0: continue
    let (p, q) = ends[key]
    if a.slicedSeg(vi, p, q): continue
    let (rd, onRay, _) = r.raySegClosest(p, q)
    var d: float32
    if over:
      let (o1, p1) = a.toScreen(vi, p)
      let (o2, p2) = a.toScreen(vi, q)
      if not (o1 and o2): continue
      d = segDist(m, p1, p2)
      if d >= 8: continue
    else:
      d = rd
    if d < best:
      best = d
      # TrenchBroom anchors the drag at the ray's point nearest the edge (its
      # handle position plus handle offset), so it feels like dragging the edge.
      result = ExtrudePick(face: drag, point: onRay)
      if cam.kind != vk3D: result.plane = r.dir
      elif refFace >= 0: result.plane = a.geo.normal(a.geo.faces[refFace])
      else: result.line = true  # An open edge: no face in front of it.

proc extrudeFaceAt*(a: App, vi: int, m: Vec2): int = a.extrudePickAt(vi, m).face

proc cutEdgeAt*(a: App, vi: int, m: Vec2): (int, Vec3, Vec3) =
  ## The selected face Ctrl+Shift+drag would cut and the edge the cut would
  ## leave from: the edge nearest the mouse of the face under it, else of any
  ## selected face. Face -1 when there's none, so the drag paints.
  result[0] = -1
  if a.geo == nil or a.selFaces.len == 0 or a.hasNodeSelection or a.tool != toolSelect: return
  let r = a.pickRay(vi, m)
  let far = a.pickFar(vi, r)
  var under = -1
  var bestT = Inf.float32
  for fi in a.selFaces:
    let f = a.geo.faces[fi]
    if f.objectId != -1 or f.verts.len < 3: continue
    let p0 = a.geo.points[f.verts[0]]
    for k in 1 ..< f.verts.len - 1:
      let t = r.rayTriangle(p0, a.geo.points[f.verts[k]], a.geo.points[f.verts[k + 1]])
      if t >= 0 and t <= far and t < bestT:
        bestT = t
        under = fi
  var best = Inf.float32
  for fi in a.selFaces:
    if under >= 0 and fi != under: continue
    let f = a.geo.faces[fi]
    if f.objectId != -1 or f.verts.len < 3: continue
    for k in 0 ..< f.verts.len:
      let (p, q) = (a.geo.points[f.verts[k]], a.geo.points[f.verts[(k + 1) mod f.verts.len]])
      if a.slicedSeg(vi, p, q): continue
      let (o1, p1) = a.toScreen(vi, p)
      let (o2, p2) = a.toScreen(vi, q)
      if not (o1 and o2) or (q - p).length < 1e-3: continue
      let d = segDist(m, p1, p2)
      if d < best:
        best = d
        result = (fi, p, q)

proc cutAxis(a: App, fi: int, p, q: Vec3): Vec3 =
  ## From face fi's edge p..q into the face, along its plane.
  let f = a.geo.faces[fi]
  result = a.geo.normal(f).cross(q - p).normalize
  if result.dot(a.geo.center(f) - p) < 0: result = -result

proc cutGroup*(a: App, fi: int, p, q: Vec3): seq[(int, Vec3, Vec3)] =
  ## The edge and the selected faces' other edges at the same distance, leading
  ## out of their faces the same way (what extrudeGroup is to faces): they
  ## extend together. Not an edge two selected faces share: it isn't open.
  result = @[(fi, p, q)]
  let axis = a.cutAxis(fi, p, q)
  let line = plane(axis, p)
  var used: HashSet[(string, string)]
  for i in a.selFaces:
    let f = a.geo.faces[i]
    for k in 0 ..< f.verts.len:
      used.incl (pkey(a.geo.points[f.verts[k]]), pkey(a.geo.points[f.verts[(k + 1) mod f.verts.len]]))
  for i in a.selFaces:
    let f = a.geo.faces[i]
    if f.objectId != -1 or f.verts.len < 3: continue
    if abs(a.geo.normal(f).dot(axis)) > 0.01 or line.dist(a.geo.center(f)) <= 0.01: continue
    for k in 0 ..< f.verts.len:
      let (u, v) = (a.geo.points[f.verts[k]], a.geo.points[f.verts[(k + 1) mod f.verts.len]])
      if abs(line.dist(u)) > 0.02 or abs(line.dist(v)) > 0.02 or (u - v).length < 1e-3: continue
      if (pkey(v), pkey(u)) in used: continue
      if i == fi and pkey(u) == pkey(p) and pkey(v) == pkey(q): continue
      result.add (i, u, v)

proc extrudeGroup*(a: App, fi: int): seq[int] =
  ## fi and the selected pieces' faces on its plane and facing the same way:
  ## Shift+drag on one of them moves them all (TrenchBroom). fi comes first.
  ## A piece that isn't a brush only moves the face itself when it is fi's own.
  result = @[fi]
  let f0 = a.geo.faces[fi]
  let pl = a.geo.facePlane(f0)
  for i, f in a.geo.faces:
    if i == fi or f.piece notin a.selPieces or f.objectId != -1 or f.verts.len < 3: continue
    if f.piece == f0.piece and not a.geo.pieces[f.piece].brush: continue
    let q = a.geo.facePlane(f)
    if q.n.dot(pl.n) > 0.9999 and abs(q.d - pl.d) < 0.1: result.add i

proc pieceCornerKeys(a: App, fi: int): HashSet[string] =
  for v in a.geo.faces[fi].verts: result.incl pkey(a.geo.points[v])

proc pieceFaceIds(g: Geometry, pc: int32): seq[int] =
  for i, f in g.faces:
    if f.piece == pc: result.add i

proc piecePoints(g: Geometry, pc: int32): seq[Vec3] =
  for f in g.faces:
    if f.piece == pc:
      for v in f.verts: result.add g.points[v]

proc planeOfFace(g: Geometry, planes: seq[Plane], fi: int): int =
  let pl = g.facePlane(g.faces[fi])
  result = -1
  var best = 0.99'f32
  for i, q in planes:
    let d = q.n.dot(pl.n)
    if d > best and abs(q.d - pl.d) < 1:
      best = d
      result = i

# --- shapes -------------------------------------------------------------------------------------

proc shapePlanes(shape: ShapeKind, lo, hi: Vec3, sides: int, steps: int, dir: Vec3): seq[seq[Plane]] =
  ## The cuboid, cone and stairs brushes filling the box lo..hi (Y is up).
  case shape
  of shCuboid: result.add boxPlanes(lo, hi)
  of shCylinder: discard   # cylinderSolids: TrenchBroom's
  of shCone:
    let n = clamp(sides, 3, 96)
    let c = (lo + hi) / 2
    let (rx, rz) = ((hi.x - lo.x) / 2, (hi.z - lo.z) / 2)
    var ring: seq[Vec3]
    for k in 0 ..< n:
      let t = (k.float32 + 0.5) / n.float32 * 2 * PI
      ring.add vec3(c.x + rx * cos(t), lo.y, c.z + rz * sin(t))
    var planes = @[plane(vec3(0, -1, 0), lo)]
    let apex = vec3(c.x, hi.y, c.z)
    for k in 0 ..< n:
      let (p, q) = (ring[k], ring[(k + 1) mod n])
      var nn = (q - p).cross(apex - p)
      if nn.dot((p + q) / 2 - vec3(c.x, (p.y + q.y) / 2, c.z)) < 0: nn = -nn
      if nn.length > 1e-5: planes.add plane(nn.normalize, p)
    result.add planes
  of shStairs: discard   # stairsShape: its own faces and flags

proc shapeCircleOf*(a: App): CircleShape =
  CircleShape(mode: a.shapeCircle, sides: a.shapeSides.int, precision: a.shapePrecision)

proc shapeKey*(a: App, lo, hi, dir: Vec3): string =
  ## Everything shapeSolids depends on.
  &"{a.shape} {lo} {hi} {dir} {a.shapeSides} {a.shapeSteps} {a.shapeClimb} {a.shapeAxis} " &
    &"{a.shapeCircle} {a.shapePrecision} {a.shapeHollow} {a.shapeThickness} {a.shapeFan}"

const ClimbNames* = ["Longer side", "+X", "-X", "+Z", "-Z"]
  ## Stairs: which way the steps go up (App.shapeClimb).

proc stairsClimb*(a: App, lo, hi, dir: Vec3): (int, bool) =
  ## The axis the stairs climb along (0 X, 2 Z) and whether toward +. Longer
  ## side: along the box's longer horizontal side, toward where dir points.
  case a.shapeClimb
  of 1: (0, true)
  of 2: (0, false)
  of 3: (2, true)
  of 4: (2, false)
  else:
    let along = if hi.x - lo.x >= hi.z - lo.z: 0 else: 2
    (along, dir[along] >= 0)

type ShapeParts* = object
  ## What a shape makes: brushes, each face with flags of its own on top of the
  ## new faces' (none when flags is empty), and lone faces (a stair ramp).
  solids*: seq[SolidPolys]
  flags*: seq[seq[uint32]]
  surfaces*: seq[seq[Vec3]]
  surfaceFlags*: seq[uint32]
  note*: string    ## Said once made (stairs too steep to walk).

proc shapeParts*(a: App, lo, hi, dir: Vec3): (ShapeParts, string) =
  ## What the chosen shape makes filling the box lo..hi, and why there's
  ## nothing when there's nothing. The cylinder is TrenchBroom's (axis, circle
  ## shape, hollow walls); dir is the drag's (stairs climb toward it).
  var parts: ShapeParts
  case a.shape
  of shCylinder:
    let (solids, err) = cylinderSolids(lo, hi, a.shapeAxis, a.shapeCircleOf, a.shapeHollow,
                                       a.shapeThickness, a.shapeFan)
    parts.solids = solids
    return (parts, err)
  of shStairs:
    let (along, up) = a.stairsClimb(lo, hi, dir)
    let st = stairsShape(lo, hi, a.shapeSteps.int, along, up)
    parts.solids = st.steps
    parts.flags = st.stepFlags
    parts.surfaces = st.walk
    parts.surfaceFlags = st.walkFlags
    if st.tooSteep:
      parts.note = "too steep to walk up (characters stand on slopes up to 60°), so the steps " &
                   "are solid: characters jump them"
  else:
    for planes in shapePlanes(a.shape, lo, hi, a.shapeSides.int, a.shapeSteps.int, dir):
      var polys: SolidPolys
      for (_, poly) in solidFromPlanes(planes): polys.add poly
      parts.solids.add polys
  (parts, "")

proc shapeSolids*(a: App, lo, hi, dir: Vec3): (seq[SolidPolys], string) =
  ## The brushes of the chosen shape filling the box lo..hi, each as its faces.
  let (parts, err) = a.shapeParts(lo, hi, dir)
  (parts.solids, err)

# --- brush tool shape ---------------------------------------------------------------------------

type AssembleShape* = object
  ## What the brush tool's points make, as TrenchBroom's polyhedron: a brush
  ## once they span a volume, a polygon while they lie in one plane (Shift+drag
  ## on it raises it into a brush), else a line or a point.
  pts*: seq[Vec3]            ## The placed points, plus a rectangle or copy being dragged.
  planes*: seq[Plane]        ## Brush: its planes, else empty.
  polys*: seq[seq[Vec3]]     ## Brush: its faces. Polygon: its outline. Else the line or the point.
  polygon*: bool
  normal*: Vec3              ## Polygon: its normal.

proc flatNormal(pts: seq[Vec3]): (bool, Vec3) =
  ## The normal of the plane all of pts lie in; false when they span a volume
  ## or no area.
  if pts.len < 3: return
  let p0 = pts[0]
  var p1 = p0
  for p in pts:
    if (p - p0).length > (p1 - p0).length: p1 = p
  var n = vec3(0, 0, 0)
  for p in pts:
    let c = (p1 - p0).cross(p - p0)
    if c.length > n.length: n = c
  if n.length < 1e-4: return
  n = n.normalize
  for p in pts:
    if abs((p - p0).dot(n)) > 0.01: return   # hullPlanes' tolerance
  (true, n)

proc flatOutline(pts: seq[Vec3], n: Vec3): seq[Vec3] =
  ## The convex outline of points in a plane with normal n, counterclockwise
  ## seen from n's side (points inside it or on its edges are left out).
  let u = (if abs(n.x) < 0.9: vec3(1, 0, 0) else: vec3(0, 1, 0)).cross(n).normalize
  let v = n.cross(u)
  var ps = uniquePoints(pts)
  ps.sort(proc(a, b: Vec3): int = cmp((a.dot(u), a.dot(v)), (b.dot(u), b.dot(v))))
  proc turn(o, a, b: Vec3): float32 = (a - o).cross(b - o).dot(n)
  var lower, upper: seq[Vec3]
  for p in ps:
    while lower.len >= 2 and turn(lower[^2], lower[^1], p) <= 1e-4: lower.setLen lower.len - 1
    lower.add p
  for i in countdown(ps.high, 0):
    let p = ps[i]
    while upper.len >= 2 and turn(upper[^2], upper[^1], p) <= 1e-4: upper.setLen upper.len - 1
    upper.add p
  result = lower[0 ..< lower.high] & upper[0 ..< upper.high]

var shapeCache: tuple[pts: seq[Vec3], shape: AssembleShape]

proc assembleShape*(a: App): AssembleShape =
  var pts = a.assemblePoints
  if a.drag.kind in {dkAssembleRect, dkAssembleDup}: pts.add a.drag.corners
  if pts == shapeCache.pts: return shapeCache.shape
  result.pts = pts
  if pts.len > 0:
    result.planes = hullPlanes(pts)
    if result.planes.len > 0:
      for (_, poly) in solidFromPlanes(result.planes): result.polys.add poly
    else:
      let (flat, n) = flatNormal(pts)
      if flat:
        result.polygon = true
        result.normal = n
        result.polys.add flatOutline(pts, n)
      else:
        # A line (its two ends) or a point.
        var p1 = pts[0]
        for p in pts:
          if (p - pts[0]).length > (p1 - pts[0]).length: p1 = p
        var p2 = p1
        for p in pts:
          if (p - p1).length > (p2 - p1).length: p2 = p
        result.polys.add (if (p2 - p1).length < 1e-3: @[p1] else: @[p1, p2])
  shapeCache = (pts, result)

proc polygonUnder(a: App, vi: int, m: Vec2, s: AssembleShape): (bool, Vec3) =
  ## Where the mouse ray meets the brush tool's polygon, in 3D (TrenchBroom
  ## starts its Shift+drag only there). In a 2D view: the mouse on its outline
  ## on screen (within 6 px: seen edge-on it is a line) or inside it, and the
  ## point under the mouse at its depth; never when it faces the view, which
  ## can't show it moving along its normal.
  if not s.polygon: return
  let r = a.viewRay(vi, m)
  let o = s.polys[0]
  if a.is3D(vi):
    for k in 1 ..< o.len - 1:
      let t = r.rayTriangle(o[0], o[k], o[k + 1])
      if t >= 0: return (true, r.origin + r.dir * t)
    return
  let tv = a.views[vi].cam.kind.axes.toViewer
  if abs(s.normal.dot(tv)) > 0.999: return
  var q: seq[Vec2]
  var c = vec3(0, 0, 0)
  for p in o:
    let (ok, sp) = a.toScreen(vi, p)
    if not ok: return
    q.add sp
    c += p
  c = c / o.len.float32
  var hit = false
  var inside = false
  for k in 0 ..< q.len:
    let (p0, p1) = (q[k], q[(k + 1) mod q.len])
    if segDist(m, p0, p1) <= 6: hit = true
    if (p0.y > m.y) != (p1.y > m.y) and m.x < p0.x + (m.y - p0.y) / (p1.y - p0.y) * (p1.x - p0.x):
      inside = not inside
  if hit or inside: result = (true, r.origin - tv * (r.origin - c).dot(tv))

# --- overlays ----------------------------------------------------------------------------------

type ClipPreview = object
  kept, cut: Geometry          ## Only the clipped pieces: what is kept, and what goes.

var clipCache: tuple[key: string, preview: ClipPreview]

proc clipPreview(a: App): ClipPreview =
  ## What the clip would keep and cut off (TrenchBroom draws both, the cut
  ## part see-through).
  let (ok, pl) = a.clipPlane
  if not ok or (a.selPieces.len == 0 and a.selFaces.len == 0) or a.geo == nil: return
  let faces = toSeq(a.selFaces).sorted
  let key = &"{a.geo.version}|{a.clipPoints}|{a.clipFace}|{a.clipSide}|{a.clipAxisLock}|{a.clipAtEnd}|{toSeq(a.selPieces).sorted}|{faces}"
  if key == clipCache.key: return clipCache.preview
  proc part(side: Side): Geometry =
    result = a.geo.clone
    if a.selPieces.len == 0:
      let left = result.clipFaces(faces, pl, side)
      var g = result
      result.faces = left.mapIt(g.faces[it])
      return
    var others: HashSet[int32]
    for pc in 0 ..< result.pieces.len:
      if pc.int32 notin a.selPieces: others.incl pc.int32
    result.removePieces(others)
    var all: HashSet[int32]
    for pc in 0 ..< result.pieces.len: all.incl pc.int32
    result.clipPieces(all, pl, side, proc(t: string): float32 = 64)
  var pv = ClipPreview(kept: part(a.clipSide))
  case a.clipSide
  of sideFront: pv.cut = part(sideBack)
  of sideBack: pv.cut = part(sideFront)
  of sideBoth: discard
  clipCache = (key, pv)
  pv

proc drawExtent(a: App): (Vec3, Vec3) = a.drag.extent

proc spinPreview*(a: App): tuple[geo: Geometry, err: string]
proc spinPreviewKey(a: App): string
proc spinCarvePreview*(a: App): tuple[carved: Geometry, targets: int]
proc spinFaceList*(a: App): seq[int]
proc spinShown(a: App): tuple[spun, carved: Geometry]
proc spinAxisVec*(a: App): Vec3
proc arrayPreviewGeo(a: App): tuple[key: string, geo: Geometry]

proc updatePreview(a: App) =
  ## The brushes being drawn or assembled, textured as they will be once
  ## created (TrenchBroom draws them like that, see render.PreviewTint).
  var key = ""
  var g: Geometry = nil
  let attr = a.newFaceAttr
  if a.geo != nil and a.drag.kind == dkDraw:
    let (lo, hi) = a.drawExtent
    key = "draw " & a.shapeKey(lo, hi, a.drag.axis) & $attr
    if key != a.rend.previewKey:
      # As createShape makes them (none when the shape can't be made: TrenchBroom
      # clears the brushes then).
      g = Geometry()
      let (solids, _) = a.shapeSolids(lo, hi, a.drag.axis)
      for polys in solids: discard g.addPolys(polys, attr, a.densityFn)
  elif a.geo != nil and a.tool == toolBrush:
    let s = a.assembleShape
    if s.planes.len > 0:
      key = "hull " & $s.pts & $attr
      if key != a.rend.previewKey:
        # As createAssembled makes it.
        g = Geometry()
        discard g.addHull(s.pts, attr, a.densityFn)
  elif a.geo != nil and a.tool == toolSpin:
    # As applySpin makes them, textured (without the faces Inner faces
    # invisible would hide). Carve: the brushes cutting.
    key = a.spinPreviewKey
    if key.len > 0 and key != a.rend.previewKey: g = a.spinShown.spun
  elif a.geo != nil and a.tool == toolArray:
    # The copies as applyArray makes them, textured.
    (key, g) = a.arrayPreviewGeo
  if key != a.rend.previewKey:
    let app = a
    a.rend.setPreview(key, g, proc(n: string): string = app.textureFile(n))

const DupFlashTime = 0.5  ## Seconds the in-place duplicate flash takes to fade.

type ObjLook = object
  ## What the views draw of an object that comes from its data, not where it
  ## is: kept between edits (see objLook), as TrenchBroom keeps its entity
  ## renderers until something changes.
  look: tuple[half: Vec3, lift: float32, col: array[4, uint8]]
  hasModel: bool
  model: ObjectModel
  hasScreen: bool
  screen, image: string
  hasVolume: bool
  volLo, volHi: Vec3

var objLooks: Table[LevelObject, ObjLook]
var objLookStamp: (int, int, int, int, pointer, bool)

proc objLook(a: App, o: LevelObject): ObjLook =
  ## o's ObjLook, worked out again after an edit (any undo step, undo, redo),
  ## a new library, or for a selected object (a field being dragged may not
  ## have made its step yet).
  if not o.selected:
    let cached = objLooks.getOrDefault(o)
    if cached.look.col[3] != 0: return cached
  result.look = o.look
  if a.opts.models:
    (result.hasModel, result.model) = o.objectModel
    if o.tag == "CONS": (result.hasScreen, result.screen, result.image) = o.consoleScreen
  (result.hasVolume, result.volLo, result.volHi) = o.volumeRange
  if result.look.col[3] == 0: result.look.col[3] = 1   # 0 marks "not cached"
  if not o.selected: objLooks[o] = result

proc lookCorners(o: LevelObject, ol: ObjLook): array[8, Vec3] =
  ## o.corners from its ObjLook.
  if ol.hasModel:
    let t = objectMatrix(o.pos, o.rot)
    var i = 0
    for x in [ol.model.lo.x, ol.model.hi.x]:
      for y in [ol.model.lo.y, ol.model.hi.y]:
        for z in [ol.model.lo.z, ol.model.hi.z]:
          result[i] = t * vec3(x, y, z)
          inc i
    return
  let l = ol.look
  if o.tag == "PART":
    let t = objectMatrix(o.pos, o.rot)
    for i, k in boxCorners(vec3(0, l.lift, 0), l.half, 0): result[i] = t * k
    return
  boxCorners(o.pos + vec3(0, l.lift, 0), l.half, o.rot.y)

proc buildOverlays*(a: App) =
  let r = a.rend
  r.lines.setLen 0
  r.tris.setLen 0
  r.faceTris.setLen 0
  r.overlayTris.setLen 0
  r.overlayLines.setLen 0
  r.modelInstances.setLen 0
  r.arrows.setLen 0
  # Boxes and outlines drawn from here on are remembered for the 2D views'
  # slice caps (render.capPolys).
  capPolys.setLen 0
  capRecord = true
  defer: capRecord = false
  # After an in-place duplicate the selection's lines start white and fade back.
  let flash = clamp(1 - (epochTime() - a.dupFlashAt) / DupFlashTime, 0, 1)
  proc sel(c: array[4, uint8]): array[4, uint8] =
    let t = flash * flash
    for k in 0 .. 2: result[k] = uint8(c[k].float + (255 - c[k].float) * t)
    result[3] = uint8(c[3].float + (255 - c[3].float) * t)
  let fresh = modelsChanged()
  if fresh: r.clearModels()
  let stamp = (a.pushCount, a.undoStack.len, a.redoStack.len, a.objects.len, cast[pointer](a.proj), a.opts.models)
  if fresh or stamp != objLookStamp:
    objLooks.clear()
    objLookStamp = stamp
    forgetDecalClasses()   # A class may have been edited into or out of being a decal.
  # Decals find their walls a few a frame: a level with many stays smooth while editing.
  var decalBudget = 8
  let groupOpen = a.openGroups.len > 0
  for o in a.objects:
    if not a.visible(o): continue
    let ol = a.objLook(o)
    var l = ol.look
    # Outside the open group: TrenchBroom's locked look (bounds in its locked
    # edge blue, models tinted bluer, no direction arrows).
    let outside = groupOpen and a.groupLocked(a.objGroup(o))
    if outside: l.col = LockedEdgeCol
    let k = o.lookCorners(ol)
    # Objects with a model show it inside a plain box, like TrenchBroom.
    let (hasModel, model) = (ol.hasModel, ol.model)
    if hasModel:
      let t = objectMatrix(o.pos, o.rot)
      let noPhoto = a.photoNoKonoko and o.tag == "CHAR" and
                    o.node.xpath("OSD/Class").str.strip.cmpIgnoreCase("konoko_generic") == 0
      for part in model.parts:
        r.modelInstances.add ModelInstance(path: model.path, base: libraryDir(), noPhoto: noPhoto,
          transform: cast[M4](t * part),
          tint: (if o.selected: vec4(1, 0.6, 0.6, 1) elif outside: LockedFaceTint else: vec4(1, 1, 1, 1)),
          wire: (if o.selected: sel(rgba(255, 110, 110, 200)) else: [l.col[0], l.col[1], l.col[2], 120'u8]))
    if a.opts.models and o.tag == "CONS":
      # The screen, showing the texture of the console's starting state.
      let (hasScreen, screen, image) = (ol.hasScreen, ol.screen, ol.image)
      if hasScreen:
        r.modelInstances.add ModelInstance(path: screen, base: libraryDir(), image: image,
          transform: cast[M4](objectMatrix(o.pos, o.rot)),
          tint: (if o.selected: vec4(1, 0.6, 0.6, 1) elif outside: LockedFaceTint else: vec4(1, 1, 1, 1)),
          wire: [l.col[0], l.col[1], l.col[2], 120'u8])
    if not a.entityGizmo(o): continue
    if o.tag == DirLightTag:
      let c = if o.lightOn: l.col else: [l.col[0] div 3 + 60, l.col[1] div 3 + 60, l.col[2] div 3 + 60, 150'u8]
      if o.selected: r.overlayLines.sunGizmo(o.pos, sel(rgba(255, 70, 70)))
      else: r.lines.sunGizmo(o.pos, c)
    elif o.tag == SpotLightTag:
      let c = if o.lightOn: l.col else: [l.col[0] div 3 + 60, l.col[1] div 3 + 60, l.col[2] div 3 + 60, 150'u8]
      let (outer, inner) = o.spotAngles
      if o.selected:
        # Where its light reaches, and where it starts fading.
        let reach = max(o.light.radius, 1)
        r.overlayLines.spotGizmo(o.pos, o.lightDir, outer, reach, sel(rgba(255, 70, 70)))
        if inner > 0.5 and inner < outer - 0.5:
          r.overlayLines.spotGizmo(o.pos, o.lightDir, inner, reach, [l.col[0], l.col[1], l.col[2], 200'u8])
      else: r.lines.spotGizmo(o.pos, o.lightDir, outer, 14, c)
    elif o.tag == PointLightTag:
      if o.selected:
        r.tris.solidSphere(o.pos, PointBall, rgba(255, 60, 60, 70))
        r.overlayLines.wireSphere(o.pos, PointBall, sel(rgba(255, 70, 70)))
      elif not o.lightOn:
        r.lines.wireSphere(o.pos, PointBall, [l.col[0] div 3 + 60, l.col[1] div 3 + 60, l.col[2] div 3 + 60, 150'u8])
      else:
        r.tris.solidSphere(o.pos, PointBall, [l.col[0], l.col[1], l.col[2], 70'u8])
        r.lines.wireSphere(o.pos, PointBall, l.col)
    elif o.isDecal:
      discard   # Its own gizmo below: a box would hide the picture on the wall.
    elif o.selected:
      if not hasModel: r.tris.solidBox(k, rgba(255, 60, 60, 70))
      r.overlayLines.wireBox(k, sel(rgba(255, 70, 70)))
    else:
      if not hasModel: r.tris.solidBox(k, [l.col[0], l.col[1], l.col[2], 70'u8])
      r.lines.wireBox(k, (if hasModel: [l.col[0], l.col[1], l.col[2], 150'u8] else: l.col))
    if a.showDirections and not outside and (o.selected or not o.isDecal):   # an arrow out of the wall covers it too
      let (points, dir) = if o.tag in [SpotLightTag, DirLightTag]: (true, o.lightDir) else: o.pointing
      if points:
        let base = if o.tag == "PART": objectMatrix(o.pos, o.rot) * vec3(0, l.lift, 0)
                   else: o.pos + vec3(0, l.lift, 0)
        r.arrows.add DirArrow(base: base, dir: dir, onTop: o.selected,
                              col: if o.selected: sel(rgba(255, 70, 70)) else: l.col)
    if o.tag == PointLightTag and o.selected:
      # How far its light reaches.
      r.overlayLines.wireSphere(o.pos, o.light.radius, [l.col[0], l.col[1], l.col[2], 200'u8])
    elif o.tag == "SNDG" and o.selected and o.node.xpath("OSD/Sphere") != nil:
      # Where it's heard: full volume inside the first, silent past the second
      # (Oni's sound distances are world units / 3; see soundscene.nim).
      for (path, alpha) in [("OSD/Sphere/MinRadius", 200'u8), ("OSD/Sphere/MaxRadius", 110'u8)]:
        let radius = try: parseFloat(o.node.xpath(path).str.strip) * 3 except ValueError: 0.0
        if radius > 0: r.overlayLines.wireSphere(o.pos, radius.float32, [l.col[0], l.col[1], l.col[2], alpha])
    let (has, lo, hi) = (ol.hasVolume, ol.volLo, ol.volHi)
    if has and (o.selected or o.tag == "TRGV"):
      let kk = o.volumeCorners(lo, hi)
      if o.selected: r.overlayLines.wireBox(kk, sel(rgba(255, 70, 70)))
      else: r.lines.wireBox(kk, [l.col[0], l.col[1], l.col[2], 110'u8])
    if o.isDecal:
      # Where the decal is drawn: the stretch behind it where the game looks
      # for a wall (its -Y), as wide and tall as the decal, ending on the
      # rectangle it lies on there. Yellow: no wall, or one with No decals.
      let land = a.decalLanding(o, decalBudget)
      let half = o.decalScale
      let depth = if land.hit: land.dist else: DecalReach
      let t = objectMatrix(o.pos, o.rot)
      var box: array[8, Vec3]
      for i, k in boxCorners(vec3(0, -depth / 2, 0), vec3(half.x, depth / 2, half.y), 0): box[i] = t * k
      let warn = land.known and (not land.hit or land.noDecals)
      let base = if warn: rgba(255, 210, 60) else: l.col
      if o.selected: r.overlayLines.wireBox(box, sel(rgba(255, 70, 70, 140)))
      else: r.lines.wireBox(box, [base[0], base[1], base[2], (if warn: 230'u8 else: 90'u8)])
      if land.hit:
        let c = land.center + land.normal * 0.05
        let q = [c - land.right + land.up, c + land.right + land.up,
                 c + land.right - land.up, c - land.right - land.up]
        let col = if o.selected: sel(rgba(255, 70, 70)) else: base
        for i in 0 .. 3:
          if o.selected: r.overlayLines.line(q[i], q[(i + 1) mod 4], col)
          else: r.lines.line(q[i], q[(i + 1) mod 4], col)
        if o.selected:   # Tinted like other selected things; unselected, only its outline.
          for i in [0, 1, 2, 0, 2, 3]: r.tris.add FlatVert(pos: q[i], col: [col[0], col[1], col[2], 45'u8])
    if o.selected and a.geo != nil and o.objectCode != -1:
      for fi in a.ownedFaces(o):
        r.faceTris.faceFill(a.geo, a.geo.faces[fi], rgba(255, 60, 60, 60))
  # Spots the views were sent to with no object there (a level particle a
  # script names): a particle-colored box pulsing on top, fading out.
  let markAge = epochTime() - a.spotMarksAt
  if markAge < SpotMarkTime:
    let fade = clamp((SpotMarkTime - markAge) / 1.0, 0, 1)
    let pulse = 0.5 + 0.5 * cos(markAge * 2 * PI * 1.5)
    let alpha = uint8(255 * fade)
    for p in a.spotMarks:
      r.overlayLines.wireBox(boxCorners(p, vec3(1.5'f32 + 1.5 * pulse.float32), 0), [255'u8, 110, 255, alpha])
      r.overlayLines.wireBox(boxCorners(p, vec3(0.6'f32), 0), [255'u8, 255, 255, alpha])
  if a.geo != nil:
    # The clip tool draws the selection as it would be after the cut instead.
    let clipping = a.tool == toolClip and a.clipPlane[0]
    # Only the selected pieces' and faces' (a level has tens of thousands).
    if not clipping and (a.selPieces.len > 0 or a.selFaces.len > 0):
      for p in a.selPieces:
        for i in a.facesOfPiece(p):
          let f = a.geo.faces[i]
          r.faceTris.faceFill(a.geo, f, rgba(255, 60, 60, 60))
          r.overlayLines.faceOutline(a.geo, f, sel(rgba(255, 70, 70)))
      for i in a.selFaces:
        if i notin 0 ..< a.geo.faces.len: continue
        let f = a.geo.faces[i]
        if f.piece in a.selPieces: continue
        r.faceTris.faceFill(a.geo, f, rgba(255, 60, 60, 110))
        r.overlayLines.faceOutline(a.geo, f, sel(rgba(255, 110, 110)))
    for fi in a.extrudeHoverFaces:
      if fi < a.geo.faces.len:
        r.overlayLines.faceOutline(a.geo, a.geo.faces[fi], rgba(255, 220, 40))
    for (_, p, q) in a.cutHover: r.overlayLines.line(p, q, rgba(255, 220, 40))
    for (p, q) in a.drag.cutLines: r.overlayLines.line(p, q, rgba(255, 220, 40))
    for (p, q) in a.drag.cutSnapped: r.overlayLines.line(p, q, rgba(60, 220, 255))
    if a.drag.kind in {dkExtrude, dkSlide, dkSplit, dkStamp} and a.drag.face >= 0 and
       a.drag.geoBefore != nil:
      # The dragged faces where they are now: found by plane, as rebuilding a
      # brush renumbers its faces. Split and stamp drag the new brushes' faces.
      let g0 = a.drag.geoBefore
      let f0 = g0.faces[a.drag.face]
      let target = plane(g0.normal(f0), g0.center(f0) + a.drag.lastDelta)
      for f in a.geo.faces:
        if f.verts.len < 3 or f.objectId != -1 or
           not (f.piece in a.selPieces or f.piece >= g0.pieces.len): continue
        let q = a.geo.facePlane(f)
        if q.n.dot(target.n) > 0.999 and abs(q.d - target.d) < 0.1:
          r.overlayLines.faceOutline(a.geo, f, rgba(255, 220, 40))
  # Selection guide in 3D: the bounds' edges extended (TrenchBroom's spikes).
  let (sok, slo, shi) = a.selectionBounds
  let guide = sok and (a.drag.kind in {dkMove, dkHandles, dkScale, dkGizmo} or
              (a.hoverView >= 0 and a.is3D(a.hoverView) and
               a.hoveringSelection(a.hoverView)))
  if guide:
    let c = (slo + shi) / 2
    r.lines.wireBox(boxCorners(c, (shi - slo) / 2, 0), rgba(255, 60, 60, 160))
    for k in boxCorners(c, (shi - slo) / 2, 0):
      for i in 0 .. 2:
        var d = vec3(0, 0, 0)
        d[i] = (if k[i] >= c[i]: 1'f32 else: -1'f32)
        r.lines.line(k, k + d * 4000, rgba(255, 60, 60, 60))
  # Tool feedback.
  case a.drag.kind
  of dkDraw:
    # Edges in the selection's color; the faces are the textured preview (updatePreview).
    let (lo, hi) = a.drawExtent
    let (parts, _) = a.shapeParts(lo, hi, a.drag.axis)
    for polys in parts.solids & parts.surfaces.mapIt(@[it]):
      for poly in polys: r.overlayLines.polyOutline(poly, rgba(255, 70, 70))
  of dkMove, dkHandles, dkGizmo:
    if a.drag.moved:
      r.overlayLines.line(a.drag.startWorld, a.drag.startWorld + a.drag.lastDelta, rgba(255, 220, 40))
  else: discard
  if a.tool == toolClip:
    # TrenchBroom's PointClipStrategy::renderPoints / FaceClipStrategy::render.
    let cps = a.clipPoints
    if cps.len > 1: r.overlayLines.line(cps[0].pos, cps[1].pos, rgba(255, 150, 40))
    if cps.len > 2:
      r.overlayLines.line(cps[1].pos, cps[2].pos, rgba(255, 150, 40))
      r.overlayLines.line(cps[2].pos, cps[0].pos, rgba(255, 150, 40))
    r.overlayLines.polyOutline(a.clipFace, rgba(255, 150, 40))
    for k in 1 ..< a.clipFace.len - 1:
      for c in [0, k, k + 1]: r.faceTris.add FlatVert(pos: a.clipFace[c], col: rgba(255, 150, 40, 70))
    let pv = a.clipPreview
    if pv.kept != nil:
      for f in pv.kept.faces:
        r.faceTris.faceFill(pv.kept, f, rgba(255, 60, 60, 60))
        r.overlayLines.faceOutline(pv.kept, f, rgba(255, 70, 70))
    if pv.cut != nil:
      for f in pv.cut.faces: r.lines.faceOutline(pv.cut, f, rgba(200, 200, 200, 110))
  if a.tool == toolBrush:
    # TrenchBroom's AssembleBrushToolController3D: the shape's edges in the
    # handle color (its corners are handles, drawViewOverlays), and with Shift
    # held, the polygon under the mouse filled to show it can be raised.
    let s = a.assembleShape
    for poly in s.polys: r.overlayLines.polyOutline(poly, HandleCol)
    if s.polygon and a.drag.kind == dkNone and a.hoverView >= 0 and a.mods.only(s = true) and
       a.polygonUnder(a.hoverView, a.ui.mouse, s)[0]:
      let o = s.polys[0]
      let fill = [HandleCol[0], HandleCol[1], HandleCol[2], 128'u8]
      for k in 1 ..< o.len - 1:
        for p in [o[0], o[k], o[k + 1]]: r.overlayTris.add FlatVert(pos: p, col: fill)
  if a.tool == toolScale and sok and not a.objScaleShown:
    r.overlayLines.wireBox(boxCorners((slo + shi) / 2, (shi - slo) / 2, 0), rgba(160, 140, 255))
  if a.tool == toolSpin and a.geo != nil:
    # The axis through the anchor, past the faces either way, and the
    # brushes' edges (their faces are the textured preview, updatePreview).
    if a.spinAnchorSet:
      var reach = 64'f32
      for fi in a.spinFaceList:
        for v in a.geo.faces[fi].verts: reach = max(reach, (a.geo.points[v] - a.spinAnchor).length + 32)
      let ax = a.spinAxisVec
      r.overlayLines.line(a.spinAnchor - ax * reach, a.spinAnchor + ax * reach, axisColor(a.spinAxis))
    # The edges in front bright, the ones behind faces dim (as TrenchBroom
    # draws selected brushes' occluded edges), so each brush's boundaries read
    # through the others. Faces Inner faces invisible would hide aren't
    # outlined: what's left are the edges that will show.
    let (pv, cv) = a.spinShown
    if pv != nil:
      for f in pv.faces:
        r.lines.faceOutline(pv, f, rgba(255, 70, 70))
        r.overlayLines.faceOutline(pv, f, rgba(255, 70, 70, if cv != nil: 110 else: 70))
    # Carve: the pieces the brushes it goes into become, their edges where they show.
    if cv != nil:
      for f in cv.faces: r.lines.faceOutline(cv, f, rgba(255, 150, 40, 220))
  if a.tool == toolArray:
    # The way from the selection's base to the end, the copies' edges
    # (their faces are the textured preview) and the selected objects'
    # copies as boxes.
    let plan = a.arrayPlan
    if plan.offsets.len > 0:
      # Snapping can leave the last copy short of the end: that bit dim.
      let last = plan.start + plan.offsets[^1]
      r.overlayLines.line(plan.start + plan.shift, last, rgba(255, 220, 40, 200))
      if (last - a.arrayEnd).length > 1e-3: r.overlayLines.line(last, a.arrayEnd, rgba(255, 220, 40, 90))
    if plan.err.len == 0:
      let (_, pv) = a.arrayPreviewGeo
      if pv != nil and pv.faces.len <= 60000:
        for f in pv.faces:
          r.lines.faceOutline(pv, f, rgba(80, 200, 255))
          r.overlayLines.faceOutline(pv, f, rgba(80, 200, 255, 70))
      var shown = plan.offsets
      if plan.shift.length >= 1e-6: shown.add plan.shift
      for o in a.selection:
        let (lo, hi) = o.pickBox
        for off in shown:
          r.overlayLines.wireBox(boxCorners((lo + hi) / 2 + off, (hi - lo) / 2, 0), rgba(80, 200, 255))
  a.updatePreview()

proc buildGrid(a: App, vi: int, body: Rect) =
  let r = a.rend
  r.gridLines.setLen 0
  let cam = a.views[vi].cam
  if cam.kind == vk3D or not a.showGrid: return
  let ax = cam.kind.axes
  var g = a.grid
  while g * cam.zoom < 6: g *= 2
  let lo = cam.pixelToPlane(0, body.h, body.w, body.h)
  let hi = cam.pixelToPlane(body.w, 0, body.w, body.h)
  # As opaque as the 3D view's face grid at the same Settings > View > Grid
  # opacity (render.nim grid(): minor lines 0.85 x 0.5, major 1.55 x 0.5, times
  # the opacity), so 0.425 and 0.775 times it here.
  let prefs = if a.settingsOpen: a.settingsEdit else: a.cfg
  let opacity = clamp(prefs.gridOpacity, 0, 1)
  proc alpha(share: float): uint8 = uint8(clamp(share * opacity * 255, 0, 255))
  let gc = prefs.gridColor
  let minor = [gc[0].uint8, gc[1].uint8, gc[2].uint8, alpha(0.425)]
  let major = [gc[0].uint8, gc[1].uint8, gc[2].uint8, alpha(0.775)]
  proc axisCol(dir: Vec3): array[4, uint8] =
    # The world axes stay stronger than the grid lines (130 at the default 0.5).
    let c = axisColor(axisIndex(dir))
    [c[0], c[1], c[2], alpha(130 / 255 / 0.5)]
  # Each line a quad Settings' thickness wide on screen (1 = one pixel).
  let half = clamp(prefs.gridThickness, MinGridThickness, MaxGridThickness).float32 / cam.zoom / 2
  proc strip(a, b, side: Vec3, col: array[4, uint8]) =
    let (p0, p1, p2, p3) = (a - side * half, b - side * half, b + side * half, a + side * half)
    for p in [p0, p1, p2, p0, p2, p3]: r.gridLines.add FlatVert(pos: p, col: col)
  var x = floor(lo.x / g) * g
  while x <= hi.x:
    let col = if abs(x) < 0.001: axisCol(ax.up) elif abs(x / (g * 8) - round(x / (g * 8))) < 0.001: major else: minor
    strip(ax.right * x + ax.up * lo.y, ax.right * x + ax.up * hi.y, ax.right, col)
    x += g
  var y = floor(lo.y / g) * g
  while y <= hi.y:
    let col = if abs(y) < 0.001: axisCol(ax.right) elif abs(y / (g * 8) - round(y / (g * 8))) < 0.001: major else: minor
    strip(ax.right * lo.x + ax.up * y, ax.right * hi.x + ax.up * y, ax.up, col)
    y += g

let filterEpoch = epochTime()   ## The texture filters' clock starts with Catwalk.

proc drawViews*(a: App) =
  let s = a.sk.uiScale
  let fb = a.window.size
  a.rend.pixelSize = s   # Solid's curvature steps this many pixels, as Blender's U.pixelsize.
  if a.geometryStale: a.refreshGeometry()
  if a.geo != nil: a.rend.setLiveColors(a.geo, float32(epochTime() - a.realtimeStart),
                                         a.realtime and ppLights in a.previewParts)
  a.buildOverlays()
  var opts = a.opts
  if not a.geometryVisible and opts.mode.wireframe: opts.mode = rmDynamicLight
  a.rend.grid3D = (if a.showGrid: a.grid else: 0)
  # The settings dialog previews their values until Save or Cancel.
  let prefs = if a.settingsOpen: a.settingsEdit else: a.cfg
  a.rend.showTriangles = prefs.showTriangles
  a.rend.gridColor = vec3(prefs.gridColor[0].float32, prefs.gridColor[1].float32,
                          prefs.gridColor[2].float32) / 255
  a.rend.gridColor3D = prefs.gridColor3D
  a.rend.gridAlpha = prefs.gridOpacity.float32
  a.rend.gridThickness = prefs.gridThickness.float32
  a.rend.brightness = prefs.brightness.float32
  a.rend.setTextureFilter(prefs.linearFilter)
  let proj = a.proj
  # Texture filters (texfilter.nim): the filtered textures drawn again for this frame.
  a.rend.setTexFilters(if proj != nil: proj.texFilters else: initTable[string, TexFilter]())
  a.rend.filterSeconds = epochTime() - filterEpoch
  a.rend.filterShown = false
  a.rend.updateFilters()
  a.rend.setSky(if proj != nil: proj.sky else: "", proc(sky, face: string): string = proj.skyImage(sky, face))
  if proj != nil: a.rend.skyGrade = proj.skyGrade
  for i in 0 .. 3:
    let v = a.views[i]
    if v.rect.w < 2: continue
    let b = v.viewBody
    a.buildGrid(i, b)
    let bg = if v.cam.kind == vk3D: View3DBackground else: vec4(0.08, 0.085, 0.095, 1)
    a.rend.drawView(v.cam, int32(b.x * s), int32(b.y * s), int32(b.w * s), int32(b.h * s),
                    fb.y, bg, opts, (a.sliceCut(i), a.sliceFarCut(i)))
  endViews(fb.x, fb.y)

# --- UI-layer drawing helpers ------------------------------------------------------------------

proc uiLine*(ui: Ui, p, q: Vec2, col: ColorRGBX, w = 1.5'f32) =
  let d = q - p
  let l = d.length
  if l < 0.01: return
  let n = vec2(-d.y, d.x) / l * (w / 2)
  let e = ui.sk.atlas.entries[WhiteTileKey]
  let uv = vec2(e.x.float32 + e.width.float32 / 2, e.y.float32 + e.height.float32 / 2)
  ui.sk.drawTriangle([p + n, q + n, q - n], [uv, uv, uv], [col, col, col])
  ui.sk.drawTriangle([p + n, q - n, p - n], [uv, uv, uv], [col, col, col])

proc dashedLine*(ui: Ui, p, q: Vec2, color: ColorRGBX, dash, gap: float32, t = 1'f32,
                 clip = rect(0, 0, 0, 0)) =
  ## With a clip rect, only the part inside it is dashed (the pattern still
  ## starts at p). A corner just in front of the 3D camera projects millions
  ## of pixels away: dashing all of it took seconds a frame, and past ~2.7e8 px
  ## `s += dash + gap` stops changing in float32 and never ends.
  let len = (q - p).length
  if not (len >= 0.5 and len < Inf): return   # NaN fails both
  let d = (q - p) / len
  var s0 = 0'f32
  var s1 = len
  if clip.w > 0:
    # Liang–Barsky, in pixels along the line.
    for (dk, lo, hi, pk) in [(d.x, clip.x, clip.x + clip.w, p.x), (d.y, clip.y, clip.y + clip.h, p.y)]:
      if abs(dk) < 1e-9:
        if pk < lo or pk > hi: return
      else:
        var ta = (lo - pk) / dk
        var tb = (hi - pk) / dk
        if ta > tb: swap(ta, tb)
        s0 = max(s0, ta)
        s1 = min(s1, tb)
    if s0 >= s1: return
  let period = dash + gap
  var s = floor(s0 / period) * period
  while s < s1:
    ui.uiLine(p + d * max(s, s0), p + d * min(s + dash, s1), color, t)
    s += period

proc uiTriangle*(ui: Ui, p, q, s: Vec2, col: ColorRGBX) =
  let e = ui.sk.atlas.entries[WhiteTileKey]
  let uv = vec2(e.x.float32 + e.width.float32 / 2, e.y.float32 + e.height.float32 / 2)
  ui.sk.drawTriangle([p, q, s], [uv, uv, uv], [col, col, col])

proc uiCircle*(ui: Ui, c: Vec2, r: float32, col: ColorRGBX, w = 1.5'f32, filled = false) =
  const n = 48
  for k in 0 ..< n:
    let t0 = k.float32 / n * 2 * PI
    let t1 = (k + 1).float32 / n * 2 * PI
    let p = c + vec2(cos(t0), sin(t0)) * r
    let q = c + vec2(cos(t1), sin(t1)) * r
    if filled:
      let e = ui.sk.atlas.entries[WhiteTileKey]
      let uv = vec2(e.x.float32 + e.width.float32 / 2, e.y.float32 + e.height.float32 / 2)
      ui.sk.drawTriangle([c, p, q], [uv, uv, uv], [col, col, col])
    else: ui.uiLine(p, q, col, w)

proc chip*(ui: Ui, s: string, at: Vec2, bg = pm(20, 22, 26, 225), fg = colText) =
  ## A small label box centered on at (TrenchBroom's measurement labels).
  let sz = ui.textSize(s, FontSmall) + vec2(10, 4)
  let r = rect((at - sz / 2).floor, sz)
  ui.rect(r, bg)
  ui.text(s, r.xy + vec2(5, 1), fg, FontSmall)

proc rotateSnap*(a: App): float =
  ## The step drags turn in: the rotate tool's angle either way round
  ## (-15 snaps like 15), 0.5 included; 0 turns freely.
  result = abs(a.rotateAngle)
  if result < 0.001: result = 0

proc fmtNum*(v: float32): string =
  var s = formatFloat(v, ffDecimal, 2)
  s.trimZeros()
  if s.endsWith("."): s.setLen(s.len - 1)
  s

proc sliceAxis*(kind: ViewKind): (string, float32) =
  ## The world axis a 2D view's slice is measured on, and the sign that turns
  ## its depth into that axis' coordinate (Side looks along +X: depth = -X).
  let t = kind.axes.toViewer
  let k = axisIndex(t)
  (["X", "Y", "Z"][k], (if t[k] < 0: -1'f32 else: 1'f32))

proc sliceLabel*(kind: ViewKind, cut: float32): string =
  ## A slice as its axis and world coordinate: "Y 120".
  let (axis, sign) = kind.sliceAxis
  axis & " " & fmtNum(cut * sign + 0'f32)   # + 0: -0 shows as 0

proc drawSliceMark(a: App, vi: int) =
  ## While a 2D view's slice slider is hovered or dragged: where that slice's
  ## cuts go through the other 2D views, as dashed lines, with what they hide
  ## tinted.
  let hv = a.sliceHot
  if hv notin 0 .. 3 or hv == vi: return
  let (hk, k) = (a.views[hv].cam.kind, a.views[vi].cam.kind)
  if hk == vk3D or k == vk3D or hk == k: return
  let ui = a.ui
  let b = a.views[vi].viewBody
  let t = hk.axes.toViewer
  let ax = k.axes
  let tint = pm(140, 177, 255, 30)
  let col = pm(140, 177, 255, 230)
  let view = ($hk).split(' ')[0]
  for (c, far) in [(a.slice2D[hk], false), (a.sliceFar2D[hk], true)]:
    if c == Inf or c == -Inf: continue
    let (ok, s) = a.toScreen(vi, t * c)
    if not ok: continue
    # The near cut hides what lies toward t from it, the far cut the rest.
    let way = if far: -t else: t
    let name = view & (if far: " far cut: " else: " slice: ") & sliceLabel(hk, c)
    if abs(t.dot(ax.right)) > 0.5:
      let x = clamp(s.x, b.x, b.x + b.w)
      let hidden = if way.dot(ax.right) > 0: rect(x, b.y, b.x + b.w - x, b.h) else: rect(b.x, b.y, x - b.x, b.h)
      if hidden.w > 0: ui.rect(hidden, tint)
      if s.x >= b.x and s.x <= b.x + b.w:
        ui.dashedLine(vec2(s.x, b.y), vec2(s.x, b.y + b.h), col, 8, 5, 1.5)
        ui.chip(name, vec2(s.x, b.y + (if far: 54'f32 else: 30'f32)), pm(20, 22, 26, 225), col)
    else:
      let y = clamp(s.y, b.y, b.y + b.h)
      let hidden = if way.dot(ax.up) > 0: rect(b.x, b.y, b.w, y - b.y) else: rect(b.x, y, b.w, b.y + b.h - y)
      if hidden.h > 0: ui.rect(hidden, tint)
      if s.y >= b.y and s.y <= b.y + b.h:
        ui.dashedLine(vec2(b.x, s.y), vec2(b.x + b.w, s.y), col, 8, 5, 1.5)
        ui.chip(name, vec2(b.x + b.w / 2, s.y + (if far: 12'f32 else: -12'f32)), pm(20, 22, 26, 225), col)

proc fmtVec*(v: Vec3): string = &"{fmtNum(v.x)} {fmtNum(v.y)} {fmtNum(v.z)}"

proc sizeLabels(a: App, vi: int, lo, hi: Vec3) =
  ## Width/height labels along the bounds (2D) or the three edge lengths (3D).
  let ui = a.ui
  let cam = a.views[vi].cam
  let size = hi - lo
  if cam.kind == vk3D:
    let c = (lo + hi) / 2
    for (axis, at) in [(0, vec3(c.x, lo.y, hi.z)), (1, vec3(lo.x, c.y, hi.z)), (2, vec3(hi.x, lo.y, c.z))]:
      let (ok, p) = a.toScreen(vi, at)
      if ok: ui.chip(["X", "Y", "Z"][axis] & ": " & fmtNum(size[axis]), p)
    return
  let ax = cam.kind.axes
  let (o1, p1) = a.toScreen(vi, lo)
  let (o2, p2) = a.toScreen(vi, hi)
  if not (o1 and o2): return
  let (x0, x1, y0, y1) = (min(p1.x, p2.x), max(p1.x, p2.x), min(p1.y, p2.y), max(p1.y, p2.y))
  let (ri, ui2) = (axisIndex(ax.right), axisIndex(ax.up))
  ui.chip(axisName(ax.right) & ": " & fmtNum(size[ri]), vec2((x0 + x1) / 2, y0 - 12))
  let t = axisName(ax.up) & ": " & fmtNum(size[ui2])
  ui.chip(t, vec2(x0 - ui.textSize(t, FontSmall).x / 2 - 12, (y0 + y1) / 2))

proc clipPointAt(a: App, vi: int, m: Vec2, help: bool): (bool, ClipPoint)
proc setViewKind*(a: App, vi: int, next: ViewKind)
proc canAddClipPoint(a: App, p: Vec3): bool
proc clipPointNear(a: App, vi: int, m: Vec2): int

proc realtimeWaits*(a: App): string =
  ## What Realtime preview can't start without yet, as "Reading level 0's
  ## sounds (3/7)": its sounds and particles while they load ("" = nothing).
  ## The queue first: every view header asks every frame, and the caches'
  ## checks look at files.
  if (ppSounds in a.previewParts or ppMusic in a.previewParts) and a.loading("sounds") and
     not hasSoundCache():
    return a.loadingText("sounds")
  if ppParticles in a.previewParts and a.loading("particles") and not hasParticleCache():
    return a.loadingText("particles")

proc switchRealtime*(a: App) =
  ## Turns Realtime preview on or off; not on while what it plays still loads.
  if not a.realtime and a.realtimeWaits.len > 0:
    a.say("Realtime preview starts once this is done: " & a.realtimeWaits)
    return
  a.toggleRealtime()

proc headerButton(a: App, r: Rect, icon: string, on: bool, tip: string, alt = false,
                  outline = false, disabled = false): bool =
  ## A toggle in a view's header. alt outlines it in the accent color: the
  ## button's alternate mode is the one shown; outline draws a plain one.
  ## disabled: greyed out, with the tip saying why.
  let ui = a.ui
  if disabled:
    ui.icon(icon & "32", r.xy + r.wh / 2, colTextDisabled)
    ui.tip(r, tip)
    return false
  let hov = ui.hover(r)
  if on: ui.roundedRect(r, colAccentDim, 2)
  elif hov: ui.roundedRect(r, colHover, 2)
  if alt: ui.roundedBorder(r, colAccent, 2, 2)
  elif outline: ui.roundedBorder(r, if on or hov: colTextDim else: colBorder, 2)
  let col = if on or hov: colWhite else: colTextDim
  ui.icon(icon & "32", r.xy + r.wh / 2, col)
  ui.tip(r, tip)
  if hov and ui.pressed():
    ui.consumeClick()
    result = true

proc partsOutline(a: App, r: Rect, on, all: bool) =
  ## A header button with parts to choose from: solid while all of them are
  ## on, dashed with only some, nothing while it's off.
  if not on: return
  if all: a.ui.roundedBorder(r, colAccent, 2, 2)
  else: a.ui.dashedBorder(r, colAccent, 4, 3, 2)

const PanesButtonW = 50'f32   ## A view header's pane layouts dropdown.

proc layoutCells*(layout: PaneLayout, r: Rect): seq[Rect] =
  ## The panes of layout drawn small inside r, in view order (as layoutViews
  ## places them), with a 2 px gap between them.
  let lw = floor(r.w * 0.55)
  let th = floor(r.h * 0.5)
  case layout
  of pl1: @[r]
  of pl2: @[rect(r.x, r.y, lw - 1, r.h), rect(r.x + lw + 1, r.y, r.w - lw - 1, r.h)]
  of pl3: @[rect(r.x, r.y, lw - 1, r.h), rect(r.x + lw + 1, r.y, r.w - lw - 1, th - 1),
            rect(r.x + lw + 1, r.y + th + 1, r.w - lw - 1, r.h - th - 1)]
  of pl4: @[rect(r.x, r.y, lw - 1, th - 1), rect(r.x + lw + 1, r.y, r.w - lw - 1, th - 1),
            rect(r.x, r.y + th + 1, lw - 1, r.h - th - 1),
            rect(r.x + lw + 1, r.y + th + 1, r.w - lw - 1, r.h - th - 1)]

proc drawViewHeader(a: App, vi: int, h: Rect, hot: bool) =
  ## The view's name (and the 3D render mode), then, like UnrealEd's viewport
  ## bar: Realtime preview, Gizmos, Editor-only, the view kind (Top, Front, Side, Perspective) and
  ## the render modes. A mode button pressed again switches to its alternate
  ## (Lighting / Solid, Wireframe / Lit Wireframe).
  let ui = a.ui
  let kind = a.views[vi].cam.kind
  let title = if kind == vk3D: "3D · " & $a.opts.mode else: $kind
  ui.pushClip(h)
  let th = ui.textSize(title).y
  ui.text(title, vec2(h.x + 8, h.y + (h.h - th) / 2).floor, if hot: colText else: colTextDim)
  # The buttons stay put whatever the title says: after the longest one.
  var titleW = 0'f32
  for m in RenderMode: titleW = max(titleW, ui.textSize("3D · " & $m).x)
  for k in ViewKind: titleW = max(titleW, ui.textSize($k).x)
  var x = h.x + 8 + titleW + 12
  let bw = 36'f32
  # Overlays and the pane layouts keep the header's right end at any width;
  # the rest is cut off before them.
  let fixedX = max(h.x, h.x + h.w - 4 - (bw + 4 + PanesButtonW))
  ui.pushClip(rect(h.x, h.y, max(0'f32, fixedX - 4 - h.x), h.h))
  proc next(): Rect =
    result = rect(x, h.y + 3, bw, h.h - 6)
    x += bw + 4
  proc separator() =
    x += 7
    ui.rect(rect(x, h.y + 11, 1, h.h - 22), colSeparator)
    x += 10
  # Right click: what it plays.
  let rt = next()
  let waits = if a.realtime: "" else: a.realtimeWaits
  let clicked = a.headerButton(rt, "gamepad", a.realtime,
                    if waits.len > 0: "Realtime preview: still loading. " & waits &
                                      ". Right click to choose what it plays"
                    else: "Realtime preview: animated vertex lighting plays, Sound objects can be heard " &
                          "from the 3D camera and the level music plays. Right click to choose which",
                    disabled = waits.len > 0)
  a.partsOutline(rt, a.realtime, a.previewParts == {PreviewPart.low .. PreviewPart.high})
  if clicked:
    if a.proj != nil: a.switchRealtime()
  elif ui.hover(rt) and ui.pressed(MouseRight):
    a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, realtime: true)
    a.menuSys.openContext(ui.mouse)
  # Right click: which object types.
  let gz = next()
  let gzClicked = a.headerButton(gz, "gizmo", a.showGizmos,
                    "Gizmos: the objects' boxes, light shapes, direction arrows and volumes. " &
                    "Selected objects keep theirs. Right click to choose which types")
  a.partsOutline(gz, a.showGizmos, a.gizmoHidden.len == 0)
  if gzClicked:
    if a.proj != nil: a.showGizmos = not a.showGizmos
  elif ui.hover(gz) and ui.pressed(MouseRight):
    a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, gizmos: true)
    a.menuSys.openContext(ui.mouse)
  # Right click: which of them.
  let eo = next()
  let eoClicked = a.headerButton(eo, "eye", a.showEditorOnly,
                    "Editor-only: what the game never draws. Invisible faces (the light cyan faces " &
                    "flagged Invisible: invisible walls, stair ramps; hidden ones can't be clicked " &
                    "either) and objects' Notes over them in the 3D view. Right click to choose which")
  a.partsOutline(eo, a.showEditorOnly, a.editorOnlyParts == {EditorOnlyPart.low .. EditorOnlyPart.high})
  if eoClicked:
    a.switchEditorOnly()
  elif ui.hover(eo) and ui.pressed(MouseRight):
    a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, editorOnly: true)
    a.menuSys.openContext(ui.mouse)
  separator()
  for (letter, k, name) in [("T", vkTop, "Top"), ("F", vkFront, "Front"), ("S", vkSide, "Side"),
                            ("P", vk3D, "Perspective (3D)")]:
    if a.headerButton(next(), "letter" & letter, kind == k, name & " view", outline = true):
      a.setViewKind(vi, k)
  separator()
  let mode = a.opts.mode
  for (m, alt, icon, altIcon) in [(rmDynamicLight, rmDynamicLight, "bulb", "bulb"),
                                  (rmUnlit, rmUnlit, "image", "image"),
                                  (rmLighting, rmSolid, "contrast", "solid"),
                                  (rmWireframe, rmLitWireframe, "cube", "cube")]:
    let isAlt = alt != m and mode == alt
    let tip = case m
      of rmDynamicLight: "Dynamic Light: textures lit by the vertex lighting"
      of rmUnlit: "Unlit: textures at full brightness"
      of rmLighting: "Lighting: the vertex lighting alone, no textures. " &
                     "Press again for Solid: plain gray faces, lit as in Blender's Solid view"
      else: "Wireframe: edges only. Press again for Lit Wireframe: edges in their vertex lighting colors"
    if a.headerButton(next(), (if isAlt: altIcon else: icon), mode in [m, alt], tip, isAlt):
      a.opts.mode = if mode == m: alt elif mode == alt: m else: m
  # On the right (after the render modes when the view is narrow): Take Photo
  # (3D views) and Bake Light, then Overlays and the pane layouts.
  let bakeW = ui.textSize("Bake Light").x + 20
  let rightW = (if kind == vk3D: bw + 4 else: 0'f32) + bakeW + 4
  x = max(x + 7, fixedX - rightW)
  if kind == vk3D:
    let pr = next()
    let photoClicked = a.headerButton(pr, "camera", false,
                      "Take Photo: this view as the game draws it (no grid, selection, gizmos or " &
                      "editor-only faces), saved as the project's preview.png. Build puts it next to " &
                      "the level: Arklite shows it as the map's picture on the Join page. Right click " &
                      "to choose what it leaves out",
                      disabled = a.proj == nil)
    # Dashed while it leaves something out (as Gizmos with some types hidden).
    a.partsOutline(pr, a.photoNoKonoko, false)
    if photoClicked:
      let app = a
      a.afterFrame.add proc() = app.takePhoto(vi)
    elif a.proj != nil and ui.hover(pr) and ui.pressed(MouseRight):
      a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, photo: true)
      a.menuSys.openContext(ui.mouse)
  # Bake Light: solid outline while it bakes automatically with the indirect
  # light, dashed without it, none while only the button bakes.
  let br = rect(x, h.y + 3, bakeW, h.h - 6)
  x += bakeW + 4
  let canBake = a.proj != nil and a.geo != nil
  let auto = a.proj != nil and a.proj.autoBake
  let stale = canBake and (a.bakeKey != a.lightingKey or a.indirectStale)
  let bakeTip = (if a.proj == nil: "Bake Light: no level open"
                 elif a.geo == nil: "Bake Light: this project has no editable geometry to light"
                 else: "Bake Light: works out every corner's vertex lighting again, bounced light included (" &
                       (if stale: "not baked since the last change" else: "baked") & "). Right click to " &
                       "bake automatically, and whether automatic bakes do the indirect light too")
  if canBake:
    # Blue while there's something to bake, as Level properties' Bake light.
    let primary = if auto: a.indirectStale and not a.proj.autoBounce else: stale
    let hov = ui.hover(br)
    let down = hov and ui.down()
    ui.roundedRect(br, (if primary: (if hov: colAccentHover else: colAccent)
                        elif down: colPressed elif hov: colHover else: colPanelRaised), 2)
    if not primary: ui.roundedBorder(br, colBorder, 2)
    a.partsOutline(br, auto, a.proj.autoBounce)
    ui.textIn("Bake Light", br, if primary: colOnAccent else: colText, h = CenterAlign)
    if hov and ui.pressed():
      ui.consumeClick()
      a.bakeLights()
    elif hov and ui.pressed(MouseRight):
      a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, bake: true)
      a.menuSys.openContext(ui.mouse)
  else:
    ui.textIn("Bake Light", br, colTextDisabled, h = CenterAlign)
  ui.tip(br, bakeTip)
  ui.popClip()
  # Overlays: its popover (panels.nim drawOverlays) opens under this button,
  # drawn by the panels from the next frame on.
  x = fixedX
  let ov = next()
  let ovOpen = a.overlaysOpen and a.overlaysView == vi
  if a.headerButton(ov, "overlays", ovOpen, "Overlays: the grid's color, opacity and thickness, " &
                    "entity directions, the 3D camera's FOV and near clip, and the poly count"):
    a.overlaysOpen = not ovOpen
    a.overlaysView = vi
  if a.overlaysOpen and a.overlaysView == vi:
    a.overlaysAnchor = ov
    a.overlaysAnchorFrame = a.frameNo
  # The pane layouts: a drawing of the current one, a menu of all of them.
  let pr = rect(x, h.y + 3, PanesButtonW, h.h - 6)
  x += PanesButtonW + 4
  let hov = ui.hover(pr)
  if hov: ui.roundedRect(pr, colHover, 2)
  let col = if hov: colWhite else: colTextDim
  let shown = if a.maximized >= 0: pl1 else: a.layout
  let cells = rect(pr.x + 8, floor(pr.y + pr.h / 2 - 8), 24, 16)
  for i, c in layoutCells(shown, cells):
    let v = if a.maximized >= 0: a.maximized else: i
    if a.views[v].cam.kind == vk3D: ui.rect(c, col)
    else: ui.border(c, col)
  ui.icon("expand16", vec2(pr.x + pr.w - 11, pr.y + pr.h / 2), col)
  ui.tip(pr, "Pane layouts: " & (if a.maximized >= 0: "a view maximized" else: $a.layout) &
             ". Click to choose one, or to maximize the current view")
  if hov and ui.pressed():
    ui.consumeClick()
    a.ctx = CtxMenu(pos: vec2(pr.x, pr.y + pr.h), view: -1, face: -1, panes: true)
    a.menuSys.openContext(vec2(pr.x, pr.y + pr.h))
  ui.popClip()

const
  NotesRangeHidden = 120'f32    ## How far an object's Notes show when a surface is in front
                                ## of them (no farther than a.notesRange, the menu's bar).
  NotesMax = 48                 ## Most notes drawn at once (the nearest).

proc drawSoundAreas(a: App, vi: int) =
  ## Sound effect on: a note over each Sound object, its sound named on hover.
  ## In the 3D view only near ones that a wall doesn't hide, but selected ones.
  let ui = a.ui
  let body = a.views[vi].viewBody
  let cam = a.views[vi].cam
  for o in a.objects:
    if o.tag != "SNDG" or not a.visible(o) or not a.entityGizmo(o) or a.objSliced(vi, o): continue
    let (box, lo, hi) = o.extentBox
    let center = if box: (lo + hi) / 2 else: o.pos
    let (ok, p) = a.toScreen(vi, center)
    if not ok or not p.inside(body): continue
    if cam.kind == vk3D and not o.selected and
       ((center - cam.pos).length > a.notesRange or a.hiddenFrom(center, cam.pos, o.objectCode)): continue
    let badge = rect(floor(p.x - 12), floor(p.y - 28), 24, 24)
    ui.roundedRect(badge, colPanel, 4)
    ui.roundedBorder(badge, if o.selected: colAccent else: colBorder, 4)
    ui.icon("music20", badge.xy + badge.wh / 2, colWhite)
    ui.tip(badge, "Sound area: " & o.node.xpath("OSD/Class").str)

proc drawNotes(a: App, vi: int) =
  ## Objects' Notes floating over them in the 3D view, nearest on top.
  let ui = a.ui
  if not a.showNotes: return
  let v = a.views[vi]
  let b = v.viewBody
  let eye = v.cam.pos
  var near: seq[(float32, LevelObject, Vec3)]
  for o in a.objects:
    if not a.visible(o): continue
    let dist = (o.pos - eye).length
    if dist > a.notesRange: continue
    let n = o.node.xpath("OSD/Notes")
    if n == nil or n.str.strip.len == 0: continue
    let (lo, hi) = o.pickBox
    let at = vec3((lo.x + hi.x) / 2, hi.y + 2, (lo.z + hi.z) / 2)
    near.add ((at - eye).length, o, at)
  near.sort(proc(x, y: (float32, LevelObject, Vec3)): int = cmp(x[0], y[0]))
  var shown: seq[(float32, LevelObject, Vec2, float32)]
  for (dist, o, at) in near:
    if shown.len >= NotesMax: break
    let (ok, p) = a.toScreen(vi, at)
    if not ok or not p.inside(b): continue
    let limit = if a.hiddenFrom(at, eye, o.objectCode): min(NotesRangeHidden, a.notesRange)
                else: a.notesRange
    if dist > limit: continue
    # Fade out over the last fifth of the range.
    let fade = min(max((limit - dist) / (limit * 0.2'f32), 0'f32), 1'f32).float32
    shown.add (dist, o, p, fade)
  for k in countdown(shown.high, 0):
    let (_, o, p, fade) = shown[k]
    let text = o.node.xpath("OSD/Notes").str.strip.splitLines.join(" ")
    let lines = ui.wrapText(text, 220, 4, FontSmall)
    if lines.len == 0: continue
    let lh = ui.textSize("Ag", FontSmall).y
    var w = 0'f32
    for l in lines: w = max(w, ui.textSize(l, FontSmall).x)
    let sz = vec2(w + 12, lh * lines.len.float32 + 6)
    let r = rect(floor(p.x - sz.x / 2), floor(p.y - sz.y - 6), sz.x, sz.y)
    let al = (fade * 255).int
    ui.roundedRect(r, pm(30, 28, 18, (fade * 215).int), 4)
    ui.uiLine(vec2(p.x, r.y + r.h), p, pm(255, 220, 120, al div 2), 1)
    for j, l in lines:
      ui.text(l, vec2(r.x + 6, r.y + 3 + lh * j.float32), pm(255, 236, 170, al), FontSmall)

proc drawViewOverlays*(a: App) =
  ## View headers, handles, labels and the lasso (drawn by the UI layer).
  let ui = a.ui
  let (sok, slo, shi) = a.selectionBounds
  # Group boxes: the selected groups' and the open ones', named.
  var boxes, dashed: seq[(Vec3, Vec3, string, ColorRGBX)]
  if a.proj != nil and a.groups.len > 0:
    let units = a.selectedUnits[0]
    let outlines = a.linkedOutlines
    # Every box from one pass over the level (per group, it took most of a
    # frame with a whole map's groups selected).
    let bs = a.groupBoxes(units & a.openGroups & outlines)
    var k = 0
    for u in units:
      let (ok, lo, hi) = bs[k]
      inc k
      let n = a.linkedCount(u)
      if ok: boxes.add (lo, hi, a.groupName(u) & (if n > 1: &" (linked ×{n})" else: ""), pm(255, 170, 60))
    for g in a.openGroups:
      let (ok, lo, hi) = bs[k]
      inc k
      if ok: boxes.add (lo, hi, a.groupName(g) & " (open)", pm(120, 200, 255))
    # The linked copies an edit of the selection reaches: dashed.
    for g in outlines:
      let (ok, lo, hi) = bs[k]
      inc k
      if ok: dashed.add (lo, hi, a.groupName(g) & " (linked)", pm(255, 170, 60))
  for i in 0 .. 3:
    let v = a.views[i]
    if v.rect.w < 2: continue
    let h = rect(v.rect.x, v.rect.y, v.rect.w, ViewHeader)
    let hot = a.hoverView == i
    ui.rect(h, if hot: colPanelRaised else: colPanel)
    a.drawViewHeader(i, h, hot)
    let b = v.viewBody
    if hot: ui.border(b, pm(157, 140, 255, 140))
    if a.proj == nil: continue
    ui.pushClip(b)
    a.drawSliceMark(i)
    let is3D = v.cam.kind == vk3D
    # Size of the selection: always in 2D, in 3D while hovering it or dragging.
    if sok and a.tool notin {toolVertex, toolEdge, toolFace} and not a.objScaleShown and
       (not is3D or a.drag.kind in {dkMove, dkScale, dkGizmo} or
        (hot and a.hoveringSelection(i))) and not a.slicedBox(i, slo, shi):
      a.sizeLabels(i, slo, shi)
    # Handles of the vertex/edge/face tools.
    if a.tool in {toolVertex, toolEdge, toolFace}:
      let col = if a.tool == toolVertex: pm(255, 220, 40) else: pm(255, 220, 40)
      for hd in a.handles:
        if a.handleSliced(i, hd): continue
        let (ok, p) = a.toScreen(i, hd.pos)
        if not ok: continue
        let sel = hd.id in a.selHandles
        ui.uiCircle(p, 4, if sel: pm(255, 60, 60) else: col, filled = true)
        if hd.id == a.hoverHandle and hot:
          ui.uiCircle(p, 7, pm(255, 60, 60), 1.5)
          ui.chip(fmtVec(hd.pos), p + vec2(0, -18), pm(200, 30, 30, 235), colWhite)
    # Rotate tool handle.
    if a.tool == toolRotate and sok and not a.slicedBox(i, slo, shi):
      let (ok, c) = a.toScreen(i, a.rotCenter)
      if ok:
        if is3D:
          for axis in 0 .. 2:
            let pts = a.ringPoints(i, axis)
            let hotRing = a.hoverHandle == "ring" & $axis or (a.drag.kind == dkRotate and
                          a.drag.axisIdx == axis)
            let col = axisColor(axis).toUi
            for k in 0 ..< pts.len - 1:
              let (o1, p1) = a.toScreen(i, pts[k])
              let (o2, p2) = a.toScreen(i, pts[k + 1])
              if o1 and o2: ui.uiLine(p1, p2, col, if hotRing: 3.0 else: 1.5)
        else:
          let axis = axisIndex(v.cam.kind.axes.toViewer)
          ui.uiCircle(c, RotateRingPx, axisColor(axis).toUi,
                      if a.hoverHandle == "ring" & $axis and hot: 3.0 else: 1.5)
        ui.uiCircle(c, 5, pm(255, 220, 40), filled = true)
        if a.hoverHandle == "center" and hot:
          ui.uiCircle(c, 8, pm(255, 60, 60), 1.5)
          ui.chip(fmtVec(a.rotCenter), c + vec2(0, -20))
        if a.drag.kind == dkRotate and a.drag.view == i:
          ui.chip(fmtNum(a.drag.angle) & "°", c + vec2(0, 22))
    # Spin extrude: the anchor, and where a click would put it.
    if a.tool == toolSpin:
      let dragging = a.drag.kind == dkSpinAnchor
      if hot and not dragging and a.drag.kind == dkNone and a.spinHover.ok and a.spinHover.view == i and
         not (a.spinAnchorSet and (a.spinHover.pos - a.spinAnchor).length < 1e-4):
        let (ok, q) = a.toScreen(i, a.spinHover.pos)
        if ok:
          ui.uiCircle(q, 6, pm(255, 220, 40, 220), 1.5)
          ui.chip(fmtVec(a.spinHover.pos), q + vec2(0, -20))
      if a.spinAnchorSet:
        let (ok, c) = a.toScreen(i, a.spinAnchor)
        if ok:
          ui.uiCircle(c, 9, axisColor(a.spinAxis).toUi, 2)
          ui.uiCircle(c, 5, pm(255, 220, 40), filled = true)
          if dragging and a.drag.view == i: ui.chip(fmtVec(a.spinAnchor), c + vec2(0, -22))
    # Array: each copy's base, the end point, and where a click would put it.
    if a.tool == toolArray:
      let dragging = a.drag.kind == dkArrayEnd
      if hot and not dragging and a.drag.kind == dkNone and a.arrayHover.ok and a.arrayHover.view == i and
         not (a.arrayEndSet and (a.arrayHover.pos - a.arrayEnd).length < 1e-4):
        let (ok, q) = a.toScreen(i, a.arrayHover.pos)
        if ok:
          ui.uiCircle(q, 6, pm(255, 220, 40, 220), 1.5)
          ui.chip(fmtVec(a.arrayHover.pos), q + vec2(0, -20))
      let plan = a.arrayPlan
      if plan.err.len == 0:
        for off in plan.offsets:
          let (ok, q) = a.toScreen(i, plan.start + off)
          if ok: ui.uiCircle(q, 3, pm(80, 200, 255), filled = true)
        if plan.shift.length >= 1e-6:
          let (ok, q) = a.toScreen(i, plan.start + plan.shift)
          if ok: ui.uiCircle(q, 4, pm(80, 200, 255), 1.5)
      if a.arrayEndSet:
        let (ok, c) = a.toScreen(i, a.arrayEnd)
        if ok:
          ui.uiCircle(c, 9, pm(80, 200, 255), 2)
          ui.uiCircle(c, 5, pm(255, 220, 40), filled = true)
          if dragging and a.drag.view == i: ui.chip(fmtVec(a.arrayEnd), c + vec2(0, -22))
    # Furniture scale gizmo.
    if a.objScaleShown and not a.slicedBox(i, slo, shi):
      let dragging = a.drag.kind == dkScaleObj
      let all = dragging and (a.drag.scaleAxes == vec3(1, 1, 1) or a.mods.s)
      for (axis, p, q) in a.objScaleHandles(i):
        let active = all or (dragging and a.drag.scaleAxes[axis] > 0) or
                     (not dragging and hot and a.hoverHandle == "scale" & $axis)
        if dragging and not active: continue
        let col = if active: HandleCol.toUi else: axisColor(axis).toUi
        let dir = (q - p).normalize
        ui.uiLine(p, q - dir * 5, col, if active: 3.0 else: 2.0)
        ui.rect(rect(q.x - 5, q.y - 5, 10, 10), col)
        ui.text(["X", "Y", "Z"][axis], q + dir * 9 + vec2(-4, -8), col, FontSmall)
      let (okc, c) = a.toScreen(i, a.objScaleCenter)
      if okc:
        let midHot = (dragging and a.drag.scaleAxes == vec3(1, 1, 1)) or
                     (not dragging and hot and a.hoverHandle == "scaleAll")
        let mc = if midHot: HandleCol.toUi else: pm(235, 235, 235)
        ui.rect(rect(c.x - 6, c.y - 6, 12, 12), pm(235, 235, 235, if midHot: 200 else: 60))
        let k = [c + vec2(-6, -6), c + vec2(6, -6), c + vec2(6, 6), c + vec2(-6, 6)]
        for j in 0 .. 3: ui.uiLine(k[j], k[(j + 1) mod 4], mc, if midHot: 2.0 else: 1.5)
        if dragging and a.drag.view == i and a.drag.objs.len > 0:
          ui.chip("Scale " & fmtVec(a.drag.objs[0].scale), c + vec2(0, 24))
    # Scale tool handles.
    elif a.tool == toolScale and sok:
      for (s, p) in a.scaleHandles(i):
        let (ok, q) = a.toScreen(i, p)
        if ok: ui.uiCircle(q, 3.5, pm(110, 230, 110), filled = true)
    # Translation gizmo on selected entities.
    if a.gizmoShown:
      let dragging = a.drag.kind == dkGizmo
      let dragAxis = a.drag.axisIdx
      for (n, quad) in a.gizmoSquares(i):
        let active = (dragging and a.drag.onPlane and dragAxis == n) or
                     (not dragging and hot and a.hoverHandle == "plane" & $n)
        if dragging and not active: continue
        let c = if active: HandleCol else: axisColor(n)
        let fill = pm(c[0].int, c[1].int, c[2].int, if active: 150 else: 70)
        ui.uiTriangle(quad[0], quad[1], quad[2], fill)
        ui.uiTriangle(quad[0], quad[2], quad[3], fill)
        for k in 0 .. 3: ui.uiLine(quad[k], quad[(k + 1) mod 4], c.toUi, if active: 2.0 else: 1.0)
      let arrows = a.gizmoArrows(i)
      for (axis, p, q) in arrows:
        # A dragged square keeps its two arrows.
        let active = (dragging and not a.drag.onPlane and dragAxis == axis) or
                     (dragging and a.drag.onPlane and axis != dragAxis) or
                     (not dragging and hot and a.hoverHandle == "axis" & $axis)
        if dragging and not active: continue
        let col = if active: HandleCol.toUi else: axisColor(axis).toUi
        let dir = (q - p).normalize
        let side = vec2(-dir.y, dir.x)
        let head = 12'f32
        let neck = q - dir * head
        ui.uiLine(p, neck, col, if active: 3.0 else: 2.0)
        ui.uiTriangle(q, neck + side * 5, neck - side * 5, col)
        ui.text(["X", "Y", "Z"][axis], q + dir * 6 + vec2(-4, -8), col, FontSmall)
      if arrows.len > 0: ui.uiCircle(arrows[0].base, 3, pm(235, 235, 235), filled = true)
    # Volume face handles.
    for k, (o, f, p) in a.boxHandles(i):
      let (ok, q) = a.toScreen(i, p)
      if not ok: continue
      let active = if a.drag.kind == dkBoxFace: a.drag.objs[0] == o and a.drag.face == f
                   else: hot and a.hoverHandle == "box" & $k
      let sel = a.boxFaceSelected(o, f)
      ui.uiCircle(q, 4, if active or sel: pm(255, 60, 60) else: pm(255, 220, 40), filled = true)
      if active:
        ui.uiCircle(q, 7, pm(255, 60, 60), 1.5)
        let ax = f div 2
        let (_, lo, hi) = o.volumeRange
        let letter = ["X", "Y", "Z"][ax]
        let label = if o.tag == "TRGV": "Size " & letter & ": " & fmtNum(hi[ax] - lo[ax])
                    else: (if f mod 2 == 0: "Min " else: "Max ") & letter & ": " &
                          fmtNum(if f mod 2 == 0: lo[ax] else: hi[ax]) &
                          "  (size " & fmtNum(hi[ax] - lo[ax]) & ")"
        ui.chip(label, q + vec2(0, -18), pm(200, 30, 30, 235), colWhite)
    # Brush tool: the shape's corners as handles, and a brush's size in 3D
    # (TrenchBroom shows its bounds there).
    if a.tool == toolBrush:
      let s = a.assembleShape
      var seen: HashSet[string]
      for poly in s.polys:
        for p in poly:
          if seen.containsOrIncl(pkey(p)): continue
          let (ok, q) = a.toScreen(i, p)
          if ok: ui.uiCircle(q, 4, HandleCol.toUi, filled = true)
      if is3D and s.planes.len > 0:
        var (lo, hi) = (vec3(Inf.float32), vec3(-Inf.float32))
        for p in s.pts:
          lo = min(lo, p)
          hi = max(hi, p)
        a.sizeLabels(i, lo, hi)
    # Clip points and their positions; the hovered or dragged one highlighted,
    # and where a click would put the next one (TrenchBroom's renderFeedback).
    if a.tool == toolClip:
      let dragging = a.drag.kind in {dkClipNew, dkClipPoint}
      let hotPoint =
        if a.drag.kind == dkClipPoint: a.drag.clipIndex
        elif a.drag.kind == dkClipNew: a.clipPoints.high
        elif hot: a.clipPointNear(i, ui.mouse)
        else: -1
      for k, p in a.clipPoints:
        let (ok, q) = a.toScreen(i, p.pos)
        if not ok: continue
        ui.uiCircle(q, 4, pm(255, 150, 40, 255), filled = true)
        if k == hotPoint: ui.uiCircle(q, 7, colWhite, 2)
        ui.chip(fmtVec(p.pos), q + vec2(0, -16), pm(200, 110, 20, 235), colWhite)
      # The start or end edge the Lock tilt cut goes through, thick and named.
      let (pok, pe0, pe1) = a.clipPivotEdge
      if pok:
        # Only the part in front of the camera and in the view: a long edge
        # running behind the camera still shows (segToScreen).
        let col = pm(90, 230, 255, 255)
        var (sok, q0, q1) = (false, vec2(0, 0), vec2(0, 0))
        if pe0 == pe1:
          let (ok, q) = a.toScreen(i, pe0)
          (sok, q0, q1) = (ok, q, q)
        else: (sok, q0, q1) = a.segToScreen(i, pe0, pe1)
        if sok:
          if pe0 == pe1: ui.uiCircle(q0, 5, col, filled = true)
          else: ui.uiLine(q0, q1, col, 4)
          ui.chip(if a.clipAtEnd: "End edge" else: "Start edge", (q0 + q1) / 2 + vec2(0, 18),
                  pm(30, 120, 150, 235), colWhite)
      if hot and not dragging and a.drag.kind == dkNone and hotPoint < 0 and ui.mouse.inside(b):
        let (ok, cp) = a.clipPointAt(i, ui.mouse, help = false)
        if ok and a.canAddClipPoint(cp.pos):
          let (sok, q) = a.toScreen(i, cp.pos)
          if sok: ui.uiCircle(q, 4, pm(255, 150, 40, 160), 1.5)
    # Move / draw feedback.
    case a.drag.kind
    of dkMove, dkHandles, dkGizmo:
      if a.drag.moved:
        var parts: seq[string]
        for k in 0 .. 2:
          if abs(a.drag.lastDelta[k]) > 1e-4: parts.add ["X", "Y", "Z"][k] & ": " & fmtNum(a.drag.lastDelta[k])
        let (ok, p) = a.toScreen(i, a.drag.startWorld + a.drag.lastDelta / 2)
        if ok and parts.len > 0: ui.chip(parts.join("  "), p + vec2(0, -14))
    of dkDraw:
      let (lo, hi) = a.drawExtent
      a.sizeLabels(i, lo, hi)
    else: discard
    for bi, (lo, hi, name, col) in boxes & dashed:
      if a.slicedBox(i, lo, hi): continue
      let dash = bi >= boxes.len
      var k: array[8, (bool, Vec2)]
      for c in 0 .. 7:
        k[c] = a.toScreen(i, vec3(if (c and 1) != 0: hi.x else: lo.x, if (c and 2) != 0: hi.y else: lo.y,
                                  if (c and 4) != 0: hi.z else: lo.z))
      for c in 0 .. 7:
        for bit in [1, 2, 4]:
          let d = c or bit
          if d != c and k[c][0] and k[d][0]:
            if dash: ui.dashedLine(k[c][1], k[d][1], col, 6, 4, clip = v.viewBody)
            else: ui.uiLine(k[c][1], k[d][1], col, 1.0)
      var top = vec2(Inf.float32, Inf.float32)
      for c in 0 .. 7:
        if k[c][0] and k[c][1].y < top.y: top = k[c][1]
      if top.y < Inf: ui.chip(name, top + vec2(0, -12), pm(20, 22, 26, 225), col)
    if a.openGroups.len > 0:
      var path: seq[string]
      for g in a.openGroups: path.add a.groupName(g)
      ui.chip("Group: " & path.join(" > ") & "  (Esc or double-click outside to close)",
              vec2(b.x + b.w / 2, b.y + 14), pm(30, 60, 90, 235), colWhite)
    # Object names in 2D: selected and hovered ones (all with View ▸ Object names).
    if not is3D:
      var n = 0
      for o in a.objects:
        if not (o.selected or o == a.hoverObj or (a.showObjectNames and a.entityGizmo(o))) or
           not a.visible(o) or a.objSliced(i, o): continue
        let (ok, p) = a.toScreen(i, o.pos)
        if ok and p.inside(b): ui.text(o.label, p + vec2(8, -18), colText, FontSmall)
        inc n
        if n > 300: break
    else:
      a.drawNotes(i)
    if a.soundEffectsOn: a.drawSoundAreas(i)
    ui.popClip()
  if a.drag.kind in {dkBox, dkSelRect}:
    let v = a.views[a.drag.view]
    let p0 = a.drag.startMouse
    let p1 = ui.mouse
    let r = rect(min(p0.x, p1.x), min(p0.y, p1.y), abs(p1.x - p0.x), abs(p1.y - p0.y))
    ui.pushClip(v.viewBody)
    ui.rect(r, colAccentDim)
    ui.border(r, colAccent)
    ui.popClip()

proc particlePanelRect*(a: App): Rect =
  ## Where the particle panel goes, while Particle objects are selected: over
  ## the 3D view (they only draw there), else the first view showing.
  if a.proj == nil or not a.selection.anyIt(it.tag == "PART"): return
  var view = -1
  for i in 0 .. 3:
    if a.views[i].rect.w < 2: continue
    if view < 0 or a.views[i].cam.kind == vk3D and a.views[view].cam.kind != vk3D: view = i
  if view < 0: return
  let b = a.views[view].viewBody
  let (w, h) = (3 * 36 + 2 * 4 + 12 + 12'f32, 38 + 12'f32)
  if b.w < w + 24 or b.h < h + 24: return
  rect(b.x + b.w - w - 12, b.y + b.h - h - 12, w, h)

const
  ToolBarPad* = 5'f32
  ToolBarGap* = 2'f32        ## Between its buttons.
  ToolBarMaxCols* = 3
  ToolBarDefaultButton* = 28 ## Its buttons' side, as dragged by its bottom edge:
  ToolBarMinButton* = 24
  ToolBarMaxButton* = 64
  ToolBarSepH* = 8'f32       ## The separator between its first two groups.
  ToolBarGrip* = 4'f32       ## How far past its edges they can be grabbed.

proc toolBarLines(n, cols: int): int = (n + cols - 1) div cols

proc toolBarLineCount(cols: int): int =
  ## Its lines of buttons: two rows of three, the four building tools, a blank
  ## row, three more, a blank row, a row of four toggles and the grid size's
  ## own row.
  3 * toolBarLines(3, cols) + 2 * toolBarLines(4, cols) + 3

proc toolBarSize*(cols, button: int): Vec2 =
  ## The views' tool bar with cols buttons a row of side button (panels.nim
  ## drawToolsBar), the separator under its first group included.
  let step = button.float32 + ToolBarGap
  vec2(2 * ToolBarPad + cols.float32 * step - ToolBarGap,
       2 * ToolBarPad + toolBarLineCount(cols).float32 * step - ToolBarGap + ToolBarSepH)

proc toolBarButtonFor*(cols: int, height: float32): int =
  ## The button side whose bar is height tall (its bottom edge dragged there).
  let step = (height - 2 * ToolBarPad + ToolBarGap - ToolBarSepH) / toolBarLineCount(cols).float32
  clamp(int(round(step - ToolBarGap)), ToolBarMinButton, ToolBarMaxButton)

proc toolBarBody*(a: App): Rect =
  ## The view the tool bar floats in: the first one showing.
  if a.proj == nil: return
  for i in 0 .. 3:
    if a.views[i].rect.w >= 2: return a.views[i].viewBody

proc toolBarCols*(a: App): int =
  ## Buttons a row as drawn: the dragged ones while its right edge or corner
  ## is dragged (0: it will hide), else 0 while hidden.
  if a.splitDrag in ["toolbar.right", "toolbar.corner"]: a.toolBarDragCols
  elif a.toolBarHidden: 0
  else: a.toolBarColumns

proc toolBarTop*(a: App): float32 =
  ## Where the tool bar (or its arrow) starts: 8 under its view's top (the
  ## tool options row sits beside it).
  a.toolBarBody.y + 8

proc toolBarButtonSide*(a: App): int =
  ## Its buttons' side as drawn: the set one (the dragged one while its
  ## bottom edge or corner is dragged), smaller when the view is too short or
  ## too narrow for it (down to ToolBarMinButton; the set one comes back as
  ## the view grows).
  result = if a.splitDrag in ["toolbar.bottom", "toolbar.corner"]: a.toolBarDragButton else: a.toolBarButton
  let b = a.toolBarBody
  if b.w <= 0: return
  let cols = max(1, a.toolBarCols).float32
  let lines = toolBarLineCount(max(1, a.toolBarCols)).float32
  # 8 around it on each side (toolBarRect), from its top.
  let room = b.y + b.h - 8 - a.toolBarTop
  let byH = (room - 2 * ToolBarPad + ToolBarGap - ToolBarSepH) / lines - ToolBarGap
  let byW = (b.w - 16 - 2 * ToolBarPad + ToolBarGap) / cols - ToolBarGap
  result = clamp(int(floor(min(byH, byW))), ToolBarMinButton, result)

proc toolBarRect*(a: App): Rect =
  ## The tool bar, empty while hidden.
  let b = a.toolBarBody
  let cols = a.toolBarCols
  if b.w <= 0 or cols <= 0: return
  let s = toolBarSize(cols, a.toolBarButtonSide)
  rect(b.x + 8, a.toolBarTop, s.x, s.y)

proc toolBarRestoreRect*(a: App): Rect =
  ## The arrow that shows the hidden tool bar again.
  let b = a.toolBarBody
  if b.w <= 0 or a.toolBarCols > 0: return
  rect(b.x, a.toolBarTop, 16, 32)

proc toolBarArea*(a: App): Rect =
  ## What the views leave to the tool bar: it, its edge's grip, or its arrow.
  let r = a.toolBarRect
  if r.w > 0: rect(r.x, r.y, r.w + ToolBarGrip, r.h + ToolBarGrip) else: a.toolBarRestoreRect

const ToolRowH* = 32'f32   ## The floating tool options row (panels.nim drawToolOptions).

proc toolRowLeft(a: App): float32 =
  ## Where it starts: 8 right of the tool bar, or of its arrow while hidden.
  let r = a.toolBarRect
  if r.w > 0: return r.x + r.w + 8
  let arrow = a.toolBarRestoreRect
  if arrow.w > 0: return arrow.x + arrow.w + 8
  a.toolBarBody.x + 8

proc toolRowMaxW*(a: App): float32 =
  ## The widest it may be: from its left to 8 in from its view's right.
  let b = a.toolBarBody
  if b.w > 0: result = max(0'f32, b.x + b.w - 8 - a.toolRowLeft)

proc toolRowRect*(a: App): Rect =
  ## In the tool bar's view, at its top, right of the tool bar; as wide as
  ## its controls were last frame (no wider than toolRowMaxW).
  let b = a.toolBarBody
  if b.w <= 0: return
  let w = min(if a.toolRowW > 0: a.toolRowW else: 480, a.toolRowMaxW)
  if w <= 0: return
  rect(a.toolRowLeft, b.y + 8, w, ToolRowH)

const ToolHintH* = 24'f32   ## The tool hint row under the options row.

proc toolHintRect*(a: App): Rect =
  ## The tool's hint, in a row of its own under the options row (so a hint
  ## that changes never moves the controls), left-aligned with it.
  let b = a.toolBarBody
  if b.w <= 0 or a.toolHintW <= 0: return
  let w = min(a.toolHintW, a.toolRowMaxW)
  if w <= 0: return
  rect(a.toolRowLeft, b.y + 8 + ToolRowH + 4, w, ToolHintH)

const
  SliceBarW* = 22'f32      ## A 2D view's slice slider: as wide as what takes the mouse,
  SliceKnobH* = 10'f32     ## its knob's height,
  SliceBarMinH = 80'f32    ## and the least height it shows at.

proc sliceBarRect*(a: App, vi: int): Rect =
  ## Where 2D view vi's slice slider goes (panels.nim drawSliceBars): down
  ## its right edge, under the tool options row, its hint and the poly count
  ## where they reach that far, above the particle panel. Empty for 3D views
  ## and views too small for it.
  if a.proj == nil or vi notin 0 .. 3 or a.views[vi].rect.w < 2 or a.views[vi].cam.kind == vk3D: return
  let b = a.views[vi].viewBody
  let x = b.x + b.w - 8 - SliceBarW
  var top = b.y + 8
  var bottom = b.y + b.h - 8
  # The floating rows over this view's top-right (only this view's reach
  # down its right edge).
  proc overColumn(r: Rect): bool =
    r.w > 0 and r.x < x + SliceBarW and r.x + r.w > x and r.y < b.y + b.h and r.y + r.h > b.y
  for r in [a.toolRowRect, a.toolHintRect, a.polyCountRect, a.loadLinesRect]:
    if overColumn(r) and r.y < b.y + b.h / 2: top = max(top, r.y + r.h + 6)
  let pp = a.particlePanelRect
  if overColumn(pp): bottom = min(bottom, pp.y - 6)
  if bottom - top < SliceBarMinH or b.w < SliceBarW + 80: return
  rect(x, top, SliceBarW, bottom - top)

proc overSliceBar*(a: App, m: Vec2): bool =
  ## The mouse is over a slice slider, or one is being dragged.
  if a.ui.activeId.startsWith("slice."): return true
  for vi in 0 .. 3:
    let r = a.sliceBarRect(vi)
    if r.w > 0 and m.inside(r): return true

proc drawParticlePanel*(a: App) =
  ## The selected Particle objects' Play, Stop and Loop.
  let r = a.particlePanelRect
  if r.w == 0: return
  let ui = a.ui
  ui.roundedRect(rect(r.x + 1, r.y + 3, r.w, r.h), colShadow, 6)
  ui.roundedRect(r, colPanel, 6)
  ui.roundedBorder(r, colBorder, 6)
  let sources = a.particleSources(a.selection.filterIt(it.tag == "PART"))
  var x = r.x + 6
  proc next(): Rect =
    result = rect(x, r.y + 6, 36, 38)
    x += 40
  let playing = a.particleSim != nil and sources.anyIt(it.id in a.particleSim.played)
  if a.headerButton(next(), "play", playing,
                    "Play: emits from the start, as the level's script would, with or without Realtime preview"):
    for s in sources:
      a.particlePlaying.incl s.id
      a.particlePlayNext.add s.id
  if a.headerButton(next(), "stop", false, "Stop: ends the emission. What's already flying finishes"):
    for s in sources: a.particleHaltNext.add s.id
  x += 6
  ui.rect(rect(x, r.y + 12, 1, r.h - 24), colSeparator)
  x += 7
  if a.headerButton(next(), "loop", a.particleLoop, "Loop: plays again when it finishes"):
    a.particleLoop = not a.particleLoop

# --- shared helpers for drags -----------------------------------------------------------------

proc pointOnView(a: App, vi: int, mouse: Vec2, depthFrom: Vec3): Vec3 =
  ## Where the mouse points in a 2D view, at the depth of depthFrom.
  let cam = a.views[vi].cam
  let r = a.viewRay(vi, mouse)
  let ax = cam.kind.axes
  r.origin - ax.toViewer * ((r.origin - depthFrom).dot(ax.toViewer))

proc dragDelta(a: App, mouse: Vec2, shift: bool): Vec3 =
  ## Movement since the drag started: on the view plane in 2D views, on the
  ## horizontal plane in 3D (vertical with Alt, which can change mid-drag).
  ## Shift locks to the axis moved along most.
  let d = a.drag
  let cam = a.views[d.view].cam
  let r = a.viewRay(d.view, mouse)
  if cam.kind == vk3D:
    if a.window.alt:
      let toCam = cam.pos - d.startWorld
      var n = vec3(toCam.x, 0, toCam.z)
      n = if n.length > 1e-3: n.normalize else: vec3(0, 0, 1)
      let (ok, p) = r.planeHit(d.startWorld, n)
      if ok: result = vec3(0, p.y - d.startWorld.y, 0)
    else:
      let (ok, p) = r.planeHit(d.startWorld, vec3(0, 1, 0))
      if ok: result = vec3(p.x - d.startWorld.x, 0, p.z - d.startWorld.z)
  else:
    result = a.pointOnView(d.view, mouse, d.startWorld) - d.startWorld
  if shift:
    let m = max(abs(result.x), max(abs(result.y), abs(result.z)))
    for i in 0 .. 2:
      if abs(result[i]) < m: result[i] = 0

proc snapOnFace(a: App, p: Vec3, fi: int): Vec3 =
  ## Snaps p to the grid but keeps it on the face's plane (TrenchBroom glues
  ## points placed in 3D to the face they were placed on).
  if not a.snap: return p
  let pl = a.geo.facePlane(a.geo.faces[fi])
  result = a.snapV(p)
  let k = axisIndex(pl.n)
  if abs(pl.n[k]) < 1e-4: return
  var s = pl.d
  for j in 0 .. 2:
    if j != k: s -= pl.n[j] * result[j]
  result[k] = s / pl.n[k]

proc snapOnView(a: App, vi: int, m: Vec2, depthFrom: Vec3): Vec3 =
  ## Where the mouse points in 2D view vi at depthFrom's depth, snapped to the
  ## grid across the view only: the depth is kept as it is.
  result = a.pointOnView(vi, m, depthFrom)
  if not a.snap: return
  let n = a.views[vi].cam.kind.axes.toViewer
  let s = a.snapV(result)
  result = s - n * (s - result).dot(n)

proc assembleDepth(a: App): Vec3 =
  ## The depth the brush tool's points go at in 2D views: the last placed
  ## point's, else the bottom of the latest selection, as 2D drawing does.
  if a.assemblePoints.len > 0: a.assemblePoints[^1] else: a.referenceBounds[0]

# --- spin extrude -----------------------------------------------------------------------------

const SpinSnapPx = 12'f32  ## How near on screen a corner pulls the spin anchor onto it.

proc spinFaceList*(a: App): seq[int] =
  ## The faces Spin extrude turns: the selected ones, in order.
  if a.geo == nil: return
  for fi in a.selFaces:
    if fi in 0 ..< a.geo.faces.len: result.add fi
  result.sort

proc spinAxisVec*(a: App): Vec3 =
  result[clamp(a.spinAxis, 0, 2)] = 1

proc setSpinAnchor*(a: App, p: Vec3) =
  a.spinAnchor = p
  a.spinAnchorSet = true
  a.spinAnchorText = fmtVec(p)

proc spinAnchorAt*(a: App, vi: int, m: Vec2): (bool, Vec3) =
  ## Where a click puts the spin anchor: the corner nearest the mouse within
  ## SpinSnapPx (none a 2D view's slice hides), of the selected faces, their
  ## pieces and the face under the mouse (a rail's inner corner); else in 3D
  ## on the face under the mouse, snapped to the grid on its plane, or in 2D
  ## on the view plane through the selected faces, snapped.
  if a.geo == nil: return
  let g = a.geo
  let faces = a.spinFaceList
  let (hit, hp) = a.faceUnder(vi, m)
  var pieces: HashSet[int32]
  var cands: seq[int]
  for fi in faces:
    cands.add fi
    if g.faces[fi].piece >= 0: pieces.incl g.faces[fi].piece
  if hit >= 0:
    cands.add hit
    if g.faces[hit].piece >= 0: pieces.incl g.faces[hit].piece
  for pc in pieces: cands.add a.facesOfPiece(pc)
  var best = SpinSnapPx
  var seen: HashSet[int32]
  for fi in cands:
    for v in g.faces[fi].verts:
      if seen.containsOrIncl(v) or a.sliced(vi, g.points[v]): continue
      let (ok, s) = a.toScreen(vi, g.points[v])
      if ok and (s - m).length <= best:
        best = (s - m).length
        result = (true, g.points[v])
  if result[0]: return
  if a.is3D(vi):
    if hit < 0: return
    return (true, a.snapOnFace(hp, hit))
  var depth = a.focus2D
  if faces.len > 0:
    var c = vec3(0, 0, 0)
    var n = 0
    for fi in faces:
      for v in g.faces[fi].verts:
        c += g.points[v]
        inc n
    depth = c / n.float32
  result = (true, a.snapV(a.pointOnView(vi, m, depth)))

var spinCache: tuple[key: string, geo: Geometry, err: string, carved: Geometry, targets: int,
                     shown, carvedShown: Geometry]
  ## shown, carvedShown: geo and carved without the faces Inner faces
  ## invisible would make Invisible (spinInnerFaces).

proc spinInnerFaces(a: App, add: Geometry, drop: openArray[int32] = []): HashSet[int] =
  ## Of add's faces (brushes Apply would put in the level, in place of drop's
  ## pieces), the ones Inner faces invisible would make Invisible: Inward
  ## Faces' check (inwardfaces.nim, as hideInnerFaces runs it) on them and the
  ## level's pieces around them. Linked group copies aren't weighed (a face
  ## inward in one copy only is left alone by Apply).
  if a.geo == nil or add == nil or add.faces.len == 0: return
  var lo = vec3(Inf.float32)
  var hi = vec3(-Inf.float32)
  for f in add.faces:
    for v in f.verts:
      lo = min(lo, add.points[v])
      hi = max(hi, add.points[v])
  lo -= vec3(1)
  hi += vec3(1)
  let g = a.geo
  let dropped = toHashSet(drop)
  var near: HashSet[int32]
  for f in g.faces:
    if f.piece < 0 or f.verts.len < 3 or f.piece in near or f.piece in dropped: continue
    var flo = g.points[f.verts[0]]
    var fhi = flo
    for v in f.verts:
      flo = min(flo, g.points[v])
      fhi = max(fhi, g.points[v])
    if flo.x <= hi.x and flo.y <= hi.y and flo.z <= hi.z and fhi.x >= lo.x and fhi.y >= lo.y and fhi.z >= lo.z:
      near.incl f.piece
  # Whole pieces, so the brushes there stay brushes.
  let local = Geometry(points: g.points, pieces: g.pieces)
  for f in g.faces:
    if f.piece in near: local.faces.add f
  let base = local.faces.len
  let (pOff, vOff) = (local.pieces.len.int32, local.points.len.int32)
  local.points.add add.points
  local.pieces.add add.pieces
  for f in add.faces:
    var h = f
    h.piece += pOff
    for v in h.verts.mitems: v += vOff
    local.faces.add h
  let check = inwardCheck(local)
  for i in 0 ..< add.faces.len:
    if check.isInward(base + i): result.incl i

proc withoutFaces(g: Geometry, gone: HashSet[int]): Geometry =
  ## g without the faces gone (the same points and pieces).
  if g == nil or gone.len == 0: return g
  result = Geometry(points: g.points, pieces: g.pieces, version: g.version)
  for i, f in g.faces:
    if i notin gone: result.faces.add f

proc spinCarveRun(a: App, faces: seq[int], spun: Geometry, segs: seq[SpinSeg],
                  into: Geometry): tuple[made, targets: seq[int32], wedges: int, err: string] =
  result = a.geo.spinCarve(faces, a.spinAnchor, a.spinAxisVec, a.spinAngle, a.spinSegments.int,
                           spun, segs, a.densityFn, into)
  if result.err.len == 0 and result.targets.len == 0:
    result.err = "Carve: the spin goes into no brush (hidden and locked ones, and the spun faces' own, are left alone)"

proc spinPreview*(a: App): tuple[geo: Geometry, err: string] =
  ## The brushes Apply would make, in a geometry of their own, or why it
  ## can't. With Carve, what they take out of the brushes they go into (and
  ## spinCache.carved the pieces those become).
  if a.geo == nil or a.tool != toolSpin: return
  let faces = a.spinFaceList
  if faces.len == 0: return (nil, "Select the faces to spin (Shift+click)")
  if not a.spinAnchorSet: return (nil, "Click a corner or a face to place the anchor")
  let key = &"{cast[uint](a.geo)} {a.geo.version} {faces} {a.spinAnchor} {a.spinAxis} {a.spinAngle} {a.spinSegments} {a.spinRings} {a.spinRise} {a.spinCarve} {a.spinInner}"
  if key != spinCache.key:
    var g = Geometry()
    var segs: seq[SpinSeg]
    var (_, err) = a.geo.spinFacesSegs(faces, a.spinAnchor, a.spinAxisVec, a.spinAngle,
                                       a.spinSegments.int, a.densityFn, g, a.spinRings.int,
                                       a.spinRise, segs)
    var carved: Geometry = nil
    var targets = 0
    var inner, carvedInner: HashSet[int]
    if err.len == 0 and a.spinCarve:
      carved = Geometry()
      let c = a.spinCarveRun(faces, g, segs, carved)
      err = c.err
      targets = c.targets.len
      if err.len == 0 and a.spinInner: carvedInner = a.spinInnerFaces(carved, c.targets)
    elif err.len == 0 and a.spinInner:
      inner = a.spinInnerFaces(g)
    if err.len > 0:
      g = nil
      carved = nil
    spinCache = (key, g, err, carved, targets, g.withoutFaces(inner), carved.withoutFaces(carvedInner))
  (spinCache.geo, spinCache.err)

proc spinCarvePreview*(a: App): tuple[carved: Geometry, targets: int] =
  ## With Carve on: the pieces Apply would leave of the brushes it carves, and how many brushes.
  if a.spinPreview.geo == nil: return
  (spinCache.carved, spinCache.targets)

proc spinShown(a: App): tuple[spun, carved: Geometry] =
  ## spinPreview's brushes and spinCarvePreview's pieces as they'll show:
  ## without the faces Inner faces invisible would make Invisible.
  if a.spinPreview.geo == nil: return
  (spinCache.shown, spinCache.carvedShown)

proc spinPreviewKey(a: App): string =
  if a.spinPreview.geo != nil: "spin " & spinCache.key else: ""

proc applySpin*(a: App) =
  ## Apply (Enter): the brushes, one undo step; they're selected after. One
  ## group when there are several, Group is on and their faces' pieces are in
  ## none (else they join those groups, as split and stamp do). With Inner
  ## faces invisible on, the faces nobody sees then (the ends where the
  ## segments meet, the faces they were spun from, a rail's end they meet)
  ## get the Invisible flag in the same step (appstate.hideInnerFaces).
  let (pv, err) = a.spinPreview
  if pv == nil:
    if err.len > 0: a.say((if a.spinCarve: "Could not spin carve: " else: "Could not spin extrude: ") & err, true)
    return
  let faces = a.spinFaceList
  let before = a.geo.clone
  var made: seq[int32]
  var carveNote = ""
  if a.spinCarve:
    # The spun brushes only show where to carve: the pieces left are what's made.
    let spun = Geometry()
    var segs: seq[SpinSeg]
    var (_, err2) = a.geo.spinFacesSegs(faces, a.spinAnchor, a.spinAxisVec, a.spinAngle,
                                        a.spinSegments.int, a.densityFn, spun, a.spinRings.int,
                                        a.spinRise, segs)
    var c: tuple[made, targets: seq[int32], wedges: int, err: string]
    if err2.len == 0:
      c = a.spinCarveRun(faces, spun, segs, a.geo)
      err2 = c.err
    if err2.len > 0:
      a.geo = before
      a.say("Could not spin carve: " & err2, true)
      return
    a.geo.removePieces(toHashSet(c.targets))
    # Removing keeps the order: the new pieces are the last ones.
    for k in a.geo.pieces.len - c.made.len ..< a.geo.pieces.len: made.add k.int32
    carveNote = (if c.targets.len == 1: "1 brush" else: &"{c.targets.len} brushes") &
                &" carved into {made.len} piece(s) in {c.wedges} wedge(s)"
  else:
    let (m, err2) = a.geo.spinFaces(faces, a.spinAnchor, a.spinAxisVec, a.spinAngle,
                                    a.spinSegments.int, a.densityFn, a.geo, a.spinRings.int,
                                    a.spinRise)
    if err2.len > 0:
      a.say("Could not spin extrude: " & err2, true)
      return
    made = m
  var grouped = false
  if a.shapeGroup and made.len > 1 and made.allIt(a.geo.pieces[it].group == 0):
    a.groupNewPieces(made, if a.spinCarve: "Spin carve" else: "Spin extrude")
    grouped = a.proj != nil
  a.push geoCmd(if a.spinCarve: "Spin carve" else: "Spin extrude", before, a.geo)
  var inner = ""
  if a.spinInner:
    let (hid, left) = a.hideInnerFaces(made)
    inner = (if hid == 1: ", 1 inner face made Invisible" else: &", {hid} inner faces made Invisible") &
            (if left > 0: &" ({left} left alone: not inner in every linked copy of their group)" else: "")
  a.clearSelection()
  for pc in made: a.selPieces.incl pc
  let axis = ["X", "Y", "Z"][clamp(a.spinAxis, 0, 2)]
  if a.spinCarve:
    a.say &"Spin carve: {faces.len} face(s) turned {fmtNum(a.spinAngle.float32)}° about {axis} " &
          &"in {a.spinSegments.int} segment(s), {carveNote}" & (if grouped: " (grouped)" else: "") & inner
    return
  a.say &"Spin extrude: {faces.len} face(s) turned {fmtNum(a.spinAngle.float32)}° about {axis} " &
        &"in {a.spinSegments.int} segment(s)" & (if a.spinRings.int > 1: &" and {a.spinRings.int} rings" else: "") &
        (if a.spinRise != 0: &", each {fmtNum(abs(a.spinRise).float32)} " & (if a.spinRise > 0: "higher" else: "lower") &
         " than the one before" else: "") &
        &", {made.len} brush(es)" & (if grouped: " (grouped)" else: "") & inner

# --- array -------------------------------------------------------------------------------------

const ArraySnapFaces = 4000  ## Most selected faces whose corners the end point snaps to.

proc setArrayEnd*(a: App, p: Vec3) =
  a.arrayEnd = p
  a.arrayEndSet = true
  a.arrayEndText = fmtVec(p)

proc arrayEndAt*(a: App, vi: int, m: Vec2): (bool, Vec3) =
  ## Where a click puts Array's end point: the corner nearest the mouse within
  ## SpinSnapPx (none a 2D view's slice hides), of the selection and of the
  ## piece under the mouse; else in 3D on the face under the mouse, snapped to
  ## the grid on its plane, or in 2D on the view plane through the
  ## selection's base, snapped.
  if a.geo != nil:
    let g = a.geo
    let (hit, hp) = a.faceUnder(vi, m)
    var cands: seq[int]
    let sel = a.selectedFaceSet
    if sel.len <= ArraySnapFaces:
      for fi in sel: cands.add fi
    if hit >= 0:
      cands.add hit
      if g.faces[hit].piece >= 0: cands.add a.facesOfPiece(g.faces[hit].piece)
    var best = SpinSnapPx
    var seen: HashSet[int32]
    for fi in cands:
      for v in g.faces[fi].verts:
        if seen.containsOrIncl(v) or a.sliced(vi, g.points[v]): continue
        let (ok, s) = a.toScreen(vi, g.points[v])
        if ok and (s - m).length <= best:
          best = (s - m).length
          result = (true, g.points[v])
    if result[0]: return
    if a.is3D(vi):
      if hit < 0: return
      return (true, a.snapOnFace(hp, hit))
  if a.is3D(vi): return
  let (ok, med) = a.selectionBase
  let depth = if ok: med else: a.focus2D
  result = (true, a.snapV(a.pointOnView(vi, m, depth)))

var arrayCache: tuple[key: string, geo: Geometry]

proc arrayPreviewKey(a: App, plan: ArrayPlan, faces: seq[int]): string =
  &"array {cast[uint](a.geo)} {a.geo.version} {hash(faces)} {faces.len} {plan.offsets} {plan.shift} {a.uvLock}"

proc arrayPreviewGeo(a: App): tuple[key: string, geo: Geometry] =
  ## The selected geometry's copies as Apply makes them, in a geometry of
  ## their own (textures as UV lock has them), and with Snap ends the
  ## selection where it moves to. Objects are drawn as boxes (drawArray).
  if a.geo == nil or a.tool != toolArray: return
  let plan = a.arrayPlan
  if plan.err.len > 0: return
  let src = a.selectedFaceSet.toSeq.sorted
  if src.len == 0: return
  let key = a.arrayPreviewKey(plan, src)
  if key == arrayCache.key: return (key, arrayCache.geo)
  # The selected faces with points and pieces of their own...
  let base = Geometry()
  var pointMap: Table[int32, int32]
  var pieceMap: Table[int32, int32]
  for fi in src:
    var f = a.geo.faces[fi]
    if f.piece notin pieceMap:
      pieceMap[f.piece] = base.pieces.len.int32
      base.pieces.add Piece(brush: f.piece >= 0 and a.geo.pieces[f.piece].brush)
    f.piece = pieceMap[f.piece]
    f.objectId = -1
    for v in f.verts.mitems:
      if v notin pointMap:
        pointMap[v] = base.points.len.int32
        base.points.add a.geo.points[v]
      v = pointMap[v]
    base.faces.add f
  # ...copied to each offset, keeping their textures in the world with UV
  # lock off as Duplicate does (appstate.holdTextures).
  var held: seq[TexFrame]
  if not a.uvLock:
    for f in base.faces: held.add base.texFrame(f, a.density(f.texture))
  let g = Geometry()
  let all = toSeq(0 ..< base.faces.len)
  var shown = plan.offsets
  if plan.shift.length >= 1e-6: shown.add plan.shift
  for off in shown:
    let first = base.faces.len
    discard base.duplicateFaces(all, off)
    for i in 0 ..< all.len:
      let fi = first + i
      if held.len > 0 and held[i].ok:
        let cur = base.texFrame(fi, a.density(base.faces[fi].texture))
        if cur.ok: discard base.setTexFrame(fi, cur, held[i])
  var gone: HashSet[int]
  for i in all: gone.incl i
  g.points = base.points
  g.pieces = base.pieces
  for i, f in base.faces:
    if i notin gone: g.faces.add f
  arrayCache = (key, g)
  (key, g)

proc applyArray*(a: App) =
  ## Apply (Enter): the copies, one undo step. The end point is cleared, so
  ## another Enter doesn't copy the copies.
  if a.arraySelection():
    a.arrayEndSet = false
    a.arrayEndText = ""

proc startGeometryDrag(a: App, kind: DragKind, vi: int, mouse: Vec2, world: Vec3,
                       points: HashSet[int32]) =
  a.drag = Drag(kind: kind, view: vi, startMouse: mouse, startWorld: world, startTime: epochTime(),
                face: -1, piece: -1, xform: identityAffine())
  for o in a.selection:
    a.drag.objs.add o
    a.drag.startPose.add (o.pos, o.rot)
  a.drag.objBefore = snapshotObjects(a.drag.objs)
  if a.geo != nil:
    a.drag.geoBefore = a.geo.clone
    for v in points: a.drag.startPoints[v] = a.geo.points[v]
    if kind in {dkMove, dkRotate, dkScale}:
      # Only selected geometry: objects' own geometry is their model.
      var faces: HashSet[int]
      for fi in a.selectedFaceSet:
        if a.geo.faces[fi].verts.allIt(it in points): faces.incl fi
      a.drag.texHold = a.holdTextures(faces)

proc beginObjScale(a: App, vi: int, mouse: Vec2, handle: string) =
  ## A press on the furniture scale gizmo (objScaleAt's handle).
  let c = a.objScaleCenter
  a.startGeometryDrag(dkScaleObj, vi, mouse, c, initHashSet[int32]())
  a.drag.pivot = c
  for o in a.drag.objs: a.drag.startScales.add o.scale
  if handle == "scaleAll":
    a.drag.scaleAxes = vec3(1, 1, 1)
    return
  let k = parseInt(handle[^1 .. ^1])
  a.drag.scaleAxes = vec3(0, 0, 0)
  a.drag.scaleAxes[k] = 1
  a.drag.axis = a.objScaleAxes[k]
  let (ok, s0) = a.viewRay(vi, mouse).alongAxis(c, a.drag.axis)
  a.drag.along = if ok: s0 else: 0

proc armAlign(a: App, grab = noCand(), corners: seq[Vec3] = @[]) =
  ## What Ctrl pressed mid-drag puts on the grid in a move: what the drag
  ## grabbed (a piece's or a handle's corners, an object's origin, where the
  ## game places it); the rest moves as much. Without a grab (the gizmo), the
  ## moved corners, else the objects' origins. Never objects' pick boxes: they
  ## stick out past the object (a light's by its radius), off the grid.
  a.drag.alignArmed = not a.window.ctrl
  var lo = vec3(Inf.float32)
  var hi = vec3(-Inf.float32)
  template add(p: Vec3) =
    lo = min(lo, p)
    hi = max(hi, p)
  if corners.len > 0:
    for p in corners: add p
  elif grab.obj != nil: add grab.obj.pos
  elif grab.piece >= 0 and a.geo != nil:
    for f in a.geo.faces:
      if f.piece == grab.piece:
        for v in f.verts:
          if v in a.drag.startPoints: add a.drag.startPoints[v]
  if lo.x > hi.x:
    for _, p in a.drag.startPoints: add p
  if lo.x > hi.x:
    for o in a.drag.objs: add o.pos
  a.drag.alignOk = lo.x <= hi.x
  a.drag.alignBox = (lo, hi)

proc beginMove(a: App, vi: int, mouse: Vec2, world: Vec3, grab = noCand()) =
  var points: HashSet[int32]
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  if a.geo != nil and (a.selPieces.len > 0 or a.selFaces.len > 0):
    let faces = a.selectedFaceSet
    a.geo.detachPoints(faces)
    points = a.geo.pointsOf(faces)
  a.startGeometryDrag(dkMove, vi, mouse, world, points)
  if geoBefore != nil: a.drag.geoBefore = geoBefore
  a.armAlign(grab)

proc alignMoveDelta(a: App, delta: Vec3, shift: bool): Vec3 =
  ## A move's delta (unsnapped) changed so the moved bounds' nearer side lands
  ## on a grid line on each axis the drag moves along.
  result = delta
  let d = a.drag
  let cam = a.views[d.view].cam
  var free: seq[int]
  if d.kind == dkGizmo:
    # Only on world axes: a turned object's own axes cross the grid.
    for k in 0 .. 2:
      if abs(d.frame[k][k]) < 0.999: return
    free = if d.onPlane: @[(d.axisIdx + 1) mod 3, (d.axisIdx + 2) mod 3] else: @[d.axisIdx]
  elif cam.kind == vk3D: free = if a.window.alt: @[1] else: @[0, 2]
  else:
    let ax = cam.kind.axes
    for i in 0 .. 2:
      if abs(ax.right[i]) > 0.5 or abs(ax.up[i]) > 0.5: free.add i
  if shift and free.len > 1 and d.kind != dkGizmo:
    var k = free[0]
    for i in free:
      if abs(delta[i]) > abs(delta[k]): k = i
    free = @[k]
  let g = a.grid
  for i in free:
    let lo = d.alignBox[0][i] + delta[i]
    let hi = d.alignBox[1][i] + delta[i]
    let (cl, ch) = (snapTo(lo, g) - lo, snapTo(hi, g) - hi)
    result[i] += (if abs(cl) <= abs(ch): cl else: ch)

proc restoreGeometry(a: App, g: Geometry) =
  let v = a.geo.version
  a.geo = g.clone
  a.geo.version = v + 1

proc restoreSelection(a: App, sel: (seq[LevelObject], HashSet[int32], HashSet[int])) =
  for o in a.objects: o.selected = o in sel[0]
  a.selPieces = sel[1]
  a.selFaces = sel[2]

proc cancelDrag*(a: App) =
  ## Esc during a drag (or a drag too short to be meant): undo what it did.
  let d = a.drag
  case d.kind
  of dkPaint, dkPaintFaces:
    for o in a.objects: o.selected = o in d.selBefore[0]
    a.selPieces = d.selBefore[1]
    a.selFaces = d.selBefore[2]
    if d.kind == dkPaintFaces: (a.lastFace, a.faceTemplate) = d.faceBefore
  of dkPlace:
    if d.placed != nil: a.undo()
  of dkRotateCenter: a.rotCenter = d.startWorld
  of dkSpinAnchor:
    a.spinAnchor = d.startWorld
    a.spinAnchorSet = d.anchorWasSet
    a.spinAnchorText = if d.anchorWasSet: fmtVec(d.startWorld) else: ""
  of dkArrayEnd:
    a.arrayEnd = d.startWorld
    a.arrayEndSet = d.anchorWasSet
    a.arrayEndText = if d.anchorWasSet: fmtVec(d.startWorld) else: ""
  of dkClipNew, dkClipPoint: a.clipPoints = d.clipBefore
  of dkBox: a.selHandles = d.handlesBefore
  else:
    if d.kind in {dkSplit, dkStamp, dkCut}: a.restoreSelection(d.selBefore)
    for i, o in d.objs:
      if i < d.objBefore.len: o.restore(d.objBefore[i])
    if d.geoBefore != nil and a.geo != nil: a.restoreGeometry(d.geoBefore)
    if d.dup: a.undo()
  a.drag = Drag(kind: dkNone, face: -1, piece: -1)

proc rehullMovedBrushes(a: App, moved: HashSet[int32], before: Geometry) =
  ## Vertex-edited brushes become the convex hull of their corners again, like
  ## TrenchBroom keeps brushes convex. Other pieces keep their raw shape.
  if a.geo == nil or moved.len == 0: return
  var pieces: HashSet[int32]
  for i, f in a.geo.faces:
    if a.geo.pieces[f.piece].brush:
      for v in f.verts:
        if v in moved:
          pieces.incl f.piece
          break
  let densityOf = a.densityFn
  for pc in pieces:
    let maps = before.pieceUVMaps(before.pieceFaceIds(pc))
    let pts = a.geo.piecePoints(pc)
    discard a.geo.rehullPiece(pc, pts, maps, densityOf)

proc finishDrag(a: App, label: string) =
  let d = a.drag
  if d.moved:
    if d.kind == dkHandles:
      var moved: HashSet[int32]
      for v, _ in d.startPoints: moved.incl v
      a.rehullMovedBrushes(moved, d.geoBefore)
      # Selected handles follow their corners.
      var ids: HashSet[string]
      for id in a.selHandles: ids.incl id
      a.selHandles.clear()
      for h in a.handles:
        var orig: seq[Vec3]
        for c in h.corners: orig.add c - d.lastDelta
        if handleId(a.tool, orig) in ids: a.selHandles.incl h.id
    if d.kind in {dkMove, dkGizmo, dkRotate, dkScale}: a.transformSelectedGroups(d.xform)
    a.push editCmd(label, d.objs, d.objBefore, d.geoBefore, a.geo)
    if d.dup:
      # Duplicate and move are one step, as in TrenchBroom.
      let move = a.undoStack.pop
      a.undoStack[^1].geoAfter = if a.geo != nil: a.geo.clone else: nil
      a.undoStack[^1].extra.add move.extra
      if move.hasGroups:
        if not a.undoStack[^1].hasGroups: a.undoStack[^1].grpBefore = move.grpBefore
        a.undoStack[^1].hasGroups = true
        a.undoStack[^1].grpAfter = move.grpAfter
      a.undoStack[^1].label = "Duplicate"
  elif d.geoBefore != nil and a.geo != nil:
    # Nothing moved: drop the point detaching done at the start.
    a.restoreGeometry(d.geoBefore)
    if d.dup: a.undo()
  a.drag = Drag(kind: dkNone, face: -1, piece: -1)

# --- tools --------------------------------------------------------------------------------

proc applyClip*(a: App) =
  ## TrenchBroom's ClipTool::performClip: the selection is replaced by what is
  ## kept, which is selected; the points are reset.
  if a.geo == nil or a.drag.kind in {dkClipNew, dkClipPoint}: return
  let (ok, pl) = a.clipPlane
  if not ok:
    if a.clipLockedFlat: a.say("Clip: the X/Y/Z toggles leave no plane for this cut", true)
    return
  let pieces = a.selPieces
  if pieces.len == 0 and a.selFaces.len > 0:
    let before = a.geo.clone
    let left = a.geo.clipFaces(toSeq(a.selFaces).sorted, pl, a.clipSide)
    if a.geo.faces == before.faces:
      a.geo = before
      a.say("Clip: the plane doesn't change the selected faces", true)
      return
    a.push geoCmd("Clip faces", before, a.geo)
    a.selFaces.clear()
    for fi in left: a.selFaces.incl fi
    a.resetClip()
    a.say "Clipped faces"
    return
  if pieces.len == 0:
    a.say("Clip: select the pieces or faces to cut first", true)
    return
  let before = a.geo.clone
  # The cut pieces are replaced by new ones appended at the end (the old ones
  # stay, empty, so nothing renumbers).
  let first = a.geo.pieces.len
  a.geo.clipPieces(pieces, pl, a.clipSide, a.densityFn)
  # Before the push: it appends the linked copies' pieces after these.
  let tail = a.geo.pieces.len
  a.push geoCmd("Clip", before, a.geo)
  a.selPieces.clear()
  for pc in first ..< tail: a.selPieces.incl pc.int32
  a.resetClip()
  a.say "Clipped"

proc mergeFaces(a: App) =
  ## TrenchBroom's convex merge of selected faces: one new brush, the convex hull
  ## of their corners. TB textures it with the current texture; here it looks
  ## like the faces (hullLike), so each one runs on across its plane. The
  ## faces' own pieces stay (any piece's faces work, not only brushes').
  if a.selFaces.len < 2:
    a.say("Convex merge: select at least two faces", true)
    return
  var pts: seq[Vec3]
  for fi in a.selFaces:
    for v in a.geo.faces[fi].verts: pts.add a.geo.points[v]
  let before = a.geo.clone
  let pc = a.geo.hullLike(pts, toSeq(a.selFaces).sorted, a.densityFn)
  if pc < 0:
    a.geo = before
    a.say("Convex merge: the faces span no volume", true)
    return
  a.push geoCmd("CSG Convex Merge", before, a.geo)
  a.clearSelection()
  a.selPieces.incl pc
  a.say "CSG merge"

proc joinPlanarFaces(a: App): bool =
  ## Ctrl+J on faces that all lie on one plane: one face where they make a
  ## convex shape. False when they don't lie on one plane (a convex merge then).
  let faces = toSeq(a.selFaces).sorted
  let f0 = a.geo.faces[faces[0]]
  let pl = a.geo.facePlane(f0)
  for fi in faces:
    let q = a.geo.facePlane(a.geo.faces[fi])
    if q.n.dot(pl.n) < 0.9999 or abs(q.d - pl.d) >= 0.1: return false
  result = true
  if faces.anyIt(a.geo.faces[it].objectId != -1):
    a.say("Join faces: faces of objects can't be joined", true)
    return
  let before = a.geo.clone
  let kept = a.geo.joinFaces(faces)
  if kept.len == 0:
    a.say("Join faces: they must touch along an edge, have the same flags and make a convex shape", true)
    return
  a.clearSelection()
  for fi in kept: a.selFaces.incl fi
  a.push geoCmd("Join faces", before, a.geo)
  a.say &"Joined faces on one plane: {faces.len} selected, {kept.len} result(s)"

proc separateSelection*(a: App) =
  ## Selected pieces fall apart into one piece per face; selected faces leave
  ## their pieces together, as one new piece. What comes out stays selected.
  if a.geo == nil: return
  a.expandGroupSelection()
  let before = a.geo.clone
  var made: seq[int32]
  if a.selPieces.len > 0:
    made = a.geo.separatePieces(toSeq(a.selPieces).sorted)
  else:
    let faces = toSeq(a.selFaces).sorted.filterIt(a.geo.faces[it].objectId == -1)
    if faces.len == 0:
      a.say("Separate: select pieces or faces first", true)
      return
    made = @[a.geo.separateFaces(faces)]
  a.push geoCmd("Separate", before, a.geo)
  a.selFaces.clear()
  a.selPieces.clear()
  for pc in made: a.selPieces.incl pc
  a.say &"Separated into {made.len} piece(s)"

proc joinParts(a: App): seq[seq[int]] =
  ## The meshes Join works on: the selected pieces, and the selected objects
  ## that own geometry (furniture...), each as its faces.
  let byPiece = a.geo.pieceFaces
  var pieces = toSeq(a.selPieces)
  pieces.sort
  for pc in pieces: result.add byPiece[pc]
  for o in a.selection:
    if not a.hasGeometry(o): continue
    let fs = a.geo.objectFaces(o.objectCode)
    if a.geo.faces[fs[0]].piece notin a.selPieces: result.add fs

proc joinFacesOnly*(a: App): bool =
  ## Only faces are selected: Join can only bridge them.
  a.selFaces.len > 0 and a.selPieces.len == 0 and a.selection.len == 0

proc joinSelection*(a: App) =
  ## Edit > Join... (Ctrl+Shift+J): asks which join, the default one or a
  ## bridge loop (drawJoinPrompt); Enter does it.
  if a.geo == nil: return
  if a.joinFacesOnly:
    if a.selFaces.len < 2:
      a.say("Join: select faces in pairs that face each other, or two pieces or objects with geometry", true)
      return
  elif a.joinParts.len != 2:
    a.say("Join: select two pieces or objects with geometry, or faces in pairs that face each other", true)
    return
  a.joinOpen = true
  a.ui.navId = ""
  a.ui.focusId = ""

proc applyJoin*(a: App, mode: int) =
  ## mode 0: the default join, the two meshes' facing ends meet halfway
  ## (joinEnds). mode 1: bridge loop, new faces join their facing ends, or each
  ## selected face to the one facing it, both of which go (bridgeMeshes,
  ## bridgeFaces). The new faces are left selected.
  if a.geo == nil: return
  let before = a.geo.clone
  if a.joinFacesOnly:
    if mode == 0:
      a.say("Join: the default join takes two pieces or objects; for faces pick Bridge loop", true)
      return
    let sel = toSeq(a.selFaces).sorted
    let (err, made) = a.geo.bridgeFaces(sel)
    if err.len > 0:
      a.geo = before
      a.say("Bridge loop: " & err, true)
      return
    a.push geoCmd("Bridge loop", before, a.geo)
    a.clearSelection()
    for fi in made: a.selFaces.incl fi
    a.say &"Bridged {sel.len div 2} pair(s) of faces: {made.len} new face(s)"
    return
  let parts = a.joinParts
  if parts.len != 2:
    a.say("Join: select two pieces or objects with geometry", true)
    return
  if mode == 0:
    let err = a.geo.joinEnds(parts[0], parts[1])
    if err.len > 0:
      a.geo = before
      a.say("Join: " & err, true)
      return
    a.push geoCmd("Join", before, a.geo)
    a.say "Joined"
  else:
    let (err, made) = a.geo.bridgeMeshes(parts[0], parts[1])
    if err.len > 0:
      a.geo = before
      a.say("Bridge loop: " & err, true)
      return
    a.push geoCmd("Bridge loop", before, a.geo)
    a.clearSelection()
    for fi in made: a.selFaces.incl fi
    a.say &"Bridged: {made.len} new face(s)"

proc csg*(a: App, op: string) =
  if a.geo == nil: return
  if op == "merge" and a.selFaces.len > 0:
    if a.selFaces.len < 2 or not a.joinPlanarFaces(): a.mergeFaces()
    return
  var pieces = toSeq(a.selPieces)
  pieces.sort
  if pieces.len == 0:
    a.say("CSG: select brushes first", true)
    return
  if a.closedGroupSelected:
    # TrenchBroom's canDoCsg: the selection has to be only brushes.
    a.say("CSG: open the group first, it can't take a closed group", true)
    return
  let byPiece = a.geo.pieceFaces
  for pc in pieces:
    if not a.geo.isConvexClosed(byPiece[pc]):
      a.say("CSG needs convex brushes; piece " & $pc & " isn't one", true)
      return
  let before = a.geo.clone
  # The geometry the op's piece removal starts from (after a surface cut).
  var base = before
  var ok = true
  # Pieces each op consumes; its results are appended after the survivors.
  var consumed = toHashSet(pieces)
  var cutNote = ""
  case op
  of "merge": ok = a.geo.csgMerge(pieces, a.densityFn)
  of "intersect": ok = a.geo.csgIntersect(pieces, a.densityFn)
  of "hollow": ok = a.geo.csgHollow(pieces, a.grid, a.densityFn) > 0
  of "subtract":
    # Like TrenchBroom: the selection is subtracted from every brush it
    # touches. Every other surface (imported level geometry, open or concave
    # pieces) loses what lies inside the selection.
    var others: seq[int32]
    var surfaces: seq[int]
    let (okb, lo, hi) = a.selectionBounds
    if okb:
      for pc in 0 ..< a.geo.pieces.len:
        if pc.int32 in a.selPieces or a.geo.pieces[pc].hidden: continue
        if not a.geo.pieces[pc].brush or not a.geo.isConvexClosed(byPiece[pc]):
          for fi in byPiece[pc]:
            let f = a.geo.faces[fi]
            # Objects' faces move with them; room links aren't surfaces.
            if f.objectId == -1 and not f.isMarkerFace: surfaces.add fi
          continue
        var touches = false
        for fi in byPiece[pc]:
          for v in a.geo.faces[fi].verts:
            let p = a.geo.points[v]
            if p.x >= lo.x - 0.1 and p.y >= lo.y - 0.1 and p.z >= lo.z - 0.1 and
               p.x <= hi.x + 0.1 and p.y <= hi.y + 0.1 and p.z <= hi.z + 0.1: touches = true
        if touches: others.add pc.int32
    let (cut, closed) =
      if surfaces.len > 0: a.geo.subtractSurfaces(surfaces, pieces, a.densityFn) else: (0, 0)
    if cut > 0:
      cutNote = &": {cut} faces cut" & (if closed > 0: &", {closed} added to close them" else: "")
    if others.len == 0:
      if cut == 0:
        a.geo = before
        a.say("Subtract: nothing goes into the selection", true)
        return
      # Piece numbers stay as they were: the selection stays on the brushes.
      a.push geoCmd("CSG subtract", before, a.geo)
      a.say "CSG subtract" & cutNote
      return
    if cut > 0: base = a.geo.clone
    consumed = toHashSet(others)
    ok = a.geo.csgSubtract(others, pieces, a.densityFn) >= 0
  else: discard
  if not ok:
    a.geo = before
    a.say("CSG " & op & " produced nothing", true)
    return
  # Survivors keep their order; empty pieces (left by group edits) are
  # dropped too, so count them rather than subtract from the old total.
  var used = newSeq[bool](base.pieces.len)
  for f in base.faces:
    if f.verts.len >= 3 and f.piece >= 0 and f.piece < used.len: used[f.piece] = true
  var kept = 0
  for pc, u in used:
    if u and pc.int32 notin consumed: inc kept
  # Before the push: it appends the linked copies' pieces after these.
  let tail = a.geo.pieces.len
  a.push geoCmd("CSG " & op, before, a.geo)
  a.selPieces.clear()
  for pc in kept ..< tail: a.selPieces.incl pc.int32
  a.say "CSG " & op & cutNote

proc extrudeSubtractCmd*(a: App) =
  ## CSG: Extrude subtract (extrudesub.nim): the brush selected first cuts
  ## every other selected brush it goes into and stays; the cut brushes'
  ## pieces are selected after, one undo step.
  if a.geo == nil: return
  a.syncSelOrder()
  if a.selOrder.len < 2:
    a.say("Extrude subtract: select the cutter first, then the brushes to cut (Shift+click)", true)
    return
  if a.closedGroupSelected:
    a.say("Extrude subtract: open the group first, it can't take a closed group", true)
    return
  let cutter = a.selOrder[0]
  let targets = a.selOrder[1 .. ^1]
  let before = a.geo.clone
  let r = a.geo.extrudeSubtract(cutter, targets, a.densityFn, a.geo)
  if r.err.len > 0:
    a.geo = before
    a.say("Extrude subtract: " & r.err, true)
    return
  a.geo.removePieces(toHashSet(r.carved))
  # Removing keeps the order: the new pieces are the last ones.
  let first = a.geo.pieces.len - r.made.len
  let tail = a.geo.pieces.len
  a.push geoCmd("CSG Extrude subtract", before, a.geo)
  a.clearSelection()
  for pc in first ..< tail: a.selPieces.incl pc.int32
  let left = targets.len - r.carved.len
  a.say &"Extrude subtract: {r.carved.len} brush(es) cut into {r.made.len} piece(s) by piece {cutter}" &
        (if r.mitered: " (mitered: the cutter has no straight sides all round)" else: "") &
        (if left > 0: &"; {left} it doesn't go into left alone" else: "")

proc addShapeBrushes(a: App, parts: ShapeParts, attr: FaceAttr): seq[int32] =
  ## The shape's brushes and faces, textured as attr; grouped when there are
  ## several and Group is on (TrenchBroom's GroupBrushesCreatedByShapeTool).
  for i, polys in parts.solids:
    let first = a.geo.faces.len
    let pc = a.geo.addPolys(polys, attr, a.densityFn)
    if pc < 0: continue
    result.add pc
    if i < parts.flags.len:
      for k, f in parts.flags[i]:
        if first + k < a.geo.faces.len: a.geo.faces[first + k].flags = a.geo.faces[first + k].flags or f
  for i, poly in parts.surfaces:
    var at = attr
    if i < parts.surfaceFlags.len: at.flags = at.flags or parts.surfaceFlags[i]
    let pc = a.geo.addSurface(poly, at, a.densityFn)
    if pc >= 0: result.add pc
  if a.shapeGroup and result.len > 1: a.groupNewPieces(result, $a.shape)

proc shapeNote(a: App, lo, hi: Vec3, made: int): string =
  result = &"{a.shape} {fmtNum(hi.x - lo.x)} × {fmtNum(hi.y - lo.y)} × {fmtNum(hi.z - lo.z)}"
  if made > 1: result &= &", {made} brushes" & (if a.shapeGroup and a.proj != nil: " (grouped)" else: "")

proc createShape*(a: App, lo, hi: Vec3, dir: Vec3, attr: FaceAttr): string =
  ## The shape filling lo..hi as the shape tool makes it, textured as attr;
  ## why there's none when there's none.
  if a.geo == nil: return "no geometry"
  if hi.x - lo.x < 0.5 or hi.y - lo.y < 0.5 or hi.z - lo.z < 0.5: return "the box is flat"
  let (parts, err) = a.shapeParts(lo, hi, dir)
  if err.len > 0:
    a.say(&"Could not create the {($a.shape).toLowerAscii}: {err}", true)
    return err
  let before = a.geo.clone
  let made = a.addShapeBrushes(parts, attr)
  if made.len == 0:
    a.geo = before
    return "it has no volume"
  a.push geoCmd("Create " & ($a.shape).toLowerAscii, before, a.geo)
  a.clearSelection()
  for pc in made: a.selPieces.incl pc
  a.say a.shapeNote(lo, hi, made.len) & (if parts.note.len > 0: ": " & parts.note else: "")

proc canApplyShape*(a: App): bool =
  ## Apply in the shape options: whole brushes or objects are selected
  ## (TrenchBroom: selection().hasNodes(); faces alone don't count).
  a.geo != nil and a.tool == toolSelect and (a.selPieces.len > 0 or a.selection.len > 0)

proc applyShapeParameters*(a: App) =
  ## Apply: the selection is replaced by the chosen shape filling its bounds,
  ## with the current options (TrenchBroom's "Apply shape parameters": remove
  ## the selected nodes, create the brushes, group them). One undo step. Unlike
  ## TrenchBroom, which deletes the selection even when the shape fails,
  ## nothing changes then.
  if not a.canApplyShape: return
  let sel = a.selection
  var lo = vec3(Inf.float32)
  var hi = vec3(-Inf.float32)
  for o in sel:
    let (l, h) = o.pickBox
    lo = min(lo, l)
    hi = max(hi, h)
  for f in a.geo.faces:
    if f.piece in a.selPieces:
      for v in f.verts:
        lo = min(lo, a.geo.points[v])
        hi = max(hi, a.geo.points[v])
  let name = ($a.shape).toLowerAscii
  if not (lo.x <= hi.x) or hi.x - lo.x < 0.5 or hi.y - lo.y < 0.5 or hi.z - lo.z < 0.5:
    a.say(&"Could not apply the {name}: the selection's bounds are flat", true)
    return
  # Stairs climb toward +X or +Z here, there being no drag.
  let (parts, err) = a.shapeParts(lo, hi, vec3(1, 0, 1))
  if err.len > 0 or not parts.solids.anyIt(it.len >= 4):
    a.say(&"Could not apply the {name}: " & (if err.len > 0: err else: "it has no volume"), true)
    return
  let before = a.geo.clone
  var c = Cmd(label: "Apply shape parameters", kind: ckRemove, objs: sel, geoBefore: before)
  var gone: HashSet[int]
  for i, f in a.geo.faces:
    if f.piece in a.selPieces: gone.incl i
  a.geo.removeFaces(gone)
  for o in sel:
    c.indices.add o.detach()
    o.selected = false
    let k = a.objects.find(o)
    if k >= 0: a.objects.delete k
    if o.objectCode != -1:
      a.geo.removeFaces(toHashSet(a.geo.objectFaces(o.objectCode)))
  let made = a.addShapeBrushes(parts, a.newFaceAttr)
  c.geoAfter = a.geo.clone
  a.push c
  a.clearSelection()
  for pc in made: a.selPieces.incl pc
  a.fieldObj = nil
  a.say a.shapeNote(lo, hi, made.len) & (if parts.note.len > 0: ": " & parts.note else: "")

proc createAssembled*(a: App) =
  ## Brush tool: the convex hull of the placed points becomes a brush (Enter).
  if a.geo == nil or a.assemblePoints.len < 4:
    a.say("Brush tool: place at least four points that span a volume", true)
    return
  let before = a.geo.clone
  let pc = a.geo.addHull(a.assemblePoints, a.newFaceAttr, a.densityFn)
  if pc < 0:
    a.say("Brush tool: the points don't span a volume", true)
    return
  a.push geoCmd("Create brush", before, a.geo)
  a.clearSelection()
  a.selPieces.incl pc
  a.assemblePoints.setLen 0
  a.say "Created a brush"

proc deleteHandles*(a: App): bool =
  ## Delete in the vertex/edge/face tools: removes the selected corners from
  ## brushes (they become the hull of what's left). False when it can't.
  if a.geo == nil or a.selHandles.len == 0: return false
  let keys = a.selectedCornerKeys
  let before = a.geo.clone
  var pieces: HashSet[int32]
  for fi in a.selectedFaceSet:
    let f = a.geo.faces[fi]
    for v in f.verts:
      if pkey(a.geo.points[v]) in keys: pieces.incl f.piece
  for pc in pieces:
    if not a.geo.pieces[pc].brush:
      a.say("Only brushes can lose corners; piece " & $pc & " isn't one", true)
      a.geo = before
      return true
    var pts: seq[Vec3]
    for p in a.geo.piecePoints(pc):
      if pkey(p) notin keys: pts.add p
    let maps = before.pieceUVMaps(before.pieceFaceIds(pc))
    if not a.geo.rehullPiece(pc, pts, maps, a.densityFn):
      a.say("Deleting these corners would leave a flat brush", true)
      a.restoreGeometry(before)
      return true
  a.selHandles.clear()
  a.push geoCmd("Delete corners", before, a.geo)
  true

proc copyShift(a: App, src, fi: int): Vec3 =
  ## How far the source's alignment moves before it goes onto face fi: not at
  ## all when the faces meet, so the texture runs on across the seam (as in
  ## TrenchBroom); otherwise center onto center, so a face elsewhere shows the
  ## same part of the texture as the source rather than wherever the
  ## source's mapping happens to reach (a strip of a texture used as trim
  ## would land on another part of the texture).
  let (sf, tf) = (a.geo.faces[src], a.geo.faces[fi])
  if a.geo.facesTouch(sf, tf): vec3(0, 0, 0) else: a.geo.center(tf) - a.geo.center(sf)

proc copyTextureTo(a: App, src, fi: int, m: UVMap, textureOnly: bool, wrap = false,
                   shift = vec3(0, 0, 0)) =
  ## The source face's texture (and, unless textureOnly, its flags, tint, unlit,
  ## emissive light and alignment) onto face fi. The alignment first moves by shift (copyShift).
  ## On a face at an angle it turns in 90° steps to suit that face and meets
  ## the source's along the line their planes share (TrenchBroom's projection);
  ## wrap (Alt+Shift) instead folds it about that line, so it runs on around
  ## corners at any angle.
  if fi == src: return
  let sf = a.geo.faces[src]
  if textureOnly:
    a.geo.retexture(fi, sf.texture, a.densityFn)
  else:
    a.geo.faces[fi].texture = sf.texture
    a.geo.faces[fi].flags = sf.flags
    a.geo.faces[fi].untint = sf.untint
    a.geo.faces[fi].light = sf.light
    let tf = a.geo.faces[fi]
    let n = a.geo.normal(tf)
    let (sp, dp) = (a.geo.facePlane(sf).moved(shift), a.geo.facePlane(tf))
    let m = if wrap: m.moved(shift).wrapUVMap(sp, dp)
            else: m.moved(shift).projectUVMap(sp, dp, a.geo.center(tf))
    if m.ok and abs(m.n.dot(n)) > 0.999:
      for k, v in a.geo.faces[fi].verts: a.geo.faces[fi].uvs[k] = m.mapUV(a.geo.points[v])
    else:
      a.geo.projectUVs(fi, a.density(sf.texture))

proc transferTexture(a: App, target: seq[int], textureOnly: bool, label: string, wrap = false,
                     anchor = -1) =
  ## Alt+click: the selected face's texture (and alignment) onto other faces.
  ## They all take the alignment moved one way: none when any of them meets
  ## the source, else as copyShift moves it onto anchor (the clicked face).
  if a.geo == nil or a.selFaces.len != 1: return
  var src = -1
  for fi in a.selFaces: src = fi
  let m = a.geo.uvMapOf(a.geo.faces[src])
  var shift = vec3(0, 0, 0)
  if anchor >= 0 and not target.anyIt(it != src and a.geo.facesTouch(a.geo.faces[src], a.geo.faces[it])):
    shift = a.copyShift(src, anchor)
  let before = a.geo.clone
  for fi in target: a.copyTextureTo(src, fi, m, textureOnly, wrap, shift)
  a.geo.bump()
  a.push geoCmd(label, before, a.geo)

proc wrapPaint(a: App, fi: int) =
  ## Alt+Shift+drag onto face fi: it takes its alignment from the latest painted
  ## face (or the source) it shares an edge with, else the latest one. Over a
  ## shared edge the alignment first turns as the strip of faces does there
  ## (wrapAcross), so the texture follows a curve; then it folds onto fi like
  ## TrenchBroom's wrap.
  if a.drag.wrapChain.len == 0:
    a.drag.wrapChain.add (a.drag.face, a.drag.maps[0], vec3(0, 0, 0))
  let tf = a.geo.faces[fi]
  var k = a.drag.wrapChain.high
  var edge = (false, vec3(0, 0, 0), vec3(0, 0, 0))
  for j in countdown(a.drag.wrapChain.high, 0):
    let e = a.geo.sharedEdge(a.geo.faces[a.drag.wrapChain[j][0]], tf)
    if e[0]:
      (k, edge) = (j, e)
      break
  let (pf, pm, pdir) = a.drag.wrapChain[k]
  var (m, dir) = (pm, vec3(0, 0, 0))
  if edge[0]:
    (m, dir) = a.geo.wrapAcross(pm, a.geo.faces[pf], tf, edge[1], edge[2], pdir)
  a.copyTextureTo(pf, fi, m, false, true, a.copyShift(pf, fi))
  a.drag.wrapChain.add (fi, a.geo.uvMapOf(a.geo.faces[fi]), dir)
  a.drag.face = fi

proc paintTextureAlong(a: App, m: Vec2) =
  ## Alt+drag: every face the mouse passes over since the last frame gets the
  ## selected face's texture (sampled every few pixels so fast moves skip none).
  ## Alt+Shift wraps and follows curves (wrapPaint).
  let d = a.drag
  let steps = max(1, int((m - d.lastMouse).length / 3))
  var changed = false
  for k in 1 .. steps:
    let p = d.lastMouse + (m - d.lastMouse) * (k.float32 / steps.float32)
    let (fi, _) = a.faceUnder(d.view, p)
    if fi >= 0 and fi != a.drag.face and fi notin a.drag.painted and fi notin a.selFaces:
      a.drag.painted.incl fi
      changed = true
      if a.drag.wrap:
        a.wrapPaint(fi)
        continue
      # Like a click (copyShift), but a face meeting one painted before takes
      # the same move as that one, so a run of faces stays seamless.
      var shift = a.copyShift(a.drag.face, fi)
      if shift != vec3(0, 0, 0):
        for (pf, ps) in a.drag.paintShifts:
          if a.geo.facesTouch(a.geo.faces[pf], a.geo.faces[fi]):
            shift = ps
            break
      a.copyTextureTo(a.drag.face, fi, a.drag.maps[0], a.drag.vertical, false, shift)
      a.drag.paintShifts.add (fi, shift)
  a.drag.lastMouse = m
  if changed: a.geo.bump()

proc coplanarRegion(a: App, start: int): seq[int] =
  ## Faces connected to start (sharing a corner position) on the same plane.
  let pl = a.geo.facePlane(a.geo.faces[start])
  var byKey: Table[string, seq[int]]
  var on: seq[int]
  for i, f in a.geo.faces:
    if not a.faceVisible(i) or f.objectId != -1: continue
    let q = a.geo.facePlane(f)
    if q.n.dot(pl.n) > 0.999 and abs(q.d - pl.d) < 0.05:
      on.add i
      for v in f.verts: byKey.mgetOrPut(pkey(a.geo.points[v]), @[]).add i
  var seen = toHashSet([start])
  var stack = @[start]
  while stack.len > 0:
    let fi = stack.pop
    result.add fi
    for v in a.geo.faces[fi].verts:
      for nb in byKey.getOrDefault(pkey(a.geo.points[v])):
        if nb notin seen:
          seen.incl nb
          stack.add nb

proc selectByBrushes*(a: App, inside: bool) =
  ## Select Touching / Select Inside: the selected brushes pick what they
  ## touch or contain, then go away (TrenchBroom's selection brushes).
  if a.geo == nil or a.selPieces.len == 0:
    a.say("Select the brushes to select with first", true)
    return
  let byPiece = a.geo.pieceFaces
  var solids: seq[seq[Plane]]
  for pc in a.selPieces:
    if not a.geo.isConvexClosed(byPiece[pc]):
      a.say("Selecting with a piece needs a convex brush", true)
      return
    solids.add a.geo.brushPlanes(byPiece[pc])[0]
  proc inSolid(p: Vec3): bool =
    for planes in solids:
      var ok = true
      for pl in planes:
        if pl.dist(p) > 0.05:
          ok = false
          break
      if ok: return true
  let tools = a.selPieces
  var pick: HashSet[int32]
  for pc in 0 ..< a.geo.pieces.len:
    if pc.int32 in tools or a.geo.pieces[pc].hidden or byPiece[pc].len == 0: continue
    var anyIn, allIn = false
    allIn = true
    for fi in byPiece[pc]:
      if a.geo.faces[fi].objectId != -1:
        allIn = false
        anyIn = false
        break
      for v in a.geo.faces[fi].verts:
        if inSolid(a.geo.points[v]): anyIn = true else: allIn = false
    if (inside and allIn) or (not inside and anyIn): pick.incl pc.int32
  var objs: seq[LevelObject]
  for o in a.objects:
    if a.pickable(o) and inSolid(o.pos): objs.add o
  let before = a.geo.clone
  a.geo.removePieces(tools)
  a.push geoCmd(if inside: "Select inside" else: "Select touching", before, a.geo)
  # Removing pieces renumbers the rest: map picked pieces through their faces.
  a.clearSelection()
  var keys: HashSet[string]
  for pc in pick:
    for fi in byPiece[pc]: keys.incl before.faces[fi].verts.mapIt(pkey(before.points[it])).join(";")
  for f in a.geo.faces:
    if f.verts.mapIt(pkey(a.geo.points[it])).join(";") in keys: a.selPieces.incl f.piece
  for o in objs: o.selected = true
  a.say &"Selected {a.selPieces.len} piece(s) and {objs.len} object(s)"

proc selectSiblings*(a: App) =
  ## Everything in the same layers as the selection.
  var tags: HashSet[string]
  for o in a.selection: tags.incl o.tag
  let geo = a.selPieces.len > 0
  for o in a.objects:
    if o.tag in tags and a.pickable(o): o.selected = true
  if geo and a.geometryEditable:
    for pc in a.worldPieces: a.selPieces.incl pc

proc faceSelectable(a: App, fi: int): bool =
  ## A face the selection-by-look commands may take: visible, and not in a
  ## locked group (TrenchBroom's collectSelectableBrushFaces).
  let f = a.geo.faces[fi]
  a.faceVisible(fi) and not (f.objectId == -1 and a.pieceLocked(f.piece))

proc selectFacesWithTexture*(a: App, tex: string) =
  ## TrenchBroom's texture browser "Select Faces": the selection becomes every
  ## selectable face with that texture (case-blind, as TB's materials).
  if a.geo == nil or not a.geometryEditable: return
  let key = tex.toLowerAscii
  a.clearSelection()
  for i, f in a.geo.faces:
    if f.texture.toLowerAscii == key and a.faceSelectable(i):
      a.selFaces.incl i
      a.lastFace = i
  a.say(if a.selFaces.len == 0: tex & " is on no selectable face"
        else: &"Selected {a.selFaces.len} face(s) with {tex}")

proc selectPiecesWithTexture*(a: App, tex: string) =
  ## TrenchBroom's "Select Brushes": the level pieces with a selectable face
  ## using the texture. Pieces are taken one by one, even in closed groups, so
  ## no piece without it comes along (TB does the same for entities).
  if a.geo == nil or not a.geometryEditable: return
  let key = tex.toLowerAscii
  a.clearSelection()
  for i, f in a.geo.faces:
    if f.objectId == -1 and f.texture.toLowerAscii == key and a.faceSelectable(i):
      a.selPieces.incl f.piece
  a.say(if a.selPieces.len == 0: tex & " is on no selectable piece"
        else: &"Selected {a.selPieces.len} piece(s) with {tex}")

proc sameFrame(x, y: TexFrame): bool =
  ## Two texture mappings the Face tab would show alike. Shifts wrap at 1.
  if x.ok != y.ok: return false
  if not x.ok: return true
  const Tol = 1e-3
  for k in 0 .. 1:
    let d = abs(x.shift[k] - y.shift[k])
    if min(d, 1 - d) > Tol or abs(x.scale[k] - y.scale[k]) > Tol: return false
  abs(x.rot - y.rot) <= 0.01

proc sameLook(a: App, f: Face, fr: TexFrame, g: Face, gr: TexFrame): bool =
  ## The Face tab's properties but shade (baked light, different on nearly
  ## every face): texture, mapping, flags, script id, tint, unlit and emissive.
  f.texture.toLowerAscii == g.texture.toLowerAscii and f.flags == g.flags and
    f.scriptId == g.scriptId and f.untint == g.untint and f.light == g.light and sameFrame(fr, gr)

proc selectMatchingFaces*(a: App) =
  ## The selected faces' looks pick every selectable face that looks exactly
  ## like one of them; the selection becomes those faces.
  if a.geo == nil or a.selFaces.len == 0: return
  var refs: seq[(int, TexFrame)]
  for fi in a.selFaces:
    if fi notin 0 .. a.geo.faces.high: continue
    let f = a.geo.faces[fi]
    let fr = a.geo.texFrame(fi, a.density(f.texture))
    if not refs.anyIt(a.sameLook(a.geo.faces[it[0]], it[1], f, fr)): refs.add (fi, fr)
  if refs.len == 0: return
  let keep = a.lastFace
  var found: HashSet[int]
  for i, f in a.geo.faces:
    if not a.faceSelectable(i) and i notin a.selFaces: continue
    # Cheap fields first: texFrame fits least squares per face.
    if not refs.anyIt(a.geo.faces[it[0]].texture.toLowerAscii == f.texture.toLowerAscii and
                      a.geo.faces[it[0]].flags == f.flags): continue
    let fr = a.geo.texFrame(i, a.density(f.texture))
    if refs.anyIt(a.sameLook(a.geo.faces[it[0]], it[1], f, fr)): found.incl i
  a.clearSelection()
  a.selFaces = found
  a.lastFace = if keep in found: keep else: -1
  if a.lastFace == -1:
    for fi in found:
      a.lastFace = fi
      break
  a.say &"Selected {found.len} face(s) with the same properties"

proc drillSelection(a: App, vi: int, m: Vec2, farther: bool) =
  ## Ctrl+wheel in 3D: move the selection to the next thing under the mouse.
  var cs = a.candidates(vi, m)
  if not farther: cs.reverse
  for i, c in cs:
    if a.isSelected(c) and i + 1 < cs.len:
      a.selectCand(c, false)
      a.selectCand(cs[i + 1], true)
      return

# --- clicks -----------------------------------------------------------------------------

proc majorAxis(n: Vec3): Vec3 =
  ## vm::get_abs_max_component_axis: n's largest component's axis, with its sign.
  let k = axisIndex(n)
  result[k] = (if n[k] < 0: -1 else: 1)

proc viewHelpVector(a: App, vi: int): Vec3 =
  ## A 2D view's help vector: the camera's direction (TrenchBroom's PartDelegate2D).
  -a.views[vi].cam.kind.axes.toViewer

proc faceHelpVectors(a: App, fi: int, p: Vec3): seq[Vec3] =
  ## TrenchBroom's selectHelpVectors: the major axes of the normals of the
  ## faces a point placed on face fi touches. On a corner that's every face of
  ## the piece meeting there, on an edge the faces either side, else fi alone.
  const MaxDist = 0.01'f32
  let g = a.geo
  let f = g.faces[fi]
  var faces: seq[int]
  var best = MaxDist
  var corner = -1
  for v in f.verts:
    let d = (g.points[v] - p).length
    if d < best: (best, corner) = (d, v.int)
  if corner >= 0:
    let c = g.points[corner]
    for gi, h in g.faces:
      if h.piece != f.piece: continue
      for v in h.verts:
        if (g.points[v] - c).length < MaxDist:
          faces.add gi
          break
  else:
    best = MaxDist
    var edge = -1
    for k in 0 ..< f.verts.len:
      let (e0, e1) = (g.points[f.verts[k]], g.points[f.verts[(k + 1) mod f.verts.len]])
      let e = e1 - e0
      let t = if e.lengthSq > 1e-12: clamp((p - e0).dot(e) / e.lengthSq, 0, 1) else: 0
      let d = (e0 + e * t - p).length
      if d < best: (best, edge) = (d, k)
    if edge >= 0:
      let (e0, e1) = (g.points[f.verts[edge]], g.points[f.verts[(edge + 1) mod f.verts.len]])
      for gi, h in g.faces:
        if h.piece != f.piece: continue
        var has0, has1 = false
        for v in h.verts:
          if (g.points[v] - e0).length < MaxDist: has0 = true
          if (g.points[v] - e1).length < MaxDist: has1 = true
        if has0 and has1: faces.add gi
  if faces.len == 0: faces = @[fi]
  for gi in faces:
    let ax = majorAxis(g.normal(g.faces[gi]))
    if ax notin result: result.add ax

proc clipPointAt(a: App, vi: int, m: Vec2, help: bool): (bool, ClipPoint) =
  ## Where a new clip point goes (TrenchBroom's PartDelegate2D/3D): in 3D on
  ## the face under the mouse, snapped on its plane; in 2D on the view plane
  ## through the selection's center, snapped.
  if a.is3D(vi):
    let (fi, p) = a.faceUnder(vi, m, locked = true)
    if fi < 0: return
    let q = a.snapOnFace(p, fi)
    return (true, ClipPoint(pos: q, help: (if help: a.faceHelpVectors(fi, q) else: @[])))
  let (okb, blo, bhi) = a.selectionBounds
  let q = a.snapV(a.pointOnView(vi, m, if okb: (blo + bhi) / 2 else: a.focus2D))
  (true, ClipPoint(pos: q, help: @[a.viewHelpVector(vi)]))

proc canAddClipPoint(a: App, p: Vec3): bool =
  ## TrenchBroom's PointClipStrategy::canAddPoint: three at most, none on
  ## another, the third not in line with the first two; none while clipping
  ## along a face.
  if a.clipFace.len > 0: return false
  for q in a.clipPoints:
    if (q.pos - p).length < 1e-3: return false
  a.clipPoints.len < 2 or
    (a.clipPoints.len == 2 and not colinear(a.clipPoints[0].pos, a.clipPoints[1].pos, p))

proc clipDragPos(a: App, m: Vec2): (bool, ClipPoint) =
  ## Where a dragged clip point goes: in 3D onto the face under the mouse; in
  ## 2D on the view plane through where the drag started, keeping the grab
  ## offset, snapped (TrenchBroom's handle position proposers).
  let d = a.drag
  if a.is3D(d.view): return a.clipPointAt(d.view, m, help = true)
  (true, ClipPoint(pos: a.snapV(a.pointOnView(d.view, m, d.startWorld) - d.handleOffset),
                   help: @[a.viewHelpVector(d.view)]))

proc dragClipPoint(a: App, k: int, cp: ClipPoint) =
  ## TrenchBroom's PointClipStrategy::dragPoint: never onto another point, nor
  ## in line with the other two.
  for i, q in a.clipPoints:
    if i != k and (q.pos - cp.pos).length < 1e-3: return
  if a.clipPoints.len == 3 and
     colinear(a.clipPoints[(k + 1) mod 3].pos, a.clipPoints[(k + 2) mod 3].pos, cp.pos): return
  a.clipPoints[k] = cp

proc clipPointNear(a: App, vi: int, m: Vec2): int =
  result = -1
  for i, p in a.clipPoints:
    let (ok, q) = a.toScreen(vi, p.pos)
    if ok and (q - m).length < 8: return i

proc selectClick(a: App, vi: int, m: Vec2, md: Mods) =
  if md.s:
    # Faces: Shift+click; Ctrl+Shift adds or removes.
    let (fi, _) = a.faceUnder(vi, m)
    if fi >= 0:
      if md.c:
        if a.hasNodeSelection: a.convertToFaces()
        if fi in a.selFaces: a.selFaces.excl fi else: a.selFaces.incl fi
      else:
        a.clearSelection()
        a.selFaces.incl fi
      a.lastFace = fi
      a.currentTexture = a.geo.faces[fi].texture
    elif not md.c:
      a.clearSelection()
    return
  let c = a.pick(vi, m)
  if c.found:
    if md.c:
      if a.isSelected(c): a.selectCand(c, false)
      else:
        if a.selFaces.len > 0: a.clearSelection()
        a.selectCand(c, true)
    else:
      a.clearSelection()
      a.selectCand(c, true)
  elif not md.c:
    a.clearSelection()

proc click(a: App, vi: int, m: Vec2) =
  let md = a.mods
  if md.none and a.gizmoAt(vi, m).len > 0: return
  case a.tool
  of toolClip:
    if md.none:
      let (ok, cp) = a.clipPointAt(vi, m, help = true)
      if ok and a.canAddClipPoint(cp.pos):
        a.clipPoints.add cp
        return
  of toolSpin:
    # A plain click places the anchor; missing everything, it keeps the
    # selected faces (Shift+click picks those).
    if md.none:
      let (ok, p) = a.spinAnchorAt(vi, m)
      if ok: a.setSpinAnchor(p)
      return
  of toolArray:
    # A plain click places the end; Ctrl+click picks what's copied.
    if md.none:
      let (ok, p) = a.arrayEndAt(vi, m)
      if ok: a.setArrayEnd(p)
      return
  of toolVertex, toolEdge, toolFace:
    if a.tool == toolVertex and md.only(s = true, al = true) and a.selHandles.len == 1:
      # Snap the selected corner onto the clicked one.
      let target = a.handleAt(vi, m)
      if target.len > 0:
        let src = a.handleById(toSeq(a.selHandles)[0])
        let dst = a.handleById(target)
        let before = a.geo.clone
        let faces = a.selectedFaceSet
        a.geo.detachPoints(faces)
        let pts = a.pointsAtKeys(faces, toHashSet([pkey(src.pos)]))
        for v in pts: a.geo.points[v] = dst.pos
        a.geo.bump()
        a.rehullMovedBrushes(pts, before)
        a.push geoCmd("Snap corner", before, a.geo)
        a.selHandles.clear()
        return
    if not md.s and not md.al:
      let h = a.handleAt(vi, m)
      if h.len > 0:
        if md.c:
          if h in a.selHandles: a.selHandles.excl h else: a.selHandles.incl h
        else:
          a.selHandles.clear()
          a.selHandles.incl h
        return
      if not md.c and a.selHandles.len > 0:
        a.selHandles.clear()
        return
  of toolBrush:
    if md.none and a.is3D(vi):
      # Any visible face, locked ones too (outside the open group), as in TrenchBroom.
      let (fi, p) = a.faceUnder(vi, m, locked = true)
      if fi >= 0:
        a.assemblePoints.add a.snapOnFace(p, fi)
        return
    elif md.none and a.geo != nil and a.geometryEditable:
      # 2D views (TrenchBroom places points in 3D only): on the grid, at the
      # depth of the last point.
      a.assemblePoints.add a.snapOnView(vi, m, a.assembleDepth)
      return
  of toolSelect:
    # Volume face handles: select one (Ctrl toggles); any other click first
    # drops the selected ones, as the vertex tool does with its handles.
    a.pruneBoxFaces()
    if md.none or md.only(c = true):
      let bh = a.boxHandleAt(vi, m)
      if bh >= 0:
        let (o, f, _) = a.boxHandles(vi)[bh]
        let k = a.selBoxFaces.find((obj: o, face: f))
        if md.c:
          if k >= 0: a.selBoxFaces.delete k else: a.selBoxFaces.add (o, f)
        else:
          a.selBoxFaces = @[(obj: o, face: f)]
        return
      if not md.c and a.selBoxFaces.len > 0:
        a.selBoxFaces.setLen 0
        return
  else: discard
  if md.al:
    # Alt / Alt+Ctrl / Alt+Shift click: copy the selected face's texture.
    if a.selFaces.len == 1 and not a.hasNodeSelection and not (md.c and md.s):
      let (fi, _) = a.faceUnder(vi, m)
      if fi >= 0: a.transferTexture(@[fi], md.c, "Copy texture", wrap = md.s, anchor = fi)
    return
  a.selectClick(vi, m, md)

proc openGroupUnder(a: App, vi: int, m: Vec2): bool =
  ## Whether a double-click at m lands on the open group's contents: the
  ## nearest thing of the group under the mouse, and in 3D nothing outside it
  ## in front (an outside wall hiding the group's piece is what's clicked).
  let c = a.pick(vi, m)
  if not c.found: return false
  if a.is3D(vi):
    let (fi, p) = a.faceUnder(vi, m, locked = true)
    if fi >= 0:
      let o = a.viewRay(vi, m).origin
      if (p - o).length < (c.point - o).length - 0.01: return false
  true

proc exitGroupAt(a: App, vi: int, m: Vec2): bool =
  ## TrenchBroom: double-clicking anything but the open group's contents
  ## (the rest is locked) closes the group.
  if a.openGroups.len == 0 or a.openGroupUnder(vi, m): return false
  a.closeGroup()
  true

proc doubleClick(a: App, vi: int, m: Vec2) =
  let md = a.mods
  case a.tool
  of toolClip:
    if md.none:
      # TrenchBroom's FaceClipStrategy: the double-clicked face's plane, any
      # visible face (outside the open group too). No face: the group closes.
      let (fi, _) = a.faceUnder(vi, m, locked = true)
      if fi >= 0:
        a.clipPoints.setLen 0
        a.clipFace = a.geo.faces[fi].verts.mapIt(a.geo.points[it])
      else: discard a.exitGroupAt(vi, m)
      return
  of toolBrush:
    if md.none and (a.is3D(vi) or (a.geo != nil and a.geometryEditable)):
      # The first click placed a point: the face's corners replace it. In 2D,
      # the frontmost face under the mouse. Outside the open group, it closes.
      if a.exitGroupAt(vi, m): return
      let (fi, _) = a.faceUnder(vi, m)
      if fi >= 0:
        if a.assemblePoints.len > 0: a.assemblePoints.setLen max(0, a.assemblePoints.len - 1)
        for v in a.geo.faces[fi].verts: a.assemblePoints.add a.geo.points[v]
      return
  else: discard
  if a.exitGroupAt(vi, m): return
  if md.al and not (md.c and md.s) and (not md.s or (a.selFaces.len == 1 and not a.hasNodeSelection)):
    # Alt / Alt+Ctrl / Alt+Shift double-click: the selected face's texture onto
    # the whole piece (Alt+Shift wraps, like the click). Without one selected
    # face, Shift+Alt falls through to selecting coplanar faces.
    if a.selFaces.len == 1 and not a.hasNodeSelection:
      let (fi, _) = a.faceUnder(vi, m)
      if fi >= 0:
        # The first click already copied to one face: make it the whole piece.
        if a.undoStack.len > 0 and a.undoStack[^1].label == "Copy texture":
          let c = a.undoStack.pop
          a.restoreGeometry(c.geoBefore)
        a.transferTexture(a.geo.pieceFaceIds(a.geo.faces[fi].piece), md.c, "Copy texture to piece",
                          wrap = md.s, anchor = fi)
    return
  if md.s:
    let (fi, _) = a.faceUnder(vi, m)
    if fi < 0: return
    let faces = if md.al: a.coplanarRegion(fi) else: a.geo.pieceFaceIds(a.geo.faces[fi].piece)
    if md.c:
      if a.hasNodeSelection: a.convertToFaces()
    else: a.clearSelection()
    for f in faces: a.selFaces.incl f
    a.lastFace = fi
    return
  let c = a.pick(vi, m)
  if not md.c:
    # TrenchBroom: double-clicking a group opens it (outside the open group
    # it closed above).
    if c.found:
      let gid = if c.obj != nil: a.objGroup(c.obj) else: a.pieceGroup(c.piece)
      let unit = a.unitOf(gid)
      if unit != 0:
        a.openGroup(unit)
        return
  if not c.found: return
  if not md.c: a.clearSelection()
  elif a.selFaces.len > 0: a.clearSelection()
  if c.obj != nil:
    for o in a.objects:
      if o.tag == c.obj.tag and a.pickable(o): o.selected = true
  else:
    for pc in a.worldPieces: a.selPieces.incl pc

# --- starting drags ---------------------------------------------------------------------------

proc startDraw(a: App, vi: int, m: Vec2) =
  let cam = a.views[vi].cam
  var start: Vec3
  if cam.kind == vk3D:
    # TrenchBroom starts on the first visible brush hit, locked ones too
    # (outside the open group): drawing doesn't go through them.
    let (fi, p) = a.faceUnder(vi, m, locked = true)
    if fi >= 0: start = p
    else:
      let r = a.viewRay(vi, m)
      let (ok, q) = r.planeHit(vec3(0, a.focus2D.y, 0), vec3(0, 1, 0))
      start = if ok and (q - r.origin).length < 4000: q else: r.origin + r.dir * 256
  else:
    let (lo, _) = a.referenceBounds(vi)
    start = a.pointOnView(vi, m, lo)
  a.drag = Drag(kind: dkDraw, view: vi, startMouse: m, startWorld: start, startTime: epochTime(),
                face: -1, piece: -1)
  a.drag.extent = (a.snapV(start), a.snapV(start))
  a.drag.lastDelta = start  # current handle position (moves on Alt in 3D)

proc faceSnapLines(a: App, fi: int, straight: bool, dir: Vec3): seq[(Vec3, Vec3)] =
  ## The lines face fi's corners travel along when it is dragged along dir:
  ## straight along dir when the corners are translated (slide, stamp,
  ## non-brush pieces), else along the brush's edges leaving the face, since a
  ## brush face moving on its plane slides its corners along those
  ## (TrenchBroom's Grid::snapMoveDistanceForFace).
  let f = a.geo.faces[fi]
  let n = a.geo.normal(f)
  if straight or not a.geo.pieces[f.piece].brush:
    for v in f.verts: result.add (a.geo.points[v], dir)
    return
  let onFace = a.pieceCornerKeys(fi)
  for g in a.geo.pieceFaceIds(f.piece):
    if g == fi: continue
    let vs = a.geo.faces[g].verts
    for k, v in vs:
      let p = a.geo.points[v]
      if pkey(p) notin onFace: continue
      for q in [a.geo.points[vs[(k + vs.len - 1) mod vs.len]], a.geo.points[vs[(k + 1) mod vs.len]]]:
        let e = q - p
        # Edges of the face itself (both ends on it) don't move the corner.
        if pkey(q) in onFace or e.length < 1e-4: continue
        result.add (p, e.normalize)
  if result.len == 0:
    for v in f.verts: result.add (a.geo.points[v], n)

proc snapToGridPlane(o, dir: Vec3, dist, g: float32): float32 =
  ## The distance along the line o + t·dir nearest dist at which it crosses a
  ## grid plane meeting at the grid corner nearest o + dist·dir
  ## (TrenchBroom's Grid::snapToGridPlane).
  result = dist
  var best = Inf.float32
  let x = o + dir * dist
  for i in 0 .. 2:
    if abs(dir[i]) < 1e-6: continue
    let t = (snapTo(x[i], g) - o[i]) / dir[i]
    if abs(t - dist) < best:
      best = abs(t - dist)
      result = t

proc snapExtrude(a: App, dist: float32): float32 =
  ## Snaps a face drag's distance along its axis so a dragged corner lands on
  ## a grid plane, the snap nearest dist over every corner and its travel line.
  ## The face's plane moves dist·(axis·normal) along its normal, so a corner
  ## sliding along e goes dist/de along it.
  let w = a.drag.axis
  var n = a.drag.faceNormal
  var k = n.dot(w)
  if abs(k) < 1e-4: (n, k) = (w, 1'f32)  # Cut drags: the axis is all there is.
  result = snapTo(dist, a.grid)
  var best = Inf.float32
  for (o, e) in a.drag.snapLines:
    let de = e.dot(n) / k
    if abs(de) < 1e-4: continue
    let s = snapToGridPlane(o, e, dist / de, a.grid) * de
    if abs(s - dist) < best:
      best = abs(s - dist)
      result = s

proc beginExtrude(a: App, vi: int, m: Vec2, pick: ExtrudePick, kind: DragKind) =
  let fi = pick.face
  let f = a.geo.faces[fi]
  a.startGeometryDrag(kind, vi, m, pick.point, initHashSet[int32]())
  let n = a.geo.normal(f)
  # How the mouse picks the distance (TrenchBroom's ExtrudeDragDelegate and
  # StampDragDelegate pickers): from the point under the mouse, along the line
  # through it on the face's direction, or across a plane through it measured
  # along that direction. Sliding in 3D always takes the line (SlideDragDelegate3D).
  a.drag.extrudeLine = pick.line or (kind == dkSlide and a.is3D(vi))
  # The direction: the face's normal with local axes on, else the world axis
  # nearest it, so a sloped face goes straight up or down (Y wins a tie). When
  # the mouse can't measure that axis (the view looks along it), the normal.
  var w = n
  if not a.gizmoLocal:
    var best = 1
    for i in [0, 2]:
      if abs(n[i]) > abs(n[best]) + 1e-4: best = i
    w = vec3(0, 0, 0)
    w[best] = (if n[best] >= 0: 1'f32 else: -1'f32)
    let across = if a.drag.extrudeLine: a.viewRay(vi, m).dir else: pick.plane
    if abs(across.dot(w)) > 0.95: w = n
  a.drag.planeNormal = if a.drag.extrudeLine: w else: pick.plane
  a.drag.face = fi
  a.drag.piece = f.piece
  a.drag.axis = w
  a.drag.faceNormal = n
  a.drag.selBefore = (a.selection, a.selPieces, a.selFaces)
  a.drag.objs.setLen 0
  a.drag.objBefore.setLen 0
  # Every selected piece with a face on fi's plane moves with it, fi's first.
  var order: seq[int32]
  var byPiece: Table[int32, seq[int]]
  for g in a.extrudeGroup(fi):
    let pc = a.geo.faces[g].piece
    if pc notin byPiece: order.add pc
    byPiece.mgetOrPut(pc, @[]).add g
  for pc in order:
    let ids = a.geo.pieceFaceIds(pc)
    var e = DragPiece(piece: pc, planeIndex: -1, maps: a.geo.pieceUVMaps(ids))
    # A brush with a face deleted before removeFaces un-brushed such pieces
    # (2026-12-11) moves point by point: its planes enclose nothing.
    if a.geo.pieces[pc].brush and not a.geo.brushOpen(ids):
      let (planes, _) = a.geo.brushPlanes(ids)
      e.planes = planes
      e.planeIndex = a.geo.planeOfFace(planes, byPiece[pc][0])
    # Corner positions of the faces, for pieces moved point by point.
    for g in byPiece[pc]:
      let gf = a.geo.faces[g]
      e.faces.add (gf.verts.mapIt(a.geo.points[it]), gf.attrOf)
    a.drag.extrudes.add e
  # Snapping: how each corner of the dragged faces travels (TrenchBroom's
  # ExtrudeToolController snappers).
  a.drag.snapLines.setLen 0
  for g in a.extrudeGroup(fi):
    a.drag.snapLines.add a.faceSnapLines(g, kind in {dkSlide, dkStamp}, w)

proc cutSnapEdges(a: App, p, axis: Vec3): seq[(float32, Vec3, Vec3)] =
  ## Multisurface snapping: the selected faces' edges parallel to a cut leaving
  ## p along axis, with how far along it each lies (not the cut's own edge).
  var seen: HashSet[(string, string)]
  for i in a.selFaces:
    let f = a.geo.faces[i]
    if f.objectId != -1 or f.verts.len < 3: continue
    for k in 0 ..< f.verts.len:
      let (u, v) = (a.geo.points[f.verts[k]], a.geo.points[f.verts[(k + 1) mod f.verts.len]])
      let e = v - u
      if e.length < 1e-3 or abs(e.normalize.dot(axis)) > 0.01: continue
      let s = ((u + v) / 2 - p).dot(axis)
      if abs(s) < 1e-3: continue
      let key = if pkey(u) < pkey(v): (pkey(u), pkey(v)) else: (pkey(v), pkey(u))
      if key in seen: continue
      seen.incl key
      result.add (s, u, v)

const MultiSnapPixels = 10'f32  ## How near on screen a cut is drawn to a parallel edge.

proc multiSnapCut(a: App, dist: float32): (bool, float32) =
  ## The distance of the parallel edge nearest dist on screen within
  ## MultiSnapPixels, noting the edges there for the overlay.
  let d = a.drag
  a.drag.cutSnapped.setLen 0
  if not a.multiSnap or d.cutSnaps.len == 0: return
  let (ok0, at) = a.toScreen(d.view, d.startWorld + d.axis * dist)
  if not ok0: return
  var best = MultiSnapPixels
  for (s, _, _) in d.cutSnaps:
    let (ok, sp) = a.toScreen(d.view, d.startWorld + d.axis * s)
    if not ok: continue
    let px = (sp - at).length
    if px <= best:
      best = px
      result = (true, s)
  if result[0]:
    for (s, u, v) in d.cutSnaps:
      if abs(s - result[1]) < 1e-3: a.drag.cutSnapped.add (u, v)

proc beginCut(a: App, vi: int, m: Vec2, fi: int, p, q: Vec3) =
  let f = a.geo.faces[fi]
  let edges = a.cutGroup(fi, p, q)
  a.startGeometryDrag(dkCut, vi, m, p, initHashSet[int32]())
  let n = a.geo.normal(f)
  let inward = a.cutAxis(fi, p, q)
  # Grab the point under the mouse on the face, so only its movement counts.
  let r = a.viewRay(vi, m)
  let (ok, at) = r.planeHit(p, n)
  let onFace = ok and (at - p).length < 100000
  if onFace: a.drag.startWorld = at
  # The edge slides across the face, so the mouse picks on the face's plane and
  # the edge stays under it (TrenchBroom's horizon-edge drag across the face in
  # front of it); on the line along the cut when the face is seen edge-on or the
  # mouse ray misses its plane, and across the view plane in 2D views
  # (TrenchBroom's 2D pickers).
  if not a.is3D(vi): a.drag.planeNormal = r.dir
  elif not onFace or abs(r.dir.dot(n)) < 0.05: a.drag.extrudeLine = true
  else: a.drag.planeNormal = n
  a.drag.face = fi
  a.drag.axis = inward
  a.drag.cutEdge = (p, q)
  a.drag.cutEdges = edges
  a.drag.selBefore = (a.selection, a.selPieces, a.selFaces)
  a.drag.snapLines = @[(p, inward), (q, inward)]
  a.drag.cutSnaps = a.cutSnapEdges(p, inward)

proc startLeftDrag(a: App, vi: int, pressPos: Vec2) =
  let md = a.mods
  let modal = a.tool != toolSelect
  let is3D = a.is3D(vi)
  let c = a.pick(vi, pressPos)
  # Alt+drag with one face selected: paint its texture onto every face touched
  # (Alt+Ctrl: the texture only).
  if md.al and not (md.c and md.s) and a.selFaces.len == 1 and not a.hasNodeSelection and a.geo != nil:
    var src = -1
    for fi in a.selFaces: src = fi
    a.drag = Drag(kind: dkPaintTexture, view: vi, startMouse: pressPos, lastMouse: pressPos,
                  startTime: epochTime(), face: src, piece: -1, vertical: md.c, wrap: md.s and not md.c,
                  geoBefore: a.geo.clone, maps: @[a.geo.uvMapOf(a.geo.faces[src])])
    a.paintTextureAlong(pressPos)
    return
  # A volume's face handle: the selected faces (this one first, Ctrl
  # adds it) along its axis, or freely when some lie on other axes.
  let bh = a.boxHandleAt(vi, pressPos)
  if bh >= 0 and (md.none or md.only(c = true)):
    let (o, f, p) = a.boxHandles(vi)[bh]
    a.pruneBoxFaces()
    if not a.boxFaceSelected(o, f):
      if not md.c: a.selBoxFaces.setLen 0
      a.selBoxFaces.add (o, f)
    var e = vec3(0, 0, 0)
    e[f div 2] = 1
    e = o.volumeTurn * e
    let (ok, s0) = a.viewRay(vi, pressPos).alongAxis(p, e)
    if ok:
      var d = Drag(kind: dkBoxFace, view: vi, startMouse: pressPos, startWorld: p, startTime: epochTime(),
                   face: f, piece: -1, axis: e, along: s0)
      var objs = @[o]
      for (so, sf) in a.selBoxFaces:
        if so notin objs: objs.add so
        if sf div 2 != f div 2: d.free = true
      for so in objs:
        d.objs.add so
        d.objBefore.add so.snapshot
        let (_, lo, hi) = so.volumeRange
        d.boxStart.add (lo, hi)
        d.boxBase.add so.pos
      a.drag = d
      return
  # Gizmo: an arrow moves along its axis, a square on its plane (Ctrl: duplicate first).
  let gz = a.gizmoAt(vi, pressPos)
  if gz.len > 0 and (md.none or md.only(c = true)):
    let onPlane = gz.startsWith("plane")
    let idx = parseInt(gz[^1 .. ^1])
    let frame = a.gizmoAxes
    let e = frame[idx]
    let c0 = a.gizmoCenter
    let r = a.viewRay(vi, pressPos)
    var (ok, s0, grab) = (false, 0'f32, c0)
    if onPlane: (ok, grab) = r.planeHit(c0, e)
    else: (ok, s0) = r.alongAxis(c0, e)
    if ok:
      if md.c: a.duplicateSelection(vec3(0, 0, 0), linked = a.selectionIsLinked)
      a.beginMove(vi, pressPos, c0)
      a.drag.kind = dkGizmo
      a.drag.dup = md.c
      a.drag.axis = e
      a.drag.along = s0
      a.drag.onPlane = onPlane
      a.drag.axisIdx = idx
      a.drag.frame = frame
      a.drag.pivot = grab
      return
  # Move (Alt: vertical, Ctrl: duplicate first).
  let held = a.selectedUnder(vi, pressPos)
  if not modal and not md.s and held.found:
    var dup = false
    if md.c:
      a.duplicateSelection(vec3(0, 0, 0), linked = a.selectionIsLinked)
      dup = true
    a.beginMove(vi, pressPos, held.point, held)
    a.drag.dup = dup
    return
  case a.tool
  of toolRotate:
    let h = a.rotateHandleAt(vi, pressPos)
    if h == "center":
      a.drag = Drag(kind: dkRotateCenter, view: vi, startMouse: pressPos, startWorld: a.rotCenter,
                    startTime: epochTime(), face: -1, piece: -1)
      return
    if h.startsWith("ring") and a.hasSelection:
      var pts: HashSet[int32]
      let geoBefore = if a.geo != nil: a.geo.clone else: nil
      if a.geo != nil and (a.selPieces.len > 0 or a.selFaces.len > 0):
        let faces = a.selectedFaceSet
        a.geo.detachPoints(faces)
        pts = a.geo.pointsOf(faces)
      a.startGeometryDrag(dkRotate, vi, pressPos, a.rotCenter, pts)
      if geoBefore != nil: a.drag.geoBefore = geoBefore
      a.drag.pivot = a.rotCenter
      # 2D views have one ring, about the world axis they look along.
      let idx = parseInt(h[4 .. ^1])
      let cam = a.views[vi].cam
      var axis = vec3(0, 0, 0)
      if cam.kind == vk3D: axis = a.gizmoAxes[idx]
      else: axis[idx] = 1
      a.drag.axisIdx = if cam.kind == vk3D or not a.gizmoLocal: idx else: -1
      # Turn the same way on screen whichever side the camera is on.
      let toViewer = if cam.kind == vk3D: -cam.forward else: cam.kind.axes.toViewer
      if axis.dot(toViewer) < 0: axis = -axis
      a.drag.axis = axis
      return
  of toolScale:
    let objHandle = a.objScaleAt(vi, pressPos)
    if objHandle.len > 0:
      a.beginObjScale(vi, pressPos, objHandle)
      return
    let (ok, sides) = if a.objScaleShown: (false, vec3(0, 0, 0)) else: a.scaleHandleAt(vi, pressPos)
    if ok:
      let (okb, lo, hi) = a.selectionBounds
      if okb:
        var pts: HashSet[int32]
        let geoBefore = if a.geo != nil: a.geo.clone else: nil
        if a.geo != nil and (a.selPieces.len > 0 or a.selFaces.len > 0):
          let faces = a.selectedFaceSet
          a.geo.detachPoints(faces)
          pts = a.geo.pointsOf(faces)
        let c0 = (lo + hi) / 2
        let half = (hi - lo) / 2
        let grab = c0 + vec3(sides.x * half.x, sides.y * half.y, sides.z * half.z)
        a.startGeometryDrag(dkScale, vi, pressPos, grab, pts)
        if geoBefore != nil: a.drag.geoBefore = geoBefore
        a.drag.extent = (lo, hi)
        a.drag.scaleAxes = sides
        return
  else: discard
  # Cut a selected face (Ctrl+Shift) from its nearest edge.
  if md.c and md.s and not md.al:
    let (fi, p, q) = a.cutEdgeAt(vi, pressPos)
    if fi >= 0:
      a.beginCut(vi, pressPos, fi, p, q)
      return
  # Paint more faces into a face selection (Shift).
  if md.only(s = true) and not modal and a.selFaces.len > 0 and not a.hasNodeSelection:
    let (fi, _) = a.faceUnder(vi, pressPos)
    if fi >= 0:
      let before = (a.selection, a.selPieces, a.selFaces)
      let faceBefore = (a.lastFace, a.faceTemplate)
      a.selFaces.incl fi
      a.lastFace = fi
      a.drag = Drag(kind: dkPaintFaces, view: vi, startMouse: pressPos, startTime: epochTime(),
                    selBefore: before, faceBefore: faceBefore, face: -1, piece: -1)
      return
  # Extrude a selected brush's face (Shift), split (Ctrl), slide (Alt), stamp (Ctrl+Alt).
  if not modal and md.s and a.geo != nil:
    let pick = a.extrudePickAt(vi, pressPos)
    if pick.face >= 0:
      let kind = if md.c and md.al: dkStamp elif md.al: dkSlide elif md.c: dkSplit else: dkExtrude
      a.beginExtrude(vi, pressPos, pick, kind)
      return
  case a.tool
  of toolClip:
    if md.none:
      # TrenchBroom's MoveClipPointPart, then AddClipPointPart: drag a point,
      # or add one where the drag starts and a second that the drag moves.
      let k = a.clipPointNear(vi, pressPos)
      var start = -1
      if k >= 0:
        a.drag = Drag(kind: dkClipPoint, clipIndex: k)
        start = k
      else:
        let (ok, cp) = a.clipPointAt(vi, pressPos, help = true)
        if ok and a.canAddClipPoint(cp.pos):
          a.drag = Drag(kind: dkClipNew, clipIndex: a.clipPoints.len, clipBefore: a.clipPoints)
          a.clipPoints.add cp
          start = a.clipPoints.high
      if start >= 0:
        let p = a.clipPoints[start].pos
        if k >= 0: a.drag.clipBefore = a.clipPoints
        a.drag.view = vi
        a.drag.startMouse = pressPos
        a.drag.startWorld = p
        a.drag.startTime = epochTime()
        a.drag.face = -1
        a.drag.piece = -1
        if not is3D: a.drag.handleOffset = a.pointOnView(vi, pressPos, p) - p
        return
  of toolSpin:
    if md.none:
      # The anchor follows the mouse (onto corners, faces, the grid) until release.
      a.drag = Drag(kind: dkSpinAnchor, view: vi, startMouse: pressPos, startWorld: a.spinAnchor,
                    startTime: epochTime(), face: -1, piece: -1, anchorWasSet: a.spinAnchorSet)
      let (ok, p) = a.spinAnchorAt(vi, pressPos)
      if ok: a.setSpinAnchor(p)
      return
  of toolArray:
    if md.none:
      # The end follows the mouse (onto corners, faces, the grid) until release.
      a.drag = Drag(kind: dkArrayEnd, view: vi, startMouse: pressPos, startWorld: a.arrayEnd,
                    startTime: epochTime(), face: -1, piece: -1, anchorWasSet: a.arrayEndSet)
      let (ok, p) = a.arrayEndAt(vi, pressPos)
      if ok: a.setArrayEnd(p)
      return
  of toolVertex, toolEdge, toolFace:
    let h = a.handleAt(vi, pressPos)
    if h.len > 0:
      if h notin a.selHandles:
        if not md.c: a.selHandles.clear()
        a.selHandles.incl h
      let faces = a.selectedFaceSet
      let before = a.geo.clone
      let keys = a.selectedCornerKeys
      a.geo.detachPoints(faces)
      let pts = a.pointsAtKeys(faces, keys)
      a.startGeometryDrag(dkHandles, vi, pressPos, a.handleById(h).pos, pts)
      a.drag.geoBefore = before
      a.drag.objs.setLen 0
      a.drag.objBefore.setLen 0
      a.armAlign(corners = a.handleById(h).corners)
      return
    if not md.s and not md.al:
      a.drag = Drag(kind: dkBox, view: vi, startMouse: pressPos, startTime: epochTime(),
                    handlesBefore: a.selHandles, face: -1, piece: -1)
      return
  of toolBrush:
    if is3D and a.geo != nil:
      if md.only(s = true):
        # Shift+drag on the polygon (a triangle or more points in one plane):
        # a copy of it along its normal, so the two make a brush (TrenchBroom's
        # DuplicateFacePart). Off the polygon, Shift+drag does nothing.
        let s = a.assembleShape
        let (hit, p) = a.polygonUnder(vi, pressPos, s)
        if hit:
          var n = s.normal
          if n.dot(a.views[vi].cam.pos - p) < 0: n = -n   # the side the mouse grabbed
          a.drag = Drag(kind: dkAssembleDup, view: vi, startMouse: pressPos, startTime: epochTime(),
                        startWorld: p, axis: n, face: -1, piece: -1)
          return
      if md.none:
        let (fi, p) = a.faceUnder(vi, pressPos)
        if fi >= 0:
          a.drag = Drag(kind: dkAssembleRect, view: vi, startMouse: pressPos, startTime: epochTime(),
                        startWorld: a.snapOnFace(p, fi), face: fi, piece: -1)
          return
    elif a.geo != nil and a.geometryEditable:
      # 2D views: the same on the view plane, at the depth of the last point
      # (face -1: the rectangle lies across the view).
      if md.only(s = true):
        let s = a.assembleShape
        let (hit, p) = a.polygonUnder(vi, pressPos, s)
        if hit:
          a.drag = Drag(kind: dkAssembleDup, view: vi, startMouse: pressPos, startTime: epochTime(),
                        startWorld: p, axis: s.normal, face: -1, piece: -1)
          return
      if md.none:
        a.drag = Drag(kind: dkAssembleRect, view: vi, startMouse: pressPos, startTime: epochTime(),
                      startWorld: a.snapOnView(vi, pressPos, a.assembleDepth),
                      axis: a.views[vi].cam.kind.axes.toViewer, face: -1, piece: -1)
        return
  else: discard
  # Paint selection (Ctrl+drag; Ctrl+Shift for faces).
  if md.c and not md.al:
    let snap = (a.selection, a.selPieces, a.selFaces)
    let faceSnap = (a.lastFace, a.faceTemplate)
    if md.s:
      let (fi, _) = a.faceUnder(vi, pressPos)
      if fi >= 0:
        if a.hasNodeSelection: a.clearSelection()
        a.selFaces.incl fi
        a.lastFace = fi
        a.drag = Drag(kind: dkPaintFaces, view: vi, startMouse: pressPos, startTime: epochTime(),
                      selBefore: snap, faceBefore: faceSnap, face: -1, piece: -1)
        return
    elif c.found:
      if a.selFaces.len > 0: a.clearSelection()
      a.selectCand(c, true)
      a.drag = Drag(kind: dkPaint, view: vi, startMouse: pressPos, startTime: epochTime(),
                    selBefore: snap, face: -1, piece: -1,
                    paintDecals: c.obj != nil and c.obj.isDecal)
      return
  # Rectangle selection while entities are selected (Ctrl toggles).
  if a.tool == toolSelect and a.selection.len > 0 and not md.s and not md.al:
    a.pruneBoxFaces()
    a.drag = Drag(kind: dkSelRect, view: vi, startMouse: pressPos, startTime: epochTime(),
                  face: -1, piece: -1)
    return
  # Draw a new brush: nothing selected, no Ctrl (and no Alt at the start in 3D).
  if not modal and not md.c and not (is3D and md.al) and not a.hasSelection and a.geo != nil:
    a.startDraw(vi, pressPos)
    return
  a.drag = Drag(kind: dkIgnore, view: vi, face: -1, piece: -1)

# --- drag updates ---------------------------------------------------------------------------------

proc updateDraw(a: App, m: Vec2) =
  let v = a.views[a.drag.view]
  let md = a.mods
  var cur = a.drag.lastDelta
  if v.cam.kind == vk3D:
    let r = a.viewRay(a.drag.view, m)
    if md.al and not md.s:
      # Alt: change the height along the vertical through the current corner.
      let toCam = v.cam.pos - cur
      var n = vec3(toCam.x, 0, toCam.z)
      n = if n.length > 1e-3: n.normalize else: vec3(0, 0, 1)
      let (ok, p) = r.planeHit(cur, n)
      if ok: cur.y = p.y
    else:
      let (ok, p) = r.planeHit(vec3(cur.x, cur.y, cur.z), vec3(0, 1, 0))
      if ok: cur = vec3(p.x, cur.y, p.z)
  else:
    cur = a.pointOnView(a.drag.view, m, a.drag.startWorld)
  a.drag.lastDelta = cur
  let s0 = a.drag.startWorld
  var lo = min(s0, cur)
  var hi = max(s0, cur)
  let g = a.grid
  if a.snap:
    for i in 0 .. 2:
      lo[i] = floor(lo[i] / g + 1e-4) * g
      hi[i] = ceil(hi[i] / g - 1e-4) * g
  if v.cam.kind == vk3D:
    # A flat side gets one grid step of thickness, away from the camera.
    for i in 0 .. 2:
      if hi[i] - lo[i] < 1e-3:
        if lo[i] < v.cam.pos[i]: hi[i] = lo[i] + g else: lo[i] = hi[i] - g
  else:
    let k = axisIndex(v.cam.kind.axes.toViewer)
    let (rlo, rhi) = a.referenceBounds(a.drag.view)
    lo[k] = rlo[k]
    hi[k] = max(rhi[k], rlo[k] + g)
    for i in 0 .. 2:
      if i != k and hi[i] - lo[i] < 1e-3: hi[i] = lo[i] + g
  if md.s:
    # Shift: square on the drawing plane; Shift+Alt: a cube.
    let viewAxis = if v.cam.kind == vk3D: 1 else: axisIndex(v.cam.kind.axes.toViewer)
    var axes: seq[int]
    for i in 0 .. 2:
      if md.al or i != viewAxis: axes.add i
    var mx = 0'f32
    for i in axes: mx = max(mx, hi[i] - lo[i])
    for i in axes:
      if cur[i] >= s0[i]: hi[i] = lo[i] + mx else: lo[i] = hi[i] - mx
  a.drag.extent = (lo, hi)
  a.drag.axis = cur - s0

proc rawExtrudeDistance(a: App, m: Vec2): (bool, float32) =
  ## How far the drag has moved the face along its normal, unsnapped; false when
  ## the mouse ray picks nothing (parallel to the line or plane, or the plane
  ## behind the camera), so the face stays where it was (TrenchBroom).
  let d = a.drag
  let n = d.axis
  let r = a.viewRay(d.view, m)
  var dist: float32
  if d.extrudeLine:
    # makeLineHandlePicker: the line's point nearest the ray.
    let (ok, s) = r.alongAxis(d.startWorld, n)
    if not ok: return (false, 0'f32)
    dist = s
  else:
    # makeCanonicalHandlePicker: the plane's point under the mouse, along the
    # normal. In 2D the plane faces the view, which has no "behind".
    let dn = r.dir.dot(d.planeNormal)
    if abs(dn) < 1e-6: return (false, 0'f32)
    let t = (d.startWorld - r.origin).dot(d.planeNormal) / dn
    if t < -1e-6 and a.is3D(d.view): return (false, 0'f32)
    dist = (r.origin + r.dir * t - d.startWorld).dot(n)
  (true, dist)

proc extrudeDistance(a: App, m: Vec2): (bool, float32) =
  ## rawExtrudeDistance, snapped to the grid.
  result = a.rawExtrudeDistance(m)
  if result[0] and a.snap: result[1] = a.snapExtrude(result[1])

proc movePieceCorners(a: App, pc: int32, corners: seq[Vec3], d: Vec3) =
  ## Moves every point of piece pc at one of the corner positions by d.
  var keys: HashSet[string]
  for c in corners: keys.incl pkey(c)
  var faces: HashSet[int]
  for i, f in a.geo.faces:
    if f.piece == pc: faces.incl i
  a.geo.detachPoints(faces)
  for v in a.pointsAtKeys(faces, keys): a.geo.points[v] += d

proc extrudePiece(a: App, kind: DragKind, e: DragPiece, dist: float32, move: Vec3): bool =
  ## Applies an extrude, slide, split or stamp drag to one piece: its faces'
  ## corners go by move, a brush's face plane by dist along its normal. False,
  ## after possibly changing some geometry, when a brush would enclose no volume.
  result = true
  let pc = e.piece
  let brush = e.planes.len > 0 and e.planeIndex >= 0
  var corners: seq[Vec3]
  for (c, _) in e.faces: corners.add c
  # Split and stamp brushes join the group of the piece they come from.
  let group = a.geo.pieces[pc].group
  proc hull(pts: seq[Vec3], attr: FaceAttr) =
    let np = a.geo.addHull(pts, attr, a.densityFn, e.maps)
    if np >= 0: a.geo.pieces[np].group = group
  case kind
  of dkExtrude:
    if brush:
      var planes = e.planes
      planes[e.planeIndex].d += dist
      return a.geo.replacePiece(pc, planes, e.maps, a.densityFn)
    a.movePieceCorners(pc, corners, move)
  of dkSlide:
    a.movePieceCorners(pc, corners, move)
    if brush: return a.geo.rehullPiece(pc, a.geo.piecePoints(pc), e.maps, a.densityFn)
  of dkSplit:
    if brush:
      let orig = e.planes[e.planeIndex]
      var moved = orig
      moved.d += dist
      var slab = e.planes
      if dist > 0:
        # Outward: a new brush between the old and the new face position.
        slab[e.planeIndex] = moved
        slab.add orig.flipped
      else:
        # Inward: the brush shrinks and the cut-off part becomes its own brush.
        var shrunk = e.planes
        shrunk[e.planeIndex] = moved
        # A brush thinner than the cut lies wholly on the cut-off side: it stays
        # as it is, and the thicker ones are still cut.
        if not a.geo.replacePiece(pc, shrunk, e.maps, a.densityFn): return true
        slab.add moved.flipped
      let np = a.geo.pieces.len.int32
      a.geo.pieces.add Piece(brush: true, group: group)
      if not a.geo.replacePiece(np, slab, e.maps, a.densityFn): a.geo.pieces.setLen np
    else:
      for (c, attr) in e.faces:
        var pts = c
        for p in c: pts.add p + move
        hull(pts, attr)
  of dkStamp:
    for (c, attr) in e.faces:
      var pts = c
      for p in c: pts.add p + move
      hull(pts, attr)
  else: discard

proc selectSplitOff(a: App, outward: bool) =
  ## Split and stamp select the brushes they made, like TrenchBroom: only those
  ## when they grow out of the face, those and the cut brushes when a split
  ## goes inward.
  var made: HashSet[int32]
  for pc in a.drag.geoBefore.pieces.len ..< a.geo.pieces.len: made.incl pc.int32
  if made.len == 0: return
  if outward or a.drag.kind == dkStamp:
    a.clearSelection()
    a.selPieces = made
  else:
    for pc in made: a.selPieces.incl pc

proc rebuildDue(a: App, move: Vec3, last: bool): bool =
  ## A drag that rebuilds from geoBefore loses the bake: it does so only when
  ## its move changes, on a frame the bake runs too, so no unlit frame is drawn
  ## (they blink). last = the drag's end, which can't wait.
  if a.drag.built and a.drag.builtMove == move: return false
  if a.bakeWaits and not last: return false
  a.drag.built = true
  a.drag.builtMove = move
  if last: a.bakeAt = 0
  true

proc updateExtrude(a: App, m: Vec2, last = false) =
  let d = a.drag
  var dist: float32
  var move: Vec3
  if d.kind == dkSlide and not a.is3D(d.view):
    move = a.pointOnView(d.view, m, d.startWorld) - d.startWorld
    if a.snap: move = a.snapV(move)
    dist = move.length
  else:
    let (ok, picked) = a.extrudeDistance(m)
    if not ok and not last: return
    dist = if ok: picked else: d.builtMove.dot(d.axis)
    move = d.axis * dist
  if abs(dist) > 1e-4: a.drag.moved = true
  if not a.rebuildDue(move, last): return
  a.restoreGeometry(d.geoBefore)
  a.drag.lastDelta = vec3(0, 0, 0)
  if d.kind in {dkSplit, dkStamp}: a.restoreSelection(d.selBefore)
  if abs(dist) < 1e-4: return
  # How far the face's plane moves along its normal: the axis may be a world
  # axis at a slant to it.
  let planeDist = dist * d.axis.dot(d.faceNormal)
  for e in d.extrudes:
    if not a.extrudePiece(d.kind, e, planeDist, move):
      # One piece can't take it (it would lose its volume): none moves.
      a.restoreGeometry(d.geoBefore)
      return
  a.geo.bump()
  a.drag.lastDelta = move
  if d.kind in {dkSplit, dkStamp}: a.selectSplitOff(dist > 0)

proc finishExtrude(a: App, m: Vec2) =
  a.updateExtrude(m, last = true)
  let d = a.drag
  if not d.moved:
    a.restoreGeometry(d.geoBefore)
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)
    return
  let label = case d.kind
    of dkSplit: "Split brush"
    of dkStamp: "Stamp brush"
    of dkSlide: "Move face"
    else: "Extrude"
  a.push geoCmd(label, d.geoBefore, a.geo)
  a.drag = Drag(kind: dkNone, face: -1, piece: -1)

proc updateCut(a: App, m: Vec2, last = false) =
  ## The cut stays parallel to its edge and moves with the mouse, like an
  ## extrude's face; it goes through every selected face it crosses. Dragged
  ## the other way, out past the edge, it extends the face across its plane.
  let d = a.drag
  var (ok, picked) = a.rawExtrudeDistance(m)
  if ok:
    # Multisurface snapping first: an edge of another selected face near the
    # mouse wins over the grid.
    let (edge, s) = a.multiSnapCut(picked)
    if edge: picked = s
    elif a.snap: picked = a.snapExtrude(picked)
  if not ok and not last: return
  let dist = if ok: picked else: d.builtMove.dot(d.axis)
  if not a.rebuildDue(d.axis * dist, last): return
  a.restoreGeometry(d.geoBefore)
  a.restoreSelection(d.selBefore)
  a.drag.cutLines.setLen 0
  a.drag.moved = false
  a.drag.cutOutward = dist < 0
  if abs(dist) < 1e-4: return
  if dist < 0:
    # Out past the edge: a new face on the plane, instead of a cut.
    let along = d.axis * dist
    for (fi, p, q) in d.cutEdges:
      let made = a.geo.extendFace(fi, p, q, along)
      if made < 0: continue
      a.selFaces.incl made
      a.drag.moved = true
      a.drag.cutLines.add [(p, p + along), (p + along, q + along), (q + along, q)]
    a.geo.bump()
    return
  let pl = plane(d.axis, d.cutEdge[0] + d.axis * dist)
  for fi in d.selBefore[2]:
    if a.geo.faces[fi].objectId != -1: continue
    let made = a.geo.cutFace(fi, pl)
    if made < 0: continue
    a.selFaces.incl made
    a.drag.moved = true
    let on = a.geo.faces[made].verts.filterIt(abs(pl.dist(a.geo.points[it])) < 0.02)
    if on.len >= 2: a.drag.cutLines.add (a.geo.points[on[0]], a.geo.points[on[^1]])
  a.geo.bump()

proc finishCut(a: App, m: Vec2) =
  a.updateCut(m, last = true)
  let d = a.drag
  if d.moved:
    # A cut is this copy's own: its linked copies keep their faces.
    var touched = d.selBefore[2].toSeq
    for (fi, _, _) in d.cutEdges: touched.add fi
    let separated = a.unlinkFaceGroups(d.geoBefore, touched)
    a.push geoCmd(if d.cutOutward: "Extend face" else: "Cut face", d.geoBefore, a.geo)
    if separated > 0:
      let verb = if d.cutOutward: "Extended" else: "Cut"
      a.say &"{verb} in this copy only: separated {separated} group(s) from their linked copies"
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)
  else: a.cancelDrag()

proc applyMoveDelta(a: App, delta: Vec3) =
  ## Moves the dragged objects and points to their start plus delta.
  if delta == a.drag.lastDelta: return
  a.drag.lastDelta = delta
  a.drag.xform = affineOf(proc(p: Vec3): Vec3 = p + delta)
  for i, o in a.drag.objs:
    a.setPose(o, a.drag.startPose[i][0] + delta, a.drag.startPose[i][1])
  if a.geo != nil and a.drag.startPoints.len > 0:
    for v, p in a.drag.startPoints: a.geo.points[v] = p + delta
    a.releaseTextures(a.drag.texHold, restore = true)
    a.geo.bump()

proc camUp(c: Camera): Vec3 = c.right.cross(c.forward)

proc canCarry(a: App, vi: int): bool =
  a.is3D(vi) and a.tool == toolSelect and
    (a.selection.len > 0 or (a.geo != nil and (a.selPieces.len > 0 or a.selFaces.len > 0)))

proc beginCarry(a: App, vi: int) =
  ## Left and right buttons together: a look drag that carries the selection,
  ## its center held where it is in front of the camera.
  let (ok, center) = a.selectionCenter
  if not ok: return
  a.beginMove(vi, vec2(0, 0), center)
  let cam = a.views[vi].cam
  let off = center - cam.pos
  a.drag.kind = dkLook
  a.drag.carry = true
  a.drag.carryLocal = vec3(off.dot(cam.right), off.dot(cam.camUp), off.dot(cam.forward))

proc updateCarry(a: App) =
  let cam = a.views[a.drag.view].cam
  let l = a.drag.carryLocal
  var delta = cam.pos + cam.right * l.x + cam.camUp * l.y + cam.forward * l.z - a.drag.startWorld
  if a.snap: delta = a.snapV(delta)
  a.applyMoveDelta(delta)

proc endCarry(a: App, cancel = false) =
  ## Commits (or undoes) the carried move; the look goes on while the right
  ## button is held.
  let view = a.drag.view
  if cancel: a.cancelDrag()
  else:
    a.drag.kind = dkMove
    a.drag.moved = a.drag.lastDelta != vec3(0, 0, 0)
    a.finishDrag("Move")
  if a.window.buttonDown[MouseRight]: a.drag = Drag(kind: dkLook, view: view, moved: true)

proc turnAbout(v, n: Vec3, deg: float32): Vec3 =
  ## v turned deg degrees about the unit axis n (v at right angles to it).
  let r = deg.degToRad
  v * cos(r) + cross(n, v) * sin(r)

proc decalUp(a: App, vi: int, n: Vec3): Vec3 =
  ## A dropped decal's top on a surface with normal n (toward the camera),
  ## before any Alt turn: up the surface on walls and slopes (as the game's own
  ## decals stand); on a floor or ceiling the world axis that reads upright on
  ## screen, which stays put while the decal follows the mouse. A floor's far
  ## side is toward the top of the screen, a ceiling's toward the bottom, so a
  ## floor's top is the axis nearest straight ahead of view vi's camera and a
  ## ceiling's the one nearest straight back.
  if abs(n.y) < 0.99: return (vec3(0, 1, 0) - n * n.y).normalize
  var ahead = cross(vec3(0, 1, 0), a.views[vi].cam.right)
  if n.y < 0: ahead = -ahead
  var best = vec3(0, 0, -1)
  var most = -2'f32
  for ax in [vec3(0, 0, -1), vec3(1, 0, 0), vec3(0, 0, 1), vec3(-1, 0, 0)]:
    if dot(ax, ahead) > most + 1e-4: (best, most) = (ax, dot(ax, ahead))
  (best - n * dot(best, n)).normalize

proc updateDrag(a: App, m: Vec2) =
  let w = a.window
  let md = a.mods
  case a.drag.kind
  of dkMove, dkHandles, dkGizmo:
    if (m - a.drag.startMouse).length > DragThreshold: a.drag.moved = true
    if not a.drag.moved: return
    var delta: Vec3
    if a.drag.kind == dkGizmo and a.drag.onPlane:
      let e = a.drag.axis
      let (ok, p) = a.viewRay(a.drag.view, m).planeHit(a.drag.pivot, e)
      if not ok: return
      delta = p - a.drag.pivot
      delta = delta - e * delta.dot(e)
    elif a.drag.kind == dkGizmo:
      let (ok, s) = a.viewRay(a.drag.view, m).alongAxis(a.drag.startWorld, a.drag.axis)
      if not ok: return
      delta = a.drag.axis * (s - a.drag.along)
    else:
      delta = a.dragDelta(m, md.s)
    # Ctrl pressed after the drag began (held from the start it duplicated):
    # the selection's bounds onto the grid instead of grid steps from the start.
    if not w.ctrl: a.drag.alignArmed = true
    if a.drag.alignOk and a.drag.alignArmed and w.ctrl:
      delta = a.alignMoveDelta(delta, md.s)
    elif a.snap:
      if a.drag.kind == dkGizmo:
        # Grid steps along the gizmo's own axes, so local ones stay on their line.
        let f = a.drag.frame
        let s = a.snapV(vec3(delta.dot(f[0]), delta.dot(f[1]), delta.dot(f[2])))
        delta = f[0] * s.x + f[1] * s.y + f[2] * s.z
      else: delta = a.snapV(delta)   # relative snapping, like TrenchBroom
    a.applyMoveDelta(delta)
  of dkExtrude, dkSlide, dkSplit, dkStamp: a.updateExtrude(m)
  of dkCut: a.updateCut(m)
  of dkBoxFace:
    if (m - a.drag.startMouse).length > DragThreshold: a.drag.moved = true
    if not a.drag.moved: return
    var delta = vec3(0, 0, 0)
    if a.drag.free:
      delta = a.dragDelta(m, md.s)
      if a.snap: delta = a.snapV(delta)
    else:
      # The grabbed face lands on the grid (TrenchBroom snaps a resized face
      # there); the other selected faces move as much. On a turned volume no
      # world grid lines up with the face, so the distance snaps instead.
      let e = a.drag.axis
      let (ok, s) = a.viewRay(a.drag.view, m).alongAxis(a.drag.startWorld, e)
      if not ok: return
      let along = max(abs(e.x), max(abs(e.y), abs(e.z))) > 0.999
      let start = if along: a.drag.startWorld.dot(e) else: 0'f32
      var moved = s - a.drag.along
      if a.snap: moved = snapTo(start + moved, a.grid) - start
      delta = e * moved
    for i, o in a.drag.objs:
      let local = o.volumeTurn.inverse * delta
      var (lo, hi) = a.drag.boxStart[i]
      # A face moved alone stays at least a unit from the opposite one.
      for k in 0 .. 2:
        let (mn, mx) = (a.boxFaceSelected(o, k * 2), a.boxFaceSelected(o, k * 2 + 1))
        if mn: lo[k] += local[k]
        if mx: hi[k] += local[k]
        if mx and not mn: hi[k] = max(hi[k], lo[k] + 1)
        elif mn and not mx: lo[k] = min(lo[k], hi[k] - 1)
      a.keepVolumeRatio(o, a.drag.boxStart[i], lo, hi)
      a.setVolumeRange(o, a.drag.boxBase[i], lo, hi)
  of dkRotate:
    let (ok, c) = a.toScreen(a.drag.view, a.drag.pivot)
    if not ok: return
    let a0 = arctan2(a.drag.startMouse.y - c.y, a.drag.startMouse.x - c.x)
    let a1 = arctan2(m.y - c.y, m.x - c.x)
    var deg = -(a1 - a0).radToDeg
    while deg > 180: deg -= 360
    while deg < -180: deg += 360
    let step = a.rotateSnap
    if step > 0: deg = round(deg / step) * step
    if abs(deg) > 0.01: a.drag.moved = true
    a.drag.angle = deg
    let axis = a.drag.axis
    let pivot = a.drag.pivot
    a.drag.xform = affineOf(proc(p: Vec3): Vec3 = rotateAxis(p, pivot, axis, deg))
    for i, o in a.drag.objs:
      let rot = turnRotation(a.drag.startPose[i][1], axis, deg)
      a.setPose(o, rotateAxis(a.drag.startPose[i][0], pivot, axis, deg), rot)
    if a.geo != nil and a.drag.startPoints.len > 0:
      for pv, p in a.drag.startPoints: a.geo.points[pv] = rotateAxis(p, pivot, axis, deg)
      a.releaseTextures(a.drag.texHold, restore = true)
      a.geo.bump()
  of dkSpinAnchor:
    let (ok, p) = a.spinAnchorAt(a.drag.view, m)
    if ok: a.setSpinAnchor(p)
  of dkArrayEnd:
    let (ok, p) = a.arrayEndAt(a.drag.view, m)
    if ok: a.setArrayEnd(p)
  of dkRotateCenter:
    var d = a.dragDelta(m, md.s)
    if a.snap: d = a.snapV(d)
    a.rotCenter = a.drag.startWorld + d
    a.rotCenterText = fmtVec(a.rotCenter)
  of dkScale:
    a.drag.moved = true
    let (lo, hi) = a.drag.extent
    let sides = a.drag.scaleAxes
    let cam = a.views[a.drag.view].cam
    var p: Vec3
    if cam.kind == vk3D:
      let r = a.viewRay(a.drag.view, m)
      let (ok, q) = r.planeHit(a.drag.startWorld, -cam.forward)
      if not ok: return
      p = q
    else:
      p = a.pointOnView(a.drag.view, m, a.drag.startWorld)
    p = a.snapV(p)
    var nlo = lo
    var nhi = hi
    let c = (lo + hi) / 2
    for i in 0 .. 2:
      if sides[i] == 0: continue
      if md.al:
        let half = max(abs(p[i] - c[i]), 0.5)
        nlo[i] = c[i] - half
        nhi[i] = c[i] + half
      elif sides[i] > 0: nhi[i] = max(p[i], lo[i] + 1)
      else: nlo[i] = min(p[i], hi[i] - 1)
    if md.s:
      # Proportional: every axis (in 2D the two on screen) by the largest factor.
      var f = 1'f32
      for i in 0 .. 2:
        if sides[i] != 0 and hi[i] - lo[i] > 1e-4:
          let g = (nhi[i] - nlo[i]) / (hi[i] - lo[i])
          if abs(g - 1) > abs(f - 1): f = g
      let depth = if cam.kind == vk3D: -1 else: axisIndex(cam.kind.axes.toViewer)
      for i in 0 .. 2:
        if sides[i] != 0 or i == depth: continue
        let span = (hi[i] - lo[i]) * f
        if md.al:
          nlo[i] = c[i] - span / 2
          nhi[i] = c[i] + span / 2
        else:
          nlo[i] = lo[i]
          nhi[i] = lo[i] + span
    proc remap(q: Vec3): Vec3 =
      for i in 0 .. 2:
        let span = hi[i] - lo[i]
        result[i] = if span > 1e-4: nlo[i] + (q[i] - lo[i]) / span * (nhi[i] - nlo[i]) else: q[i]
    a.drag.xform = affineOf(remap)
    for i, o in a.drag.objs: a.setPose(o, remap(a.drag.startPose[i][0]), a.drag.startPose[i][1])
    if a.geo != nil:
      for pv, q in a.drag.startPoints: a.geo.points[pv] = remap(q)
      a.releaseTextures(a.drag.texHold, restore = true)
      a.geo.bump()
  of dkScaleObj:
    if (m - a.drag.startMouse).length > DragThreshold: a.drag.moved = true
    if not a.drag.moved: return
    let middle = a.drag.scaleAxes == vec3(1, 1, 1)
    var f: float32
    if middle:
      # Right or up grows, left or down shrinks: twice as big per 120 pixels.
      let d = (m.x - a.drag.startMouse.x) - (m.y - a.drag.startMouse.y)
      f = pow(2'f32, d / 120)
    else:
      # The handle's box stays under the mouse.
      let (ok, s) = a.viewRay(a.drag.view, m).alongAxis(a.drag.pivot, a.drag.axis)
      if not ok or abs(a.drag.along) < 1e-4: return
      f = s / a.drag.along
    let all = middle or md.s or a.ratioLocked("Scale")   # Scale's ratio lock: all three alike.
    for i, o in a.drag.objs:
      var sc = a.drag.startScales[i]
      for k in 0 .. 2:
        if not all and a.drag.scaleAxes[k] == 0: continue
        var v = max(sc[k] * f, MinScale)
        if a.snap and round(v / ScaleSnap) > 0: v = round(v / ScaleSnap) * ScaleSnap
        sc[k] = v
      a.setScale(o, sc)
  of dkDraw: a.updateDraw(m)
  of dkBox: discard
  of dkSelRect:
    if a.drag.rectMode == 0:
      let r = a.selRect(m)
      if a.rectBoxFaces(r).len > 0: a.drag.rectMode = 1
      elif a.rectObjects(r).len > 0: a.drag.rectMode = 2
  of dkClipPoint, dkClipNew:
    let k = a.drag.clipIndex
    if a.drag.kind == dkClipNew and a.clipPoints.len == k + 1:
      # TrenchBroom's AddClipPointDragDelegate: once the mouse leaves the
      # first point, a second is added there, which the rest of the drag moves.
      let (ok, cp) = a.clipPointAt(a.drag.view, m, help = true)
      if ok and a.canAddClipPoint(cp.pos): a.clipPoints.add cp
    else:
      let j = if a.drag.kind == dkClipNew: k + 1 else: k
      let (ok, cp) = a.clipDragPos(m)
      if ok and j < a.clipPoints.len: a.dragClipPoint(j, cp)
  of dkPaint:
    # Started on a decal: the wall between decals stays out (what's nearest
    # still has to be a decal, so none joins from behind a wall).
    let c = a.pick(a.drag.view, m)
    if c.found and not a.isSelected(c) and (not a.drag.paintDecals or (c.obj != nil and c.obj.isDecal)):
      a.selectCand(c, true)
  of dkPaintTexture: a.paintTextureAlong(m)
  of dkPaintFaces:
    let (fi, _) = a.faceUnder(a.drag.view, m)
    if fi >= 0 and fi notin a.selFaces:
      a.selFaces.incl fi
      a.lastFace = fi
  of dkAssembleRect:
    let f = a.drag.face
    let s = a.drag.startWorld
    var n, q: Vec3
    if f >= 0:
      n = a.geo.normal(a.geo.faces[f])
      let r = a.viewRay(a.drag.view, m)
      let (ok, p) = r.planeHit(s, n)
      if not ok: return
      q = a.snapOnFace(p, f)
    else:
      # A 2D view: on the view plane through the start.
      n = a.drag.axis
      q = a.snapOnView(a.drag.view, m, s)
    # A rectangle in the face plane, along the two world axes in it.
    let k = axisIndex(n)
    var u, v = vec3(0, 0, 0)
    u[(k + 1) mod 3] = 1
    v[(k + 2) mod 3] = 1
    let d = q - s
    let p1 = s + u * d.dot(u)
    let p3 = s + v * d.dot(v)
    let p2 = p1 + (p3 - s)
    proc onPlane(x: Vec3): Vec3 = x - n * (x - s).dot(n)
    a.drag.corners = @[s, onPlane(p1), onPlane(p2), onPlane(p3)]
  of dkAssembleDup:
    # TrenchBroom's DuplicateFaceDragDelegate: the point on the line along the
    # normal nearest the mouse ray.
    let (ok, s) = a.viewRay(a.drag.view, m).alongAxis(a.drag.startWorld, a.drag.axis)
    if not ok: return
    let n = a.drag.axis
    var dist = s
    if a.snap: dist = snapTo(dist, a.grid)
    a.drag.corners = if abs(dist) < 1e-4: @[] else: a.assemblePoints.mapIt(it + n * dist)
  of dkPlace:
    let o = a.drag.placed
    if o == nil: return
    let vi = a.drag.view
    var p: Vec3
    if a.is3D(vi):
      # On the surface under the mouse, never on the object's own geometry.
      let r = a.viewRay(vi, m)
      if a.drag.placeHeld and not a.window.alt:
        a.drag.placeHeld = false   # Alt let go: it follows the mouse again, keeping its turn.
      if a.drag.placeHeld:
        # Alt held: the decal stays where it is and turns about its normal, its
        # top toward the mouse, in the rotate tool's steps.
        let d = a.drag
        let (ok, q) = r.planeHit(d.placeHit, d.placeN)
        let (seen, c) = a.toScreen(vi, d.placeHit)
        if ok and seen and (m - c).length > 6:
          var dir = q - d.placeHit
          dir -= d.placeN * dot(dir, d.placeN)
          if dir.lengthSq > 1e-10:
            dir = dir.normalize
            var deg = arctan2(dot(cross(d.placeUp, dir), d.placeN), dot(d.placeUp, dir)).radToDeg
            let step = a.rotateSnap
            a.drag.placeTurn = if step > 0: round(deg / step) * step else: deg
        let up = turnAbout(d.placeUp, d.placeN, a.drag.placeTurn)
        let rot = objectRotation(cross(d.placeN, up), d.placeN, up)
        if d.placeAt != o.pos or rot != o.rot: a.setPose(o, d.placeAt, rot)
        return
      var (fi, t) = (-1, 0'f32)
      if a.geometryEditable:
        let code = o.objectCode
        let pickable = a.facePickable(vi, r)
        let app = a
        (fi, t) = a.geo.pickFace(r, proc(i: int): bool =
          (code == -1 or app.geo.faces[i].objectId != code) and pickable(i))
      p = if fi >= 0: r.origin + r.dir * t else: r.origin + r.dir * 256
      if fi >= 0 and o.isDecal:
        # A decal faces the surface it's dropped on (its +Y out of it, on the
        # side the camera is), upright along its +Z, a unit off the surface:
        # the game projects it along its -Y onto the first wall within 10 units.
        var n = a.geo.normal(a.geo.faces[fi]).normalize
        if dot(n, r.dir) > 0: n = -n
        let up0 = a.decalUp(vi, n)
        let up = turnAbout(up0, n, a.drag.placeTurn)
        let hit = p
        p = a.snapV(p)
        p = p - n * dot(p - hit, n) + n   # snapped within the surface's plane only
        let rot = objectRotation(cross(n, up), n, up)
        if p != o.pos or rot != o.rot: a.setPose(o, p, rot)
        if a.window.alt:
          # Alt pressed: from here on it stays put and turns (above).
          a.drag.placeHeld = true
          (a.drag.placeAt, a.drag.placeHit, a.drag.placeN, a.drag.placeUp) = (p, p - n, n, up0)
        return
    else:
      # Under the mouse on the view's plane (snapped there), on the far side of
      # the latest selection as the drag began (onReference).
      let (lo, hi) = a.drag.placeRef
      p = a.onReference(vi, o, a.snapV(a.pointOnView(vi, m, o.pos)), lo, hi)
    if a.is3D(vi): p = a.snapV(p)
    if p != o.pos: a.setPose(o, p, o.rot)
  of dkLook, dkOrbit, dkPan, dkNone, dkIgnore: discard

proc endDrag(a: App, m: Vec2) =
  let d = a.drag
  case d.kind
  of dkMove, dkGizmo: a.finishDrag(if d.dup: "Duplicate" else: "Move")
  of dkHandles: a.finishDrag($a.tool)
  of dkRotate: a.finishDrag("Rotate")
  of dkScale, dkScaleObj: a.finishDrag("Scale")
  of dkBoxFace: a.finishDrag("Resize volume")
  of dkExtrude, dkSlide, dkSplit, dkStamp: a.finishExtrude(m)
  of dkCut: a.finishCut(m)
  of dkDraw:
    let (lo, hi) = d.extent
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)
    discard a.createShape(lo, hi, d.axis, a.newFaceAttr)
  of dkBox:
    let v = a.views[d.view]
    let b = v.viewBody
    let p0 = d.startMouse
    let lo = vec2(min(p0.x, m.x), min(p0.y, m.y)) - b.xy
    let hi = vec2(max(p0.x, m.x), max(p0.y, m.y)) - b.xy
    var inside: seq[string]
    for h in a.handles:
      if a.handleSliced(d.view, h): continue
      let (ok, p) = v.cam.project(h.pos, b.w, b.h)
      if ok and p.x >= lo.x and p.x <= hi.x and p.y >= lo.y and p.y <= hi.y: inside.add h.id
    if not a.window.ctrl: a.selHandles.clear()
    for id in inside:
      if id in a.selHandles: a.selHandles.excl id else: a.selHandles.incl id
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)
  of dkSelRect:
    let r = a.selRect(m)
    let ctrl = a.window.ctrl
    var mode = d.rectMode
    if mode == 0:
      if a.rectBoxFaces(r).len > 0: mode = 1
      elif a.rectObjects(r).len > 0: mode = 2
    case mode
    of 1:
      # Volume face handles, toggled like the vertex tool's lasso.
      if not ctrl: a.selBoxFaces.setLen 0
      for h in a.rectBoxFaces(r):
        let k = a.selBoxFaces.find(h)
        if k >= 0: a.selBoxFaces.delete k else: a.selBoxFaces.add h
    of 2:
      let objs = a.rectObjects(r)
      let before = a.selection
      if not ctrl: a.clearSelection()
      elif a.selFaces.len > 0: a.clearSelection()
      # Each closed group toggles once, whichever member was inside.
      var units: HashSet[int32]
      for o in objs:
        let unit = a.unitOf(a.objGroup(o))
        if unit != 0 and units.containsOrIncl(unit): continue
        a.selectCand(Cand(obj: o, piece: -1, face: -1), on = not ctrl or o notin before)
      a.pruneBoxFaces()
    else:
      # Touched nothing: like a click on empty space.
      if not ctrl:
        if a.selBoxFaces.len > 0: a.selBoxFaces.setLen 0
        else: a.clearSelection()
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)
  of dkPaintTexture:
    if d.painted.len > 0:
      a.push geoCmd(if d.vertical: "Paint texture" elif d.wrap: "Paint texture, wrapped"
                    else: "Paint texture and alignment", d.geoBefore, a.geo)
      a.say &"Gave {d.painted.len} face(s) the texture {a.geo.faces[d.face].texture}"
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)
  of dkAssembleRect, dkAssembleDup:
    for p in d.corners: a.assemblePoints.add p
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)
  of dkPlace:
    if d.placed != nil:
      # The create step's geometry is where the object ended up.
      if a.undoStack.len > 0 and a.undoStack[^1].geoAfter != nil and d.placed in a.undoStack[^1].objs:
        a.undoStack[^1].geoAfter = a.geo.clone
      if a.undoStack.len > 0 and d.placed in a.undoStack[^1].objs: a.amendLast()
      a.say "Placed " & (if d.preset.generic: "a new " & typeName(d.placed.tag) else: d.preset.label)
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)
  else:
    a.drag = Drag(kind: dkNone, face: -1, piece: -1)

# --- mouse ----------------------------------------------------------------------------------

proc lookDelta(a: App, d: Vec2): Vec2 =
  ## Mouse motion for looking and orbiting, scaled and inverted per Settings > Mouse.
  result = d * (a.cfg.lookSpeed / 0.5).float32
  if a.cfg.lookInvertX: result.x = -result.x
  if a.cfg.lookInvertY: result.y = -result.y

proc wheelSign(a: App): float32 = (if a.cfg.invertWheel: -1 else: 1)

proc handleViews*(a: App, dt: float32) =
  let ui = a.ui
  let w = a.window
  let m = ui.mouse
  let blocked = ui.captured or a.modalOpen or a.menuSys.isOpen or a.splitDrag.len > 0 or
                m.inside(a.particlePanelRect) or m.inside(a.toolBarArea) or m.inside(a.toolRowRect) or
                m.inside(a.toolHintRect) or a.overSliceBar(m)
  a.hoverView = if blocked: -1 else: a.viewAt(m)
  if a.drag.kind == dkPlace: a.hoverView = if blocked and a.menuSys.contextOpen: -1 else: a.viewAt(m)
  elif a.drag.kind != dkNone: a.hoverView = a.drag.view
  elif a.press.active: a.hoverView = a.press.view
  let vi = a.hoverView
  if vi >= 0: a.activeView = vi
  a.hoverObj = nil
  a.extrudeHover = -1
  a.extrudeHoverFaces.setLen 0
  a.cutHover.setLen 0

  # Camera drags.
  case a.drag.kind
  of dkLook:
    if not w.buttonDown[MouseRight]:
      if a.drag.moved or a.drag.carry: a.rmbPress.dragging = true
      if a.drag.carry: a.endCarry()
      a.drag.kind = dkNone
    else:
      # Left button too: carry the selection (it can come and go mid-look).
      if a.drag.carry and not w.buttonDown[MouseLeft]: a.endCarry()
      elif not a.drag.carry and w.buttonPressed[MouseLeft] and not ui.clickConsumed and
           a.canCarry(a.drag.view):
        ui.consumeClick()
        a.beginCarry(a.drag.view)
      let cam = addr a.views[a.drag.view].cam
      let d = a.lookDelta(w.mouseDelta.vec2)
      if d.length > 0: a.drag.moved = true
      cam.yaw -= d.x * 0.004
      cam.pitch = clamp(cam.pitch - d.y * 0.004, -1.55, 1.55)
      # Wheel while flying: up = faster, down = slower.
      let notches = a.wheelSign * ui.wheelNotches
      if notches != 0 and not ui.scrollConsumed:
        a.flySpeed = clamp(a.flySpeed * pow(FlyWheelStep, -notches), MinFlySpeed, MaxFlySpeed)
        a.drag.moved = true
        a.say(if a.flySpeed < 10: &"Fly speed {a.flySpeed:.1f}" else: &"Fly speed {a.flySpeed.round.int}")
      var speed = a.flySpeed * dt
      if w.shiftDown: speed *= 3
      var mv = vec3(0, 0, 0)
      if w.buttonDown[KeyW]: mv += cam[].forward
      if w.buttonDown[KeyS]: mv -= cam[].forward
      if w.buttonDown[KeyD]: mv += cam[].right
      if w.buttonDown[KeyA]: mv -= cam[].right
      if w.buttonDown[KeyE]: mv += vec3(0, 1, 0)
      if w.buttonDown[KeyQ]: mv -= vec3(0, 1, 0)
      if mv.length > 0: a.drag.moved = true
      cam.pos += mv * speed
      if a.drag.carry: a.updateCarry()
      return
  of dkOrbit:
    if not w.buttonDown[MouseRight]:
      if a.drag.moved: a.rmbPress.dragging = true
      a.drag.kind = dkNone
    else:
      let cam = addr a.views[a.drag.view].cam
      let d = a.lookDelta(w.mouseDelta.vec2)
      if d.length > 0: a.drag.moved = true
      let notches = a.wheelSign * ui.wheelNotches
      if notches != 0 and not ui.scrollConsumed:
        a.drag.orbitDist = clamp(a.drag.orbitDist * pow(1.15'f32, notches), 8, 40000)
      cam.yaw -= d.x * 0.006
      cam.pitch = clamp(cam.pitch - d.y * 0.006, -1.5, 1.5)
      cam.pos = a.drag.pivot - cam[].forward * a.drag.orbitDist
      return
  of dkNone:
    # WASD without the right button: walk the 3D view the mouse was last over,
    # unless a text field has the keys, a menu or dialog is open, or a
    # modifier is held (those keys are shortcuts then).
    let av = a.activeView
    if not blocked and ui.focusId.len == 0 and av >= 0 and av < a.views.len and a.is3D(av) and
       a.views[av].rect.w > 1 and not (w.ctrl or w.shiftDown or w.alt or w.meta):
      let cam = addr a.views[av].cam
      var mv = vec3(0, 0, 0)
      if w.buttonDown[KeyW] and KeyW notin ui.navTaken: mv += cam[].forward
      if w.buttonDown[KeyS] and KeyS notin ui.navTaken: mv -= cam[].forward
      if w.buttonDown[KeyD] and KeyD notin ui.navTaken: mv += cam[].right
      if w.buttonDown[KeyA] and KeyA notin ui.navTaken: mv -= cam[].right
      cam.pos += mv * (a.flySpeed * dt)
  of dkPan:
    if not (w.buttonDown[MouseMiddle] or w.buttonDown[MouseRight]):
      if a.drag.moved: a.rmbPress.dragging = true
      a.drag.kind = dkNone
    else:
      var d = w.mouseDelta.vec2 / a.sk.uiScale * (a.cfg.panSpeed / 0.5).float32
      if a.cfg.panInvertX: d.x = -d.x
      if a.cfg.panInvertY: d.y = -d.y
      if d.length > 0: a.drag.moved = true
      let cam = addr a.views[a.drag.view].cam
      if cam.kind == vk3D:
        cam.pos += cam[].right * (-d.x) + vec3(0, 1, 0) * d.y
      else:
        let ax = cam.kind.axes
        a.focus2D += (ax.right * (-d.x) + ax.up * d.y) / a.zoom2D
        a.sync2D()
      return
  else: discard

  # Right click without moving: the view's context menu.
  if a.rmbPress.active and w.buttonReleased[MouseRight]:
    let p = a.rmbPress
    a.rmbPress.active = false
    if not blocked and not p.dragging and (m - p.pos).length <= 3 and p.view >= 0 and
       a.views[p.view].rect.w > 1:
      let cs = a.candidates(p.view, m)
      let (fi, fp) = a.faceUnder(p.view, m)
      var point = fp
      if fi < 0:
        point = if a.is3D(p.view): a.viewRay(p.view, m).origin + a.viewRay(p.view, m).dir * 256
                else: a.pointOnView(p.view, m, a.referenceBounds(p.view)[1])
      # The group under the click, looking past the selection (it can't be
      # the group the selection joins, and it often sits in front of it).
      var groupHit = 0'i32
      for c in cs:
        if a.isSelected(c): continue
        groupHit = if c.obj != nil: a.objGroup(c.obj) else: a.pieceGroup(c.piece)
        break
      a.ctx = CtxMenu(pos: m, view: p.view, point: point, face: fi,
                      obj: (if cs.len > 0: cs[0].obj else: nil), groupHit: groupHit)
      a.menuSys.openContext(m)
      return

  # Left button: click or drag.
  if a.press.active:
    if w.buttonPressed[MouseRight] and not a.press.dragging and a.canCarry(a.press.view):
      # Right button joins a left press that hasn't dragged yet: carry.
      a.press.active = false
      a.rmbPress = Press(active: true, view: a.press.view, pos: m, time: epochTime())
      a.drag = Drag(kind: dkLook, view: a.press.view)
      a.beginCarry(a.press.view)
      return
    if w.buttonDown[MouseLeft]:
      if not a.press.dragging and (m - a.press.pos).length > DragThreshold:
        a.press.dragging = true
        a.startLeftDrag(a.press.view, a.press.pos)
      if a.press.dragging and a.drag.kind != dkNone: a.updateDrag(m)
      return
    # Released.
    let p = a.press
    a.press.active = false
    if p.dragging:
      if a.drag.kind notin {dkNone, dkIgnore} and epochTime() - p.time < MinDragTime:
        # Too quick to be a drag: undo it, and count it as a click if it stayed put.
        a.cancelDrag()
        if (m - p.pos).length <= DragThreshold: a.click(p.view, p.pos)
      else:
        a.endDrag(m)
      a.drag = Drag(kind: dkNone, face: -1, piece: -1)
      return
    let now = epochTime()
    if a.lastClick.view == p.view and now - a.lastClick.time < 0.4 and
       (p.pos - a.lastClick.pos).length <= 4:
      a.doubleClick(p.view, p.pos)
      a.lastClick.time = 0
    else:
      a.click(p.view, p.pos)
      a.lastClick = (now, p.pos, p.view)
    return
  if a.drag.kind == dkPlace:
    # Dragging from the entity browser.
    if not w.buttonDown[MouseLeft]:
      a.endDrag(m)
      return
    if vi >= 0 and a.drag.placed == nil:
      a.drag.view = vi
      a.drag.placed = a.addPreset(a.drag.preset, a.focus2D)
      if a.drag.placed == nil:
        a.drag = Drag(kind: dkNone, face: -1, piece: -1)
        return
    elif vi < 0 and a.drag.placed != nil:
      a.undo()
      a.drag.placed = nil
      a.drag.placeHeld = false   # the next one is placed where the mouse comes back
    if a.drag.placed != nil:
      if vi >= 0: a.drag.view = vi
      a.updateDrag(m)
    return

  if vi < 0 or a.proj == nil: return
  let cam = addr a.views[vi].cam
  let b = a.views[vi].viewBody
  let md = a.mods

  # Hover feedback.
  if not w.buttonDown[MouseLeft]:
    a.hoverHandle = ""
    case a.tool
    of toolVertex, toolEdge, toolFace: a.hoverHandle = a.handleAt(vi, m)
    of toolRotate: a.hoverHandle = a.rotateHandleAt(vi, m)
    of toolScale: a.hoverHandle = a.objScaleAt(vi, m)
    of toolSpin:
      let (ok, p) = a.spinAnchorAt(vi, m)
      a.spinHover = (ok, p, vi)
    of toolArray:
      let (ok, p) = a.arrayEndAt(vi, m)
      a.arrayHover = (ok, p, vi)
    of toolSelect:
      let bh = a.boxHandleAt(vi, m)
      a.hoverHandle = if bh >= 0: "box" & $bh else: a.gizmoAt(vi, m)
      if md.s and a.selPieces.len > 0:
        a.extrudeHover = a.extrudeFaceAt(vi, m)
        if a.extrudeHover >= 0: a.extrudeHoverFaces = a.extrudeGroup(a.extrudeHover)
      if md.c and md.s and not md.al:
        let (fi, p, q) = a.cutEdgeAt(vi, m)
        if fi >= 0: a.cutHover = a.cutGroup(fi, p, q)
    else: discard
    if not a.is3D(vi):
      let c = a.pick(vi, m)
      if c.obj != nil: a.hoverObj = c.obj

  # Wheel.
  let notches = ui.wheelNotches
  if notches != 0 and not ui.scrollConsumed:
    if md.c and md.al:
      # Ctrl+Alt+wheel: grid size.
      a.gridIndex = clamp(a.gridIndex + (if notches < 0: 1 else: -1), 0, GridSizes.high)
    elif md.c and not md.s:
      if cam.kind == vk3D: a.drillSelection(vi, m, notches < 0)
    elif cam.kind == vk3D:
      if md.s:
        # Shift+wheel: zoom (field of view); Ctrl+Alt+Z resets it.
        cam.fovY = clamp(cam.fovY * pow(1.1'f32, notches), 10'f32.degToRad, 120'f32.degToRad)
      else:
        # Toward the cursor or straight ahead (Settings > Mouse), by a share
        # of the distance to what is there, so steps shrink near it; 64 units
        # a notch into the void.
        let aim = if a.cfg.moveTowardCursor: m else: vec2(b.x + b.w / 2, b.y + b.h / 2)
        let r = a.viewRay(vi, aim)
        let dir = if a.cfg.moveTowardCursor: r.dir.normalize else: cam[].forward
        let speed = (a.cfg.moveSpeed / 0.5).float32
        let s = a.wheelSign * notches
        var dist = Inf.float32
        let hit = a.pickAt(vi, aim, geometryToo = false)
        if hit.kind != hkNone: dist = (hit.point - r.origin).length
        let (fi, fp) = a.faceUnder(vi, aim, locked = true)
        if fi >= 0: dist = min(dist, (fp - r.origin).length)
        var step: float32
        if dist < Inf:
          let share = clamp(WheelMoveShare * speed, 0.02, 0.6)
          step = dist - dist * pow(1 - share, -s)
          if abs(step) < WheelMinStep * abs(s): step = -WheelMinStep * s
        else:
          step = -s * 64 * speed
        cam.pos += dir * step
    else:
      let before = cam[].pixelToPlane(m.x - b.x, m.y - b.y, b.w, b.h)
      a.zoom2D = clamp(a.zoom2D * pow(1.2'f32, -a.wheelSign * notches), 0.005, 80)
      cam.zoom = a.zoom2D
      let after = cam[].pixelToPlane(m.x - b.x, m.y - b.y, b.w, b.h)
      let ax = cam.kind.axes
      a.focus2D += ax.right * (before.x - after.x) + ax.up * (before.y - after.y)
      a.sync2D()

  if w.buttonPressed[MouseRight]:
    a.rmbPress = Press(active: true, view: vi, pos: m, time: epochTime())
    if cam.kind == vk3D and md.al:
      let c = a.pick(vi, m)
      let pivot = if c.found: c.point else: cam.pos + cam[].forward * 300
      a.drag = Drag(kind: dkOrbit, view: vi, pivot: pivot, orbitDist: (pivot - cam.pos).length)
    else:
      a.drag = Drag(kind: (if cam.kind == vk3D: dkLook else: dkPan), view: vi)
    return
  if w.buttonPressed[MouseMiddle]:
    a.drag = Drag(kind: dkPan, view: vi)
    return
  if w.buttonPressed[MouseLeft] and not ui.clickConsumed:
    ui.consumeClick()
    a.press = Press(active: true, view: vi, pos: m, time: epochTime())

proc startPlacing*(a: App, p: Preset) =
  ## A drag from the entity browser: the object appears once the mouse is
  ## over a view and follows it until the button is released.
  a.drag = Drag(kind: dkPlace, view: -1, preset: p, startTime: epochTime(), face: -1, piece: -1,
                placeRef: a.referenceBounds)

# --- keyboard --------------------------------------------------------------------------------

proc mainAxis(v: Vec3): int = axisIndex(v)

proc viewAxes*(a: App): tuple[right, up, toViewer: Vec3] =
  ## Directions arrow keys use: the hovered 2D view's axes, or in 3D the world
  ## axes nearest to the camera's.
  let vi = if a.hoverView >= 0: a.hoverView else: a.activeView
  let cam = a.views[clamp(vi, 0, 3)].cam
  if cam.kind != vk3D: return cam.kind.axes
  let f = cam.forward
  let flat = vec3(f.x, 0, f.z)
  let fwd = if flat.length > 0.01: flat.normalize else: vec3(0, 0, -1)
  var up: Vec3
  if abs(fwd.x) > abs(fwd.z): up = vec3(sgn(fwd.x).float32, 0, 0)
  else: up = vec3(0, 0, sgn(fwd.z).float32)
  (vec3(-up.z, 0, up.x), up, vec3(0, 1, 0))

proc flipAxis*(a: App, vertical: bool): int =
  ## World axis Ctrl+F (horizontal) and Ctrl+Alt+F (vertical) mirror along,
  ## as TrenchBroom's MapView2D/MapView3D::flipAxis: a 2D view's screen axes;
  ## in 3D, vertical is always world up and horizontal is the axis nearest the
  ## camera's right, unless that is also the forward axis (camera at 45°).
  let vi = if a.hoverView >= 0: a.hoverView else: a.activeView
  let cam = a.views[clamp(vi, 0, 3)].cam
  if cam.kind != vk3D:
    let ax = cam.kind.axes
    return mainAxis(if vertical: ax.up else: ax.right)
  if vertical: return 1
  let f = cam.forward
  let flat = vec3(f.x, 0, f.z)
  # Looking straight down or up, forward is the camera's up projected flat.
  let fwd = if flat.length > 0.001: mainAxis(flat) else: mainAxis(cam.right.cross(f))
  let r = mainAxis(cam.right)
  if r == fwd: (if r == 0: 2 else: 0) else: r

proc moveTextures(a: App, d: Vec2, rot: float32) =
  let faces = a.selectedFaceSet
  if faces.len == 0 or a.geo == nil: return
  let before = a.geo.clone
  for fi in faces: a.geo.transformUVs(fi, d, vec2(1, 1), rot)
  a.geo.bump()
  a.push geoCmd("Move texture", before, a.geo)

proc flipTextures*(a: App, u: bool) =
  let faces = a.selectedFaceSet
  if faces.len == 0 or a.geo == nil: return
  let before = a.geo.clone
  for fi in faces: a.geo.transformUVs(fi, vec2(0, 0), (if u: vec2(-1, 1) else: vec2(1, -1)), 0)
  a.geo.bump()
  a.push geoCmd("Flip texture", before, a.geo)

proc resetTextures*(a: App) =
  let faces = a.selectedFaceSet
  if faces.len == 0 or a.geo == nil: return
  let before = a.geo.clone
  for fi in faces: a.geo.projectUVs(fi, a.density(a.geo.faces[fi].texture))
  a.geo.bump()
  a.push geoCmd("Reset texture", before, a.geo)

proc moveHandles(a: App, d: Vec3) =
  ## Arrow keys in the vertex/edge/face tools.
  if a.selHandles.len == 0 or a.geo == nil: return
  let before = a.geo.clone
  let faces = a.selectedFaceSet
  let keys = a.selectedCornerKeys
  a.geo.detachPoints(faces)
  let pts = a.pointsAtKeys(faces, keys)
  for v in pts: a.geo.points[v] += d
  a.geo.bump()
  a.rehullMovedBrushes(pts, before)
  var ids = a.selHandles
  a.selHandles.clear()
  for h in a.handles:
    var orig: seq[Vec3]
    for c in h.corners: orig.add c - d
    if handleId(a.tool, orig) in ids: a.selHandles.incl h.id
  a.push geoCmd($a.tool, before, a.geo)

proc setViewKind*(a: App, vi: int, next: ViewKind) =
  ## Each pane keeps its 3D camera while it shows a 2D view, like TrenchBroom's
  ## cycling map view; 2D views follow the shared focus2D/zoom2D.
  let old = a.views[vi].cam
  if old.kind == next: return
  if old.kind == vk3D: a.views[vi].last3D = old
  var c = Camera(kind: next, fovY: a.defaultFov, zoom: a.zoom2D)
  if next == vk3D:
    if a.views[vi].last3D.fovY > 0:
      c = a.views[vi].last3D
    else:
      c.pos = a.focus2D + vec3(0, 200, 400)
      c.yaw = 0
      c.pitch = -0.4
  a.views[vi].cam = c
  a.sync2D()

proc cycleView(a: App) =
  let vi = if a.hoverView >= 0: a.hoverView else: a.activeView
  if vi < 0: return
  let old = a.views[vi].cam.kind
  a.setViewKind(vi, ViewKind((ord(old) + 1) mod (ord(high(ViewKind)) + 1)))

proc setTool*(a: App, t: Tool) =
  ## Toggles a modal tool (pressing its key again leaves it).
  let next = if a.tool == t: toolSelect else: t
  if next == a.tool: return
  a.tool = next
  a.selHandles.clear()
  a.hoverHandle = ""
  if next == toolRotate: a.resetRotateCenter()
  if next == toolSpin:
    a.spinAnchorSet = false
    a.spinAnchorText = ""
  if next == toolArray:
    a.arrayEndSet = false
    a.arrayEndText = ""
  a.spinHover.ok = false
  a.arrayHover.ok = false
  a.resetClip()
  if next != toolBrush: a.assemblePoints.setLen 0

proc focusFace*(a: App, fi: int, corner = -1) =
  ## A log link or issue: selects the face (its whole brush, so the brush stays
  ## closed while it's edited), switches to the vertex tool with the named corner
  ## selected and frames the face in every view. Whatever hides or locks the
  ## face is lifted, so the corner can be dragged or nudged straight away.
  if a.geo == nil or fi < 0 or fi >= a.geo.faces.len:
    a.say(&"Face {fi} no longer exists (the geometry changed since that message)", true)
    return
  let f = a.geo.faces[fi]
  let before = a.visState
  a.layerHidden.excl GeometryLayer
  a.layerLocked.excl GeometryLayer
  if f.isMarkerFace: a.opts.markers = true
  if f.isInvisibleFace and not a.showInvisible:
    a.showEditorOnly = true
    a.editorOnlyParts.incl eoInvisible
    a.geo.bump()
  if f.piece >= 0 and f.piece < a.geo.pieces.len and a.geo.pieces[f.piece].hidden:
    a.geo.pieces[f.piece].hidden = false
    a.geo.bump()
  a.pushVisibility("Ensure Objects Visible", before)
  if a.tool != toolVertex: a.setTool(toolVertex)
  a.clearSelection()
  if f.piece >= 0: a.selPieces.incl f.piece.int32
  else: a.selFaces.incl fi
  a.lastFace = fi
  if corner >= 0 and corner < f.verts.len:
    a.selHandles.incl handleId(toolVertex, @[a.geo.points[f.verts[corner]]])
  var lo = vec3(Inf.float32)
  var hi = vec3(-Inf.float32)
  for v in f.verts:
    lo = min(lo, a.geo.points[v])
    hi = max(hi, a.geo.points[v])
  a.frameBox(lo, hi)

proc cancel*(a: App) =
  ## Esc: the drag in progress, then the tool's own state, then the tool,
  ## then the selection (TrenchBroom's order).
  if a.drag.kind notin {dkNone, dkLook, dkOrbit, dkPan}:
    a.cancelDrag()
    a.press.active = false
    return
  case a.tool
  of toolClip:
    if a.clipPoints.len > 0: a.clipPoints.setLen(a.clipPoints.len - 1)
    elif a.clipFace.len > 0: a.clipFace.setLen 0
    else: a.setTool(toolSelect)
  of toolBrush:
    if a.assemblePoints.len > 0: a.assemblePoints.setLen 0
    else: a.setTool(toolSelect)
  of toolVertex, toolEdge, toolFace:
    if a.selHandles.len > 0: a.selHandles.clear()
    else: a.setTool(toolSelect)
  of toolSpin:
    if a.spinAnchorSet:
      a.spinAnchorSet = false
      a.spinAnchorText = ""
    else: a.setTool(toolSelect)
  of toolArray:
    if a.arrayEndSet:
      a.arrayEndSet = false
      a.arrayEndText = ""
    else: a.setTool(toolSelect)
  of toolRotate, toolScale: a.setTool(toolSelect)
  of toolSelect:
    # TrenchBroom: Esc deselects, then closes the open group.
    if a.hasSelection: a.clearSelection()
    elif a.openGroups.len > 0: a.closeGroup()

proc rotateKeyed*(a: App, axis: Vec3, sign: float32, label: string) =
  ## Alt+arrows: 90° about the selection's center, or with the rotate tool its
  ## angle about its center.
  if a.tool == toolRotate:
    let sel = a.selection
    let geoSel = (a.selPieces.len > 0 or a.selFaces.len > 0) and a.geo != nil
    if sel.len == 0 and not geoSel: return
    let deg = a.rotateAngle.float32 * sign
    let pivot = a.rotCenter
    let geoBefore = if a.geo != nil: a.geo.clone else: nil
    let before = snapshotObjects(sel)
    for o in sel:
      a.setPose(o, rotateAxis(o.pos, pivot, axis, deg), turnRotation(o.rot, axis, deg))
    if geoSel:
      let faces = a.selectedFaceSet
      let hold = a.holdTextures(faces)
      a.geo.detachPoints(faces)
      a.geo.transformPoints(a.geo.pointsOf(faces), proc(p: Vec3): Vec3 = rotateAxis(p, pivot, axis, deg))
      a.releaseTextures(hold)
    a.transformSelectedGroups(affineOf(proc(p: Vec3): Vec3 = rotateAxis(p, pivot, axis, deg)))
    a.push editCmd(label, sel, before, geoBefore, a.geo)
  else:
    a.rotateSelection(axis, 90 * sign, label)

proc scaleSelection*(a: App, f: Vec3) =
  ## Scale tool's Apply: by per-axis factors about the selection's center.
  let (ok, lo, hi) = a.selectionBounds
  if not ok: return
  let sel = a.selection
  let geoSel = (a.selPieces.len > 0 or a.selFaces.len > 0) and a.geo != nil
  let c = (lo + hi) / 2
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  let before = snapshotObjects(sel)
  proc sc(p: Vec3): Vec3 = c + vec3((p.x - c.x) * f.x, (p.y - c.y) * f.y, (p.z - c.z) * f.z)
  for o in sel: a.setPose(o, sc(o.pos), o.rot)
  if geoSel:
    let faces = a.selectedFaceSet
    let hold = a.holdTextures(faces)
    a.geo.detachPoints(faces)
    a.geo.transformPoints(a.geo.pointsOf(faces), sc)
    if f.x * f.y * f.z < 0: a.geo.reverseWinding(faces)
    a.releaseTextures(hold)
  a.transformSelectedGroups(affineOf(sc))
  a.push editCmd("Scale", sel, before, geoBefore, a.geo)

proc scaleObjects*(a: App, f: Vec3) =
  ## Scale tool's Apply on furniture: each one's scale times f, along its own axes.
  let sel = a.selection.filterIt(it.canScale)
  if sel.len == 0: return
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  let before = snapshotObjects(sel)
  for o in sel: a.setScale(o, vec3(o.scale.x * f.x, o.scale.y * f.y, o.scale.z * f.z))
  a.push editCmd("Scale", sel, before, geoBefore, a.geo)

proc gridKeys(a: App, c, al: bool): bool =
  ## Grid shortcuts: 0 show grid, Alt+0 snap, +/- size, 1-9 size 1..256.
  ## Returns true if one was pressed.
  let w = a.window
  template pressed(k: Button): bool = w.buttonPressed[k]
  result = true
  if al and pressed(Key0): a.snap = not a.snap
  elif pressed(Key0): a.showGrid = not a.showGrid
  elif pressed(KeyEqual) or pressed(NumpadAdd): a.gridIndex = min(GridSizes.high, a.gridIndex + 1)
  elif pressed(KeyMinus) or pressed(NumpadSubtract): a.gridIndex = max(0, a.gridIndex - 1)
  else:
    if not c and not al:
      if pressed(Key1):
        a.gridIndex = GridHalfIndex
        return
      for (k, i) in [(Key2, 0), (Key3, 1), (Key4, 2), (Key5, 3), (Key6, 4), (Key7, 5), (Key8, 6),
                     (Key9, 7)]:
        if pressed(k):
          a.gridIndex = GridKeyBase + i
          return
    result = false

proc handleKeys*(a: App, menuAction: proc(label: string): bool) =
  ## Keyboard shortcuts (TrenchBroom's defaults where they apply).
  let w = a.window
  let ui = a.ui
  if ui.focusId.len > 0 or a.modalOpen: return
  let c = w.ctrl
  let sh = w.shiftDown
  let al = w.alt
  # While flying (RMB + WASD) or orbiting, only the grid keys work.
  if a.drag.kind in {dkLook, dkOrbit}:
    # Esc while carrying puts the selection back.
    if a.drag.carry and w.buttonPressed[KeyEscape]: a.endCarry(cancel = true)
    else: discard a.gridKeys(c, al)
    return
  # Keys the focused panel widget listens to (Space on a button, arrows in a
  # list...) are its, not the views'.
  template pressed(k: Button): bool = w.buttonPressed[k] and k notin ui.navTaken
  template run(label: string) = discard menuAction(label)
  let faceMode = a.selFaces.len > 0 and a.selection.len == 0 and a.selPieces.len == 0
  let handleMode = a.tool in {toolVertex, toolEdge, toolFace} and a.selHandles.len > 0

  if pressed(KeyEscape):
    if sh: a.setTool(toolSelect) else: a.cancel()
  elif c and sh and pressed(KeyS): run "Save As..."
  elif c and al and pressed(KeyS): run "Save a copy..."
  elif c and pressed(KeyS): run "Save"
  elif c and pressed(KeyO): run "Open project..."
  elif c and pressed(KeyN): run "New project..."
  elif c and pressed(KeyW): run "Close project"
  elif c and pressed(KeyQ): run "Quit"
  elif c and al and pressed(KeyZ):
    for i in 0 .. 3:
      if a.views[i].cam.kind == vk3D: a.views[i].cam.fovY = a.defaultFov
  elif c and pressed(KeyZ): (if sh: a.redo() else: a.undo())
  elif c and pressed(KeyY): a.redo()
  elif c and sh and pressed(KeyD): run "Create linked duplicate"
  elif c and pressed(KeyD): a.duplicateSelection(vec3(0, 0, 0), flash = true)
  elif c and sh and pressed(KeyG): run "Ungroup selected objects"
  elif c and al and pressed(KeyG): run "Rename selected groups..."
  elif c and pressed(KeyG): run "Group selected objects..."
  elif c and pressed(KeyX): run "Cut"
  elif c and pressed(KeyC): run "Copy"
  elif c and al and pressed(KeyV): run "Paste at original position"
  elif c and sh and pressed(KeyV): run "Paste surface properties"
  elif c and pressed(KeyV): run "Paste"
  elif c and al and pressed(KeyA): run "Invert selection"
  elif c and sh and pressed(KeyA): a.clearSelection()
  elif c and pressed(KeyA): run "Select all"
  elif c and pressed(KeyB): a.selectSiblings()
  elif c and sh and pressed(KeyE): a.selectByBrushes(inside = true)
  elif c and pressed(KeyE): a.selectByBrushes(inside = true)
  elif c and pressed(KeyT): a.selectByBrushes(inside = false)
  elif c and sh and pressed(KeyJ): a.joinSelection()
  elif c and pressed(KeyJ): a.csg("merge")
  elif c and sh and pressed(KeyK): a.csg("hollow")
  elif c and pressed(KeyK): a.csg("subtract")
  elif c and pressed(KeyL): a.csg("intersect")
  elif c and al and pressed(KeyF):
    if faceMode: a.flipTextures(false) else: a.flipSelection(a.flipAxis(vertical = true))
  elif c and pressed(KeyF):
    if faceMode: a.flipTextures(true) else: a.flipSelection(a.flipAxis(vertical = false))
  elif sh and not c and pressed(KeyPeriod): a.resetCameras()
  elif not c and not al and pressed(KeyPeriod): a.frameSelection()
  elif c and sh and pressed(KeyI): run "Show all"
  elif c and al and pressed(KeyI): run "Hide selection"
  elif c and pressed(KeyI): run "Isolate selection"
  elif al and pressed(KeyI): run "Save screenshot..."
  elif c and al and pressed(KeyM): run "Move objects..."
  elif c and pressed(Key1): a.showPanel(pkMap)
  elif c and pressed(Key2): a.showPanel(pkProperties)
  elif c and pressed(Key3): a.showPanel(pkClasses)
  elif c and pressed(Key4): a.togglePanel(pkConsole)
  elif c and pressed(Key5): a.togglePanel(pkProperties)
  elif c and pressed(Key6): a.togglePanel(pkScripts)
  elif (c or w.meta) and pressed(KeySpace):
    a.maximized = if a.maximized >= 0: -1 else: max(a.hoverView, 0)
  elif c and (pressed(KeyEnter) or pressed(NumpadEnter)):
    # TrenchBroom's ClipTool::toggleSide: front, both, back.
    if a.tool == toolClip and a.clipPlane[0]:
      a.clipSide = case a.clipSide
        of sideFront: sideBoth
        of sideBoth: sideBack
        of sideBack: sideFront
  elif pressed(KeyF5): run "Play"
  elif pressed(KeyF7): run "Build"
  elif pressed(KeyEnter) or pressed(NumpadEnter):
    if a.tool == toolClip: a.applyClip()
    elif a.tool == toolBrush: a.createAssembled()
    elif a.tool == toolSpin: a.applySpin()
    elif a.tool == toolArray: a.applyArray()
  elif pressed(KeyDelete) or pressed(KeyBackspace):
    if a.tool == toolClip and a.clipPoints.len > 0: a.clipPoints.setLen(a.clipPoints.len - 1)
    elif a.tool == toolClip and a.clipFace.len > 0: a.clipFace.setLen 0
    elif handleMode: discard a.deleteHandles()
    else: a.deleteSelection()
  elif sh and al and pressed(KeyR): a.resetTextures()
  elif sh and pressed(KeyR): a.resetTextures()
  elif not c and not al and pressed(KeyB): a.setTool(toolBrush)
  elif not c and not al and pressed(KeyC): a.setTool(toolClip)
  elif not c and not al and pressed(KeyV): a.setTool(toolVertex)
  elif not c and not al and pressed(KeyE): a.setTool(toolEdge)
  elif not c and not al and pressed(KeyF): a.setTool(toolFace)
  elif not c and not al and not sh and pressed(KeyR): a.setTool(toolRotate)
  elif not c and not al and pressed(KeyT): a.setTool(toolScale)
  elif not c and not al and pressed(KeyU): a.toggleUvLock()
  elif not c and al and not sh and pressed(KeyH): run "Show all"
  elif not c and not al and not sh and pressed(KeyH): run "Hide selection"
  elif not c and not al and not sh and pressed(KeyL): a.toggleGizmoLocal()
  elif not c and pressed(KeySpace): a.cycleView()
  elif a.gridKeys(c, al): discard
  else:
    let ax = a.viewAxes
    let step = if c: 1 / 64 elif sh: 1 / 4 else: 1 / 16
    for (k, dir) in [(KeyLeft, -ax.right), (KeyRight, ax.right), (KeyUp, ax.up), (KeyDown, -ax.up),
                     (KeyPageUp, ax.toViewer), (KeyPageDown, -ax.toViewer)]:
      if not pressed(k): continue
      if a.tool == toolSpin and a.spinAnchorSet and not c and not al:
        # The anchor, a grid step (faces stay selected, so not their textures).
        a.setSpinAnchor(a.spinAnchor + dir * a.grid)
      elif a.tool == toolArray and a.arrayEndSet and not c and not al:
        # The end, a grid step (the selection stays where it is).
        a.setArrayEnd(a.arrayEnd + dir * a.grid)
      elif faceMode and not al:
        case k
        of KeyLeft: a.moveTextures(vec2(-step, 0), 0)
        of KeyRight: a.moveTextures(vec2(step, 0), 0)
        of KeyUp: a.moveTextures(vec2(0, -step), 0)
        of KeyDown: a.moveTextures(vec2(0, step), 0)
        of KeyPageUp: a.moveTextures(vec2(0, 0), (if c: 1 elif sh: 90 else: 15))
        of KeyPageDown: a.moveTextures(vec2(0, 0), -(if c: 1 elif sh: 90 else: 15).float32)
        else: discard
      elif al:
        # Alt+arrows: yaw (left/right), roll (up/down), pitch (PgUp/PgDn).
        case k
        of KeyLeft: a.rotateKeyed(vec3(0, 1, 0), 1, "Yaw")
        of KeyRight: a.rotateKeyed(vec3(0, 1, 0), -1, "Yaw")
        of KeyUp: a.rotateKeyed(ax.right.cross(ax.up).normalize, 1, "Roll")
        of KeyDown: a.rotateKeyed(ax.right.cross(ax.up).normalize, -1, "Roll")
        of KeyPageUp: a.rotateKeyed(ax.right, 1, "Pitch")
        of KeyPageDown: a.rotateKeyed(ax.right, -1, "Pitch")
        else: discard
      elif handleMode:
        a.moveHandles(dir * a.grid)
      elif a.tool == toolRotate and not c:
        a.rotCenter += dir * a.grid
        a.rotCenterText = fmtVec(a.rotCenter)
      elif c:
        a.duplicateSelection(dir * a.grid, linked = a.selectionIsLinked)
      else:
        a.moveSelection(dir * a.grid)
      return

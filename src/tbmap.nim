## TrenchBroom .map files (File > Import > TrenchBroom map): every brush
## becomes a Catwalk brush with its textures and their alignment,
## TrenchBroom's groups and linked groups become Catwalk's, and what sits on a
## hidden layer starts hidden.
##
## Read as TrenchBroom reads them (lib/TbMdlLib/src/StandardMapParser.cpp):
##   - Faces in the Standard (Quake) or Valve 220 form; the numbers some games
##     add after them (Quake 2 and 3 surface flags, Hexen 2, Daikatana colors)
##     are passed over. Brush primitives (brushDef) and patches (patchDef2/3)
##     are left out: TrenchBroom itself leaves out brush primitives.
##   - Face points are snapped to whole numbers within 0.001 (vm::correct);
##     the plane faces out along (p3 - p1) x (p2 - p1).
##   - UVs as UvCoordSystem::uvCoords: ((p . u) / scale.u + offset.u) / width,
##     the same for v (a scale within 0.001 of 0 counts as 1). Valve 220 gives
##     u and v; Standard takes the axes of the face's paraxial plane
##     (ParaxialUvCoordSystem) turned by its rotation. V runs down the
##     picture, as Catwalk's does.
##   - Groups: func_group entities with _tb_type _tb_group (name _tb_name,
##     parent _tb_group, link _tb_linked_group_id, placement
##     _tb_transformation, a row-major 4x4). Layers: _tb_type _tb_layer, with
##     _tb_layer_hidden and _tb_layer_omit_from_export; a group or entity
##     outside the default layer names it with _tb_layer, and loose brushes on
##     a layer are inside the layer's own entity.
##
## Conversion:
##   - Axes: TrenchBroom is Z up, Oni Y up. (x, y, z) is Oni's (x, z, -y),
##     times the scale: a turn, so every face keeps facing out.
##   - Scale: Oni units per TrenchBroom unit (DefaultTbScale).
##   - Textures: each picture becomes CW_<its name>, fitted to 256 like
##     imported models' (stock Oni's upload limit). They are looked up the way
##     TrenchBroom finds them: under the materials root of the map's game
##     ("// Game: <name>", its path from TrenchBroom's Preferences.json), then
##     next to the map. A texture that isn't found gets a checkered stand-in
##     under the same name, so a picture saved over it later fits the UVs.
##   - Tool textures, by name: skip, nodraw, caulk and the clips become
##     Invisible faces (they still collide, as their brush's solid does in
##     Quake); hint, hintskip, origin and trigger become Invisible faces with
##     No collision.
##   - Brush entities: their brushes are ordinary brushes of their group.
##     collision_preset "NoCollision" (the Generic game's UE collision
##     property) gives their faces No collision.
##   - Corners get the plain light from above that imported models get
##     (modelimport.shadeColor) until Bake light relights them.

import std/[os, strutils, tables, math, json, sets, algorithm]
import vmath
import geometry, geomops, pictures, tga, jobs, project, modelimport

const
  DefaultTbScale* = 0.25'f32    ## Keeps the 16-unit Quake grid whole (16 -> 4); a Quake
                                ## player (56 tall) comes out 14 tall, Konoko is 17.
  MinTbScale* = 0.001'f32
  MaxTbScale* = 100'f32
  CorrectEps = 0.001            ## vm::correct_epsilon (QBSP's).
  ScaleEps = 0.001              ## vm::constants::almost_zero, for safeScale.
  MissingSide = 64              ## Stand-in texture size.
  TbPictureExts = ["png", "tga", "jpg", "jpeg", "bmp", "gif", "qoi", "ppm"]
  InvisibleTools = ["skip", "nodraw", "caulk", "clip", "playerclip", "monsterclip", "botclip"]
  PassableTools = ["hint", "hintskip", "origin", "trigger"]

type
  TbFace* = object
    p*: array[3, DVec3]          ## TrenchBroom axes.
    texture*: string
    valve*: bool
    u*, v*: DVec3                ## Valve 220: the texture axes.
    offset*: array[2, float64]
    rotation*: float64
    scale*: array[2, float64]

  TbBrush* = object
    faces*: seq[TbFace]
    line*: int

  TbEntity* = object
    props*: OrderedTable[string, string]
    brushes*: seq[TbBrush]
    line*: int

  TbMap* = object
    game*: string                ## From "// Game: <name>", "" = none.
    entities*: seq[TbEntity]
    skipped*: int                ## Patches and brush primitives left out.

  TbGroup* = object
    name*: string
    parent*: int                 ## Into TbImport.groups, -1 = none.
    link*: string                ## TrenchBroom's linked group id, "" = none.
    m*: array[3, Vec3]           ## Placement in Oni axes and units: the images of
    t*: Vec3                     ## X, Y and Z, then the move (an Affine's fields).

  TbImport* = object
    file*: string
    scale*: float32              ## Oni units per TrenchBroom unit it was made at.
    geo*: Geometry               ## Brush pieces; Piece.group is 1 + an index into groups
                                 ## (0 = none), Piece.hidden for hidden layers.
    groups*: seq[TbGroup]
    textures*: seq[string]       ## Textures its faces use.
    brushes*, faces*: int        ## Made.
    empty*: int                  ## Brushes whose planes enclose nothing.
    hidden*: int                 ## Brushes on hidden layers.
    omitted*: int                ## Brushes on layers omitted from export.
    missing*: seq[string]        ## Texture names with no picture found.
    warnings*: seq[string]

proc isTbMap*(path: string): bool = path.splitFile.ext.toLowerAscii == ".map"

# --- reading ---------------------------------------------------------------------------------------

type Reader = object
  s: string
  i: int
  line: int

proc fail(r: Reader, msg: string) {.noreturn.} =
  raise newException(ValueError, "line " & $r.line & ": " & msg)

proc skipSpace(r: var Reader) =
  ## Whitespace and comments (// and Heretic 2's ;) up to the next token.
  while r.i < r.s.len:
    let c = r.s[r.i]
    if c == '\n':
      inc r.line
      inc r.i
    elif c in {' ', '\t', '\r'}: inc r.i
    elif (c == '/' and r.i + 1 < r.s.len and r.s[r.i + 1] == '/') or c == ';':
      while r.i < r.s.len and r.s[r.i] != '\n': inc r.i
    else: break

proc peek(r: var Reader): char =
  r.skipSpace()
  if r.i < r.s.len: r.s[r.i] else: '\0'

proc expect(r: var Reader, c: char) =
  if r.peek != c:
    r.fail("expected '" & $c & "'" & (if r.i < r.s.len: ", found '" & $r.s[r.i] & "'" else: " before the end"))
  inc r.i

proc quoted(r: var Reader): string =
  ## A "..." string (the quote is next), \" and \\ unescaped.
  inc r.i
  while r.i < r.s.len and r.s[r.i] != '"':
    if r.s[r.i] == '\\' and r.i + 1 < r.s.len and r.s[r.i + 1] in {'"', '\\'}: inc r.i
    if r.s[r.i] == '\n': inc r.line
    result.add r.s[r.i]
    inc r.i
  if r.i >= r.s.len: r.fail("a quoted string doesn't end")
  inc r.i

proc word(r: var Reader): string =
  ## Everything up to the next whitespace, as TrenchBroom reads texture names
  ## ("{grate" and "*water" included).
  discard r.peek
  if r.i < r.s.len and r.s[r.i] == '"': return r.quoted
  let start = r.i
  while r.i < r.s.len and r.s[r.i] notin {' ', '\t', '\r', '\n'}: inc r.i
  r.s[start ..< r.i]

proc number(r: var Reader): float64 =
  ## A number, ending at whitespace or ')' / ']'.
  discard r.peek
  let start = r.i
  while r.i < r.s.len and r.s[r.i] notin {' ', '\t', '\r', '\n', ')', ']'}: inc r.i
  let t = r.s[start ..< r.i]
  try: result = parseFloat(t)
  except ValueError: r.fail("expected a number, found '" & t & "'")
  if result.classify in {fcNan, fcInf, fcNegInf}: r.fail("expected a number, found '" & t & "'")

proc correct(x: float64): float64 =
  let k = round(x)
  if abs(x - k) < CorrectEps: k + 0.0 else: x

proc point(r: var Reader): DVec3 =
  r.expect('(')
  result = dvec3(correct(r.number), correct(r.number), correct(r.number))
  r.expect(')')

proc face(r: var Reader): TbFace =
  for k in 0 .. 2: result.p[k] = r.point
  result.texture = r.word
  if result.texture.len == 0: r.fail("a face has no texture")
  if r.peek == '[':
    result.valve = true
    var axes: array[2, DVec3]
    for k in 0 .. 1:
      r.expect('[')
      axes[k] = dvec3(r.number, r.number, r.number)
      result.offset[k] = r.number
      r.expect(']')
    (result.u, result.v) = (axes[0], axes[1])
  else:
    result.offset = [r.number, r.number]
  result.rotation = r.number
  result.scale = [r.number, r.number]
  # Quake 2 / 3, Hexen 2 and Daikatana add numbers after these: passed over.
  while r.peek notin {'(', '}', '\0'}: discard r.word

proc skipBlock(r: var Reader) =
  ## From a brush primitive's or patch's keyword to the '}' closing its
  ## object (left for the caller), nested braces included.
  var depth = 0
  while true:
    let c = r.peek
    case c
    of '\0': r.fail("a brush primitive or patch doesn't end")
    of '{':
      inc depth
      inc r.i
    of '}':
      if depth == 0: return
      dec depth
      inc r.i
    of '"': discard r.quoted
    else: discard r.word

proc readTbMap*(text: string): TbMap =
  var r = Reader(s: text, line: 1)
  # TrenchBroom's header names the game whose textures the map uses.
  for l in text[0 ..< min(text.len, 4096)].splitLines:
    let t = l.strip
    if t.startsWith("// Game:"): result.game = t[8 .. ^1].strip
    elif t.len > 0 and not t.startsWith("//"): break
  while true:
    let c = r.peek
    if c == '\0': break
    if c != '{': r.fail("expected '{' to start an entity, found '" & $c & "'")
    var e = TbEntity(line: r.line)
    inc r.i
    while true:
      let k = r.peek
      if k == '"':
        let key = r.quoted
        if r.peek != '"': r.fail("the property " & key & " has no value")
        let value = r.quoted
        if key notin e.props: e.props[key] = value   # TrenchBroom keeps the first
      elif k == '{':
        inc r.i
        let line = r.line
        let n = r.peek
        if n == '(':
          var b = TbBrush(line: line)
          while r.peek == '(': b.faces.add r.face
          e.brushes.add b
        elif n != '}':
          r.skipBlock()
          inc result.skipped
        r.expect('}')
      elif k == '}':
        inc r.i
        break
      elif k == '\0': r.fail("the entity from line " & $e.line & " doesn't end")
      else: r.fail("unexpected '" & $k & "' in an entity")
    result.entities.add e

# --- texture mapping (TrenchBroom's UvCoordSystem) -------------------------------------------------

const BaseAxes = [
  # Plane normal, u, v (ParaxialUvCoordSystem.cpp BaseAxes).
  [dvec3(0, 0, 1), dvec3(1, 0, 0), dvec3(0, -1, 0)],
  [dvec3(0, 0, -1), dvec3(1, 0, 0), dvec3(0, -1, 0)],
  [dvec3(1, 0, 0), dvec3(0, 1, 0), dvec3(0, 0, -1)],
  [dvec3(-1, 0, 0), dvec3(0, 1, 0), dvec3(0, 0, -1)],
  [dvec3(0, 1, 0), dvec3(1, 0, 0), dvec3(0, 0, -1)],
  [dvec3(0, -1, 0), dvec3(1, 0, 0), dvec3(0, 0, -1)]]

proc correct(v: DVec3): DVec3 = dvec3(correct(v.x), correct(v.y), correct(v.z))

proc faceNormal*(f: TbFace): (bool, DVec3) =
  ## Outward unit normal, as vm::plane_normal(p1, p2, p3).
  let n = cross(f.p[2] - f.p[0], f.p[1] - f.p[0])
  let l = n.length
  if l < 1e-9 or l.classify in {fcNan, fcInf}: return (false, dvec3(0, 0, 0))
  (true, n / l)

proc paraxialIndex(n: DVec3): int =
  ## ParaxialUvCoordSystem::planeNormalIndex: the first base normal closest to n.
  var best = 0.0
  for i in 0 .. 5:
    let d = n.dot(BaseAxes[i][0])
    if d > best:
      best = d
      result = i

proc uvAxes*(f: TbFace, n: DVec3): (DVec3, DVec3) =
  ## The face's texture axes in TrenchBroom space.
  if f.valve: return (f.u, f.v)
  let i = paraxialIndex(n)
  # rotateAxes: a turn by the rotation around v x u (a base normal's axis).
  let k = cross(BaseAxes[i][2], BaseAxes[i][1])
  let a = f.rotation.degToRad
  proc turn(x: DVec3): DVec3 =
    correct(x * cos(a) + cross(k, x) * sin(a) + k * (k.dot(x) * (1 - cos(a))))
  (turn(BaseAxes[i][1]), turn(BaseAxes[i][2]))

proc safeScale(s: float64): float64 = (if abs(s) < ScaleEps: 1.0 else: s)

proc tbUv*(f: TbFace, axes: (DVec3, DVec3), p: DVec3, size: (int, int)): Vec2 =
  ## UvCoordSystem::uvCoords: in texture repeats, v down the picture.
  let u = (p.dot(axes[0]) / safeScale(f.scale[0]) + f.offset[0]) / size[0].float64
  let v = (p.dot(axes[1]) / safeScale(f.scale[1]) + f.offset[1]) / size[1].float64
  vec2(u.float32, v.float32)

# --- placement -------------------------------------------------------------------------------------

proc toOni*(p: DVec3, scale: float64): DVec3 = dvec3(p.x, p.z, -p.y) * scale
proc fromOni*(p: DVec3, scale: float64): DVec3 = dvec3(p.x, -p.z, p.y) / scale

proc parseTransformation(s: string): (bool, array[16, float64]) =
  ## _tb_transformation: a 4x4 in rows.
  let parts = s.splitWhitespace
  if parts.len != 16: return
  for i, t in parts:
    try: result[1][i] = parseFloat(t)
    except ValueError: return
    if result[1][i].classify in {fcNan, fcInf, fcNegInf}: return
  result[0] = true

proc oniPlacement(m: array[16, float64], scale: float64): (array[3, Vec3], Vec3) =
  ## A TrenchBroom placement in Oni axes and units: R A R^-1 and s R t.
  proc applyTb(p: DVec3): DVec3 =
    dvec3(m[0] * p.x + m[1] * p.y + m[2] * p.z, m[4] * p.x + m[5] * p.y + m[6] * p.z,
          m[8] * p.x + m[9] * p.y + m[10] * p.z)
  for i in 0 .. 2:
    var e = dvec3(0, 0, 0)
    e[i] = 1
    let img = toOni(applyTb(fromOni(e, 1)), 1)
    result[0][i] = vec3(img.x.float32, img.y.float32, img.z.float32)
  let t = toOni(dvec3(m[3], m[7], m[11]), scale)
  result[1] = vec3(t.x.float32, t.y.float32, t.z.float32)

# --- textures --------------------------------------------------------------------------------------

proc tbPreferences(): string =
  ## TrenchBroom's Preferences.json.
  when defined(windows): getEnv("APPDATA") / "TrenchBroom" / "Preferences.json"
  elif defined(macosx): getHomeDir() / "Library" / "Application Support" / "TrenchBroom" / "Preferences.json"
  else:
    for d in [getHomeDir() / ".TrenchBroom", getEnv("XDG_DATA_HOME", getHomeDir() / ".local" / "share") / "TrenchBroom"]:
      if fileExists(d / "Preferences.json"): return d / "Preferences.json"
    getHomeDir() / ".TrenchBroom" / "Preferences.json"

proc gameTextureDirs*(game: string): seq[string] =
  ## Where TrenchBroom finds the textures of game: its path (Preferences.json
  ## "Games/<game>/Path") under each materials root its GameConfig.cfg names
  ## (a user-made game's is next to Preferences.json, in games/<game>), else
  ## "textures"; then the path itself.
  if game.len == 0: return
  let prefs = tbPreferences()
  var path = ""
  try:
    let j = parseFile(prefs)
    path = j{"Games/" & game & "/Path"}.getStr
  except CatchableError: return
  if path.len == 0 or not dirExists(path): return
  var roots: seq[string]
  let cfg = prefs.parentDir / "games" / game / "GameConfig.cfg"
  if fileExists(cfg):
    # Its materials (older: textures) root, as "root": "textures".
    var text = ""
    try: text = readFile(cfg)
    except CatchableError: discard
    var at = 0
    while true:
      at = text.find("root", at)
      if at < 0: break
      var k = at + 4
      if k < text.len and text[k] == '"': inc k
      while k < text.len and text[k] in Whitespace: inc k
      if k < text.len and text[k] == ':':
        inc k
        while k < text.len and text[k] in Whitespace: inc k
        if k < text.len and text[k] == '"':
          let e = text.find('"', k + 1)
          if e > k + 1 and text[k + 1 ..< e] notin roots: roots.add text[k + 1 ..< e]
      at += 4
  if "textures" notin roots: roots.add "textures"
  for r in roots: result.add path / r
  result.add path

proc findPicture*(name: string, dirs: seq[string]): string =
  ## The picture of a texture name ("colors/grayscale_5"), "" = none.
  let n = name.replace('\\', '/')
  for d in dirs:
    for cand in [n, n.toLowerAscii]:
      for ext in TbPictureExts:
        for e in [ext, ext.toUpperAscii]:
          let f = d / cand & "." & e
          if fileExists(f): return f
  ""

proc isToolTexture(name: string, tools: openArray[string]): bool =
  let n = name.replace('\\', '/')
  let last = n[n.rfind('/') + 1 .. ^1].toLowerAscii
  last in tools

proc missingPicture*(): TgaImage =
  ## A magenta and black checkerboard, the usual "no texture".
  result = TgaImage(width: MissingSide, height: MissingSide, rgba: newSeq[uint8](MissingSide * MissingSide * 4))
  for y in 0 ..< MissingSide:
    for x in 0 ..< MissingSide:
      let k = (y * MissingSide + x) * 4
      let on = ((x div 8) + (y div 8)) mod 2 == 0
      result.rgba[k] = (if on: 255 else: 0)
      result.rgba[k + 1] = 0
      result.rgba[k + 2] = (if on: 255 else: 0)
      result.rgba[k + 3] = 255

# --- brushes ---------------------------------------------------------------------------------------

type TbPlane* = object
  n*: DVec3        ## Outward unit normal, TrenchBroom axes.
  d*: float64      ## n . p on the plane; inside where n . p < d.

const
  OnPlaneEps = 0.001     ## TrenchBroom units: a corner this close to a plane is on it.
  SameCornerOni = 0.01   ## Oni units (geomops' Eps): corners closer than this are one.
                         ## Catwalk calls corners within 0.001 a face's repeated corner.

proc tbSolid*(planes: seq[TbPlane], sameCorner: float64): seq[(int, seq[DVec3])] =
  ## Corners of the convex solid the planes bound, per plane (CCW seen from
  ## outside), in TrenchBroom units and float64 throughout, as TrenchBroom
  ## builds brushes: geomops.solidFromPlanes works in float32 Oni units and
  ## merges corners 0.1 apart, which, after the scale, bent the faces of
  ## small round brushes and gave linked copies different corners.
  ## A plane that doesn't touch the solid (or only along an edge or at a
  ## corner) makes no face; a second face on the same plane neither.
  ## sameCorner: TrenchBroom units within which corners are one.
  var pts: seq[DVec3]
  var owners: seq[seq[int]]
  let n = planes.len
  for i in 0 ..< n:
    for j in i + 1 ..< n:
      let ij = planes[i].n.cross(planes[j].n)
      if ij.length < 1e-9: continue
      for k in j + 1 ..< n:
        let det = planes[k].n.dot(ij)
        if abs(det) < 1e-9: continue
        let p = (planes[j].n.cross(planes[k].n) * planes[i].d + planes[k].n.cross(planes[i].n) * planes[j].d +
                 ij * planes[k].d) / det
        var inside = true
        for pl in planes:
          if pl.n.dot(p) - pl.d > OnPlaneEps:
            inside = false
            break
        if not inside: continue
        var dup = -1
        for q in 0 ..< pts.len:
          if (pts[q] - p).length < sameCorner:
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
    var on: seq[DVec3]
    for q, p in pts:
      if i in owners[q] or abs(pl.n.dot(p) - pl.d) < OnPlaneEps: on.add p
    if on.len < 3: continue
    var twice = false
    for j in made:
      if planes[j].n.dot(pl.n) > 1 - 1e-9 and abs(planes[j].d - pl.d) < OnPlaneEps:
        twice = true
        break
    if twice: continue
    var c = dvec3(0, 0, 0)
    for p in on: c += p
    c /= on.len.float64
    # Corners at the center (all on one line) give no direction.
    var far = 0
    for q in 1 ..< on.len:
      if (on[q] - c).length > (on[far] - c).length: far = q
    if (on[far] - c).length < sameCorner: continue
    let u = (on[far] - c).normalize
    let v = pl.n.cross(u)
    on.sort(proc(a, b: DVec3): int =
      cmp(arctan2((a - c).dot(v), (a - c).dot(u)), arctan2((b - c).dot(v), (b - c).dot(u))))
    # No area (the plane only grazes an edge): no face.
    var area = dvec3(0, 0, 0)
    for q in 1 ..< on.len - 1: area += (on[q] - on[0]).cross(on[q + 1] - on[0])
    if area.length < 1e-6: continue
    made.add i
    result.add (i, on)

type TextureInfo* = object
  name*: string          ## Catwalk's texture.
  size*: (int, int)      ## The picture's own size: UVs are in its repeats.

proc layerOf(ents: seq[TbEntity], byId: Table[string, int], e: int): int =
  ## The layer entity e is on (index into ents), -1 = the default layer.
  var cur = e
  var guard = 0
  while cur >= 0 and guard < 1000:
    inc guard
    let p = ents[cur].props
    if p.getOrDefault("_tb_type") == "_tb_layer": return cur
    let l = p.getOrDefault("_tb_layer")
    if l.len > 0: return byId.getOrDefault(l, -1)
    let g = p.getOrDefault("_tb_group")
    cur = if g.len > 0: byId.getOrDefault(g, -1) else: -1
  -1

proc buildImport*(m: TbMap, file: string, scale: float32, tex: Table[string, TextureInfo]): TbImport =
  ## The map as Catwalk brushes and groups; tex: each face texture's Catwalk
  ## texture and size.
  result = TbImport(file: file, scale: scale, geo: Geometry())
  let g = result.geo
  let s = scale.float64
  # Groups and layers by their _tb_id.
  var byId: Table[string, int]
  for i, e in m.entities:
    let t = e.props.getOrDefault("_tb_type")
    let id = e.props.getOrDefault("_tb_id")
    if t in ["_tb_group", "_tb_layer"] and id.len > 0: byId[id] = i
  var groupOf: Table[int, int]          # entity -> index into result.groups
  for i, e in m.entities:
    if e.props.getOrDefault("_tb_type") != "_tb_group": continue
    var grp = TbGroup(name: e.props.getOrDefault("_tb_name"), parent: -1,
                      link: e.props.getOrDefault("_tb_linked_group_id"),
                      m: [vec3(1, 0, 0), vec3(0, 1, 0), vec3(0, 0, 1)])
    if grp.name.len == 0: grp.name = "Group " & e.props.getOrDefault("_tb_id")
    let tr = e.props.getOrDefault("_tb_transformation")
    if tr.len > 0:
      let (ok, mx) = parseTransformation(tr)
      if ok: (grp.m, grp.t) = oniPlacement(mx, s)
      else: result.warnings.add "group " & grp.name & " has a placement Catwalk can't read; it's taken as none"
    groupOf[i] = result.groups.len
    result.groups.add grp
  for i, gi in groupOf:
    let p = m.entities[i].props.getOrDefault("_tb_group")
    if p.len > 0:
      let pe = byId.getOrDefault(p, -1)
      if pe >= 0 and pe in groupOf and pe != i: result.groups[gi].parent = groupOf[pe]
  # A parent loop would hang every walk up the tree: cut it.
  for gi in 0 ..< result.groups.len:
    var seen: HashSet[int]
    var cur = gi
    while cur >= 0:
      if cur in seen:
        result.groups[cur].parent = -1
        break
      seen.incl cur
      cur = result.groups[cur].parent
  var points: CountTable[string]
  var used: seq[string]
  var degenerate = 0
  for i, e in m.entities:
    if e.brushes.len == 0:
      let cls = e.props.getOrDefault("classname")
      if e.props.getOrDefault("_tb_type").len == 0 and cls != "worldspawn": points.inc cls
      continue
    let layer = layerOf(m.entities, byId, i)
    let lp = if layer >= 0: m.entities[layer].props else: initOrderedTable[string, string]()
    if lp.getOrDefault("_tb_layer_omit_from_export") == "1":
      result.omitted += e.brushes.len
      continue
    let hidden = lp.getOrDefault("_tb_layer_hidden") == "1"
    # The brushes' group: the entity itself, else the group it's in.
    var grp = groupOf.getOrDefault(i, -1)
    if grp < 0:
      let p = e.props.getOrDefault("_tb_group")
      if p.len > 0: grp = groupOf.getOrDefault(byId.getOrDefault(p, -1), -1)
    let noCollision = e.props.getOrDefault("collision_preset") == "NoCollision"
    for b in e.brushes:
      var planes: seq[TbPlane]
      var faces: seq[TbFace]
      for f in b.faces:
        let (ok, n) = f.faceNormal
        if not ok:
          inc degenerate
          continue
        planes.add TbPlane(n: n, d: n.dot(f.p[0]))
        faces.add f
      let polys = tbSolid(planes, SameCornerOni / s)
      if polys.len < 4:
        inc result.empty
        continue
      let pc = g.pieces.len.int32
      g.pieces.add Piece(brush: true, hidden: hidden, group: (grp + 1).int32)
      if hidden: inc result.hidden
      for (k, poly) in polys:
        let f = faces[k]
        let info = tex.getOrDefault(f.texture, TextureInfo(name: f.texture, size: (MissingSide, MissingSide)))
        var flags = 0'u32
        if f.texture.isToolTexture(InvisibleTools): flags = gfInvisible
        elif f.texture.isToolTexture(PassableTools): flags = gfInvisible or gfNoCollision
        if noCollision: flags = flags or gfNoCollision
        var nf = Face(texture: info.name, flags: flags, objectId: -1, piece: pc)
        let axes = f.uvAxes(planes[k].n)
        let on = toOni(planes[k].n, 1)
        let sh = shadeColor(vec3(on.x.float32, on.y.float32, on.z.float32))
        for q in poly:
          let w = toOni(q, s)
          nf.verts.add g.points.len.int32
          g.points.add vec3(w.x.float32, w.y.float32, w.z.float32)
          nf.uvs.add f.tbUv(axes, q, info.size)
          nf.colors.add [sh, sh, sh, 255'u8]
        g.faces.add nf
        inc result.faces
        if info.name notin used: used.add info.name
      inc result.brushes
  g.bump()
  result.textures = used
  if degenerate > 0:
    result.warnings.add $degenerate & " faces whose three points are on one line were left out"
  if points.len > 0:
    var names: seq[string]
    for cls, n in points: names.add (if cls.len > 0: cls else: "no class") & (if n > 1: " x" & $n else: "")
    names.sort
    result.warnings.add "point entities aren't imported: " & names.join(", ")

# --- the job ---------------------------------------------------------------------------------------

proc importTbMapJob*(p: Project, file: string, scale: float32, textureDir: string,
                     onDone: proc(r: TbImport)): Job =
  ## Reads the map, makes its textures (env/images, CW_<name>) and brushes;
  ## onDone gets them to place. textureDir: a folder to look in first ("" = none).
  let work = p.buildDir / "import" / "tbmap"
  type State = object
    map: TbMap
    tex: Table[string, TextureInfo]
    made: seq[string]
    missing: seq[string]
    notes: seq[string]
    result: TbImport
  let st = new State
  let steps = @[
    action("Reading the map", proc() =
      var text: string
      try: text = readFile(file)
      except IOError as e: raise newException(ValueError, file.extractFilename & ": " & e.msg)
      try: st.map = readTbMap(text)
      except ValueError as e: raise newException(ValueError, file.extractFilename & ", " & e.msg)
      var brushes = 0
      for e in st.map.entities: brushes += e.brushes.len
      if brushes == 0: raise newException(ValueError, file.extractFilename & " has no brushes")),
    action("Making textures", proc() =
      if dirExists(work): removeDir(work)
      createDir(work)
      var dirs: seq[string]
      if textureDir.len > 0: dirs.add textureDir
      dirs.add gameTextureDirs(st.map.game)
      let mapDir = file.parentDir
      for d in [mapDir / "textures", mapDir, mapDir.parentDir / "textures", mapDir.parentDir.parentDir / "textures"]:
        if d notin dirs: dirs.add d
      var names: seq[string]
      for e in st.map.entities:
        for b in e.brushes:
          for f in b.faces:
            if f.texture notin st.tex:
              st.tex[f.texture] = TextureInfo()
              names.add f.texture
      var wad = false
      for e in st.map.entities:
        if e.props.getOrDefault("wad").len > 0: wad = true
      for n in names:
        let last = n.replace('\\', '/')
        let base = "CW_" & safeName(last[last.rfind('/') + 1 .. ^1] & ".x")
        let pic = findPicture(n, dirs)
        var img: TgaImage
        var ok = false
        if pic.len > 0:
          try:
            img = readPicture(pic)
            ok = img.width > 0 and img.height > 0
          except CatchableError as e: st.notes.add "the texture " & n & " couldn't be read (" & e.msg & ")"
        if ok:
          st.tex[n] = TextureInfo(name: saveTexture(p, base, fittedModelTexture(img), work, st.made),
                                  size: (img.width, img.height))
        else:
          st.missing.add n
          st.tex[n] = TextureInfo(name: saveTexture(p, base, missingPicture(), work, st.made),
                                  size: (MissingSide, MissingSide))
      if st.missing.len > 0 and wad:
        st.notes.add "textures in WAD files aren't read"
      removeDir(work)),
    action("Making brushes", proc() =
      st.result = buildImport(st.map, file, scale, st.tex)
      st.result.missing = st.missing
      if st.map.skipped > 0:
        st.result.warnings.add $st.map.skipped & " patches and brush primitives aren't imported"
      st.result.warnings.add st.notes
      if st.result.faces == 0: raise newException(ValueError, file.extractFilename & ": no brush encloses anything")),
    action("Done", proc() =
      for t in st.made:
        if t notin p.customTextures: p.customTextures.add t
      p.save()
      onDone(st.result))]
  newJob("Importing " & file.extractFilename, p.logPath, steps)

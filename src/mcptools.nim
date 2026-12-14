## What Catwalk's MCP tools do (mcp.nim is the transport). pollMcp runs at the
## start of a frame, on the main thread, so tools use the same procs the menus do.

import std/[algorithm, base64, json, math, os, sequtils, sets, strformat, strutils, tables]
import vmath, bumpy, pixie
import appstate, camera, geometry, geomops, jobs, levelobjects, mcp, objtemplates, panels,
       project, screenshot, viewtools, tbmap, inwardfaces

const
  DefaultLimit = 200
  MaxLimit = 5000
  ReadOnlyTools = ["status", "log", "list_projects", "list_menu", "list_objects", "get_object",
                   "list_pieces", "get_faces", "list_textures", "screenshot", "list_scripts",
                   "read_script"]

proc fail(msg: string) = raise newException(McpError, msg)

proc round3(f: float32): float = round(f.float * 1000) / 1000

proc arr(v: Vec3): JsonNode = %[round3(v.x), round3(v.y), round3(v.z)]

proc vecArg(j: JsonNode, name: string): Vec3 =
  let n = j{name}
  if n == nil or n.kind != JArray or n.len != 3: fail name & " must be [x, y, z]"
  vec3(n[0].getFloat.float32, n[1].getFloat.float32, n[2].getFloat.float32)

proc strArg(j: JsonNode, name: string): string =
  result = j{name}.getStr
  if result.len == 0: fail name & " is required"

proc needProject(a: App) =
  if a.proj == nil: fail "No project is open"

proc inwardArg(j: JsonNode): int =
  ## An import's inward: an InwardAction, -1 = none.
  let v = j{"inward"}.getStr
  if v.len == 0: return -1
  if v notin ["invisible", "remove"]: fail "inward is invisible or remove"
  parseEnum[InwardAction](v).int

proc needGeometry(a: App) =
  a.needProject()
  if a.geo == nil: fail "This project has no editable geometry yet"

proc needFree(a: App) =
  ## Nothing may replace the open project while a job runs or changes are unsaved.
  if a.busy: fail "Busy: " & a.job.title
  if a.proj != nil and a.dirty: fail "The project has unsaved changes: save or undo them first"

proc findObject(a: App, tag: string, id: int): LevelObject =
  for o in a.objects:
    if o.tag == tag and o.id == id: return o
  fail &"No object {tag} {id}"

proc paged(j: JsonNode, total: int): (int, int) =
  ## The (first, last + 1) of a page of total.
  let first = clamp(j{"offset"}.getInt(0), 0, total)
  (first, min(total, first + clamp(j{"limit"}.getInt(DefaultLimit), 1, MaxLimit)))

proc logLines(a: App, n: int): JsonNode =
  result = newJArray()
  for l in a.log[max(0, a.log.len - n) .. ^1]:
    result.add %((if l.error: "error: " else: "") & l.text)

proc viewJson(a: App, i: int): JsonNode =
  let c = a.views[i].cam
  result = %*{"view": i, "kind": $c.kind, "width": a.views[i].viewBody.w.int,
              "height": a.views[i].viewBody.h.int}
  if c.kind == vk3D:
    result["pos"] = arr(c.pos)
    result["yaw"] = %round3(c.yaw.radToDeg)
    result["pitch"] = %round3(c.pitch.radToDeg)
  else:
    result["center"] = %[round3(c.center.x), round3(c.center.y)]
    result["zoom"] = %round3(c.zoom)
    let (cut, far) = (a.slice2D[c.kind], a.sliceFar2D[c.kind])
    let (axis, sign) = c.kind.sliceAxis
    result["slice"] = if cut == Inf: newJNull() else: %round3(cut * sign + 0)
    result["slice_far"] = if far == -Inf: newJNull() else: %round3(far * sign + 0)
    result["slice_axis"] = %axis

proc status(a: App): JsonNode =
  result = %*{"project": nil, "busy": a.busy, "tool": $a.tool, "grid": a.grid, "snap": a.snap,
              "layout": $a.layout, "maximized": a.maximized, "recent_log": a.logLines(5)}
  result["views"] = newJArray()
  for i in a.shownViews: result["views"].add a.viewJson(i)
  if a.busy:
    result["job"] = %*{"title": a.job.title, "step": a.job.stepLabel, "progress": a.job.progress}
  if a.loads.len > 0:
    result["loading"] = newJArray()
    for l in a.loads: result["loading"].add %l.loadState
  if a.proj == nil: return
  let p = a.proj
  result["project"] = %*{"dir": p.dir, "title": p.title, "env": p.envName, "level": p.levelNumber,
                         "sky": p.sky, "music": p.music, "scratch": p.scratch}
  result["dirty"] = %a.dirty
  var tags = initCountTable[string]()
  for o in a.objects: tags.inc o.tag
  var counts = newJObject()
  for t, n in tags: counts[t] = %n
  result["objects"] = counts
  var types = newJArray()
  for t in Templates.keys: types.add %t
  result["object_types"] = types
  if a.geo != nil:
    result["geometry"] = %*{"pieces": a.geo.pieces.len, "faces": a.geo.faces.len,
                            "points": a.geo.points.len}
  var sel = newJArray()
  for o in a.selection: sel.add %*{"tag": o.tag, "id": o.id}
  var pieces = newJArray()
  for pc in a.selPieces: pieces.add %pc
  var faces = newJArray()
  for f in a.selFaces: faces.add %f
  result["selection"] = %*{"objects": sel, "pieces": pieces, "faces": faces}
  var issues = newJArray()
  for i in a.issues[0 ..< min(a.issues.len, 20)]: issues.add %*{"severity": $i.severity, "text": i.text}
  result["issues"] = issues

proc listProjects(a: App): JsonNode =
  var names: seq[string]
  for kind, path in walkDir(a.cfg.projectsDir):
    if kind == pcDir and path.isProject: names.add path.lastPathPart
  names.sort
  %*{"projects_dir": a.cfg.projectsDir, "projects": names, "game_levels": a.cfg.gameLevels}

proc openProjectTool(a: App, j: JsonNode): JsonNode =
  a.needFree()
  var dir = j.strArg("path")
  if not dir.isAbsolute: dir = a.cfg.projectsDir / dir
  if not dir.isProject: fail "Not a Catwalk project: " & dir
  a.openProjectDir(dir)
  a.status

proc replaceProject(a: App) =
  a.needFree()
  if a.proj != nil: a.closeProject()

proc menuJson(items: seq[MenuItem], prefix: string, acc: JsonNode) =
  for it in items:
    if it.separator: continue
    let path = if prefix.len > 0: prefix & " > " & it.label else: it.label
    if it.sub.len > 0: menuJson(it.sub, path, acc)
    else: acc.add %*{"path": path, "shortcut": it.shortcut, "enabled": it.enabled, "checked": it.checked}

proc findMenu(items: seq[MenuItem], prefix, want: string, found: var seq[MenuItem]) =
  for it in items:
    if it.separator: continue
    let path = if prefix.len > 0: prefix & " > " & it.label else: it.label
    if it.sub.len > 0: findMenu(it.sub, path, want, found)
    elif path == want or it.label == want: found.add it

proc runMenuTool(a: App, j: JsonNode): JsonNode =
  let want = j.strArg("path")
  var found: seq[MenuItem]
  for (name, items) in a.menus: findMenu(items, name, want, found)
  if found.len == 0: fail "No menu item " & want
  if found.len > 1: fail want & " is ambiguous: use its full path from list_menu"
  if not found[0].enabled: fail want & " is disabled right now"
  found[0].action()
  %*{"ran": want}

proc objectJson(a: App, o: LevelObject): JsonNode =
  ## hidden: it can't be seen (and Build leaves it out), by itself or by its layer.
  %*{"tag": o.tag, "id": o.id, "name": o.label, "pos": arr(o.pos), "rot": arr(o.rot),
     "scale": arr(o.scale), "hidden": not a.visible(o), "selected": o.selected}

proc listObjects(a: App, j: JsonNode): JsonNode =
  a.needProject()
  let tag = j{"tag"}.getStr
  let onlySel = j{"selected"}.getBool
  var hits: seq[LevelObject]
  for o in a.objects:
    if (tag.len == 0 or o.tag == tag) and (not onlySel or o.selected): hits.add o
  let (first, last) = paged(j, hits.len)
  var objs = newJArray()
  for o in hits[first ..< last]: objs.add a.objectJson(o)
  %*{"total": hits.len, "objects": objs}

proc fieldKey(f: ObjectField): string =
  if f.attr.len > 0: f.path & "@" & f.attr else: f.path

proc getObject(a: App, j: JsonNode): JsonNode =
  a.needProject()
  let o = a.findObject(j.strArg("tag"), j{"id"}.getInt)
  result = a.objectJson(o)
  var fields = newJObject()
  for f in o.fields: fields[f.fieldKey] = %f.value
  result["fields"] = fields
  if a.canTint(o):
    # One tint, or the faces' different ones.
    var tints = newJArray()
    for t in a.objectTints(o): tints.add %*[t[0].int, t[1].int, t[2].int]
    result["tint"] = if tints.len == 1: tints[0] else: tints
    # Surface flags on every face it owns, and those only some of them have.
    let (any, all) = a.objectFlags(o)
    result["flags"] = %flagsText(all and not DerivedFlags)
    result["flagsMixed"] = %flagsText((any and not all) and not DerivedFlags)

proc setObject(a: App, j: JsonNode): JsonNode =
  a.needProject()
  let o = a.findObject(j.strArg("tag"), j{"id"}.getInt)
  var changes: seq[(ObjectField, string)]
  for key, value in j{"fields"}.getFields:
    var found = false
    for f in o.fields:
      if f.fieldKey == key:
        changes.add (f, value.getStr($value))
        found = true
    if not found: fail &"{o.tag} {o.id} has no field {key}"
  let pos = if j.hasKey("pos"): j.vecArg("pos") else: o.pos
  let rot = if j.hasKey("rot"): j.vecArg("rot") else: o.rot
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  let before = @[o.snapshot]
  for (f, v) in changes: o.setField(f, v)
  o.syncFromNode()
  a.setPose(o, pos, rot)
  if j.hasKey("scale"):
    if not o.canScale: fail &"{o.tag} objects don't scale (furniture does)"
    a.setScale(o, j.vecArg("scale"))
  if j.hasKey("tint"):
    let t = j{"tint"}
    if not a.canTint(o): fail &"{o.tag} {o.id} has no tint (furniture with geometry does)"
    if t.kind != JArray or t.len != 3: fail "tint must be [r, g, b]"
    discard a.setObjectTint(o, [t[0].getInt, t[1].getInt, t[2].getInt])
  if j.hasKey("flags"):
    if not a.canTint(o): fail &"{o.tag} {o.id} has no surface flags (furniture with geometry does)"
    for name, on in j{"flags"}.getFields:
      let bit = parseFlags(name)
      if bit == 0 or (bit and DerivedFlags) != 0 or name notin FlagNames.mapIt(it[0]):
        fail "Unknown surface flag " & name
      discard a.setObjectFlag(o, bit, on.getBool)
  a.push editCmd("Edit object", @[o], before, geoBefore, a.geo)
  a.objectJson(o)

proc createObject(a: App, j: JsonNode): JsonNode =
  a.needProject()
  let tag = j.strArg("tag")
  if tag notin Templates: fail "Unknown object type " & tag
  let o = a.addObject(tag, j.vecArg("pos"))
  if j.hasKey("rot"): a.setPose(o, o.pos, j.vecArg("rot"))
  a.objectJson(o)

proc faceBounds(g: Geometry, f: Face): (Vec3, Vec3) =
  var lo = g.points[f.verts[0]]
  var hi = lo
  for v in f.verts:
    lo = min(lo, g.points[v])
    hi = max(hi, g.points[v])
  (lo, hi)

proc boxFilter(j: JsonNode): (bool, Vec3, Vec3) =
  if j.hasKey("min") or j.hasKey("max"): (true, j.vecArg("min"), j.vecArg("max"))
  else: (false, vec3(0, 0, 0), vec3(0, 0, 0))

proc overlaps(lo, hi, boxLo, boxHi: Vec3): bool =
  lo.x <= boxHi.x and hi.x >= boxLo.x and lo.y <= boxHi.y and hi.y >= boxLo.y and
    lo.z <= boxHi.z and hi.z >= boxLo.z

proc listPieces(a: App, j: JsonNode): JsonNode =
  a.needGeometry()
  let (boxed, boxLo, boxHi) = boxFilter(j)
  let g = a.geo
  var rows: seq[JsonNode]
  for pc, faces in g.pieceFaces:
    if faces.len == 0: continue
    var (lo, hi) = g.faceBounds(g.faces[faces[0]])
    var textures = initHashSet[string]()
    for fi in faces:
      let (l, h) = g.faceBounds(g.faces[fi])
      lo = min(lo, l)
      hi = max(hi, h)
      textures.incl g.faces[fi].texture
    if boxed and not overlaps(lo, hi, boxLo, boxHi): continue
    var names: seq[string]
    for t in textures: names.add t
    rows.add %*{"piece": pc, "brush": g.pieces[pc].brush, "hidden": g.pieces[pc].hidden,
                "group": g.pieces[pc].group, "faces": faces.len, "min": arr(lo), "max": arr(hi),
                "textures": names.sorted}
  let (first, last) = paged(j, rows.len)
  %*{"total": rows.len, "pieces": rows[first ..< last]}

proc getFaces(a: App, j: JsonNode): JsonNode =
  a.needGeometry()
  let (boxed, boxLo, boxHi) = boxFilter(j)
  let g = a.geo
  let texture = j{"texture"}.getStr
  let flag = j{"flag"}.getStr
  var pieces = initHashSet[int32]()
  for p in j{"pieces"}.getElems: pieces.incl p.getInt.int32
  var hits: seq[int]
  for fi, f in g.faces:
    if f.verts.len == 0: continue
    if pieces.len > 0 and f.piece notin pieces: continue
    if texture.len > 0 and f.texture != texture: continue
    if flag.len > 0 and flag notin f.flags.flagsText.splitWhitespace: continue
    if boxed:
      let (lo, hi) = g.faceBounds(f)
      if not overlaps(lo, hi, boxLo, boxHi): continue
    hits.add fi
  let (first, last) = paged(j, hits.len)
  var faces = newJArray()
  for fi in hits[first ..< last]:
    let f = g.faces[fi]
    var corners = newJArray()
    for v in f.verts: corners.add arr(g.points[v])
    var uvs = newJArray()
    for uv in f.uvs: uvs.add %*[uv.x, uv.y]
    var row = %*{"face": fi, "piece": f.piece, "corners": corners, "uvs": uvs, "normal": arr(g.normal(f)),
                 "texture": f.texture, "flags": f.flags.flagsText}
    if f.scriptId != 0: row["script_id"] = %f.scriptId
    if f.objectId != -1: row["object_id"] = %f.objectId
    if f.tinted: row["tint"] = %*[f.tint[0].int, f.tint[1].int, f.tint[2].int]
    if f.light.unlit > 0: row["unlit"] = %f.light.unlit
    if f.light.emissive:
      let c = f.light.emitColor
      row["emissive"] = %*{"color": [c[0].int, c[1].int, c[2].int], "radius": f.light.emitRadius}
    faces.add row
  %*{"total": hits.len, "faces": faces}

proc listTextures(a: App, j: JsonNode): JsonNode =
  a.needProject()
  let filter = j{"filter"}.getStr.toLowerAscii
  var names: seq[string]
  var seen: HashSet[string]
  for t in a.textures & a.enabledTextures.mapIt(it[0]):
    if not seen.containsOrIncl(t) and (filter.len == 0 or filter in t.toLowerAscii): names.add t
  %*{"current": a.currentTexture, "textures": names}

proc createBrush(a: App, j: JsonNode): JsonNode =
  a.needGeometry()
  var pts: seq[Vec3]
  if j.hasKey("points"):
    for p in j["points"].getElems:
      if p.kind != JArray or p.len != 3: fail "points must be [x, y, z] arrays"
      pts.add vec3(p[0].getFloat.float32, p[1].getFloat.float32, p[2].getFloat.float32)
  else:
    let (lo, hi) = (j.vecArg("min"), j.vecArg("max"))
    for x in [lo.x, hi.x]:
      for y in [lo.y, hi.y]:
        for z in [lo.z, hi.z]: pts.add vec3(x, y, z)
  var attr = a.newFaceAttr
  let texture = j{"texture"}.getStr
  if texture.len > 0:
    if not a.hasTexture(texture): fail "No texture " & texture
    attr.texture = texture
  let before = a.geo.clone
  let pc = a.geo.addHull(pts, attr, a.densityFn)
  if pc < 0: fail "The points don't span a volume"
  a.push geoCmd("Create brush", before, a.geo)
  a.clearSelection()
  a.selPieces.incl pc
  %*{"piece": pc}

proc createShapeTool(a: App, j: JsonNode): JsonNode =
  ## The shape tool's shapes (viewtools.createShape), with its options set as
  ## the tool bar sets them.
  a.needGeometry()
  let name = j.strArg("shape")
  var found = false
  for k in ShapeKind:
    if cmpIgnoreCase($k, name) == 0:
      a.shape = k
      found = true
  if not found: fail "No shape " & name & " (Cuboid, Cylinder, Cone or Stairs)"
  if j.hasKey("steps"): a.shapeSteps = clamp(j["steps"].getInt, 1, 64).float
  if j.hasKey("sides"): a.shapeSides = clamp(j["sides"].getInt, 3, 96).float
  if j.hasKey("climb"):
    let c = ClimbNames.find(j["climb"].getStr)
    if c < 0: fail "climb is one of " & ClimbNames.join(", ")
    a.shapeClimb = c
  let (p, q) = (j.vecArg("min"), j.vecArg("max"))
  let dir = if j.hasKey("dir"): j.vecArg("dir") else: q - p
  var attr = a.newFaceAttr
  let texture = j{"texture"}.getStr
  if texture.len > 0:
    if not a.hasTexture(texture): fail "No texture " & texture
    attr.texture = texture
  let pieces0 = a.geo.pieces.len
  let err = a.createShape(min(p, q), max(p, q), dir, attr)
  if err.len > 0: fail "Could not create the shape: " & err
  var made = newJArray()
  for pc in pieces0 ..< a.geo.pieces.len: made.add %pc
  %*{"pieces": made}

proc selectTool(a: App, j: JsonNode): JsonNode =
  a.needProject()
  if not j{"add"}.getBool: a.clearSelection()
  for o in j{"objects"}.getElems: a.findObject(o.strArg("tag"), o{"id"}.getInt).selected = true
  for p in j{"pieces"}.getElems:
    if a.geo == nil or p.getInt notin 0 .. a.geo.pieces.high: fail &"No piece {p}"
    a.selPieces.incl p.getInt.int32
  for f in j{"faces"}.getElems:
    if a.geo == nil or f.getInt notin 0 .. a.geo.faces.high: fail &"No face {f}"
    a.selFaces.incl f.getInt
  a.status{"selection"}

proc viewArg(a: App, j: JsonNode): int =
  ## The view asked for, else the first one showing.
  let views = a.shownViews
  if views.len == 0: fail "No viewport is showing"
  result = j{"view"}.getInt(views[0])
  if result notin views: fail &"View {result} isn't showing; status lists the views"

proc setCamera(a: App, j: JsonNode): JsonNode =
  a.needProject()
  let vi = a.viewArg(j)
  a.camAnim.on = false
  if j.hasKey("kind"):
    let want = j.strArg("kind")
    var found = false
    for k in ViewKind:
      if ($k).split(' ')[0] == want:
        a.setViewKind(vi, k)
        found = true
    if not found: fail "kind must be 3D, Top, Front or Side"
  template c: untyped = a.views[vi].cam
  if j.hasKey("pos"): c.pos = j.vecArg("pos")
  if j.hasKey("yaw"): c.yaw = j["yaw"].getFloat.float32.degToRad
  if j.hasKey("pitch"): c.pitch = j["pitch"].getFloat.float32.degToRad
  if j.hasKey("look_at"):
    let f = (j.vecArg("look_at") - c.pos).normalize
    c.pitch = arcsin(clamp(f.y, -1, 1))
    c.yaw = arctan2(-f.x, -f.z)
  if j.hasKey("center"):
    let n = j["center"]
    if n.kind != JArray or n.len != 2: fail "center must be [x, y]"
    c.center = vec2(n[0].getFloat.float32, n[1].getFloat.float32)
  if j.hasKey("zoom"):
    c.zoom = j["zoom"].getFloat.float32
    a.zoom2D = c.zoom
  if j.hasKey("slice") or j.hasKey("slice_far"):
    if c.kind == vk3D: fail "Only Top, Front and Side views have a slice"
    let sign = c.kind.sliceAxis[1]
    var (near, far) = (a.slice2D[c.kind], a.sliceFar2D[c.kind])
    for (key, isFar) in [("slice", false), ("slice_far", true)]:
      if not j.hasKey(key): continue
      let n = j[key]
      if n.kind == JNull: (if isFar: far = -Inf else: near = Inf)
      elif n.kind in {JInt, JFloat}: (if isFar: far = n.getFloat.float32 * sign else: near = n.getFloat.float32 * sign)
      else: fail key & " must be a number or null"
    if near < far: fail "slice and slice_far leave nothing between them (slice is the cut nearer the viewer)"
    (a.slice2D[c.kind], a.sliceFar2D[c.kind]) = (near, far)
  a.viewJson(vi)

proc screenshotTool(a: App, id, j: JsonNode, reqId: int) =
  ## Answers after the frame is drawn.
  a.needProject()
  let views = if j.hasKey("view"): @[a.viewArg(j)] else: a.shownViews
  if views.len == 0: fail "No viewport is showing"
  let path = j{"path"}.getStr
  let maxSize = clamp(j{"max_size"}.getInt(1280), 64, 8192)
  a.afterFrame.add proc() =
    var content = newJArray()
    let paths = if path.len > 0: a.viewPaths(views, path) else: @[]
    if path.len > 0: createDir(path.parentDir)
    for i, vi in views:
      var img = a.readView(vi)
      if paths.len > 0: img.writeFile(paths[i])
      let longest = max(img.width, img.height)
      if longest > maxSize:
        img = img.resize(img.width * maxSize div longest, img.height * maxSize div longest)
      content.add a.viewJson(vi)
      content.add %*{"type": "image", "mimeType": "image/png", "data": encode(img.encodeImage(PngFormat))}
    var blocks = newJArray()
    for b in content:
      if b.hasKey("type"): blocks.add b
      else: blocks.add %*{"type": "text", "text": $b}
    answerMcp(reqId, $rpcResult(id, %*{"content": blocks, "isError": false}))

proc listScripts(a: App): JsonNode =
  a.needProject()
  result = newJArray()
  for v in a.scriptViews():
    var errors, warnings = 0
    for p in v.problems:
      if p.error: inc errors else: inc warnings
    var row = %*{"file": v.rel, "open": v.open, "unsaved": v.dirty, "errors": errors, "warnings": warnings}
    if v.active:
      row["shown"] = %true
      row["caret"] = %[v.caret.line + 1, v.caret.col + 1]
    if v.changedOnDisk: row["changed_on_disk"] = %true
    result.add row

proc readScript(a: App, j: JsonNode): JsonNode =
  a.needProject()
  var file = j{"file"}.getStr
  if file.len == 0:
    for v in a.scriptViews():
      if v.active: file = v.path
    if file.len == 0: fail "No script tab is shown: give file (list_scripts names them)"
  let views = a.scriptViews(file, text = true)
  if views.len == 0: fail "No script " & file & " in this level (list_scripts names them)"
  let v = views[0]
  let first = clamp(j{"from_line"}.getInt(1), 1, max(1, v.lines.len))
  let last = clamp(j{"to_line"}.getInt(v.lines.len), first, max(1, v.lines.len))
  var text = ""
  for i in first .. last:
    if i <= v.lines.len: text.add &"{i:>5}  {v.lines[i - 1]}\n"
  var problems = newJArray()
  for p in v.problems:
    problems.add %*{"line": p.line, "col": p.col, "severity": (if p.error: "error" else: "warning"), "text": p.msg}
  result = %*{"file": v.rel, "open": v.open, "unsaved": v.dirty, "lines": v.lines.len,
              "shown_lines": [first, last], "text": text, "problems": problems}
  if v.open: result["caret"] = %[v.caret.line + 1, v.caret.col + 1]
  if v.changedOnDisk: result["changed_on_disk"] = %true

proc callTool(a: App, name: string, j: JsonNode): JsonNode =
  case name
  of "start_catwalk": %*{"running": true, "note": "Already running: use open_project"}
  of "status": a.status
  of "log": %*{"lines": a.logLines(clamp(j{"lines"}.getInt(50), 1, 2000))}
  of "list_projects": a.listProjects
  of "open_project": a.openProjectTool(j)
  of "import_level":
    a.replaceProject()
    a.importLevel(j{"level"}.getInt, j.strArg("name"))
    a.status
  of "new_level":
    a.replaceProject()
    a.newEmptyLevel(j.strArg("name"))
    a.status
  of "save":
    a.needProject()
    if a.proj.preview: fail "This is a preview of a game level: it can't be saved, only saved as a project (File > Save As...)"
    a.saveProject()
    a.status
  of "build":
    a.needProject()
    if a.busy: fail "Busy: " & a.job.title
    a.build(play = false)
    a.status
  of "undo":
    a.needProject()
    a.undo()
    a.status
  of "redo":
    a.needProject()
    a.redo()
    a.status
  of "list_menu":
    var acc = newJArray()
    for (name, items) in a.menus: menuJson(items, name, acc)
    acc
  of "run_menu": a.runMenuTool(j)
  of "list_scripts": a.listScripts()
  of "read_script": a.readScript(j)
  of "list_objects": a.listObjects(j)
  of "get_object": a.getObject(j)
  of "create_object": a.createObject(j)
  of "import_model":
    a.needGeometry()
    if a.busy: fail "Busy: " & a.job.title
    var paths: seq[string]
    for p in j{"paths"}.getElems:
      let f = p.getStr.expandTilde
      if not fileExists(f): fail "No such file: " & f
      paths.add f.absolutePath
    if paths.len == 0: fail "paths is required"
    let kind = j{"as"}.getStr("furniture")
    if kind notin ["furniture", "geometry"]: fail "as is furniture or geometry"
    a.importModels(paths, if j.hasKey("pos"): j.vecArg("pos") else: vec3(0, 0, 0), j.hasKey("pos"),
                   credit = j{"credit"}.getStr, asGeometry = kind == "geometry", inward = j.inwardArg)
    a.status
  of "import_decals":
    if a.proj == nil: fail "No project is open"
    if a.busy: fail "Busy: " & a.job.title
    var paths: seq[string]
    for p in j{"paths"}.getElems:
      let f = p.getStr.expandTilde
      if not fileExists(f): fail "No such file: " & f
      paths.add f.absolutePath
    if paths.len == 0: fail "paths is required"
    a.importDecals(paths)
    a.status
  of "import_map":
    a.needGeometry()
    if a.busy: fail "Busy: " & a.job.title
    let f = j{"path"}.getStr.expandTilde
    if f.len == 0: fail "path is required"
    if not fileExists(f): fail "No such file: " & f
    if not f.isTbMap: fail "Not a .map file: " & f
    let scale = j{"scale"}.getFloat(DefaultTbScale.float)
    if not (scale >= MinTbScale and scale <= MaxTbScale): fail &"scale goes from {MinTbScale} to {MaxTbScale}"
    let tex = j{"textures"}.getStr.expandTilde
    if tex.len > 0 and not dirExists(tex): fail "No such folder: " & tex
    a.importTbMap(f.absolutePath, scale.float32, if tex.len > 0: tex.absolutePath else: "", j.inwardArg)
    a.status
  of "set_object": a.setObject(j)
  of "list_pieces": a.listPieces(j)
  of "get_faces": a.getFaces(j)
  of "list_textures": a.listTextures(j)
  of "create_brush": a.createBrush(j)
  of "create_shape": a.createShapeTool(j)
  of "select": a.selectTool(j)
  of "move_selection":
    a.needProject()
    if not a.hasSelection: fail "Nothing is selected"
    a.moveSelection(j.vecArg("offset"))
    a.status{"selection"}
  of "set_camera": a.setCamera(j)
  of "inward_faces":
    a.needGeometry()
    if a.busy: fail "Busy: " & a.job.title
    let actionName = j{"action"}.getStr("invisible")
    if actionName notin ["invisible", "remove"]: fail "action is invisible or remove"
    let action = parseEnum[InwardAction](actionName)
    var faces: seq[int]
    case j{"target"}.getStr("level")
    of "level": faces = toSeq(0 ..< a.geo.faces.len)
    of "selection":
      faces = toSeq(a.selectedFaceSet.items)
      if faces.len == 0: fail "Nothing is selected: select brushes or faces"
    else: fail "target is level or selection"
    faces.sort()
    let (found, left, unaligned) = a.inwardFind(faces)
    if j{"dry_run"}.getBool:
      return %*{"faces": found, "linked_left": left, "linked_unaligned": unaligned, "changed": 0}
    let n = a.inwardFaces(faces, action)
    %*{"faces": found, "linked_left": left, "changed": n, "result": inwardNote(n, action)}
  of "rescale_level":
    a.needGeometry()
    if a.busy: fail "Busy: " & a.job.title
    var k = j{"factor"}.getFloat(0)
    if not j.hasKey("factor"):
      if not j.hasKey("to"): fail "Give factor, or to (and from)"
      var src = j{"from"}.getFloat(0)
      if not j.hasKey("from"):
        let want = j{"map"}.getStr
        for m in a.geo.mapScales:
          if want.len == 0 or m.file == want:
            src = m.scale
            break
        if src <= 0: fail (if want.len > 0: "No map " & want & " is recorded in this level"
                           else: "No TrenchBroom map scale is recorded in this level: give from")
      if not (src > 0): fail "from must be above 0"
      k = j{"to"}.getFloat / src
    if not (k >= MinRescale and k <= MaxRescale): fail &"The factor goes from {MinRescale} to {MaxRescale}"
    if k == 1: fail "That's the size it is: nothing to rescale"
    var c = vec3(0, 0, 0)
    case j{"anchor"}.getStr("origin")
    of "origin": discard
    of "corner":
      let (ok, lo, hi) = a.levelBounds
      if not ok: fail "No geometry is visible to take a corner from"
      let sides = j{"corner"}.getElems
      for i in 0 .. 2:
        let side = if i < sides.len: sides[i].getStr else: "min"
        if side notin ["min", "max"]: fail "corner sides are min or max"
        c[i] = if side == "max": hi[i] else: lo[i]
    of "selection":
      let sel = a.selection
      if sel.len != 1: fail "Select one object to scale the level about it"
      c = sel[0].pos
    else: fail "anchor is origin, corner or selection"
    let said = a.rescaleLevel(k, c)
    var mapsNow = newJArray()
    for m in a.geo.mapScales: mapsNow.add %*{"file": m.file, "scale": m.scale}
    %*{"result": said, "factor": k, "anchor": [c.x, c.y, c.z], "maps": mapsNow}
  else: raise newException(KeyError, "Unknown tool " & name)

proc handle(a: App, reqId: int, body: string, version: string) =
  var req: JsonNode
  try: req = parseJson(body)
  except CatchableError:
    answerMcp(reqId, $rpcError(newJNull(), -32700, "Parse error"))
    return
  let id = req{"id"}
  let (known, reply) = answerProtocol(req, version)
  if known:
    answerMcp(reqId, if reply != nil: $reply else: "\0")
    return
  if req{"method"}.getStr != "tools/call":
    answerMcp(reqId, $rpcError(id, -32601, "Method not found"))
    return
  let name = req{"params"}{"name"}.getStr
  let args = if req{"params"}{"arguments"} != nil: req{"params"}{"arguments"} else: newJObject()
  if name notin ReadOnlyTools: a.say "MCP: " & name
  try:
    if name == "screenshot": a.screenshotTool(id, args, reqId)
    else: answerMcp(reqId, $toolText(id, $a.callTool(name, args)))
  except KeyError as e: answerMcp(reqId, $rpcError(id, -32602, e.msg))
  except CatchableError as e:
    a.say(&"MCP: {name}: {e.msg}", true)
    answerMcp(reqId, $toolText(id, e.msg, true))

proc pollMcp*(a: App, version: string) =
  ## One request per frame. A drag in progress waits: tools push undo steps.
  if a.drag.kind != dkNone: return
  var id: int
  var body: string
  if takeMcpRequest(id, body): a.handle(id, body, version)

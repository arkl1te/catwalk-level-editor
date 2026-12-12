## Groups, ported from TrenchBroom (Map_Groups.cpp, SelectionTool, the linked
## group updates): Ctrl+G groups the selection, a click on any member selects
## the whole group, a double-click opens it (everything else is locked until it
## is closed again), Ctrl+D copies it and Ctrl+Shift+D makes a linked
## duplicate, whose contents follow every edit made inside any of its copies.
##
## Included by appstate.nim. Objects are members through Group.objs, pieces
## through Piece.group; object-owned geometry goes with its object. Each push
## records the group table (captureGroups), so undo covers group changes.

const
  GroupsFile = "groups.json"
  AffineScale = 256'f32   ## affineOf samples this far out: less float32 rounding.

# --- affine maps ------------------------------------------------------------------------------

proc identityAffine*(): Affine = Affine(m: [vec3(1, 0, 0), vec3(0, 1, 0), vec3(0, 0, 1)])

proc apply*(x: Affine, p: Vec3): Vec3 = x.m[0] * p.x + x.m[1] * p.y + x.m[2] * p.z + x.t
proc applyDir*(x: Affine, d: Vec3): Vec3 = x.m[0] * d.x + x.m[1] * d.y + x.m[2] * d.z

proc `*`*(x, y: Affine): Affine =
  ## x after y.
  for i in 0 .. 2: result.m[i] = x.applyDir(y.m[i])
  result.t = x.apply(y.t)

proc det*(x: Affine): float32 = x.m[0].dot(x.m[1].cross(x.m[2]))

proc inverse*(x: Affine): Affine =
  let d = x.det
  if abs(d) < 1e-12: return identityAffine()
  let r0 = x.m[1].cross(x.m[2]) / d
  let r1 = x.m[2].cross(x.m[0]) / d
  let r2 = x.m[0].cross(x.m[1]) / d
  result.m = [vec3(r0.x, r1.x, r2.x), vec3(r0.y, r1.y, r2.y), vec3(r0.z, r1.z, r2.z)]
  result.t = -result.applyDir(x.t)

proc affineOf*(f: proc(p: Vec3): Vec3): Affine =
  ## The affine map f is (move, rotate, mirror, scale).
  result.t = f(vec3(0, 0, 0))
  for i in 0 .. 2:
    var e = vec3(0, 0, 0)
    e[i] = AffineScale
    result.m[i] = (f(e) - result.t) / AffineScale

proc affineJson(x: Affine): JsonNode =
  result = newJArray()
  for v in [x.m[0], x.m[1], x.m[2], x.t]:
    for k in 0 .. 2: result.add %v[k]

proc affineFrom(j: JsonNode): Affine =
  let e = j.getElems
  if e.len != 12: return identityAffine()
  for i in 0 .. 2: result.m[i] = vec3(e[i * 3].getFloat, e[i * 3 + 1].getFloat, e[i * 3 + 2].getFloat)
  result.t = vec3(e[9].getFloat, e[10].getFloat, e[11].getFloat)

proc poseThrough(x: Affine, o: LevelObject): (Vec3, Vec3) =
  ## An object's position and rotation carried through x. Its box center goes
  ## through x, as flipSelection places objects (a model's box isn't centered
  ## on the position), and a mirror turns the pose like a flip: the side axis
  ## follows.
  let m = objectMatrix(vec3(0, 0, 0), o.rot)
  var ex = x.applyDir(m * vec3(1, 0, 0)).normalize
  let ey = x.applyDir(m * vec3(0, 1, 0)).normalize
  let ez = x.applyDir(m * vec3(0, 0, 1)).normalize
  if x.det < 0: ex = -ex
  let rot = objectRotation(ex, ey, ez)
  let target = x.apply(o.boxCenter)
  let (pos0, rot0) = (o.pos, o.rot)
  o.pos = vec3(0, 0, 0)
  o.rot = rot
  let offset = o.boxCenter
  o.pos = pos0
  o.rot = rot0
  (target - offset, rot)

# --- membership -------------------------------------------------------------------------------

proc newGroupId(a: App): int32 =
  for g in a.groups: result = max(result, g.id)
  inc result

var linkCounter = 0

proc newLink(a: App): string =
  var used: HashSet[string]
  for g in a.groups: used.incl g.link
  while true:
    inc linkCounter
    result = &"L{int64(epochTime() * 1000)}-{linkCounter}"
    if result notin used: return

proc addToGroup(a: App, o: LevelObject, gid: int32) =
  ## Makes o a direct member of group gid (0 = of none).
  for g in a.groups.mitems:
    let k = g.objs.find(o)
    if k >= 0: g.objs.delete k
  let i = a.groupAt(gid)
  if i >= 0: a.groups[i].objs.add o

proc groupName*(a: App, id: int32): string =
  let i = a.groupAt(id)
  if i >= 0: a.groups[i].name else: ""

proc inside*(a: App, gid, anc: int32): bool =
  ## Whether group gid is anc or inside it.
  var g = gid
  var guard = 0
  while g != 0 and guard < 1000:
    if g == anc: return true
    let i = a.groupAt(g)
    g = if i >= 0: a.groups[i].parent else: 0
    inc guard

proc depth(a: App, gid: int32): int =
  var g = gid
  while g != 0 and result < 1000:
    let i = a.groupAt(g)
    g = if i >= 0: a.groups[i].parent else: 0
    inc result

type GroupTree = object
  ## The group table's links, made once for many lookups: groupAt and a walk
  ## over every group per question are linear, which with hundreds of groups
  ## selected (a whole imported map) took most of each frame.
  at: Table[int32, int]                ## Group id -> its index in a.groups.
  kids: Table[int32, seq[int32]]       ## Group id -> the groups directly inside it.

proc groupTree(a: App): GroupTree =
  for i, g in a.groups:
    if not result.at.hasKey(g.id): result.at[g.id] = i   # groupAt finds the first
    if g.parent != 0: result.kids.mgetOrPut(g.parent, @[]).add g.id

proc subtree(t: GroupTree, gid: int32): HashSet[int32] =
  ## gid and every group inside it (none when gid isn't a group). Walks down
  ## from gid: asking inside() of every group walked up through groupAt, a
  ## linear search, which with an imported map's 367 groups made each edit
  ## check of its linked groups slow.
  if not t.at.hasKey(gid): return
  var todo = @[gid]
  while todo.len > 0:
    let id = todo.pop
    if result.containsOrIncl(id): continue
    for k in t.kids.getOrDefault(id): todo.add k

proc subtree(a: App, gid: int32): HashSet[int32] = a.groupTree.subtree(gid)

var worldSetCache: tuple[geo: Geometry, version: int, world: seq[bool]]

proc worldPieceSet(a: App): seq[bool] =
  ## Which pieces have level geometry (faces no object owns). Kept until the
  ## geometry changes: asked every frame while a group is selected or open,
  ## and a walk over every face of a big level is most of a frame's budget.
  if a.geo == nil: return
  if worldSetCache.geo != a.geo or worldSetCache.version != a.geo.version:
    var world = newSeq[bool](a.geo.pieces.len)
    for f in a.geo.faces:
      if f.objectId == -1 and f.piece >= 0 and f.piece < world.len: world[f.piece] = true
    worldSetCache = (a.geo, a.geo.version, world)
  worldSetCache.world

type GroupScan* = ref object
  ## What members and groupBounds need, made in one pass over the level, so a
  ## frame with many groups selected asks it per group instead of walking
  ## every face per group (Select all in a map of 367 groups: 400 ms a frame).
  ## Shared between callers: never changed once made.
  tree: GroupTree
  live: HashSet[LevelObject]
  piecesOf: Table[int32, seq[int32]]   ## Group id -> its own pieces with level geometry, in order.

var groupScanCache: tuple[key: Hash, scan: GroupScan]

proc groupScanKey(a: App): Hash =
  ## Everything a scan is made from, as one number: the groups' tree and
  ## members, the objects, and which group each piece is in.
  var h = hash(a.groups.len)
  for g in a.groups:
    h = h !& g.id.int !& g.parent.int !& g.objs.len
    for o in g.objs: h = h !& cast[int](o)
  h = h !& a.objects.len
  for o in a.objects: h = h !& cast[int](o)
  if a.geo != nil:
    h = h !& cast[int](a.geo) !& a.geo.version !& a.geo.pieces.len
    for p in a.geo.pieces: h = h !& p.group.int
  !$h

proc groupScan*(a: App): GroupScan =
  ## Kept until what it's made from changes: a selected or open group asks for
  ## one several times a frame.
  let key = a.groupScanKey
  if groupScanCache.scan != nil and groupScanCache.key == key: return groupScanCache.scan
  result = GroupScan(tree: a.groupTree)
  for o in a.objects: result.live.incl o
  if a.geo != nil:
    let world = a.worldPieceSet
    for pc in 0 ..< world.len:
      let pg = a.geo.pieces[pc].group
      if world[pc] and pg != 0: result.piecesOf.mgetOrPut(pg, @[]).add pc.int32
  groupScanCache = (key, result)

proc members*(a: App, s: GroupScan, gid: int32): (seq[LevelObject], seq[int32]) =
  ## members, from a scan made once for many groups.
  let set = s.tree.subtree(gid)
  if set.len == 0: return
  for g in a.groups:
    if g.id in set:
      for o in g.objs:
        if o in s.live: result[0].add o
  for id in set: result[1].add s.piecesOf.getOrDefault(id)
  result[1].sort

proc members*(a: App, gid: int32): (seq[LevelObject], seq[int32]) =
  ## The objects and pieces in group gid, groups inside it included.
  a.members(a.groupScan, gid)

proc groupBounds(a: App, s: GroupScan, gid: int32): (bool, Vec3, Vec3) =
  ## Only the group's own pieces' faces are looked at (the level's other
  ## faces cost a frame's budget, every frame a group is selected or open).
  var lo = vec3(Inf.float32)
  var hi = vec3(-Inf.float32)
  let (objs, pieces) = a.members(s, gid)
  for o in objs:
    let (l, h) = o.pickBox
    lo = min(lo, l)
    hi = max(hi, h)
  for pc in pieces:
    for fi in a.facesOfPiece(pc):
      let f = a.geo.faces[fi]
      if f.objectId != -1: continue
      for v in f.verts:
        lo = min(lo, a.geo.points[v])
        hi = max(hi, a.geo.points[v])
  (lo.x <= hi.x, lo, hi)

proc groupBounds*(a: App, gid: int32): (bool, Vec3, Vec3) =
  ## The box around a group's contents (TrenchBroom draws it around groups).
  a.groupBounds(a.groupScan, gid)

proc groupBoxes*(a: App, gids: seq[int32]): seq[(bool, Vec3, Vec3)] =
  ## groupBounds of each group, from one scan of the level.
  if gids.len == 0: return
  let s = a.groupScan
  for g in gids: result.add a.groupBounds(s, g)

proc selectGroup(a: App, s: GroupScan, gid: int32, on = true) =
  let (objs, pieces) = a.members(s, gid)
  for o in objs: o.selected = on
  for pc in pieces:
    if on: a.selPieces.incl pc else: a.selPieces.excl pc

proc selectGroup*(a: App, gid: int32, on = true) = a.selectGroup(a.groupScan, gid, on)

proc selectedUnits*(a: App): (seq[int32], bool) =
  ## Closed groups the selection holds, outermost (what a click selects), and
  ## whether it also holds objects or pieces outside them. unitOf is asked once
  ## per group, not per selected piece (a select all holds thousands).
  var seen: HashSet[int32]
  var unit: Table[int32, int32]
  proc note(gid: int32, res: var (seq[int32], bool)) =
    var u: int32
    if gid == 0: u = 0
    elif unit.hasKey(gid): u = unit[gid]
    else:
      u = a.unitOf(gid)
      unit[gid] = u
    if u == 0: res[1] = true
    elif not seen.containsOrIncl(u): res[0].add u
  let sel = a.selection
  if sel.len > 0:
    var objGroup: Table[LevelObject, int32]   # as objGroup: the first group holding it
    for g in a.groups:
      for o in g.objs:
        if not objGroup.hasKey(o): objGroup[o] = g.id
    for o in sel: note(objGroup.getOrDefault(o, 0), result)
  for pc in a.selPieces: note(a.pieceGroup(pc), result)

proc expandGroupSelection*(a: App) =
  ## Once a frame: a selected member of a closed group selects the whole group
  ## (TrenchBroom selects group nodes; select all and the rest select members.
  ## The Map tab opens the group first to select one member: openTo).
  if a.groups.len == 0: return
  let units = a.selectedUnits[0]
  if units.len == 0: return
  let s = a.groupScan
  for u in units: a.selectGroup(s, u)

proc closedGroupSelected*(a: App): bool = a.selectedUnits[0].len > 0

proc onlyGroupsSelected*(a: App): bool =
  let (units, loose) = a.selectedUnits
  units.len > 0 and not loose and a.selFaces.len == 0

proc memberCounts(a: App): Table[int32, (int, int)] =
  ## Per group: how many objects and pieces it holds, groups inside it
  ## included, and how many of them are selected.
  let t = a.groupTree
  proc count(a: App, gid: int32, sel: bool, res: var Table[int32, (int, int)]) =
    var g = gid
    var guard = 0
    while g != 0 and guard < 1000:
      var c = res.getOrDefault(g)
      inc c[0]
      if sel: inc c[1]
      res[g] = c
      let i = t.at.getOrDefault(g, -1)
      g = if i >= 0: a.groups[i].parent else: 0
      inc guard
  var live: HashSet[LevelObject]
  for o in a.objects: live.incl o
  for g in a.groups:
    for o in g.objs:
      if o in live: a.count(g.id, o.selected, result)
  let world = a.worldPieceSet
  for pc in 0 ..< world.len:
    if world[pc] and a.geo.pieces[pc].group != 0:
      a.count(a.geo.pieces[pc].group, pc.int32 in a.selPieces, result)

proc transformSelectedGroups*(a: App, x: Affine) =
  ## A selected closed group (and every group inside it) moved, turned or
  ## flipped whole: its xform follows, so linked copies keep their own place.
  if a.groups.len == 0 or abs(x.det) < 1e-6: return   # a drag that set no xform
  let counts = a.memberCounts
  for g in a.groups.mitems:
    if g.id in a.openGroups: continue
    let (n, s) = counts.getOrDefault(g.id)
    if n > 0 and n == s: g.xform = x * g.xform

proc pruneGroups(a: App) =
  ## Members that were deleted leave their group; groups left empty go
  ## (TrenchBroom removes empty groups).
  var live: HashSet[LevelObject]
  for o in a.objects: live.incl o
  for g in a.groups.mitems: g.objs.keepIf(proc(o: LevelObject): bool = o in live)
  let world = a.worldPieceSet
  var used: HashSet[int32]
  for pc in 0 ..< world.len:
    if world[pc]: used.incl a.geo.pieces[pc].group
  var full: HashSet[int32]
  let t = a.groupTree
  for g in a.groups:
    if g.objs.len > 0 or g.id in used:
      var p = g.id
      var guard = 0
      while p != 0 and not full.containsOrIncl(p) and guard < 1000:
        let i = t.at.getOrDefault(p, -1)
        p = if i >= 0: a.groups[i].parent else: 0
        inc guard
  a.groups.keepIf(proc(g: Group): bool = g.id in full)

# --- linked groups ----------------------------------------------------------------------------

type GroupIndex = object
  ## Lookups for comparing and copying group contents, made once per sync.
  tree: GroupTree
  objGroup: Table[LevelObject, int32]
  byPiece: seq[seq[int]]
  owned: Table[int32, seq[int]]
  world: seq[bool]
  groupPieces: Table[int32, seq[int]]   ## Per group: its own pieces with level geometry, in order.

proc groupIndex(a: App): GroupIndex =
  result.tree = a.groupTree
  var live: HashSet[LevelObject]
  for o in a.objects: live.incl o
  for g in a.groups:
    for o in g.objs:
      if o in live: result.objGroup[o] = g.id
  if a.geo != nil:
    result.byPiece = a.geo.pieceFaces
    result.world = a.worldPieceSet
    for i, f in a.geo.faces:
      if f.objectId != -1: result.owned.mgetOrPut(f.objectId, @[]).add i
    for pc in 0 ..< result.world.len:
      let pg = a.geo.pieces[pc].group
      if result.world[pc] and pg != 0: result.groupPieces.mgetOrPut(pg, @[]).add pc

proc preserved(o: LevelObject): seq[string] =
  ## Fields each linked copy keeps its own value of (TrenchBroom's protected
  ## properties): scripts tell copies apart by them.
  if o.tag in ScriptIdFields: result.add ScriptIdFields[o.tag]
  if o.tag == "CHAR": result.add "OSD/Name"

proc faceSig(f: Face, g: Geometry): Hash =
  ## A face as its link set shares it: corners and look. Baked colors stay
  ## each copy's own (they depend on where it is). A hash of the numbers, not
  ## their text: writing them out took 200 ms an edit with the 279 linked
  ## copies of an imported TrenchBroom map.
  var h = hash(f.texture) !& hash(f.flags) !& hash(f.scriptId) !& hash(f.verts.len)
  for v in f.verts:
    let p = g.points[v]
    h = h !& hash(p.x) !& hash(p.y) !& hash(p.z)
  for uv in f.uvs: h = h !& hash(uv.x) !& hash(uv.y)
  for m in f.anims: h = h !& hash($m)
  !$h

proc linkedSig(a: App, gid: int32, ix: GroupIndex): LinkSig =
  ## The group's objects and geometry exactly as they are, and its xform. A
  ## different sig with the same xform is an edit inside it; a new xform is the
  ## group moved whole (transformSelectedGroups), which changes nothing inside.
  let set = ix.tree.subtree(gid)
  # A template, not a closure: a closure's environment held a copy of ix (a
  # face list per piece), made and freed per linked group on every edit.
  template linkOf(id: int32): string =
    (if id == gid: "" else: a.groups[ix.tree.at[id]].link)
  var objs = ""
  for o in a.objects:
    let og = ix.objGroup.getOrDefault(o, 0)
    if og == 0 or og notin set: continue
    let n = parseXml(o.snapshot)
    n.attrs = nil
    for path in o.preserved:
      let e = n.xpath(path)
      if e != nil: e.setText("")
    objs.add o.tag & "|" & linkOf(og) & "|" & $n
    for fi in ix.owned.getOrDefault(o.objectCode): objs.add "\n" & $faceSig(a.geo.faces[fi], a.geo)
    objs.add "\n"
  var geo: Hash = 0
  # The pieces of the groups in it, in piece order (no walk over every piece
  # per linked group: a map can have hundreds of them).
  var pcs: seq[int]
  for id in set: pcs.add ix.groupPieces.getOrDefault(id)
  pcs.sort
  for pc in pcs:
    let pg = a.geo.pieces[pc].group
    geo = geo !& hash(a.geo.pieces[pc].brush) !& hash(linkOf(pg)) !& hash(ix.byPiece[pc].len)
    for fi in ix.byPiece[pc]:
      if a.geo.faces[fi].objectId == -1: geo = geo !& faceSig(a.geo.faces[fi], a.geo)
  (hash(objs), !$geo, a.groups[ix.tree.at[gid]].xform)

proc linkedGroups(a: App): seq[int32] =
  ## Groups whose link set has more than one member.
  var n: CountTable[string]
  for g in a.groups: n.inc g.link
  for g in a.groups:
    if n[g.link] > 1: result.add g.id

proc storeLinkSigs(a: App) =
  a.linkSigs.clear()
  let linked = a.linkedGroups
  if linked.len == 0: return
  let ix = a.groupIndex
  for id in linked: a.linkSigs[id] = a.linkedSig(id, ix)

proc removeFacesKeepPieces(a: App, gone: HashSet[int]) =
  ## Drops faces without renumbering pieces (the selection's pieces stay put);
  ## selected faces are renumbered. Empty pieces and loose points go on the
  ## next compact.
  if gone.len == 0: return
  var keep: seq[Face]
  var newIndex = newSeq[int](a.geo.faces.len)
  for i, f in a.geo.faces:
    if i in gone: newIndex[i] = -1
    else:
      newIndex[i] = keep.len
      keep.add f
  a.geo.faces = keep
  var sel: HashSet[int]
  for fi in a.selFaces:
    if fi < newIndex.len and newIndex[fi] >= 0: sel.incl newIndex[fi]
  a.selFaces = sel
  if a.lastFace >= 0 and a.lastFace < newIndex.len: a.lastFace = newIndex[a.lastFace]
  a.geo.bump()

proc copyFacesThrough(a: App, faces: seq[int], x: Affine): seq[int] =
  ## Copies faces (into new pieces, like duplicateFaces) carried through x.
  if faces.len == 0: return
  result = a.geo.duplicateFaces(faces, vec3(0, 0, 0))
  let added = toHashSet(result)
  for v in a.geo.pointsOf(added): a.geo.points[v] = x.apply(a.geo.points[v])
  if x.det < 0: a.geo.reverseWinding(added)
  a.geo.bump()

proc replaceContents(a: App, tid, sid: int32, doObjs, doGeo: bool, c: var Cmd) =
  ## Makes linked group tid's contents a copy of sid's, placed by tid's xform
  ## (TrenchBroom's UpdateLinkedGroupsHelper). Objects keep their ids and
  ## preserved fields; groups inside are matched by link.
  let ix = a.groupIndex
  let x = a.groups[a.groupAt(tid)].xform * a.groups[a.groupAt(sid)].xform.inverse
  let sSet = a.subtree(sid)
  let tSet = a.subtree(tid)
  # What tid holds now (before groups inside it are renumbered).
  var tObjs, sObjs: seq[LevelObject]
  for o in a.objects:
    let og = ix.objGroup.getOrDefault(o, 0)
    if og in tSet: tObjs.add o
    elif og in sSet: sObjs.add o
  var tFaces, sFaces: seq[int]
  if a.geo != nil:
    for pc in 0 ..< ix.world.len:
      let pg = a.geo.pieces[pc].group
      if not ix.world[pc] or pg == 0: continue
      for fi in ix.byPiece[pc]:
        if a.geo.faces[fi].objectId != -1: continue
        if pg in tSet: tFaces.add fi
        elif pg in sSet: sFaces.add fi
  # Groups inside: reuse tid's by link, make the missing ones, drop the rest.
  var map = {sid: tid}.toTable
  var usedT: HashSet[int32]
  var made: seq[Group]
  var nextId = a.newGroupId
  for sg in a.groups:
    if sg.id == sid or sg.id notin sSet: continue
    var found = 0'i32
    for tg in a.groups:
      if tg.id != tid and tg.id in tSet and tg.id notin usedT and tg.link == sg.link:
        found = tg.id
        break
    if found == 0:
      found = nextId
      inc nextId
      made.add Group(id: found)
    usedT.incl found
    map[sg.id] = found
  a.groups.add made
  for sg in a.groups:
    if sg.id == sid or sg.id notin sSet: continue
    let k = a.groupAt(map[sg.id])
    a.groups[k].name = sg.name
    a.groups[k].link = sg.link
    a.groups[k].parent = map.getOrDefault(sg.parent, sg.parent)
    a.groups[k].xform = x * sg.xform
  var orphans: seq[LevelObject]
  var kept: seq[Group]
  for g in a.groups:
    if g.id != tid and g.id in tSet and g.id notin usedT:
      orphans.add g.objs
    else: kept.add g
  a.groups = kept
  for o in orphans: a.addToGroup(o, tid)
  var gone: HashSet[int]
  if doObjs:
    # Pair tid's objects with sid's, per type in order.
    var byTag: Table[string, seq[LevelObject]]
    for o in tObjs: byTag.mgetOrPut(o.tag, @[]).add o
    var nextObj = a.objects.nextId
    var codes: seq[(LevelObject, int32)]   # (source, owner code its geometry goes to)
    for so in sObjs:
      let sg = ix.objGroup.getOrDefault(so, sid)
      var to: LevelObject = nil
      if byTag.getOrDefault(so.tag).len > 0:
        to = byTag[so.tag][0]
        byTag[so.tag].delete 0
        let before = to.snapshot
        var keep: seq[(string, string)]
        for path in to.preserved: keep.add (path, to.node.xpath(path).str)
        let oldId = to.node.attr("Id")
        to.restore(so.snapshot)
        to.node.setAttr("Id", oldId)
        for (path, v) in keep:
          let e = to.node.xpath(path)
          if e != nil: e.setText(v)
        to.syncFromNode()
        let (p, r) = x.poseThrough(so)
        a.setPose(to, p, r, moveGeometry = false)
        c.extra.add Cmd(label: c.label, kind: ckEdit, objs: @[to], before: @[before], after: @[to.snapshot])
      else:
        to = so.duplicate(nextObj)
        inc nextObj
        let (p, r) = x.poseThrough(so)
        a.setPose(to, p, r, moveGeometry = false)
        a.objects.add to
        c.extra.add Cmd(label: c.label, kind: ckAdd, objs: @[to], indices: @[to.file.list.findChild(to.node)])
      if to.tag == "DOOR":
        let sc = so.node.xpath("OSD/Center")
        let tc = to.node.xpath("OSD/Center")
        if sc != nil and tc != nil: tc.setText(fmtVec3(x.apply(parseVec3(sc.str))))
        to.syncToNode()
      a.addToGroup(to, map.getOrDefault(sg, tid))
      codes.add (so, to.objectCode)
    for _, rest in byTag:
      for o in rest:
        let idx = o.detach()
        o.selected = false
        a.removeFromList(o)
        a.addToGroup(o, 0)
        c.extra.add Cmd(label: c.label, kind: ckRemove, objs: @[o], indices: @[idx])
    if a.geo != nil:
      for o in tObjs:
        for fi in ix.owned.getOrDefault(o.objectCode): gone.incl fi
      for (so, code) in codes:
        for fi in a.copyFacesThrough(ix.owned.getOrDefault(so.objectCode), x):
          a.geo.faces[fi].objectId = code
  if doGeo and a.geo != nil:
    for fi in tFaces: gone.incl fi
    for fi in a.copyFacesThrough(sFaces.sorted, x):
      let pc = a.geo.faces[fi].piece
      a.geo.pieces[pc].group = map.getOrDefault(a.geo.pieces[pc].group, tid)
  if a.geo != nil: a.removeFacesKeepPieces(gone)

proc adoptNew(a: App, c: Cmd): bool =
  ## TrenchBroom adds new nodes to the open group: objects the command made and
  ## pieces it added. True if pieces changed.
  if a.openGroups.len == 0: return
  let cur = a.openGroups[^1]
  if c.kind == ckAdd:
    for o in c.objs:
      if a.objGroup(o) == 0 and o in a.objects: a.addToGroup(o, cur)
  if c.geoBefore != nil and a.geo != nil:
    let world = a.worldPieceSet
    for pc in c.geoBefore.pieces.len ..< a.geo.pieces.len:
      if world[pc] and a.geo.pieces[pc].group == 0:
        a.geo.pieces[pc].group = cur
        result = true

proc syncLinkedGroups(a: App, c: var Cmd) =
  ## Before a command is pushed: new things join the open group, empty groups
  ## go, and an edit inside one linked group is copied into the rest of its
  ## link set (outermost first; a copy's groups inside are synced after).
  var geoTouched = a.adoptNew(c)
  a.pruneGroups()
  let linked = a.linkedGroups
  # The sigs of the last check, when nothing changed after it: what
  # storeLinkSigs would work out again (a second pass over every linked group).
  var fresh: Table[int32, LinkSig]
  var freshNow = false
  if linked.len > 0:
    # The geometry as it was, copied only once a sync is going to change it
    # (a copy of the whole level per edit otherwise).
    var geoStart: Geometry = nil
    let objCount = c.extra.len
    var guard = 0
    while guard < 32:
      inc guard
      let ix = a.groupIndex
      var changed: seq[(int32, bool, bool)]
      fresh.clear()
      for id in a.linkedGroups:
        let now = a.linkedSig(id, ix)
        fresh[id] = now
        let was = a.linkSigs.getOrDefault(id, now)
        if now[2] == was[2] and (now[0] != was[0] or now[1] != was[1]):
          changed.add (id, now[0] != was[0], now[1] != was[1])
      if changed.len == 0:
        freshNow = true
        break
      # The edited copy: the outermost changed group, preferring the open one.
      var best = 0
      proc rank(k: int): (int, int) =
        let id = changed[k][0]
        (a.depth(id), (if a.openGroups.len > 0 and a.inside(a.openGroups[^1], id): 0 else: 1))
      for k in 1 ..< changed.len:
        if rank(k) < rank(best): best = k
      let (sid, doObjs, doGeo) = changed[best]
      let link = a.groups[a.groupAt(sid)].link
      var targets: seq[int32]
      for g in a.groups:
        if g.link == link and g.id != sid and not a.inside(g.id, sid) and not a.inside(sid, g.id):
          targets.add g.id
      if geoStart == nil and a.geo != nil and targets.len > 0: geoStart = a.geo.clone
      for t in targets: a.replaceContents(t, sid, doObjs, doGeo, c)
      a.pruneGroups()
      # The copies are in line now; what changed inside the source still has
      # to reach groups linked to its own groups, so those keep their old state.
      let ix2 = a.groupIndex
      a.linkSigs[sid] = a.linkedSig(sid, ix2)
      for t in targets:
        if a.groupAt(t) < 0: continue
        for id in a.subtree(t): a.linkSigs[id] = a.linkedSig(id, ix2)
    if guard >= 32: a.say("Linked groups: gave up bringing every copy in line", true)
    if a.geo != nil and geoStart != nil and a.geo.version != geoStart.version:
      geoTouched = true
      if c.geoBefore == nil:
        c.extra.insert(geoCmd(c.label, geoStart, a.geo), objCount)
  if geoTouched and c.geoBefore != nil and a.geo != nil: c.geoAfter = a.geo.clone
  a.refreshOpenSet()
  if freshNow: a.linkSigs = fresh
  else: a.storeLinkSigs()

proc amendLast*(a: App) =
  ## A live edit merged into the last undo step (Face tab typing): its linked
  ## copies follow, and the step ends where the geometry is now.
  if a.undoStack.len == 0: return
  a.syncLinkedGroups(a.undoStack[^1])
  a.captureGroups(a.undoStack[^1])
  if a.geo != nil and a.undoStack[^1].geoBefore != nil: a.undoStack[^1].geoAfter = a.geo.clone

# --- group commands ---------------------------------------------------------------------------

proc groupCmd(a: App, label: string, geoBefore: Geometry): Cmd =
  if geoBefore != nil and a.geo != nil and a.geo.version != geoBefore.version:
    geoCmd(label, geoBefore, a.geo)
  else: Cmd(label: label, kind: ckEdit)

proc canGroup*(a: App): bool =
  a.proj != nil and (a.selection.len > 0 or a.selPieces.len > 0)

proc groupSelection*(a: App, name: string) =
  ## Ctrl+G: the selection becomes one group (in the open group, if any).
  if not a.canGroup: return
  let (units, _) = a.selectedUnits
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  let id = a.newGroupId
  a.groups.add Group(id: id, name: name, parent: (if a.openGroups.len > 0: a.openGroups[^1] else: 0),
                     link: a.newLink, xform: identityAffine())
  for u in units: a.groups[a.groupAt(u)].parent = id
  for o in a.selection:
    if a.unitOf(a.objGroup(o)) == 0: a.addToGroup(o, id)
  var changed = false
  let world = a.worldPieceSet
  for pc in a.selPieces:
    if pc < world.len and world[pc] and a.unitOf(a.geo.pieces[pc].group) == 0:
      a.geo.pieces[pc].group = id
      changed = true
  if changed: a.geo.bump()
  a.push a.groupCmd("Group Selected Objects", geoBefore)
  a.say &"Grouped the selection as {name}"

proc groupNewPieces*(a: App, pieces: seq[int32], name: string) =
  ## The brushes a shape just made become one group named after it, in the
  ## open group if any (TrenchBroom's CreateBrushesToolBase::createBrushes:
  ## groupSelectedNodes in the same transaction). No undo step of its own: the
  ## caller's push records the group.
  if a.proj == nil or a.geo == nil or pieces.len < 2: return
  let id = a.newGroupId
  a.groups.add Group(id: id, name: name, parent: (if a.openGroups.len > 0: a.openGroups[^1] else: 0),
                     link: a.newLink, xform: identityAffine())
  for pc in pieces: a.geo.pieces[pc].group = id
  a.geo.bump()

proc ungroupSelection*(a: App) =
  ## Ctrl+Shift+G: the selected groups' contents go up a level; they stay selected.
  let (units, _) = a.selectedUnits
  if units.len == 0: return
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  var changed = false
  for u in units:
    let i = a.groupAt(u)
    if i < 0: continue
    let parent = a.groups[i].parent
    let objs = a.groups[i].objs
    for o in objs: a.addToGroup(o, parent)
    for g in a.groups.mitems:
      if g.parent == u: g.parent = parent
    if a.geo != nil:
      for p in a.geo.pieces.mitems:
        if p.group == u:
          p.group = parent
          changed = true
    a.groups.delete a.groupAt(u)
  if changed: a.geo.bump()
  a.push a.groupCmd("Ungroup", geoBefore)
  a.say &"Ungrouped {units.len} group(s)"

proc renameSelectedGroups*(a: App, name: string) =
  let (units, _) = a.selectedUnits
  if units.len == 0: return
  for u in units: a.groups[a.groupAt(u)].name = name
  a.push Cmd(label: (if units.len == 1: "Rename Group" else: "Rename Groups"), kind: ckEdit)

proc renameGroup*(a: App, gid: int32, name: string) =
  a.groups[a.groupAt(gid)].name = name
  a.push Cmd(label: "Rename Group", kind: ckEdit)

proc setGroupSpin*(a: App, gid: int32, seconds: float32) =
  a.groups[a.groupAt(gid)].spin = seconds
  a.push Cmd(label: "Group Spin", kind: ckEdit)

proc canLinkedDuplicate*(a: App): bool =
  let (units, loose) = a.selectedUnits
  units.len == 1 and not loose and a.selFaces.len == 0

proc copySelectedGroups(a: App, offset: Vec3, linked: bool): Table[int32, int32] =
  ## Duplicate: the selected closed groups and the groups inside them get
  ## copies (linked: in the same link sets). Old id -> new id.
  let (units, _) = a.selectedUnits
  if units.len == 0: return
  var copied: HashSet[int32]
  for u in units:
    for id in a.subtree(u): copied.incl id
  var id = a.newGroupId
  for g in a.groups:
    if g.id in copied:
      result[g.id] = id
      inc id
  let move = affineOf(proc(p: Vec3): Vec3 = p + offset)
  var made: seq[Group]
  var links: Table[string, string]   # unlinked copies: one new link per old one
  for g in a.groups:
    if g.id notin copied: continue
    let link = if linked: g.link else: links.mgetOrPut(g.link, a.newLink & "-" & $made.len)
    made.add Group(id: result[g.id], name: g.name, parent: result.getOrDefault(g.parent, g.parent),
                   link: link, xform: move * g.xform)
  a.groups.add made

proc selectLinkedGroups*(a: App) =
  ## Every group linked to a selected one (that can be selected as a whole).
  let (units, _) = a.selectedUnits
  var links: HashSet[string]
  for u in units: links.incl a.groups[a.groupAt(u)].link
  for g in a.groups:
    if g.link in links and a.unitOf(g.id) == g.id and not a.groupLocked(g.parent):
      a.selectGroup(g.id)

proc canSelectLinkedGroups*(a: App): bool =
  let (units, _) = a.selectedUnits
  for u in units:
    let link = a.groups[a.groupAt(u)].link
    for g in a.groups:
      if g.id != u and g.link == link: return true

proc canSeparateLinkedGroups*(a: App): bool =
  ## A selected group linked to one that isn't selected.
  let (units, _) = a.selectedUnits
  let sel = toHashSet(units)
  for u in units:
    let link = a.groups[a.groupAt(u)].link
    for g in a.groups:
      if g.link == link and g.id notin sel: return true

proc separateLinkedGroups*(a: App) =
  ## The selected groups leave their link sets; selected groups of one set stay
  ## linked to each other (TrenchBroom's separateSelectedLinkedGroups).
  let (units, _) = a.selectedUnits
  let sel = toHashSet(units)
  var byLink: Table[string, seq[int32]]
  for u in units: byLink.mgetOrPut(a.groups[a.groupAt(u)].link, @[]).add u
  var n = 0
  for link, us in byLink:
    var all = 0
    for g in a.groups:
      if g.link == link: inc all
    if all == us.len: continue
    var remap: Table[string, string]
    for u in us:
      for id in a.subtree(u):
        let i = a.groupAt(id)
        if not remap.hasKey(a.groups[i].link): remap[a.groups[i].link] = a.newLink & "-" & $remap.len
        a.groups[i].link = remap[a.groups[i].link]
    n += us.len
  discard sel
  if n > 0:
    a.push Cmd(label: "Separate Linked Groups", kind: ckEdit)
    a.say &"Separated {n} group(s) from their linked copies"

proc linkedCount*(a: App, gid: int32): int =
  let i = a.groupAt(gid)
  if i < 0: return 0
  for g in a.groups:
    if g.link == a.groups[i].link: inc result

proc unlinkFaceGroups*(a: App, g: Geometry, faces: seq[int]): int =
  ## Before an edit that should stay in its own copy (a face cut): every
  ## linked group the faces' pieces sit in, up to the outermost, leaves its link
  ## set, so the sync has nothing to copy. Groups inside it that the faces
  ## aren't in stay linked. The number of groups separated.
  if g == nil: return
  var chain: HashSet[int32]
  for fi in faces:
    if fi < 0 or fi >= g.faces.len: continue
    let pc = g.faces[fi].piece
    if pc < 0 or pc >= g.pieces.len: continue
    var id = g.pieces[pc].group
    var guard = 0
    while id != 0 and guard < 1000:
      let i = a.groupAt(id)
      if i < 0: break
      chain.incl id
      id = a.groups[i].parent
      inc guard
  for id in chain:
    if a.linkedCount(id) > 1:
      a.groups[a.groupAt(id)].link = a.newLink
      inc result

proc selectionIsLinked*(a: App): bool =
  ## Just one linked group selected: Ctrl+drag copies it as another linked duplicate.
  if not a.canLinkedDuplicate: return false
  let (units, _) = a.selectedUnits
  a.linkedCount(units[0]) > 1

proc affectedLinks(a: App, units: seq[int32], t: GroupTree): HashSet[string] =
  if units.len == 0: return
  var n: CountTable[string]
  for g in a.groups: n.inc g.link
  for u in units:
    for id in t.subtree(u):
      let link = a.groups[t.at[id]].link
      if n[link] > 1: result.incl link

proc affectedLinks*(a: App): HashSet[string] =
  ## Link sets an edit of the selection reaches: those of the selected groups
  ## and of the groups inside them, when they have other members.
  a.affectedLinks(a.selectedUnits[0], a.groupTree)

proc linkedOutlines*(a: App): seq[int32] =
  ## Groups the selection's links reach, minus the selected groups and the
  ## groups inside them (the views dash their boxes).
  let units = a.selectedUnits[0]
  let t = a.groupTree
  let links = a.affectedLinks(units, t)
  if links.len == 0: return
  var inSel: HashSet[int32]
  for u in units: inSel.incl t.subtree(u)
  for g in a.groups:
    if g.link in links and g.id notin inSel: result.add g.id

proc openGroup*(a: App, gid: int32) =
  ## Double-click: edit inside the group; the rest is locked until it closes.
  if a.groupAt(gid) < 0: return
  a.clearSelection()
  a.openGroups.add gid
  a.refreshOpenSet()
  a.say "Opened group " & a.groupName(gid)

proc closeGroup*(a: App) =
  if a.openGroups.len == 0: return
  let gid = a.openGroups.pop
  a.clearSelection()
  a.refreshOpenSet()
  a.say "Closed group " & a.groupName(gid)

proc openTo*(a: App, gid: int32): bool =
  ## Makes exactly gid and the groups around it open (0 = none), so what is
  ## directly in gid can be selected by itself. True if that changed anything
  ## (the selection is cleared then, as opening and closing do).
  var path: seq[int32]
  var g = gid
  while g != 0 and a.groupAt(g) >= 0 and path.len < 1000:
    path.insert(g, 0)
    g = a.groups[a.groupAt(g)].parent
  if path == a.openGroups: return false
  a.clearSelection()
  a.openGroups = path
  a.refreshOpenSet()
  a.say(if gid != 0: "Opened group " & a.groupName(gid) else: "Closed all groups")
  true

proc canRemoveFromGroup*(a: App): bool =
  a.openGroups.len > 0 and (a.selection.len > 0 or a.selPieces.len > 0)

proc moveSelectionToGroup(a: App, target: int32, label: string) =
  ## Reparents what is selected (whole closed groups, or things themselves).
  let (units, _) = a.selectedUnits
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  for u in units:
    if u != target and not a.inside(target, u): a.groups[a.groupAt(u)].parent = target
  for o in a.selection:
    if a.unitOf(a.objGroup(o)) == 0: a.addToGroup(o, target)
  var changed = false
  let world = a.worldPieceSet
  for pc in a.selPieces:
    if pc < world.len and world[pc] and a.unitOf(a.geo.pieces[pc].group) == 0:
      a.geo.pieces[pc].group = target
      changed = true
  if changed: a.geo.bump()
  a.push a.groupCmd(label, geoBefore)

proc removeSelectionFromGroup*(a: App) =
  ## TrenchBroom's Remove Objects from Group: out of every group, all closed.
  if not a.canRemoveFromGroup: return
  let objs = a.selection
  let pieces = a.selPieces
  let name = a.groupName(a.openGroups[^1])
  a.moveSelectionToGroup(0, "Remove Objects from Group")
  a.openGroups.setLen 0
  a.refreshOpenSet()
  for o in objs: o.selected = o in a.objects
  a.selPieces = pieces
  a.say "Removed the selection from group " & name

proc addSelectionToGroup*(a: App, gid: int32, join = false) =
  ## TrenchBroom's Add Objects to Group (the group under the right click);
  ## join: the selection held nothing grouped (the menu's Join to group).
  if a.groupAt(gid) < 0: return
  a.moveSelectionToGroup(gid, if join: "Join Group" else: "Add Objects to Group")
  a.clearSelection()
  a.selectGroup(gid)
  a.say (if join: "Joined the selection to group " else: "Added the selection to group ") & a.groupName(gid)

proc joinTarget*(a: App): int32 =
  ## The group the selection's loose things can join: the selection holds
  ## exactly one closed group and things outside every closed group (0 if not).
  let (units, loose) = a.selectedUnits
  if units.len == 1 and loose: units[0] else: 0'i32

proc joinSelectedGroup*(a: App) =
  ## Groups > Join selection to group: the loose things selected become
  ## members of the one group selected with them (Join to group, the group
  ## taken from the selection rather than from under the right click).
  let gid = a.joinTarget
  if gid != 0: a.addSelectionToGroup(gid, join = true)

proc mergeSelectedGroups*(a: App, into: int32) =
  ## TrenchBroom's Merge Groups: the other selected groups' contents go into one.
  let (units, _) = a.selectedUnits
  if units.len < 2 or into notin units: return
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  var changed = false
  for u in units:
    if u == into: continue
    let objs = a.groups[a.groupAt(u)].objs
    for o in objs: a.addToGroup(o, into)
    for g in a.groups.mitems:
      if g.parent == u: g.parent = into
    if a.geo != nil:
      for p in a.geo.pieces.mitems:
        if p.group == u:
          p.group = into
          changed = true
    a.groups.delete a.groupAt(u)
  if changed: a.geo.bump()
  a.push a.groupCmd("Merge Groups", geoBefore)
  a.selectGroup(into)

proc canDropIntoGroup*(a: App, units: openArray[int32], target: int32): bool =
  ## Whether the groups in units can go into group target: not into one of them
  ## or a group inside one.
  for u in units:
    if target != 0 and a.inside(target, u): return false
  true

proc dropIntoGroup*(a: App, units: openArray[int32], objs: openArray[LevelObject],
                    pieces: openArray[int32], target: int32): bool =
  ## The Map panel's drag and drop: the groups in units go into group target
  ## (0: into none), with what they hold, and the objects and pieces become its
  ## direct members, whether or not a group is open. Then the open groups are
  ## the target and those around it, as a click on a row there opens them, so
  ## what was dragged in can stay selected. No undo step: pushRegroup makes it.
  ## False when nothing changed.
  if target != 0 and a.groupAt(target) < 0: return false
  if not a.canDropIntoGroup(units, target): return false
  for u in units:
    let i = a.groupAt(u)
    if i >= 0 and a.groups[i].parent != target:
      a.groups[i].parent = target
      result = true
  for o in objs:
    if a.objGroup(o) != target:
      a.addToGroup(o, target)
      result = true
  if a.geo != nil and pieces.len > 0:
    var changed = false
    let world = a.worldPieceSet
    for pc in pieces:
      if pc >= 0 and pc < world.len and world[pc] and a.geo.pieces[pc].group != target:
        a.geo.pieces[pc].group = target
        changed = true
    if changed:
      a.geo.bump()
      result = true
  if not result: return
  var path: seq[int32]
  var g = target
  while g != 0 and a.groupAt(g) >= 0 and path.len < 1000:
    path.insert(g, 0)
    g = a.groups[a.groupAt(g)].parent
  a.openGroups = path
  a.refreshOpenSet()

proc pushRegroup*(a: App, label: string, geoBefore: Geometry, visBefore: VisState) =
  ## One undo step for a Map panel drop that changed groups (dropIntoGroup),
  ## collections too if it moved things between them.
  var c = a.groupCmd(label, geoBefore)
  let after = a.visState
  if not sameVis(visBefore, after):
    c.extra.add Cmd(label: label, kind: ckVisibility, visBefore: visBefore, visAfter: after)
  a.push c

proc groupPoints(a: App, gid: int32, ix: GroupIndex): seq[Vec3] =
  ## Where a group's contents are, in the order replaceContents copies them:
  ## object positions, then the corners of its level geometry.
  let set = a.subtree(gid)
  for o in a.objects:
    if ix.objGroup.getOrDefault(o, 0) in set and ix.objGroup.getOrDefault(o, 0) != 0: result.add o.pos
  for pc in 0 ..< ix.world.len:
    let pg = a.geo.pieces[pc].group
    if not ix.world[pc] or pg == 0 or pg notin set: continue
    for fi in ix.byPiece[pc]:
      if a.geo.faces[fi].objectId == -1:
        for v in a.geo.faces[fi].verts: result.add a.geo.points[v]

proc fitAffine(src, dst: seq[Vec3]): (bool, Affine) =
  ## A move / turn / flip / even scale taking the corners src onto dst, as
  ## sets (edits reorder faces): both sets' centers, then three corners of src
  ## matched to corners of dst at the same distances.
  proc key(p: Vec3): (int, int, int) = (int(round(p.x * 20)), int(round(p.y * 20)), int(round(p.z * 20)))
  proc unique(q: seq[Vec3]): seq[Vec3] =
    var seen: HashSet[(int, int, int)]
    for p in q:
      if not seen.containsOrIncl(p.key): result.add p
  let s = unique(src)
  let d = unique(dst)
  if s.len != d.len or s.len == 0: return
  var cs, cd = vec3(0, 0, 0)
  for p in s: cs += p
  for p in d: cd += p
  cs /= s.len.float32
  cd /= d.len.float32
  var rs, rd = 0'f32
  for p in s: rs += (p - cs).lengthSq
  for p in d: rd += (p - cd).lengthSq
  if rs < 1e-6: return
  let scale = sqrt(rd / rs)
  var dset: HashSet[(int, int, int)]
  for p in d: dset.incl p.key
  # Three corners of src spanning the most room around its center.
  var k1, k2, k3 = 0
  for i, p in s:
    if (p - cs).length > (s[k1] - cs).length: k1 = i
  let e1 = s[k1] - cs
  for i, p in s:
    if e1.cross(p - cs).length > e1.cross(s[k2] - cs).length: k2 = i
  let n = e1.cross(s[k2] - cs)
  if e1.length < 1e-3 or n.length < 1e-3: return
  for i, p in s:
    if abs(n.dot(p - cs)) > abs(n.dot(s[k3] - cs)): k3 = i
  let flat = abs(n.normalize.dot(s[k3] - cs)) < 0.05
  let tol = 0.05'f32 * max(scale, 1)
  proc near(i: int): seq[Vec3] =
    let r = (s[i] - cs).length * scale
    for q in d:
      if abs((q - cd).length - r) < tol: result.add q
  let (c1, c2) = (near(k1), near(k2))
  let c3 = if flat: @[vec3(0, 0, 0)] else: near(k3)
  let sm = Affine(m: [e1, s[k2] - cs, (if flat: n.normalize * e1.length else: s[k3] - cs)], t: cs)
  if abs(sm.det) < 1e-6: return
  let si = sm.inverse
  let d12 = (s[k1] - s[k2]).length * scale
  var tries = 0
  for b1 in c1:
    for b2 in c2:
      if abs((b1 - b2).length - d12) > tol * 2: continue
      for b3 in c3:
        inc tries
        if tries > 200_000: return
        let f1 = b1 - cd
        let f2 = b2 - cd
        let f3 = if flat: f1.cross(f2).normalize * f1.length else: b3 - cd
        for mirror in (if flat: @[1'f32, -1] else: @[1'f32]):
          let x = Affine(m: [f1, f2, f3 * mirror], t: cd) * si
          var ok = true
          for p in s:
            if x.apply(p).key notin dset:
              ok = false
              break
          if ok: return (true, x)

proc repairXforms(a: App) =
  ## A linked group whose xform got lost (all zeros: an old drag that set
  ## none) gets it back by fitting its contents onto a linked copy's; left as
  ## it was, every sync would squash its copy into a point.
  var bad: seq[int]
  for i, g in a.groups:
    if abs(g.xform.det) < 1e-6: bad.add i
  if bad.len == 0: return
  let ix = a.groupIndex
  var fixed = 0
  for i in bad:
    for g in a.groups:
      if g.id == a.groups[i].id or g.link != a.groups[i].link or abs(g.xform.det) < 1e-6: continue
      let (ok, x) = fitAffine(a.groupPoints(g.id, ix), a.groupPoints(a.groups[i].id, ix))
      if ok:
        a.groups[i].xform = x * g.xform
        inc fixed
        break
    if abs(a.groups[i].xform.det) < 1e-6 and a.linkedCount(a.groups[i].id) == 1:
      a.groups[i].xform = identityAffine()   # unlinked: nothing to place it by
      inc fixed
  if fixed < bad.len: a.say(&"Groups: {bad.len - fixed} linked group(s) have a broken placement", warning = true)

# --- saving -------------------------------------------------------------------------------------

proc loadGroups(a: App) =
  ## <project>/groups.json: the group table and which objects are in which
  ## group (by type and id; pieces keep their group in geometry.json).
  a.groups.setLen 0
  a.openGroups.setLen 0
  let path = a.proj.dir / GroupsFile
  if fileExists(path):
    try:
      let j = parseFile(path)
      for gj in j{"groups"}.getElems:
        a.groups.add Group(id: gj{"id"}.getInt.int32, name: gj{"name"}.getStr,
                           parent: gj{"parent"}.getInt.int32, link: gj{"link"}.getStr,
                           spin: gj{"spin"}.getFloat.float32,
                           xform: if gj.hasKey("xform"): affineFrom(gj["xform"]) else: identityAffine())
      var byKey: Table[string, LevelObject]
      for o in a.objects: byKey[o.tag & ":" & $o.id] = o
      for e in j{"objects"}.getElems:
        let k = e.getElems
        if k.len != 3: continue
        let o = byKey.getOrDefault(k[0].getStr & ":" & $k[1].getInt)
        if o != nil:
          let i = a.groupAt(k[2].getInt.int32)
          if i >= 0: a.groups[i].objs.add o
    except CatchableError as e:
      a.say("Could not read groups: " & e.msg, true)
  if a.geo != nil: a.repairXforms()
  a.groupsRecorded = a.groups
  a.refreshOpenSet()
  a.storeLinkSigs()

proc saveGroups(a: App, dir: string) =
  let path = dir / GroupsFile
  if a.groups.len == 0:
    if fileExists(path): removeFile(path)
    return
  var gs = newJArray()
  var objs = newJArray()
  var live: HashSet[LevelObject]
  for o in a.objects: live.incl o
  for g in a.groups:
    var gj = %*{"id": g.id, "name": g.name, "parent": g.parent, "link": g.link, "xform": affineJson(g.xform)}
    if g.spin != 0: gj["spin"] = %g.spin
    gs.add gj
    for o in g.objs:
      if o in live: objs.add %*[o.tag, o.id, g.id]
  try:
    writeFile(path, pretty(%*{"version": 1, "groups": gs, "objects": objs}))
  except CatchableError as e:
    a.say("Could not save groups: " & e.msg, true)

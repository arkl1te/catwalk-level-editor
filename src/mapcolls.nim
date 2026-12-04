## The Map panel's collections (Blender's outliner collections): named, nested
## folders that sort the level's objects and pieces, whatever their type. They
## only sort: a collection's eye or lock hides or locks what's in it (each
## member's own flag), so Build leaves out the same things as ever. Members
## carry their collection (LevelObject.coll; Piece.coll, kept in geometry.json);
## the table and the objects' membership are in <project>/collections.json.
## Every change is a visibility undo step (pushVisibility).
##
## Also the Map panel's own selection of what the views can't select (hidden
## or locked things): mapExtra and mapExtraPieces.
##
## Included by appstate.nim.

const CollectionsFile = "collections.json"

proc collAt*(a: App, id: int32): int =
  ## Index of collection id in a.colls, or -1.
  if id == 0: return -1
  for i, c in a.colls:
    if c.id == id: return i
  -1

proc collName*(a: App, id: int32): string =
  let i = a.collAt(id)
  if i >= 0: a.colls[i].name else: ""

proc collParent*(a: App, id: int32): int32 =
  let i = a.collAt(id)
  if i >= 0: a.colls[i].parent else: 0

proc collInside*(a: App, id, anc: int32): bool =
  ## Whether collection id is anc or inside it.
  var c = id
  var guard = 0
  while c != 0 and guard < 1000:
    if c == anc: return true
    c = a.collParent(c)
    inc guard

proc collChildren*(a: App, id: int32): seq[int32] =
  ## The collections directly in id (0: the top level), in the panel's order.
  for c in a.colls:
    if c.parent == id: result.add c.id

proc collSubtree*(a: App, id: int32): HashSet[int32] =
  ## id and every collection inside it.
  result.incl id
  var grew = true
  while grew:
    grew = false
    for c in a.colls:
      if c.parent in result and c.id notin result:
        result.incl c.id
        grew = true

proc collMembers*(a: App, id: int32): (seq[LevelObject], seq[int32]) =
  ## The objects and pieces in collection id, collections inside it included.
  let set = a.collSubtree(id)
  for o in a.objects:
    if o.coll != 0 and o.coll in set: result[0].add o
  if a.geo != nil:
    for i, p in a.geo.pieces:
      if p.coll != 0 and p.coll in set: result[1].add i.int32

proc newCollName*(a: App): string =
  ## "Collection", then "Collection 2", "Collection 3"... whichever is free.
  var n = 1
  while true:
    let name = if n == 1: "Collection" else: "Collection " & $n
    if a.colls.allIt(it.name != name): return name
    inc n

proc addCollection*(a: App, parent: int32, name = ""): int32 =
  ## A new empty collection, last in parent (0: the top level). No undo step
  ## of its own: the caller pushes one.
  result = 1
  for c in a.colls: result = max(result, c.id + 1)
  a.colls.add MapColl(id: result, name: if name.len > 0: name else: a.newCollName,
                      parent: if a.collAt(parent) >= 0: parent else: 0)

proc putInCollection*(a: App, objs: openArray[LevelObject], pieces: openArray[int32], id: int32) =
  ## Moves objects and pieces into collection id (0: out of every collection).
  for o in objs: o.coll = id
  if a.geo != nil and pieces.len > 0:
    for pc in pieces:
      if pc >= 0 and pc < a.geo.pieces.len: a.geo.pieces[pc].coll = id
    a.geo.bump()

proc deleteCollection*(a: App, id: int32) =
  ## Removes collection id. What it held goes to its parent, as Blender's
  ## Delete does: nothing in the level goes with it.
  let i = a.collAt(id)
  if i < 0: return
  let up = a.colls[i].parent
  for c in a.colls.mitems:
    if c.parent == id: c.parent = up
  for o in a.objects:
    if o.coll == id: o.coll = up
  if a.geo != nil:
    var changed = false
    for p in a.geo.pieces.mitems:
      if p.coll == id:
        p.coll = up
        changed = true
    if changed: a.geo.bump()
  a.colls.delete(a.collAt(id))
  a.collsPicked.excl id
  if a.collRename == id: a.collRename = 0

proc moveCollection*(a: App, id, parent: int32, before = 0'i32, after = 0'i32): bool =
  ## Puts collection id into parent (0: the top level): last there, or right
  ## before or after a collection in it. False when that's inside id itself.
  let i = a.collAt(id)
  if i < 0 or (parent != 0 and a.collInside(parent, id)): return false
  var c = a.colls[i]
  c.parent = parent
  a.colls.delete(i)
  var at = a.colls.len
  if before != 0 and a.collAt(before) >= 0: at = a.collAt(before)
  elif after != 0 and a.collAt(after) >= 0: at = a.collAt(after) + 1
  a.colls.insert(c, at)
  true

# --- the Map panel's selection of what the views can't select -----------------------------------

proc pieceSelectable*(a: App, pc: int32): bool =
  ## Whether the views can select piece pc (not hidden, not locked).
  a.geometryEditable and pc >= 0 and pc < a.geo.pieces.len and not a.geo.pieces[pc].hidden and
    not a.pieceLocked(pc)

proc settleMapSelection*(a: App) =
  ## After hiding, showing, locking or unlocking: what the views can no longer
  ## select stays selected on the Map panel only, and what they can again
  ## goes back into the selection.
  for o in a.objects:
    if o.selected and not a.pickable(o):
      o.selected = false
      a.mapExtra.incl o
    elif o in a.mapExtra and a.pickable(o):
      o.selected = true
      a.mapExtra.excl o
  if a.geo == nil:
    a.mapExtraPieces.clear()
    return
  for pc in toSeq(a.selPieces):
    if not a.pieceSelectable(pc):
      a.selPieces.excl pc
      if pc >= 0 and pc < a.geo.pieces.len: a.mapExtraPieces.incl pc
  for pc in toSeq(a.mapExtraPieces):
    if pc < 0 or pc >= a.geo.pieces.len: a.mapExtraPieces.excl pc
    elif a.pieceSelectable(pc):
      a.mapExtraPieces.excl pc
      a.selPieces.incl pc

proc pruneMapSelection*(a: App) =
  ## Drops what's gone from the Map panel's own selection (deleted objects,
  ## pieces, collections).
  if a.mapExtra.len > 0:
    var live: HashSet[LevelObject]
    for o in a.objects: live.incl o
    for o in toSeq(a.mapExtra):
      if o notin live or o.selected: a.mapExtra.excl o
  if a.mapExtraPieces.len > 0:
    let n = if a.geo == nil: 0 else: a.geo.pieces.len
    for pc in toSeq(a.mapExtraPieces):
      if pc >= n or pc in a.selPieces: a.mapExtraPieces.excl pc
  for c in toSeq(a.collsPicked):
    if a.collAt(c) < 0: a.collsPicked.excl c
  if a.collRename != 0 and a.collAt(a.collRename) < 0: a.collRename = 0

# --- saving -------------------------------------------------------------------------------------

proc loadCollections(a: App) =
  ## <project>/collections.json: the collection table and which objects are
  ## in which (by type and id; pieces keep theirs in geometry.json).
  a.colls.setLen 0
  a.collsPicked.clear()
  a.mapExtra.clear()
  a.mapExtraPieces.clear()
  a.collRename = 0
  for o in a.objects: o.coll = 0
  let path = a.proj.dir / CollectionsFile
  if fileExists(path):
    try:
      let j = parseFile(path)
      for cj in j{"collections"}.getElems:
        a.colls.add MapColl(id: cj{"id"}.getInt.int32, name: cj{"name"}.getStr,
                            parent: cj{"parent"}.getInt.int32)
      var byKey: Table[string, LevelObject]
      for o in a.objects: byKey[o.tag & ":" & $o.id] = o
      for e in j{"objects"}.getElems:
        let k = e.getElems
        if k.len != 3: continue
        let o = byKey.getOrDefault(k[0].getStr & ":" & $k[1].getInt)
        if o != nil: o.coll = k[2].getInt.int32
    except CatchableError as e:
      a.say("Could not read collections: " & e.msg, true)
  # A member of a collection that isn't there (an edited file) goes loose; a
  # collection whose parent isn't there, or that loops, to the top level.
  var ids: HashSet[int32]
  for c in a.colls: ids.incl c.id
  for i in 0 ..< a.colls.len:
    let c = a.colls[i]
    if c.parent notin ids or a.collInside(c.parent, c.id): a.colls[i].parent = 0
  for o in a.objects:
    if o.coll notin ids: o.coll = 0
  if a.geo != nil:
    for p in a.geo.pieces.mitems:
      if p.coll != 0 and p.coll notin ids: p.coll = 0

proc saveCollections(a: App, dir: string): bool =
  ## Writes collections.json, or removes it when there are none. True when
  ## that changed the file.
  let path = dir / CollectionsFile
  if a.colls.len == 0:
    if not fileExists(path): return false
    try:
      removeFile(path)
      return true
    except CatchableError as e: a.say("Could not remove " & path & ": " & e.msg, true)
    return false
  var cs = newJArray()
  for c in a.colls: cs.add %*{"id": c.id, "name": c.name, "parent": c.parent}
  var objs = newJArray()
  for o in a.objects:
    if o.coll != 0: objs.add %*[o.tag, o.id, o.coll]
  let text = pretty(%*{"version": 1, "collections": cs, "objects": objs})
  try:
    if fileExists(path) and readFile(path) == text: return false
    writeFile(path, text)
    true
  except CatchableError as e:
    a.say("Could not save collections: " & e.msg, true)
    false

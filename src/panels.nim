## Everything around the map views, laid out like TrenchBroom: menu bar,
## toolbar, tool options strip, the inspector (Map / Entity / Face tabs with the
## entity and texture browsers), the Console / Issues panel, the status bar, the
## welcome screen and the settings dialog.

import std/[os, osproc, strutils, strformat, math, tables, sets, algorithm, times, sequtils, xmltree, xmlparser, hashes]
import silky, vmath, bumpy, pixie
import theme, ui, dialogs, icons, music, sky, menutree, colorpick, mcp, pictures, skyconvert, skyfit, tga
import crashlog, shellopen, credits, lowpoly, splitmodel, resizemodel, inwardfaces
import particleevents, levelobjects, project, jobs, camera, render, geometry, geomops, objtemplates, appstate, viewtools,
  presets, library, thumbs, fieldchoices, fieldtypes, classes, files, soundscene, particlesim, ambients,
  modelimport, importedmodels, tbmap, texanim, texfilter
import spinextrude, textmatch
from std/unicode import runeLen, runeSubStr

var wantCursor*: CursorKind   ## The mouse cursor this frame asks for (applyCursor).

const
  ToolbarHeight* = 38'f32
  RowH = 22'f32

proc duplicateAmbient(a: App, source: string, pick: proc(v: string) = nil)
proc editAmbient(a: App, name: string)
proc openAeMapImport*(a: App)

# --- small widgets ------------------------------------------------------------------------

proc sectionTitle(ui: Ui, r: Rect, title: string) =
  ui.rect(r, colPanelRaised)
  ui.rect(rect(r.x, r.y + r.h - 1, r.w, 1), colBorder)
  ui.text(title, vec2(r.x + 8, r.y + (r.h - 18) / 2), colText, FontSmall)

proc foldArrow(ui: Ui, open: bool, center: Vec2) =
  ## The arrow of everything in the panels that folds.
  ui.icon(if open: "foldopen16" else: "foldshut16", center, colText)

proc foldTitle(ui: Ui, id: string, r: Rect, title: string, open: bool): bool =
  ## A sectionTitle that folds what's under it: true when clicked or activated.
  let focused = ui.tabStop(id, r)
  let hov = ui.hover(r)
  ui.sectionTitle(r, "")
  if hov: ui.rect(rect(r.x, r.y, r.w, r.h - 1), colHover)
  ui.foldArrow(open, vec2(r.x + 10, r.y + r.h / 2))
  ui.text(title, vec2(r.x + 22, r.y + (r.h - 18) / 2), colText, FontSmall)
  if hov and ui.pressed():
    ui.consumeClick()
    result = true
  if focused:
    ui.cursorRing(r)
    if ui.navActivate(id): result = true

proc tabs[T: enum](ui: Ui, id: string, r: Rect, value: var T) =
  ## One Tab stop; Left/Right switch tabs while it has keyboard focus.
  let focused = ui.tabStop(id, r)
  if ui.navKey(id, KeyLeft): value = (if value == T.low: T.high else: pred(value))
  if ui.navKey(id, KeyRight): value = (if value == T.high: T.low else: succ(value))
  var x = r.x + 6
  for t in T:
    let label = $t
    let w = ui.textSize(label).x + 20
    let tr = rect(x, r.y, w, r.h)
    let sel = value == t
    if ui.hover(tr) and ui.pressed():
      value = t
      ui.navId = id
      ui.consumeClick()
    ui.textIn(label, tr, if sel: colText else: colTextDim, h = CenterAlign)
    if sel: ui.rect(rect(tr.x + 4, tr.y + tr.h - 2, tr.w - 8, 2), colAccent)
    if sel and focused: ui.cursorRing(rect(tr.x + 1, tr.y + 2, tr.w - 2, tr.h - 4))
    x += w
  ui.rect(rect(r.x, r.y + r.h - 1, r.w, 1), colBorder)

proc dropdown(a: App, id: string, r: Rect, label: string, items: seq[string], clickFocus = true,
              font = FontMain, compact = false): int =
  ## A button that opens a list; returns the picked index (or -1). With
  ## keyboard focus Space, Enter or Down opens it; then Up/Down pick a row,
  ## Space/Enter take it and Esc or Tab close it. clickFocus as textButton's.
  ## compact: less room around the label, none for the arrow under 48 wide (the tool bar's grid).
  result = -1
  let ui = a.ui
  var open = a.openDropdown == id
  let hov = ui.hover(r)
  let focused = ui.tabStop(id, r)
  ui.rect(r, if open: colPressed elif hov: colHover else: colPanel)
  ui.border(r, colBorder)
  let arrow = not compact or r.w >= 48   # a compact one too narrow for it: the label alone, centered
  let (lx, lw) = if not compact: (8'f32, r.w - 28) elif arrow: (5'f32, r.w - 21) else: (2'f32, r.w - 4)
  ui.textIn(ui.ellipsize(label, lw, font), rect(r.x + lx, r.y, lw, r.h), colText, font,
            h = (if arrow: LeftAlign else: CenterAlign))
  if arrow: ui.icon("expand16", vec2(r.x + r.w - (if compact: 9 else: 12), r.y + r.h / 2), colTextDim)
  if focused: ui.focusRing(r)
  if hov and ui.pressed():
    a.openDropdown = if open: "" else: id
    a.dropdownHi = -1
    if clickFocus: ui.navId = id
    ui.consumeClick()
    return
  if focused and items.len > 0:
    if not open:
      if ui.navActivate(id) or ui.navKey(id, KeyDown):
        a.openDropdown = id
        a.dropdownHi = max(0, items.find(label))
        open = true
    else:
      if ui.navKey(id, KeyDown): a.dropdownHi = min(items.high, a.dropdownHi + 1)
      if ui.navKey(id, KeyUp): a.dropdownHi = max(0, a.dropdownHi - 1)
      if ui.navKey(id, KeyHome): a.dropdownHi = 0
      if ui.navKey(id, KeyEnd): a.dropdownHi = items.high
      if ui.navActivate(id) and a.dropdownHi in 0 .. items.high:
        result = a.dropdownHi
        a.openDropdown = ""
        return
      if ui.navKey(id, KeyEscape) or ui.window.buttonPressed[KeyTab]:
        a.openDropdown = ""
        return
  if not open: return
  # Long lists wrap into columns so the whole list stays on screen.
  let maxRows = max(1, int((ui.size.y - 24) / 24))
  let cols = (items.len + maxRows - 1) div maxRows
  let rows = (items.len + cols - 1) div cols
  var colW = max(r.w, 160)
  for it in items: colW = max(colW, ui.textSize(it).x + 36)
  let h = rows.float32 * 24 + 8
  var box = rect(r.x, r.y + r.h + 2, colW * cols.float32, h)
  if box.y + box.h > ui.size.y:
    box.y = if r.y - h - 2 >= 0: r.y - h - 2 else: max(0'f32, ui.size.y - h - 8)
  if box.x + box.w > ui.size.x: box.x = max(0'f32, ui.size.x - box.w - 8)
  ui.sk.pushLayer(PopupsLayer)
  ui.sk.pushRawClipRect(rect(0, 0, ui.size.x, ui.size.y))   # It may reach past its panel.
  ui.rect(rect(box.x + 3, box.y + 3, box.w, box.h), colShadow)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  for i, it in items:
    let ir = rect(box.x + 4 + (i div rows).float32 * colW, box.y + 4 + (i mod rows).float32 * 24,
                  colW - 8, 24)
    if i == a.dropdownHi: ui.rect(ir, colAccentDim)
    elif ui.mouse.inside(ir): ui.rect(ir, colHover)
    ui.textIn(it, rect(ir.x + 8, ir.y, ir.w - 8, ir.h), colText)
    if ui.mouse.inside(ir) and ui.window.buttonPressed[MouseLeft]:
      result = i
      if clickFocus: ui.navId = id
  ui.sk.popClipRect()
  ui.sk.popLayer()
  if ui.window.buttonPressed[MouseLeft]:
    a.openDropdown = ""
    ui.consumeClick()
  elif (ui.window.buttonPressed[MouseRight] or ui.window.buttonPressed[MouseMiddle]) and
       not ui.mouse.inside(box):
    # Closes the list and goes on to what's under it, so a held button moves
    # the camera straight away.
    a.openDropdown = ""
    return
  ui.captured = true

proc matchesFilter(filter, name, value: string): bool =
  ## Every word of filter is in the field's name or value, ignoring case.
  let words = strutils.splitWhitespace(filter.toLowerAscii)
  if words.len == 0: return true
  let hay = (name & " " & value).toLowerAscii
  words.allIt(it in hay)

proc evalField(old, typed: string): string =
  ## Number fields accept arithmetic ("64*3", "-16+8"), like Majestic.
  try:
    discard parseFloat(old.strip)
  except ValueError:
    return typed
  let t = typed.strip
  if t.len == 0: return typed
  try:
    discard parseFloat(t)
    return t
  except ValueError: discard
  try:
    var r = formatFloat(evalMath(t), ffDecimal, 4)
    r.trimZeros()
    r
  except CatchableError: typed

# --- property rows ------------------------------------------------------------------

const KeyShare = 0.42'f32   ## Properties rows: the name column's share of the width.

const NestW = 10'f32   ## A heading's rows: how far in they move, a level (as the Classes page's fields).

var
  propDepth = 0          ## Properties: the headings open around the rows being drawn (propHeading).
  propSearching = false  ## Properties' search has text: every heading shows open and doesn't fold.
  propFoldNext: tuple[key: string, fold, all: bool]   ## A heading clicked: folded once the page is drawn.
  propHeads: HashSet[string]   ## Every heading drawn: Shift+click folds the ones under it too.

proc propIndent(): float32 = propDepth.float32 * NestW

proc propName(a: App, name: string, x, y, w: float32, tip = ""): Rect =
  ## A property row's name, in the left column (in under the headings it's in);
  ## returns its value's rect, where it is whatever the headings.
  let ui = a.ui
  let kw = w * KeyShare
  let ind = propIndent()
  let lr = rect(x + ind, y, kw - ind, 26)
  ui.textIn(ui.ellipsize(name, kw - ind - 6, FontSmall), lr, colTextDim, FontSmall)
  if tip.len > 0: ui.tip(lr, tip)
  rect(x + kw, y, w - kw, 26)

proc propText(a: App, name, value: string, x: float32, y: var float32, w: float32, tip = "") =
  ## A read-only property row.
  let ui = a.ui
  let vr = a.propName(name, x, y, w, tip)
  ui.textIn(ui.ellipsize(value, vr.w - 4, FontSmall), vr, colText, FontSmall)
  if tip.len > 0: ui.tip(vr, tip)
  y += 30

proc propHeading(a: App, key, title: string, x: float32, y: var float32, w: float32, tip = "",
                 folded = false, right = 0'f32): bool =
  ## A heading over the rows that follow, as the Classes page has them: its arrow
  ## folds them (Shift: the headings under it too). True when they show: the
  ## caller then draws them a level in (propDepth). key names it in the layout
  ## (a heading inside another: "outer/inner"); folded is how it starts until
  ## it's folded or opened by hand. right > 0 ends it there (something of its
  ## own, right of it), else it's the row's width.
  let ui = a.ui
  propHeads.incl key
  y += 4
  let ind = propIndent()
  let hr = rect(x - 2 + ind, y, (if right > 0: x + right else: x + w + 2) - (x - 2 + ind), 20)
  let shut = not propSearching and a.propFolds.getOrDefault(key, folded)
  let id = "pfold." & key
  let focused = ui.tabStop(id, hr)
  let hov = ui.hover(hr)
  if hov: ui.rect(hr, colHover)
  ui.foldArrow(not shut, vec2(hr.x + 9, y + 10))
  ui.textIn(ui.ellipsize(title, hr.w - 20, FontSmall), rect(hr.x + 18, y, hr.w - 20, 20), colAccent, FontSmall)
  ui.tip(hr, (if tip.len > 0: tip & " · " else: "") & "Shift+click: everything under it too")
  if hov and ui.pressed() and not propSearching:
    ui.consumeClick()
    propFoldNext = (key, not shut, ui.window.shiftDown)
  if focused:
    ui.cursorRing(hr)
    if ui.navActivate(id) and not propSearching: propFoldNext = (key, not shut, ui.window.shiftDown)
  y += 22
  not shut

proc applyPropFold(a: App) =
  ## The heading clicked this frame folds or opens, after the rows under it were
  ## drawn (a field being left still commits).
  let t = propFoldNext
  if t.key.len == 0: return
  propFoldNext = (key: "", fold: false, all: false)
  a.propFolds[t.key] = t.fold
  if t.all:
    for k in propHeads:
      if k.startsWith(t.key & "/"): a.propFolds[k] = t.fold
  a.saveLayout()   # (as a ratio lock: kept even if Catwalk doesn't close cleanly)

proc propNote(a: App, text: string, x: float32, y: var float32, w: float32) =
  ## Dim small print under the rows, wrapped (in under the headings it's in).
  let ind = propIndent()
  for line in a.ui.wrapText(text, w - ind, 4, FontSmall):
    a.ui.text(line, vec2(x + ind, y), colTextDim, FontSmall)
    y += 17
  y += 6

proc scrolledRows(a: App, id: string, area: Rect, scroll: var float32,
                  draw: proc(y: float32): float32) =
  ## A scrolled column of property rows: draw lays them out from y (the area's
  ## top, scrolled) and returns where they end.
  let ui = a.ui
  ui.scrollArea(id, area, scroll)
  ui.pushClip(area)
  ui.scrollIntoView(scroll)
  let contentH = draw(area.y + 8 - scroll) + scroll - area.y + 12
  # After the rows, so a wheel over a number field steps it instead.
  if ui.hover(area) and not ui.scrollConsumed: scroll += ui.wheelNotches * RowH * 3
  scroll = clamp(scroll, 0, max(0, contentH - area.h))
  ui.popClip()
  ui.scrollbar(id, area, scroll, contentH)


# --- menus -------------------------------------------------------------------------------

type MenuItem* = object
  label*, shortcut*: string
  enabled*, checked*, separator*: bool
  action*: proc()
  sub*: seq[MenuItem]               ## Non-empty: a submenu, opened by hovering the row.

proc item(label: string, shortcut = "", enabled = true, checked = false, action: proc()): MenuItem =
  MenuItem(label: label, shortcut: shortcut, enabled: enabled, checked: checked, action: action)

proc sep(): MenuItem = MenuItem(separator: true)

proc subMenu(label: string, items: seq[MenuItem]): MenuItem =
  MenuItem(label: label, enabled: true, sub: items)

proc leaves*(items: seq[MenuItem]): seq[MenuItem] =
  ## The items, with submenus replaced by their contents.
  for it in items:
    if it.sub.len > 0: result.add leaves(it.sub)
    else: result.add it

proc build*(a: App, play: bool)
proc openProjectDir*(a: App, dir: string)

proc copySelection(a: App) =
  a.clipboard.setLen 0
  a.clipboardGeo = nil
  for o in a.selection:
    a.clipboard.add o.tag
    a.clipboard.add o.snapshot
  if a.geo != nil and (a.selPieces.len > 0 or a.selFaces.len > 0):
    let g = Geometry(points: a.geo.points, pieces: a.geo.pieces)
    let picked = a.selectedFaceSet
    # Some of a brush's faces paste as faces, not as a brush (partialPieces).
    for pc in a.geo.partialPieces(picked): g.pieces[pc].brush = false
    for fi in picked.toSeq.sorted: g.faces.add a.geo.faces[fi]
    g.compact()
    a.clipboardGeo = g
  # A face selection also copies the look of the face the Face tab shows.
  var src = -1
  if a.geo != nil and a.selFaces.len > 0:
    src = if a.lastFace in a.selFaces and a.lastFace in 0 .. a.geo.faces.high: a.lastFace
          else: a.selFaces.toSeq.min
    if src notin 0 .. a.geo.faces.high: src = -1
  if src >= 0:
    let f = a.geo.faces[src]
    a.faceClip = attrOf(f)
    a.faceClip.frame = a.geo.texFrame(src, a.density(f.texture))
    a.hasFaceClip = true
  a.say &"Copied {a.clipboard.len div 2} object(s)" &
    (if a.clipboardGeo != nil: &" and {a.clipboardGeo.faces.len} face(s)" else: "") &
    (if src >= 0: " and the surface properties of " & a.faceClip.texture else: "")

proc pasteFaceProps(a: App) =
  ## Ctrl+Shift+V: the copied face's texture, mapping (shift, scale,
  ## rotation), flags, script id, tint, unlit and emissive onto the selected faces. Shade stays:
  ## it is each face's own baked light.
  let faces = a.selectedFaceSet
  if not a.hasFaceClip or a.geo == nil or faces.len == 0: return
  let t = a.faceClip
  let before = a.geo.clone
  for fi in faces:
    a.geo.faces[fi].texture = t.texture
    a.geo.faces[fi].flags = t.flags
    a.geo.faces[fi].scriptId = t.scriptId
    a.geo.faces[fi].untint = t.untint
    a.geo.faces[fi].light = t.light
    let d = a.density(t.texture)
    var cur = a.geo.texFrame(fi, d)
    if not cur.ok:
      # UVs squashed to a point or line: start from World align.
      a.geo.projectUVs(fi, d)
      cur = a.geo.texFrame(fi, d)
    if t.frame.ok and cur.ok: discard a.geo.setTexFrame(fi, cur, t.frame)
    elif not t.frame.ok: a.geo.projectUVs(fi, d)
  a.adoptTexture(t.texture)
  a.geo.bump()
  a.push geoCmd("Paste surface properties", before, a.geo)
  a.say &"Pasted surface properties onto {faces.len} face(s)"

proc clipboardBounds(a: App): (bool, Vec3, Vec3) =
  var lo = vec3(Inf.float32)
  var hi = vec3(-Inf.float32)
  var i = 0
  while i + 1 < a.clipboard.len:
    # Not in any file, so read the snapshot directly (restore needs o.file).
    let o = LevelObject(tag: a.clipboard[i], node: parseXml(a.clipboard[i + 1]))
    o.syncFromNode()
    lo = min(lo, o.pos)
    hi = max(hi, o.pos)
    i += 2
  if a.clipboardGeo != nil:
    for f in a.clipboardGeo.faces:
      for v in f.verts:
        lo = min(lo, a.clipboardGeo.points[v])
        hi = max(hi, a.clipboardGeo.points[v])
  (lo.x <= hi.x, lo, hi)

proc pasteOffset(a: App): Vec3 =
  ## TrenchBroom's Paste: centered under the mouse, on the surface there in
  ## 3D; in 2D at the far side of the latest selection, or into the view's
  ## slice when that would hide all of it.
  let (ok, lo, hi) = a.clipboardBounds
  if not ok: return vec3(a.grid, 0, a.grid)
  let vi = if a.hoverView >= 0: a.hoverView else: a.activeView
  if vi < 0 or vi > 3 or a.views[vi].rect.w < 2: return vec3(a.grid, 0, a.grid)
  let c = (lo + hi) / 2
  let m = a.ui.mouse
  let cam = a.views[vi].cam
  if cam.kind == vk3D:
    let (fi, p) = a.faceUnder(vi, m)
    let r = a.viewRay(vi, m)
    let target = if fi >= 0: p else: r.origin + r.dir * 256
    result = a.snapV(target - vec3(c.x, lo.y, c.z))
  else:
    let ax = cam.kind.axes
    let k = ax.toViewer
    let depth = if a.lastSel.ok: a.lastSel.hi else: a.focus2D
    let r = a.viewRay(vi, m)
    var target = r.origin - k * ((r.origin - depth).dot(k))
    result = a.snapV(target - c)
    result += a.intoSlice(vi, lo + result, hi + result)

proc paste(a: App, inPlace: bool) =
  if a.proj == nil: return
  let offset = if inPlace: vec3(0, 0, 0) else: a.pasteOffset
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  var c = Cmd(label: "Paste", kind: ckAdd, geoBefore: geoBefore)
  a.clearSelection()
  var i = 0
  var id = a.objects.nextId
  while i + 1 < a.clipboard.len:
    let tag = a.clipboard[i]
    let xml = a.clipboard[i + 1]
    i += 2
    let o = a.addObject(tag, vec3(0, 0, 0))
    discard a.undoStack.pop   # folded into this paste's command
    o.restore(xml)
    o.node.setAttr("Id", $id)
    inc id
    o.syncFromNode()
    o.pos = o.pos + offset
    o.syncToNode()
    o.selected = true
    c.objs.add o
    c.indices.add o.file.list.findChild(o.node)
  if a.clipboardGeo != nil and a.geo != nil:
    let g = a.clipboardGeo
    let base = a.geo.points.len.int32
    let pbase = a.geo.pieces.len.int32
    for p in g.points: a.geo.points.add p + offset
    for p in g.pieces:
      var np = p
      np.group = 0   # pasted outside groups (into the open one, if any: see adoptNew)
      a.geo.pieces.add np
    for f in g.faces:
      var nf = f
      for v in nf.verts.mitems: v += base
      nf.piece += pbase
      nf.objectId = -1
      a.geo.faces.add nf
      a.selPieces.incl nf.piece
    a.geo.bump()
  if geoBefore != nil: c.geoAfter = a.geo.clone
  if c.objs.len > 0 or a.clipboardGeo != nil:
    a.push c
    a.say "Pasted"

proc selectAll(a: App) =
  ## Everything, or with a group open everything in it.
  for o in a.objects: o.selected = a.pickable(o)
  if a.geometryEditable:
    for f in a.geo.faces:
      if f.objectId == -1 and not a.geo.pieces[f.piece].hidden and not a.pieceLocked(f.piece):
        a.selPieces.incl f.piece

proc invertSelection(a: App) =
  ## Closed groups count as one thing: a group with any member selected is
  ## deselected as a whole, the others selected whole.
  let wasUnits = toHashSet(a.selectedUnits[0])
  for o in a.objects:
    if a.pickable(o) and a.unitOf(a.objGroup(o)) == 0: o.selected = not o.selected
  if a.geometryEditable:
    var all: HashSet[int32]
    for f in a.geo.faces:
      if f.objectId == -1 and not a.pieceLocked(f.piece) and a.unitOf(a.pieceGroup(f.piece)) == 0:
        all.incl f.piece
    var grouped: HashSet[int32]
    for pc in a.selPieces:
      if a.unitOf(a.pieceGroup(pc)) != 0: grouped.incl pc
    a.selPieces = all.difference(a.selPieces) + grouped
  for g in a.groups:
    if a.unitOf(g.id) == g.id and not a.groupLocked(g.parent):
      a.selectGroup(g.id, g.id notin wasUnits)

proc askName*(a: App, title, initial: string, done: proc(name: string), back = "") =
  ## A one-line name prompt (TrenchBroom's queryGroupName); done runs on OK.
  ## back: the widget that gets the keyboard back when it closes (OK or Cancel),
  ## the frame after.
  a.namePromptBack = back
  a.namePromptTitle = title
  a.namePromptText = initial
  a.namePrompt = done
  a.ui.navId = ""
  a.ui.focusId = "nameprompt.text"
  a.ui.focusFresh = true

proc groupItems(a: App): seq[MenuItem] =
  ## TrenchBroom's Groups menu.
  let (units, _) = a.selectedUnits
  @[item("Group selected objects...", "Ctrl+G", a.canGroup, action = proc() =
      a.askName("Group name", "Unnamed", proc(name: string) = a.groupSelection(name))),
    item("Ungroup selected objects", "Ctrl+Shift+G", units.len > 0, action = proc() = a.ungroupSelection()),
    item("Join selection to group", "", a.joinTarget != 0, action = proc() = a.joinSelectedGroup()),
    item("Rename selected groups...", "Ctrl+Alt+G", a.onlyGroupsSelected, action = proc() =
      let first = a.selectedUnits[0]
      a.askName("Rename group", a.groupName(first[0]), proc(name: string) = a.renameSelectedGroups(name))),
    sep(),
    item("Create linked duplicate", "Ctrl+Shift+D", a.canLinkedDuplicate, action = proc() =
      a.duplicateSelection(vec3(0, 0, 0), linked = true, flash = true)),
    item("Select linked groups", "", a.canSelectLinkedGroups, action = proc() = a.selectLinkedGroups()),
    item("Separate selected groups", "", a.canSeparateLinkedGroups, action = proc() = a.separateLinkedGroups()),
    sep(),
    item("Remove objects from group", "", a.canRemoveFromGroup, action = proc() = a.removeSelectionFromGroup()),
    item("Close group", "Esc", a.openGroups.len > 0, action = proc() = a.closeGroup())]

proc hideSelection(a: App) =
  let before = a.visState
  for o in a.selection:
    o.hidden = true
    o.shown = false
    o.selected = false
  if a.geo != nil:
    for pc in a.selPieces: a.geo.pieces[pc].hidden = true
    a.selPieces.clear()
    a.geo.bump()
  a.pushVisibility("Hide Objects", before)

proc isolateSelection(a: App) =
  let before = a.visState
  for o in a.objects:
    o.hidden = not o.selected
    o.shown = o.selected and o.layer in a.layerHidden
  if a.geo != nil:
    for pc in 0 ..< a.geo.pieces.len: a.geo.pieces[pc].hidden = pc.int32 notin a.selPieces
    a.geo.bump()
  a.pushVisibility("Isolate Objects", before)

proc showAll(a: App) =
  let before = a.visState
  for o in a.objects:
    o.hidden = false
    o.shown = false
  a.layerHidden.clear()
  if a.geo != nil:
    for p in a.geo.pieces.mitems: p.hidden = false
    a.geo.bump()
  a.pushVisibility("Reset Visibility", before)

proc openSettings(a: App) =
  a.ui.navId = ""  # Keys go to the dialog, not a widget behind it.
  a.settingsEdit = a.cfg
  a.settingsFly = a.flySpeed
  a.settingsOpen = true

proc setMcpPortIssue(a: App, text: string) =
  a.mcpPortIssue = text
  a.issues.keepItIf(not it.mcpPort)
  if text.len > 0:
    a.issues.insert(Issue(severity: sevError, text: text, time: epochTime(), face: -1, mcpPort: true), 0)
    a.showPanel(pkIssues)

proc applyMcp*(a: App) =
  ## Turns the server on or off to match the settings.
  let want = a.cfg.mcpEnabled or a.mcpForced
  if mcpRunning() and (not want or mcpServingPort() != a.cfg.mcpPort):
    stopMcp()
    a.say "MCP server stopped"
  a.setMcpPortIssue("")
  if want and not mcpRunning():
    try:
      startMcp(a.cfg.mcpPort)
      a.say &"MCP server on http://127.0.0.1:{a.cfg.mcpPort}/mcp"
    except OSError as e:
      a.say(&"Could not start the MCP server on port {a.cfg.mcpPort}: {e.msg.splitLines[0]}", true)
      if e.portBlocked:
        a.setMcpPortIssue(&"MCP server: port {a.cfg.mcpPort} is taken or blocked. Click to change it in Settings.")

proc openModelImport(a: App) =
  ## File > Import > Models: the model files, how they're imported, their
  ## credit for Third-party licenses.txt and the add-ons run on them first.
  ## The last choices stay.
  a.modelImportOpen = true
  a.modelImportError = ""
  a.modelImportAsk = false
  if a.lowPolyKeep <= 0: a.lowPolyKeep = 25
  if a.resizePercent <= 0: a.resizePercent = 100
  if a.resizeSize <= 0: a.resizeSize = 17.15
  a.ui.navId = ""
  a.ui.focusId = ""

proc openTbMapImport(a: App) =
  ## File > Import > TrenchBroom map: the map, its scale and where its
  ## textures are. The last choices stay.
  a.tbMapOpen = true
  a.tbMapError = ""
  if a.tbMapScale <= 0: a.tbMapScale = DefaultTbScale
  a.ui.navId = ""
  a.ui.focusId = ""

proc rescaleMapPick(a: App) =
  ## Level Rescale's "now" scale: the picked TrenchBroom map's, else the first
  ## recorded one's.
  if a.geo == nil or a.geo.mapScales.len == 0:
    a.rescaleFromMap = ""
    return
  var m = a.geo.mapScales[0]
  for x in a.geo.mapScales:
    if x.file == a.rescaleFromMap: m = x
  a.rescaleFromMap = m.file
  a.rescaleFrom = m.scale

proc openRescaleLevel(a: App) =
  ## Run > Add-Ons > Level Rescale. Its last choices stay; the map scale it
  ## starts from is the level's as recorded now.
  a.rescaleOpen = true
  a.rescaleError = ""
  if a.rescaleFactor <= 0: a.rescaleFactor = 1
  a.rescaleMapPick()
  if a.rescaleFrom <= 0: a.rescaleFrom = DefaultTbScale
  if a.rescaleTo <= 0: a.rescaleTo = a.rescaleFrom
  if a.rescaleFromMap.len > 0 and a.rescaleBy == 0 and a.rescaleFactor == 1: a.rescaleBy = 1
  a.ui.navId = ""
  a.ui.focusId = ""

proc openSkyConvert(a: App) =
  ## Run > Add-Ons > Skybox Converter. Its last picture and choices stay.
  a.skyConvertOpen = true
  a.skyConvertError = ""
  if a.skyConvertFile.len == 0: a.skyConvertUse = true
  a.ui.navId = ""
  a.ui.focusId = ""

proc openInwardFaces(a: App) =
  ## Run > Add-Ons > Inward Faces. Its last choices stay.
  a.inwardOpen = true
  a.inwardError = ""
  a.ui.navId = ""
  a.ui.focusId = ""

proc mcpItems(a: App): seq[MenuItem] =
  ## Run > MCP server: for this run only; the setting stays as it is.
  let on = mcpRunning()
  @[item("Status: " & (if on: "Active" else: "Off"), "", false, action = nil),
    sep(),
    item("Start", "", not on, action = proc() =
      a.mcpForced = true
      a.applyMcp()
      a.mcpForced = mcpRunning()),
    item("End", "", on, action = proc() =
      a.mcpForced = false
      stopMcp()
      a.setMcpPortIssue("")
      a.say "MCP server stopped")]

proc panelItem(a: App, kind: PanelKind): MenuItem =
  # A proc per item: a closure made in panelItems' loop would share its variable.
  let shortcut = case kind
    of pkConsole: "Ctrl+4"
    of pkProperties: "Ctrl+5"
    of pkScripts: "Ctrl+6"
    else: ""
  item($kind, shortcut, true, a.dock.leafOf(kind) != nil, action = proc() =
    if a.dock.leafOf(kind) != nil: a.hidePanel(kind) else: a.showPanel(kind))

proc panelItems(a: App): seq[MenuItem] =
  ## View > Panels: each panel on or off (the Viewport always stays), and the
  ## default layout back.
  for k in PanelKind:
    if k != pkViewport: result.add a.panelItem(k)
  result.add sep()
  result.add item("Reset panel layout", "", true, action = proc() = a.dock = defaultDock())

proc recentItem(a: App, dir, label: string): MenuItem =
  item(label, "", not a.busy, action = proc() = a.whenSaved(proc() = a.openProjectDir(dir)))

var recentChecked: tuple[at: float, list, dirs: seq[string], limit: int]

proc recentItems(a: App): seq[MenuItem] =
  ## File > Open Recent: the last opened projects that still exist, then Clear
  ## Recent (TrenchBroom's recent documents menu). Folder names that repeat
  ## show the whole path.
  # The menus are built every frame: which still exist is looked up on disk
  # every two seconds, or when the list changes.
  let now = epochTime()
  if now - recentChecked.at > 2 or recentChecked.list != a.cfg.recentProjects or
     recentChecked.limit != a.cfg.recentLimit:
    recentChecked.dirs.setLen 0
    for d in a.cfg.recentProjects:
      if recentChecked.dirs.len >= a.cfg.recentLimit: break
      if d.isProject: recentChecked.dirs.add d
    recentChecked.at = now
    recentChecked.list = a.cfg.recentProjects
    recentChecked.limit = a.cfg.recentLimit
  let dirs = recentChecked.dirs
  for d in dirs:
    let name = d.lastPathPart
    var dup = false
    for o in dirs:
      if o != d and o.lastPathPart == name: dup = true
    result.add a.recentItem(d, if dup: d else: name)
  if result.len > 0: result.add sep()
  result.add item("Clear Recent", "", a.cfg.recentProjects.len > 0, action = proc() =
    a.cfg.recentProjects.setLen 0
    try: a.cfg.save()
    except CatchableError: discard)

proc pickDecalImages*(a: App) =
  ## File > Import > Decal images... and the Entity tab's button.
  if a.dialog != nil or a.proj == nil: return
  a.dialog = startDialog(dkOpenFiles, "decals", "Import decal images", a.cfg.importDir("decals"),
                         @DirectFormats & @OniSplitFormats, "Images")

proc importMenuItems(a: App, hasProj: bool): seq[MenuItem] =
  ## File > Import: recordings from sound files, decal images, models (as
  ## furniture or level geometry) and TrenchBroom maps.
  @[item("Sounds...", "", hasProj and not a.busy and a.dialog == nil, action = proc() =
      a.dialog = startDialog(dkOpenFiles, "sounds", "Import sounds", a.cfg.importDir("sounds"),
                             @SoundFormats, "Sounds")),
    item("Decal images...", "", hasProj and not a.busy and a.dialog == nil, action = proc() = a.pickDecalImages()),
    item("Models...", "", hasProj and a.geo != nil and not a.busy, action = proc() =
      a.openModelImport()),
    item("TrenchBroom map...", "", hasProj and a.geo != nil and not a.busy, action = proc() =
      a.openTbMapImport())]

proc ambientMenuItems(a: App, hasProj: bool): seq[MenuItem] =
  ## File > Ambient sounds: each of the project's own ambients to edit (none: no submenu).
  if not hasProj: return
  let on = not a.busy
  proc editItem(n: string): MenuItem =
    item("Edit " & n & "...", "", on, action = proc() = a.editAmbient(n))
  for n in ambientNames(a.proj.ambientsPath): result.add editItem(n)

proc menus*(a: App): seq[(string, seq[MenuItem])] =
  let hasProj = a.proj != nil
  let hasSel = a.hasSelection
  let geo = a.geo != nil
  let brushes = a.selPieces.len > 0 and not a.closedGroupSelected
  result.add ("File", @[
    item("New project...", "Ctrl+N", not a.busy, action = proc() =
      a.whenSaved(proc() =
        a.closeProject()
        a.newName = "")),
    item("Open project...", "Ctrl+O", not a.busy, action = proc() =
      a.dialog = startDialog(dkOpenDir, "project", "Open Catwalk project", a.cfg.projectsDir, @[])),
    subMenu("Open Recent", a.recentItems()),
    item("Import map from AE...", "", not a.busy, action = proc() = a.openAeMapImport()),
    item("Close project", "Ctrl+W", hasProj and not a.busy, action = proc() =
      a.whenSaved(proc() =
        a.closeProject())),
    sep(),
    item("Save", "Ctrl+S", hasProj, action = proc() = a.saveProject()),
    item("Save As...", "Ctrl+Shift+S", hasProj and not a.busy, action = proc() =
      a.dialog = startDialog(dkSaveFile, "saveas", "Save project as", a.nextFreeProjectDir())),
    item("Save a copy...", "Ctrl+Alt+S", hasProj and not a.busy, action = proc() =
      a.dialog = startDialog(dkSaveFile, "savecopy", "Save a copy of the project",
                             a.nextFreeProjectDir())),
    item("Save screenshot...", "Alt+I", hasProj and a.viewsArea.w >= 2, action = proc() =
      let dir = a.proj.dir / "screenshots"
      createDir(dir)
      a.dialog = startDialog(dkSaveFile, "screenshot", "Save screenshot of the viewports",
                             dir / a.proj.folder & now().format("'_'yyyy-MM-dd'_'HH-mm-ss") & ".png",
                             @["png"], "PNG images")),
    sep(),
    subMenu("Import", a.importMenuItems(hasProj))])
  let ambients = a.ambientMenuItems(hasProj)
  if ambients.len > 0: result[^1][1].add subMenu("Ambient sounds", ambients)
  result[^1][1].add sep()
  result[^1][1].add item("Quit", "Ctrl+Q", true, action = proc() = a.window.closeRequested = true)
  result.add ("Edit", @[
    item("Undo", "Ctrl+Z", a.undoStack.len > 0, action = proc() = a.undo()),
    item("Redo", "Ctrl+Shift+Z", a.redoStack.len > 0, action = proc() = a.redo()),
    sep(),
    item("Cut", "Ctrl+X", hasSel, action = proc() =
      a.copySelection()
      a.deleteSelection()),
    item("Copy", "Ctrl+C", hasSel, action = proc() = a.copySelection()),
    item("Paste", "Ctrl+V", a.clipboard.len > 0 or a.clipboardGeo != nil, action = proc() = a.paste(false)),
    item("Paste at original position", "Ctrl+Alt+V", a.clipboard.len > 0 or a.clipboardGeo != nil,
         action = proc() = a.paste(true)),
    item("Paste surface properties", "Ctrl+Shift+V", a.hasFaceClip and a.geo != nil and (a.selFaces.len > 0 or a.selPieces.len > 0),
         action = proc() = a.pasteFaceProps()),
    item("Duplicate", "Ctrl+D", hasSel, action = proc() = a.duplicateSelection(vec3(0, 0, 0), flash = true)),
    item("Separate", "", a.selPieces.len > 0 or a.selFaces.len > 0, action = proc() = a.separateSelection()),
    item("Delete", "Del", hasSel, action = proc() = a.deleteSelection()),
    item("Move objects...", "Ctrl+Alt+M", hasSel, action = proc() =
      a.tool = toolSelect
      a.ui.focusId = "opt.moveby"
      a.ui.focusFresh = true),
    sep(),
    item("Flip horizontally", "Ctrl+F", hasSel, action = proc() =
      a.flipSelection(a.flipAxis(vertical = false))),
    item("Flip vertically", "Ctrl+Alt+F", hasSel, action = proc() =
      a.flipSelection(a.flipAxis(vertical = true))),
    sep(),
    item("CSG: Convex merge", "Ctrl+J", geo and (brushes or a.selFaces.len > 1), action = proc() = a.csg("merge")),
    item("CSG: Subtract", "Ctrl+K", geo and brushes, action = proc() = a.csg("subtract")),
    item("CSG: Extrude subtract", "", geo and brushes and a.selPieces.len > 1,
         action = proc() = a.extrudeSubtractCmd()),
    item("CSG: Hollow", "Ctrl+Shift+K", geo and brushes, action = proc() = a.csg("hollow")),
    item("CSG: Intersect", "Ctrl+L", geo and brushes and a.selPieces.len > 1, action = proc() = a.csg("intersect")),
    item("Join...", "Ctrl+Shift+J", geo and (a.selPieces.len + a.selection.len >= 2 or a.selFaces.len >= 2),
         action = proc() = a.joinSelection()),
    sep(),
    item("Reset texture alignment", "Shift+R", a.selFaces.len > 0 or a.selPieces.len > 0,
         action = proc() = a.resetTextures()),
    item("UV lock", "U", true, a.uvLock, action = proc() = a.toggleUvLock()),
    item("Local gizmo axes", "L", true, a.gizmoLocal, action = proc() = a.toggleGizmoLocal()),
    item("Multisurface snapping", "", true, a.multiSnap, action = proc() = a.toggleMultiSnap())])
  result.add ("Selection", @[
    item("Select all", "Ctrl+A", hasProj, action = proc() = a.selectAll()),
    item("Select none", "Ctrl+Shift+A", hasSel, action = proc() = a.clearSelection()),
    item("Invert selection", "Ctrl+Alt+A", hasProj, action = proc() = a.invertSelection()),
    sep(),
    item("Select siblings", "Ctrl+B", hasSel, action = proc() = a.selectSiblings()),
    item("Select touching", "Ctrl+T", geo and a.selPieces.len > 0, action = proc() = a.selectByBrushes(false)),
    item("Select inside", "Ctrl+E", geo and a.selPieces.len > 0, action = proc() = a.selectByBrushes(true))])
  result.add ("Groups", a.groupItems)
  result.add ("Tools", @[
    item("No tool (select, move, draw)", "Shift+Esc", true, a.tool == toolSelect, action = proc() =
      a.setTool(toolSelect)),
    item("Brush tool", "B", geo, a.tool == toolBrush, action = proc() = a.setTool(toolBrush)),
    sep(),
    item("Vertex tool", "V", geo, a.tool == toolVertex, action = proc() = a.setTool(toolVertex)),
    item("Edge tool", "E", geo, a.tool == toolEdge, action = proc() = a.setTool(toolEdge)),
    item("Face tool", "F", geo, a.tool == toolFace, action = proc() = a.setTool(toolFace)),
    sep(),
    item("Clip tool", "C", geo, a.tool == toolClip, action = proc() = a.setTool(toolClip)),
    item("Spin extrude", "", geo, a.tool == toolSpin, action = proc() = a.setTool(toolSpin)),
    item("Array", "", true, a.tool == toolArray, action = proc() = a.setTool(toolArray)),
    item("Rotate tool", "R", true, a.tool == toolRotate, action = proc() = a.setTool(toolRotate)),
    item("Scale tool", "T", true, a.tool == toolScale, action = proc() = a.setTool(toolScale))])
  proc gridSize(i: int): MenuItem =
    item(&"Grid {GridSizes[i]:g}", (if i in GridHalfIndex .. GridKeyBase + 7: $(i - GridHalfIndex + 1) else: ""), true, a.gridIndex == i, action = proc() = a.gridIndex = i)
  var gridSizes: seq[MenuItem]
  for i in 0 .. GridSizes.high: gridSizes.add gridSize(i)
  proc renderMode(m: RenderMode): MenuItem =
    item($m, "", true, a.opts.mode == m, action = proc() = a.opts.mode = m)
  var renderModes: seq[MenuItem]
  for m in RenderMode: renderModes.add renderMode(m)
  result.add ("View", @[
    subMenu("Panes", @[
      item("One pane", "", true, a.layout == pl1, action = proc() = a.layout = pl1),
      item("Two panes", "", true, a.layout == pl2, action = proc() = a.layout = pl2),
      item("Three panes", "", true, a.layout == pl3, action = proc() = a.layout = pl3),
      item("Four panes", "", true, a.layout == pl4, action = proc() = a.layout = pl4),
      sep(),
      item("Maximize current view", "Ctrl+Space", true, a.maximized >= 0, action = proc() =
        a.maximized = if a.maximized >= 0: -1 else: max(a.activeView, 0))]),
    subMenu("Grid", @[
      item("Show grid", "0", true, a.showGrid, action = proc() = a.showGrid = not a.showGrid),
      item("Snap to grid", "Alt+0", true, a.snap, action = proc() = a.snap = not a.snap),
      sep(),
      item("Larger grid", "+", a.gridIndex < GridSizes.high, action = proc() = inc a.gridIndex),
      item("Smaller grid", "-", a.gridIndex > 0, action = proc() = dec a.gridIndex),
      sep()] & gridSizes),
    subMenu("Render", renderModes & @[
      sep(),
      item(if not a.realtime and a.realtimeWaits.len > 0: "Realtime preview (loading)" else: "Realtime preview",
           "", hasProj and (a.realtime or a.realtimeWaits.len == 0), a.realtime,
           action = proc() = a.switchRealtime()),
      item("Gizmos", "", hasProj, a.showGizmos, action = proc() = a.showGizmos = not a.showGizmos),
      item("Sound effect", "", hasProj, a.soundEffectsOn, action = proc() =
        if a.realtime: a.togglePreviewPart(ppSounds)
        else:
          a.previewParts.incl ppSounds
          a.switchRealtime()),
      sep(),
      item("Editor-only", "", true, a.showEditorOnly, action = proc() = a.switchEditorOnly()),
      item("Marker faces", "", true, a.opts.markers, action = proc() =
        a.opts.markers = not a.opts.markers
        if a.geo != nil: a.geo.bump()),
      item("AI rooms", "", true, a.opts.rooms, action = proc() = a.opts.rooms = not a.opts.rooms),
      item("Entity models", "", true, a.opts.models, action = proc() = a.opts.models = not a.opts.models),
      item("Sky", "", true, a.opts.sky, action = proc() = a.opts.sky = not a.opts.sky),
      item("Unlit decals", "", true, a.opts.decalsUnlit, action = proc() =
        a.opts.decalsUnlit = not a.opts.decalsUnlit),
      item("Object names in 2D", "", true, a.showObjectNames, action = proc() =
        a.showObjectNames = not a.showObjectNames)]),
    item("Poly count", "", true, a.showPolyCount, action = proc() =
      a.showPolyCount = not a.showPolyCount),
    subMenu("Camera", @[
      item("Focus camera on selection", ".", hasProj, action = proc() = a.frameSelection()),
      item("Reset cameras", "Shift+.", hasProj, action = proc() = a.resetCameras()),
      item("Reset camera zoom", "Ctrl+Alt+Z", hasProj, action = proc() =
        for i in 0 .. 3:
          if a.views[i].cam.kind == vk3D: a.views[i].cam.fovY = a.defaultFov)]),
    sep(),
    item("Isolate selection", "Ctrl+I", hasSel, action = proc() = a.isolateSelection()),
    item("Hide selection", "H", hasSel, action = proc() = a.hideSelection()),
    item("Show all", "Alt+H", hasProj, action = proc() = a.showAll()),
    sep(),
    item("Map", "Ctrl+1", true, a.panelShown(pkMap), action = proc() = a.showPanel(pkMap)),
    item("Properties", "Ctrl+2", true, a.panelShown(pkProperties), action = proc() = a.showPanel(pkProperties)),
    item("Classes", "Ctrl+3", true, a.panelShown(pkClasses), action = proc() = a.showPanel(pkClasses)),
    subMenu("Panels", a.panelItems),
    sep(),
    item("Settings...", "", true, action = proc() = a.openSettings())])
  result.add ("Run", @[
    item("Play", "F5", hasProj and not a.busy, action = proc() = a.build(play = true)),
    item("Build", "F7", hasProj and not a.busy, action = proc() = a.build(play = false)),
    sep(),
    item("Open project folder", "", hasProj, action = proc() =
      openPath(a.proj.dir)),
    item("Open build log", "", hasProj, action = proc() =
      openPath(a.proj.logPath)),
    sep(),
    subMenu("Add-Ons", @[item("Skybox Converter...", "", hasProj and not a.busy, action = proc() =
      a.openSkyConvert()),
      item("Level Rescale...", "", hasProj and a.geo != nil and not a.busy, action = proc() =
        a.openRescaleLevel()),
      item("Inward Faces...", "", hasProj and a.geo != nil and not a.busy, action = proc() =
        a.openInwardFaces())]),
    subMenu("MCP server", a.mcpItems)])
  result.add ("Help", @[
    item("Catwalk README", "F1", true, action = proc() =
      let readme = getAppDir() / "README.md"
      openPath(readme)),
    item("Open logs folder", "", true, action = proc() =
      openPath(logDir()))])

proc runMenu*(a: App, label: string): bool =
  ## Runs a menu item by label (used by keyboard shortcuts).
  for (_, items) in a.menus:
    for it in items.leaves:
      if it.label == label and it.enabled and it.action != nil:
        it.action()
        return true

proc addItems(parent: MenuNode, items: seq[MenuItem]) =
  for it in items:
    if it.separator: parent.sep()
    elif it.sub.len > 0: parent.sub(it.label, it.enabled).addItems(it.sub)
    elif it.checked: parent.check(it.label, it.shortcut, true, it.enabled, it.action)
    else: parent.item(it.label, it.shortcut, it.enabled, it.action)

proc drawMenuBar*(a: App) =
  ## The menu bar strip. Its menus (and the context menu) open in popup
  ## windows of their own, so they can extend past the main window; they are
  ## laid out by updateMenus and drawn by renderPopups after the swap.
  let ui = a.ui
  a.menuTree = newMenuRoot()
  for (title, items) in a.menus: a.menuTree.sub(title).addItems(items)
  # A modal dialog keeps the bar from opening menus.
  let wasCaptured = ui.captured
  if a.modalOpen: ui.captured = true
  a.menuSys.drawBar(ui, a.menuTree, rect(0, 0, ui.size.x, MenuBarHeight))
  ui.captured = wasCaptured or a.menuSys.isOpen
  if a.proj != nil:
    let t = a.proj.title & (if a.dirty: "  •" else: "")
    let tw = ui.textSize(t, FontSmall).x
    ui.text(t, vec2(ui.size.x - tw - 12, 6), colTextDim, FontSmall)

# --- map view context menu ---------------------------------------------------------------

proc fileContextTree(a: App, rel: string): MenuNode
proc scriptContextTree(a: App): MenuNode

proc realtimeTree(a: App): MenuNode =
  ## Right click on a view's Realtime preview button: what it plays.
  result = newMenuRoot()
  proc partItem(menu: MenuNode, p: PreviewPart) =
    menu.check($p, checked = p in a.previewParts, action = proc() = a.togglePreviewPart(p))
  for p in PreviewPart: partItem(result, p)
  result.check("Preview dormant emitters", checked = a.previewDormant, action = proc() =
    a.previewDormant = not a.previewDormant)
  result.sep()
  result.item("Enable all", enabled = a.previewParts != {PreviewPart.low .. PreviewPart.high},
              action = proc() = a.previewParts = {PreviewPart.low .. PreviewPart.high})
  result.sep()
  # The preview's own volumes: the built level keeps its own. Sound objects
  # volume is also what the sound fields' play buttons play at.
  result.slider("Sound objects volume", a.previewSoundVolume,
                onChange = proc(v: float) = a.previewSoundVolume = v)
  result.slider("Music volume", a.previewMusicVolume,
                onChange = proc(v: float) = a.previewMusicVolume = v)

proc gizmosTree(a: App): MenuNode =
  ## Right click on a view's Gizmos button: which object types show theirs.
  result = newMenuRoot()
  proc kindItem(menu: MenuNode, tag: string) =
    menu.check(typeName(tag), checked = tag notin a.gizmoHidden, action = proc() = a.toggleGizmoKind(tag))
  for i, c in Categories:
    if i > 0: result.sep()
    for t in c.tags: kindItem(result, t)
  result.sep()
  result.item("Enable all", enabled = a.gizmoHidden.len > 0, action = proc() = a.gizmoHidden.clear())

proc photoTree(a: App): MenuNode =
  ## Right click on a 3D view's Take Photo button: what the photo leaves out.
  result = newMenuRoot()
  result.check("konoko_generic", checked = not a.photoNoKonoko, action = proc() = a.togglePhotoKonoko())

proc bakeTree(a: App): MenuNode =
  ## Right click on a view's Bake Light button: Level properties' automatic
  ## baking toggles.
  result = newMenuRoot()
  if a.proj == nil: return
  result.check("Bake automatically", checked = a.proj.autoBake,
               action = proc() = a.setAutoBake(not a.proj.autoBake))
  result.check("Indirect light too", checked = a.proj.autoBounce, enabled = a.proj.autoBake,
               action = proc() = a.setAutoBounce(not a.proj.autoBounce))

proc panesTree(a: App): MenuNode =
  ## A view header's pane layouts dropdown: View > Panes.
  result = newMenuRoot()
  for l in PaneLayout:
    let l = l
    result.radio($l, checked = a.layout == l and a.maximized < 0, action = proc() =
      a.layout = l
      a.maximized = -1)
  result.sep()
  result.check("Maximize current view", "Ctrl+Space", a.maximized >= 0, action = proc() =
    a.maximized = if a.maximized >= 0: -1 else: max(a.activeView, 0))

proc editorOnlyTree(a: App): MenuNode =
  ## Right click on a view's Editor-only button: which of its things show.
  result = newMenuRoot()
  proc partItem(menu: MenuNode, p: EditorOnlyPart) =
    menu.check($p, checked = p in a.editorOnlyParts, action = proc() = a.toggleEditorOnlyPart(p))
  for p in EditorOnlyPart: partItem(result, p)
  result.sep()
  result.item("Enable all", enabled = a.editorOnlyParts != {EditorOnlyPart.low .. EditorOnlyPart.high},
              action = proc() =
                a.editorOnlyParts = {EditorOnlyPart.low .. EditorOnlyPart.high}
                if a.geo != nil: a.geo.bump())
  result.sep()
  # How close to the 3D camera an object has to be for its Notes to show.
  # The slider's 0..1 maps onto MinNotesRange..MaxNotesRange, in its 5 % steps.
  let span = MaxNotesRange - MinNotesRange
  result.slider("Notes appear within", (a.notesRange - MinNotesRange) / span,
                enabled = eoNotes in a.editorOnlyParts,
                onChange = proc(v: float) =
                  a.notesRange = round((MinNotesRange + v.float32 * span) / NotesRangeStep) * NotesRangeStep,
                valueText = proc(v: float): string = $int(round(MinNotesRange + v.float32 * span)))

proc editParticleEvents(a: App, o: LevelObject, label: string, change: proc(root: XmlNode): int) =
  ## One undo step of a change to the class's Events. change returns how many
  ## Action parameters lost the action they named.
  let before = @[o.snapshot]
  let lost = change(o.node)
  o.file.dirty = true
  o.syncFromNode()
  a.push editCmd(label, @[o], before)
  if lost > 0:
    a.say(&"{lost} action(s) named the one removed and now name action 0: check their Action", warning = true)

proc classLabel(name: string): string
proc classParents(a: App, key: string): seq[string]
proc classChain(a: App, key: string): seq[string]

proc classParentsTree(a: App, child: string): MenuNode =
  ## The arrow on a breadcrumb: child's other parents, to follow one of those instead.
  result = newMenuRoot()
  let at = if child == a.className: a.classTrail.len else: a.classTrail.find(child)
  if at < 1: return
  let shownParent = a.classTrail[at - 1]
  let below = a.classTrail[at .. ^1]
  let root = result
  root.item("Also spawned by", enabled = false)
  proc parentItem(alt: string) =
    root.item(alt.classLabel, action = proc() =
      a.classTrail = a.classChain(alt) & alt & below)
  for alt in a.classParents(child):
    if alt != shownParent: parentItem(alt)

proc classAddTree(a: App, what: string): MenuNode =
  ## The + on the Events heading (what = "+": an event) or on an event: its action.
  let root = newMenuRoot()
  result = root
  let o = a.classes.getOrDefault(a.className)
  if o == nil: return
  proc show(event: string) =
    a.classFolded.excl "p:Events"
    a.classFolded.excl "p:Events/" & event
  proc eventItem(e: EventDef) =
    root.item(e.label, action = proc() =
      a.editParticleEvents(o, "Add event " & e.name, proc(n: XmlNode): int = discard n.addEvent(e.name))
      show(e.name))
  proc actionItem(menu: MenuNode, d: ActionDef) =
    menu.item(d.label, action = proc() =
      a.editParticleEvents(o, "Add " & d.name, proc(n: XmlNode): int = n.addAction(what, d.name))
      show(what))
  if what == "+":
    for e in EventDefs:
      if o.node.eventOf(e.name) == nil: eventItem(e)
  else:
    for g in ActionGroups:
      let menu = root.sub(g)
      for d in ActionDefs:
        if d.group == g: actionItem(menu, d)

proc dockTree(a: App, leaf: DockNode): MenuNode =
  ## Right click on a panel stack's tab bar: any panel can join it, from
  ## wherever it is (the Viewport always stays where it is).
  result = newMenuRoot()
  let add = result.sub("Add panel")
  proc panelItem(menu: MenuNode, kind: PanelKind) =
    # A proc per item: a closure made in the loop would share its variable.
    menu.check($kind, checked = a.dock.leafOf(kind) != nil, enabled = kind notin leaf.tabs,
               action = proc() = a.addPanelTo(kind, leaf))
  for k in PanelKind:
    if k != pkViewport: panelItem(add, k)

proc soundTree(a: App, value: string, group: SoundGroup): MenuNode
proc refreshTexture*(a: App, name: string): bool
proc toggleLiveTexture*(a: App, name: string)

proc mapContextTree(a: App, coll, home: int32): MenuNode
proc sliceTree(a: App, vi: int): MenuNode

proc contextTree(a: App): MenuNode =
  ## Right click in a view (TrenchBroom's map view menu, for Oni's objects).
  let c = a.ctx
  if c.mapMenu: return a.mapContextTree(c.mapColl, c.mapHome)
  if c.dockLeaf != nil: return a.dockTree(c.dockLeaf)
  if c.sound.len > 0: return a.soundTree(c.sound, SoundGroup(c.soundGroup))
  if c.file.len > 0: return a.fileContextTree(c.file)
  if c.scripts: return a.scriptContextTree()
  if c.realtime: return a.realtimeTree()
  if c.gizmos: return a.gizmosTree()
  if c.editorOnly: return a.editorOnlyTree()
  if c.photo: return a.photoTree()
  if c.bake: return a.bakeTree()
  if c.slice: return a.sliceTree(c.view)
  if c.panes: return a.panesTree()
  if c.classAdd.len > 0: return a.classAddTree(c.classAdd)
  if c.classParentsOf.len > 0: return a.classParentsTree(c.classParentsOf)
  if c.importedModel.len > 0:
    result = newMenuRoot()
    let dir = c.importedModel
    result.item("Remove from the Entity Browser", action = proc() =
      for p in a.presets:
        if p.imported == dir:
          try:
            removeImported(p)
            a.say "Removed " & p.label & " from the Entity Browser (furniture placed from it stays)"
          except CatchableError as e: a.say("Could not remove " & p.label & ": " & e.msg, true)
          break
      a.refreshImported())
    return
  if c.texture.len > 0:
    # TrenchBroom's material browser menu.
    result = newMenuRoot()
    let (tex, ok) = (c.texture, a.geometryEditable)
    result.item("Select faces", enabled = ok, action = proc() = a.selectFacesWithTexture(tex))
    result.item("Select pieces", enabled = ok, action = proc() = a.selectPiecesWithTexture(tex))
    result.sep()
    # The file it's made from: an import's or collection's picture, else its TGA.
    result.check("Live editing", checked = tex in a.liveTextures,
                 action = proc() = a.toggleLiveTexture(tex))
    result.item("Refresh", action = proc() = discard a.refreshTexture(tex))
    result.sep()
    result.item("Copy name", action = proc() =
      setClipboardString(tex)
      a.say "Copied " & tex)
    return
  if c.ambient.len > 0:
    result = newMenuRoot()
    let (amb, pick) = (c.ambient, c.ambientPick)
    result.item("Duplicate as new ambient...", enabled = a.proj != nil and not a.busy,
                action = proc() = a.duplicateAmbient(amb, pick))
    if isProjectAmbient(amb):
      result.item("Edit ambient...", enabled = not a.busy, action = proc() = a.editAmbient(amb))
    return
  result = newMenuRoot()
  let create = result.sub("Create object", a.proj != nil)
  # Object types, placed where the menu was opened. A proc per item, as
  # closures made in a loop would all share the last tag.
  proc createItem(menu: MenuNode, tag: string) =
    let col = LevelObject(tag: tag).look.col
    menu.item(typeName(tag), swatch = rgbx(col[0], col[1], col[2], 255), action = proc() =
      discard a.addObject(tag, a.snapV(c.point))
      a.say "Placed a new " & typeName(tag))
  # By category, like TrenchBroom's Create Point Entity menu by entity group.
  var tags = toSeq(Templates.keys)
  tags.sort(proc(x, y: string): int = cmp(typeName(x), typeName(y)))
  for c in Categories:
    if not tags.anyIt(it in c.tags): continue   # Decals: Particle objects, placed from the Entity tab
    let menu = create.sub(c.name)
    for t in tags:
      if t in c.tags: createItem(menu, t)
  if c.obj != nil and c.obj.isSpawnPoint and a.proj != nil:
    let o = c.obj
    result.check("Use as Play's spawn point", checked = a.playSpawn == o, action = proc() =
      if a.playSpawn == o:
        a.proj.startSpawn = 0
        a.say "Play's spawn point is back to the default"
      else:
        a.proj.startSpawn = o.id
        a.say &"Play starts at {o.label} #{o.id}")
  if c.obj != nil:
    let layer = c.obj.layer
    result.item("Select all " & typeName(layer), action = proc() =
      a.clearSelection()
      for o in a.objects:
        if o.layer == layer and a.pickable(o): o.selected = true)
  if c.face >= 0 and a.geo != nil and c.face < a.geo.faces.len:
    let tex = a.geo.faces[c.face].texture
    result.item("Reveal " & tex & " in texture browser", action = proc() =
      a.currentTexture = tex
      a.texFilter = tex
      a.showPanel(pkTextureBrowser))
  if a.selFaces.len > 0:
    result.item("Select faces with the same properties", action = proc() = a.selectMatchingFaces())
  result.sep()
  # Groups, as TrenchBroom's map view menu: the group under the click can take
  # the selection, or take in the other selected groups.
  let hit = if c.groupHit != 0: c.groupHit
            elif c.obj != nil: a.objGroup(c.obj)
            elif c.face >= 0 and a.geo != nil and c.face < a.geo.faces.len and
                 a.geo.faces[c.face].objectId == -1: a.pieceGroup(a.geo.faces[c.face].piece)
            else: 0'i32
  let hitUnit = a.unitOf(hit)
  let (units, loose) = a.selectedUnits
  for it in a.groupItems:
    if it.separator: result.sep()
    elif it.label == "Ungroup selected objects":
      result.item(it.label, it.shortcut, it.enabled, it.action)
      if units.len >= 2 and not loose and hitUnit in units:
        result.item("Merge groups into " & a.groupName(hitUnit), action = proc() =
          a.mergeSelectedGroups(hitUnit))
      if hitUnit != 0 and units.len == 0 and loose:
        # Nothing grouped selected: the loose things join the group clicked on.
        result.item("Join to group " & a.groupName(hitUnit), action = proc() =
          a.addSelectionToGroup(hitUnit, join = true))
      elif hitUnit != 0 and hitUnit notin units and units.len > 0:
        result.item("Add objects to group " & a.groupName(hitUnit), action = proc() =
          a.addSelectionToGroup(hitUnit))
    elif it.label == "Join selection to group":
      # One group and loose things selected: the loose things join that group,
      # wherever the right click was.
      if it.enabled:
        result.item("Join to group " & a.groupName(a.joinTarget), it.shortcut, true, it.action)
    elif it.label == "Remove objects from group":
      if it.enabled:
        result.item("Remove objects from group " & a.groupName(a.openGroups[^1]), it.shortcut, true, it.action)
    elif it.label == "Close group":
      if it.enabled: result.item(it.label, it.shortcut, true, it.action)
    else: result.item(it.label, it.shortcut, it.enabled, it.action)
  result.sep()
  let hasSel = a.hasSelection
  result.item("Duplicate", enabled = hasSel, action = proc() = a.duplicateSelection(vec3(0, 0, 0), flash = true))
  result.item("Separate", enabled = a.selPieces.len > 0 or a.selFaces.len > 0, action = proc() = a.separateSelection())
  result.item("Delete", enabled = hasSel, action = proc() = a.deleteSelection())
  result.item("Scatter selection", enabled = a.selection.len > 1, action = proc() = a.scatterSelection())
  result.sep()
  result.item("Hide selection", enabled = hasSel, action = proc() = discard a.runMenu("Hide selection"))
  result.item("Isolate selection", enabled = hasSel, action = proc() = discard a.runMenu("Isolate selection"))
  result.item("Show all", action = proc() = discard a.runMenu("Show all"))
  result.item("Select all in layers", enabled = hasSel, action = proc() = a.selectSiblings())
  result.sep()
  result.item("Focus camera on selection", enabled = hasSel, action = proc() = a.frameSelection())

proc updateMenus*(a: App) =
  ## Lays out the open menus, tracks hover and runs a clicked item. Call after
  ## the rest of the frame's widgets.
  let ctxTree = if a.menuSys.contextOpen: a.contextTree() else: newMenuRoot()
  a.menuSys.updatePopups(a.ui, a.menuTree, ctxTree)
  if a.ctxPending:
    a.ctxPending = false
    a.menuSys.openContext(a.ctx.pos)

# --- build and play ----------------------------------------------------------------------

proc startJob*(a: App, j: Job, onDone: proc() = nil) =
  a.job = j
  a.jobDone = onDone
  a.say j.title & "..."

proc startLoad*(a: App, key, title: string, make: proc(): Job, onDone: proc() = nil) =
  ## Queues a cache to make in the background (see Load): make runs when its
  ## turn comes. Queued already under key: onDone joins it.
  for l in a.loads:
    if l.key == key:
      if onDone != nil: l.done.add onDone
      return
  let l = Load(key: key, title: title, make: make)
  if onDone != nil: l.done.add onDone
  a.loads.add l

const
  LoadLineHold = 2.0   ## Seconds a finished load's line says done at full strength,
  LoadLineGone = 3.0   ## then fading out, gone at this many.

proc loadEnded(a: App, l: Load, failed: bool) =
  ## Its loading line in the view says done (or failed), then fades out.
  let now = epochTime()
  a.loadsEnded.add (l.loadName, now, failed)
  a.animUntil = max(a.animUntil, now + LoadLineGone)   # frames keep coming for the fade

proc pollLoads*(a: App) =
  ## Advances the first load. While a job the user started runs (a new
  ## project's textures, Build) loads wait, so that it has the machine: none
  ## starts, and one under way starts nothing more (its running commands end).
  if a.loads.len == 0 or a.busy: return
  let l = a.loads[0]
  if l.job == nil:
    try: l.job = l.make()
    except CatchableError as e:
      a.loads.delete(0)
      a.say(l.title & ": " & e.msg, true)
      return
    if l.job == nil:   # Nothing to do any more.
      a.loads.delete(0)
      return
    a.say l.title & "..."
  l.job.poll()
  case l.job.state
  of jsRunning: discard
  of jsDone:
    a.loads.delete(0)
    a.loadEnded(l, failed = false)
    let lines = a.log.len + a.logDropped
    for d in l.done: d()
    if a.log.len + a.logDropped == lines:
      a.say &"{l.title}: done in {max(1, int(epochTime() - l.job.started + 0.5))} s"
  of jsFailed:
    a.loads.delete(0)
    a.loadEnded(l, failed = true)
    a.buildAfterLoad = 0   # Build, if it waited for this, will say what's missing.
    a.say(l.title & ": " & l.job.error, true)
    for line in l.job.logTail(8).splitLines: a.say("  " & line, true)
    a.showPanel(pkConsole)

proc progressBar(a: App, r: Rect, frac: float32) =
  a.ui.rect(r, colTrack)
  a.ui.rect(rect(r.x, r.y, r.w * clamp(frac, 0.03, 1), r.h), colAccent)

proc jobCount(j: Job): string =
  let (done, all) = j.progressCount
  &"({done}/{all})"

proc loadProgress(l: Load): float32 = (if l.job == nil: 0'f32 else: l.job.progress)

proc loadingBar(a: App, r: Rect, key: string) =
  ## A load's progress in the middle of r: a bar, and "what (done/all)" under it.
  let ui = a.ui
  for l in a.loads:
    if l.key != key: continue
    let w = min(260'f32, r.w - 32)
    let bar = rect(r.x + (r.w - w) / 2, r.y + r.h / 2 - 14, w, 8)
    a.progressBar(bar, l.loadProgress)
    ui.textIn(ui.ellipsize(l.loadState, r.w - 16, FontSmall), rect(r.x, bar.y + 12, r.w, 20), colTextDim,
              FontSmall, h = CenterAlign)
    return

proc loadSounds(a: App, then: proc() = nil) =
  ## Level 0's sounds, extracted in the background; then runs after.
  let c = a.cfg
  a.startLoad("sounds", "Reading level 0's sounds", proc(): Job =
    soundCacheJob(c, soundDir().parentDir / "sounds.log"), then)

proc loadParticles(a: App, then: proc() = nil) =
  a.particleAutoBuild = true
  let c = a.cfg
  a.startLoad("particles", "Reading level 0's particles", proc(): Job =
    particleCacheJob(c, particleDir() / "particles.log"), then)

proc libraryLoading*(a: App): Load =
  ## The library build or the levels being added to it, if either is queued.
  for l in a.loads:
    if l.key == "library" or l.key.startsWith("library "): return l

proc buildWaits(a: App): Load =
  ## A load Build reads from, if one is under way: the library's door files
  ## (when the level has doors), level 0's skies and recordings.
  let p = a.proj
  if p == nil: return
  let lib = a.libraryLoading
  if lib != nil and a.objects.anyIt(it.tag == "DOOR"): return lib
  for l in a.loads:
    if l.key == "sky" and p.sky.len > 0: return l
    if l.key == "sounds" and not hasSoundCache(): return l

proc build*(a: App, play: bool) =
  if a.proj == nil or a.busy: return
  if a.proj.preview and (a.cfg.projectsDir / a.proj.folder).isProject:
    # The project of that name builds to the same CustomLevels folder.
    a.say(&"A project is named {a.proj.folder}, the folder this preview builds to: rename it to build or play the preview", true)
    return
  # Recordings the level plays (rec_ sounds, its own ambients' tracks) come
  # from level 0's sounds: read them now if nothing has yet, and wait for them.
  if not hasSoundCache() and not a.loading("sounds") and
     (a.proj.usedRecordings.len > 0 or loadAmbients(a.proj.ambientsPath).len > 0):
    a.loadSounds()
  let waits = a.buildWaits
  if waits != nil:
    # Starts by itself once that's made (if the level is still open).
    let app = a
    let p = a.proj
    if a.buildAfterLoad == 0:
      waits.done.add proc() =
        let again = app.buildAfterLoad
        app.buildAfterLoad = 0
        if app.proj == p and not app.busy: app.build(play = again == 2)
    a.buildAfterLoad = if play: 2 else: 1
    a.say((if play: "Play" else: "Build") & " starts once this is done: " & waits.loadState)
    return
  a.saveForBuild()
  var then: seq[Step]
  let spawn = a.playSpawn
  if play: then.add launchStep(a.cfg, a.proj, if spawn != nil: spawn.id else: 0)
  let p = a.proj
  try:
    a.startJob(buildJob(a.cfg, p, then), proc() =
      if play:
        let at =
          if p.startSavePoint == TrainingSavePoint: " at Combat Training"
          elif p.startSavePoint > 0: &" at save point {p.startSavePoint}"
          else: ""
        let spawnAt = if spawn != nil: &", spawn point {spawn.label} #{spawn.id}" else: ""
        a.say &"Started Oni with {p.folder}{at}{spawnAt}"
      else: a.say "Built CustomLevels/" & p.folder)
  except CatchableError as e:
    a.say(e.msg, true)

proc importLevel*(a: App, number: int, name: string) =
  if a.busy: return
  let folder = name.strip
  if folder.len == 0 or folder.contains({'/', '\\'}):
    a.say("Choose a folder name for the project", true)
    return
  try:
    createDir(a.cfg.projectsDir)
    var loaded: Project
    let j = importJob(a.cfg, number, folder, folder, proc(p: Project) = loaded = p)
    a.startJob(j, proc() = a.loadProject(loaded))
  except CatchableError as e:
    a.say(e.msg, true)

proc previewLevel*(a: App, number: int) =
  ## Opens a game level to look at, without making a project.
  if a.busy: return
  try:
    var loaded: Project
    let j = previewJob(a.cfg, number, proc(p: Project) = loaded = p)
    a.startJob(j, proc() = a.loadProject(loaded))
  except CatchableError as e:
    a.say(e.msg, true)

proc newEmptyLevel*(a: App, name: string) =
  if a.busy: return
  let folder = name.strip
  if folder.len == 0 or folder.contains({'/', '\\'}):
    a.say("Choose a folder name for the project", true)
    return
  let levels = if a.newTexLevel > 0: @[a.newTexLevel] elif a.newTexLevel < 0: @[] else: a.cfg.gameLevels
  try:
    createDir(a.cfg.projectsDir)
    var made: Project
    let j = newLevelJob(a.cfg, folder, folder, levels, a.newSky, proc(p: Project) = made = p)
    a.startJob(j, proc() = a.loadProject(made))
  except CatchableError as e:
    a.say(e.msg, true)

proc openProjectDir*(a: App, dir: string) =
  if not isProject(dir):
    a.say("Not a Catwalk project (no project.json): " & dir, true)
    return
  try:
    let p = openProject(dir)
    if p.hasGeometry:
      a.loadProject(p)
    else:
      # Projects from before geometry editing: convert their geometry first.
      a.startJob(geometryJob(a.cfg, p, proc() = a.loadProject(p)))
  except CatchableError as e:
    a.say("Could not open " & dir & ": " & e.msg, true)

proc importTextures*(a: App, files: seq[string]) =
  ## Files picked for the Texture Browser become textures of this project.
  if a.busy or a.proj == nil:
    a.say("Busy: import the textures once the current job ends", true)
    return
  let app = a
  a.startJob(importTexturesJob(a.cfg, a.proj, files, proc(names: seq[string]) =
    app.textures.add names
    app.textures.sort
    app.refreshCollections()
    if "custom" notin app.proj.textureCollections:
      app.proj.textureCollections.add "custom"
      app.proj.save()
    if names.len > 0:
      app.currentTexture = names[0]
      app.say(&"Imported {names.len} texture(s)")))

proc importDecals*(a: App, files: seq[string]) =
  ## Pictures picked for decals become decal classes of this project
  ## (project.importDecalsJob), listed under Imported decals in the Entity tab.
  if a.busy or a.proj == nil:
    a.say("Busy: import the decals once the current job ends", true)
    return
  let app = a
  a.startJob(importDecalsJob(a.cfg, a.proj, files, proc(classes: seq[string]) =
    app.refreshDecalPresets()
    app.classOnDiskRead = false     # the new classes count as the project's own
    forgetDecalClasses()
    app.browserOpen.incl ImportedDecalsGroup
    app.particleStaleCheck = true   # a picture imported again: the preview's copy too
    if classes.len > 0:
      app.say(&"Imported {classes.len} decal(s): place them from Imported decals in the Entity tab")))

proc importSounds*(a: App, files: seq[string], pick: proc(v: string) = nil) =
  ## Files picked with File > Import > Sounds become recordings of this project:
  ## every sound field lists them as rec_cw_<name>. pick: the sound field they
  ## were imported from (Import sound... in its list), which gets the first.
  if a.busy or a.proj == nil:
    a.say("Busy: import the sounds once the current job ends", true)
    return
  let app = a
  let proj = a.proj
  a.startJob(importSoundsJob(a.cfg, a.proj, files, proc(names: seq[string]) =
    app.catalog.forgetProject()
    if names.len == 0: return
    let list = names.mapIt(RecordingPrefix & it).join(", ")
    if pick != nil and app.proj == proj:
      pick(RecordingPrefix & names[0])
      app.say("Imported " & list & (if names.len > 1: " (the first is in the field; all are in every sound field)"
                                    else: ", now in the field"))
    else:
      app.say("Imported " & $names.len & " sound(s): " & list & " in every sound field")))

proc importSoundInto(a: App, o: LevelObject, pick: proc(v: string)) =
  ## Import sound... in a sound field's list: the files picked become the
  ## project's recordings, and the first goes in the field, unless its object
  ## is gone by then.
  if a.proj == nil: return
  if a.busy or a.dialog != nil:
    a.say("Busy: import the sound once the current job ends", true)
    return
  let app = a
  a.soundImportPick = proc(v: string) =
    var alive = o in app.objects
    for c in app.classes.values:
      if c == o: alive = true
    if alive: pick(v)
  a.dialog = startDialog(dkOpenFiles, "fieldsound", "Import sound", a.cfg.importDir("sounds"), @SoundFormats, "Sounds")

proc importSky*(a: App, dir: string) =
  ## A folder of faces: its popup asks which picture goes where.
  if a.busy or a.proj == nil:
    a.say("Busy: import the sky once the current job ends", true)
    return
  let files = skyFolderPictures(dir)
  if files.len == 0:
    a.say("No pictures in " & dir, true)
    return
  var names: seq[string]
  for f in files: names.add f.splitFile.name
  a.skyImportFiles = files
  a.skyImportSides = guessSides(names)
  a.skyImportTurns = newSeq[int](files.len)
  for t in a.skyImportTurns.mitems: t = -1
  a.skyImportScroll = 0
  a.skyImportFit = nil
  # Their edges show how they really fit, whatever their names say.
  if files.len in 5 .. 6:
    try:
      var pictures: seq[TgaImage]
      for f in files: pictures.add readPicture(f)
      a.skyImportFit = newSkyFit(pictures)
      var wanted: seq[int]
      for n in names: wanted.add sideByName(n)
      let fit = a.skyImportFit.arrange(wanted)
      if fit.ok: a.skyImportSides = fit.sides
    except CatchableError: a.skyImportFit = nil   # dds, tif: names and order will do.
  a.skyImportDir = dir
  a.ui.navId = ""
  a.ui.focusId = ""

proc skyImportMissing(a: App): string =
  ## The sides no picture is on yet (bottom is optional).
  var left: seq[string]
  for side in 0 .. 4:
    if side notin a.skyImportSides: left.add SkySides[side]
  left.join(", ")

proc finishSkyImport(a: App) =
  let app = a
  let fit = a.skyImportFit.turnsFor(a.skyImportSides)
  var faces: seq[tuple[file: string, side, turns: int]]
  for i, f in a.skyImportFiles:
    if a.skyImportSides[i] >= 0:
      faces.add (f, a.skyImportSides[i], if a.skyImportTurns[i] >= 0: a.skyImportTurns[i] else: fit.turns[i])
  a.startJob(importSkyJob(a.cfg, a.proj, a.skyImportDir, faces, proc(sky: string) =
    let before = app.proj.projSettings
    app.proj.sky = sky
    app.editProject("Change Sky", before)
    app.say("Imported sky " & sky)))

proc convertSky(a: App, file: string, kind: SkySource, use: bool) =
  ## One picture becomes a sky of this project, and the level's sky if use.
  let app = a
  a.startJob(convertSkyJob(a.cfg, a.proj, file, kind, proc(sky: string) =
    if use:
      let before = app.proj.projSettings
      app.proj.sky = sky
      app.editProject("Change Sky", before)
      app.say("Converted the picture and set the level's sky to " & sky)
    else:
      app.say("Converted the picture to " & sky & ": pick it under Sky in Properties")))

proc extractCollections*(a: App, levels: seq[int]) =
  ## Extracts the levels' textures; with the entity library built, their
  ## classes join it in the same job (one export of each level for both).
  if a.busy:
    a.say("Busy: enable the collection once the current job ends", true)
    return
  let app = a
  if a.libraryLoading == nil and libraryBuilt() and not libraryBusyElsewhere():
    a.startJob(addLevelsJob(a.cfg, levels, libraryDir().parentDir / "library.log", proc() = discard), proc() =
      app.refreshCollections()
      app.loadPresets())
  else:
    a.startJob(levelTexturesJob(a.cfg, levels, a.proj.buildDir / "textures.log"), proc() = app.refreshCollections())
    if a.libraryLoading != nil:
      # The library is being made: the levels' classes join it after, from
      # these textures (unless it started late enough to take them itself).
      a.startLoad("library " & levels.join(" "), "Adding levels to the entity library", proc(): Job =
        if not libraryBuilt() or libraryBusyElsewhere(): return nil
        let missing = levels.filterIt(it notin libraryLevels())
        if missing.len == 0: return nil
        addLevelsJob(app.cfg, missing, libraryDir().parentDir / "library.log", proc() = discard),
        proc() = app.loadPresets())

proc buildLibrary*(a: App) =
  ## Makes the entity library in the background (see Load).
  if a.loading("library"): return
  let app = a
  a.startLoad("library", "Building the entity library", proc(): Job =
      libraryJob(app.cfg, libraryDir().parentDir / "library.log", proc() = discard),
    proc() =
      app.loadPresets()
      app.say "Built the entity library: " & libraryDir())

proc autoBuildPreviews*(a: App) =
  ## The entity browser's tiles and the views' entity models come from the
  ## library build: when they're shown and missing or from an older version,
  ## rebuild once, unasked, whichever panel is open.
  let wanted = a.entityPreview > 0 or a.opts.models
  if a.proj != nil and wanted and not hasPreviews() and not a.loading("library") and
     not a.previewAutoBuild and not libraryBusyElsewhere():
    a.previewAutoBuild = true
    a.say "Building the entity library: level 0 and level 1 (more levels join it with their Texture Collections)"
    a.buildLibrary()

proc autoExtractSky*(a: App) =
  ## The 3D view's skybox needs level 0's sky images: extract them once,
  ## unasked, when a project with a sky is open.
  if a.opts.sky and a.proj != nil and a.proj.sky.len > 0 and not hasSkyCache() and
     not a.skyAutoBuild:
    a.skyAutoBuild = true
    let c = a.cfg
    a.startLoad("sky", "Reading level 0's skies", proc(): Job =
      skyCacheJob(c, skyDir().parentDir / "sky.log"))

var autoLoadAt: float

proc autoLoad*(a: App) =
  ## Once a level is open (its textures and geometry come first), what the
  ## views and panels show of the game is made in the background while the
  ## user works: entity models, skies, then what Realtime preview plays.
  ## Twice a second: the checks look at files.
  if a.proj == nil: return
  let now = epochTime()
  if now - autoLoadAt < 0.5: return
  autoLoadAt = now
  a.autoBuildPreviews()
  a.autoExtractSky()
  # Level 0's particles and sounds, as they take most of the first minute: with
  # Settings > General's Preload, or for a level with Particle objects (decals
  # too: their classes and pictures are in level 0's particles) or Sound objects.
  # Else they're read when first needed (Realtime preview, a sound's preview, the
  # Classes page's particles, Build).
  let preload = a.cfg.preloadLevel0
  if not hasParticleCache() and not a.particleAutoBuild and
     (preload or a.objects.anyIt(it.tag == "PART")):
    a.loadParticles()
  if not hasSoundCache() and not a.soundAutoBuild and
     (preload or a.objects.anyIt(it.tag == "SNDG")):
    a.soundAutoBuild = true
    a.loadSounds()

proc issuesFromJob(a: App): seq[string] {.discardable.} =
  ## Moves the job's "info:", "warning:" and "error:" lines into the Issues
  ## list (refreshing its checks too), leaving one line in the console.
  ## Returns the log lines it took.
  var warnings: seq[(Severity, string)]
  try:
    for l in readFile(a.job.logPath).splitLines:
      for sev in Severity:
        let tag = $sev & ": "
        if l.startsWith(tag):
          warnings.add (sev, l[tag.len .. ^1])
          result.add l
          break
  except IOError: discard
  # Only the level's own jobs (build, geometry) refresh the list unasked.
  if a.proj == nil or (warnings.len == 0 and a.job.logPath != a.proj.logPath): return
  a.findIssues(warnings)
  if a.issues.len > 0:
    var counts: seq[string]
    for sev in Severity:
      let n = a.issues.countIt(it.severity == sev)
      if n > 0: counts.add &"{n} {sev}" & (if n > 1 and sev != sevInfo: "s" else: "")
    a.say(&"{a.job.title}: {counts.join(\", \")}, listed under Issues", a.issues[0].severity == sevError)
    a.showPanel(pkIssues)

proc pollJob*(a: App) =
  if a.job == nil: return
  a.job.poll()
  case a.job.state
  of jsRunning: discard
  of jsDone:
    a.issuesFromJob()
    let j = a.job
    let done = a.jobDone
    a.job = nil
    a.jobDone = nil
    let lines = a.log.len + a.logDropped
    if done != nil: done()
    # Jobs that say nothing when done (the caches made unasked) still end in
    # the Console, else their "..." line looks like they never finished.
    if a.log.len + a.logDropped == lines:
      a.say &"{j.title}: done in {max(1, int(epochTime() - j.started + 0.5))} s"
  of jsFailed:
    let shown = a.issuesFromJob()
    a.say(a.job.error, true)
    for l in a.job.logTail(8).splitLines:
      if l notin shown: a.say("  " & l, true)
    a.showPanel(pkConsole)
    a.job = nil
    a.jobDone = nil

# --- toolbar ---------------------------------------------------------------------------

const PlayKeysTip = "In the game: PageDown/PageUp take Konoko to the next/previous player placement, " &
                    "V flies (walls stop her), Shift+V flies through everything, and the same key again lands her"

proc drawToolbar*(a: App) =
  let ui = a.ui
  let bar = rect(0, MenuBarHeight, ui.size.x, ToolbarHeight)
  ui.rect(bar, colPanelRaised)
  ui.rect(rect(0, bar.y + bar.h - 1, bar.w, 1), colBorder)
  let hasProj = a.proj != nil
  let x = 8'f32   # (the tool buttons float over the views: drawToolsBar)
  let y = bar.y + 5

  # Start point, Build and Play on the right.
  let playR = rect(ui.size.x - 104, y, 96, 28)
  let buildR = rect(playR.x - 88, y, 82, 28)
  let startR = rect(buildR.x - 184, y, 176, 28)
  let spawnR = rect(startR.x - 192, y, 184, 28)
  let can = hasProj and not a.busy
  if hasProj:
    var starts = @[0]
    if a.proj.hasTraining: starts.add TrainingSavePoint
    for n in a.savePointList:
      if not (a.proj.hasTraining and n == 1): starts.add n   # level 1's beginning
    var labels: seq[string]
    for sp in starts: labels.add a.proj.startLabel(sp)
    let pick = a.dropdown("tb.start", startR, a.proj.startLabel(a.proj.startSavePoint), labels,
                          clickFocus = false)
    if pick >= 0: a.proj.startSavePoint = starts[pick]
    ui.tip(startR, "Where Play starts the level. A save point uses the map's own saved game, else the original level's, else the map's script alone.")
    # Play's debug spawn point, when there's room left of the start point.
    if spawnR.x >= x:
      let points = a.spawnPoints
      let chosen = a.playSpawn
      var labels = @[spawnLabel(nil, points.len)]
      for o in points: labels.add spawnLabel(o, points.len)
      let pick = a.dropdown("tb.spawn", spawnR, spawnLabel(chosen, points.len), labels, clickFocus = false)
      if pick == 0: a.proj.startSpawn = 0
      elif pick > 0: a.proj.startSpawn = points[pick - 1].id
      ui.tip(spawnR, "Which player placement (a character with the IsPlayer flag) Play starts Konoko at. " &
                     "Random: Arklite picks one when the map has two or more (a multiplayer map). " &
                     "Right-click a placement for Use as Play's spawn point. A save point's script can still move her.")
  if can:
    if ui.textButton("tb.build", buildR, "Build", clickFocus = false): a.build(play = false)
    if ui.textButton("tb.play", playR, "", primary = true, clickFocus = false): a.build(play = true)
    ui.icon("play20", vec2(playR.x + 22, playR.y + playR.h / 2), colOnAccent)
    ui.text("Play", vec2(playR.x + 38, playR.y + 5), colOnAccent)
  else:
    ui.rect(buildR, colPanel)
    ui.textIn("Build", buildR, colTextDisabled, h = CenterAlign)
    ui.rect(playR, colAccentDim)
    ui.icon("play20", vec2(playR.x + 22, playR.y + playR.h / 2), colTextDisabled)
    ui.text("Play", vec2(playR.x + 38, playR.y + 5), colTextDisabled)
  if hasProj and a.proj.preview:
    ui.tip(playR, &"Build this preview into CustomLevels/{a.proj.folder} and start Oni in it (F5). Nothing is saved. " & PlayKeysTip)
    ui.tip(buildR, &"Build this preview into CustomLevels/{a.proj.folder} (F7). Nothing is saved")
  else:
    ui.tip(playR, "Save, build into CustomLevels and start Oni in this level (F5). " & PlayKeysTip)
    ui.tip(buildR, "Save and build into CustomLevels (F7)")

# --- tool bar ----------------------------------------------------------------------------
# The tools and their toggles, floating over the first view: up to three
# buttons a row, grouped by blank rows. Its right edge drags its width (1..3
# columns); dragged all the way left it hides behind a small arrow, which
# brings it back at the size it had. Its bottom edge drags its buttons' size;
# its corner both.

proc drawToolsBar*(a: App) =
  let ui = a.ui
  if a.proj == nil: return
  let body = a.toolBarBody
  if body.w <= 0: return
  ui.pushClip(body)
  defer: ui.popClip()
  let r = a.toolBarRect
  if r.w <= 0:
    # Hidden (or being dragged shut): the arrow.
    let ar = a.toolBarRestoreRect
    let hov = ui.hover(ar) and a.splitDrag.len == 0
    ui.roundedRect(rect(ar.x + 1, ar.y + 3, ar.w, ar.h), colShadow, 4)
    ui.roundedRect(ar, if hov: colHover else: colPanel, 4)
    ui.roundedBorder(ar, colBorder, 4)
    ui.icon("arrow16", vec2(ar.x + ar.w / 2, ar.y + ar.h / 2), if hov: colText else: colTextDim)
    ui.tip(ar, "Show the tool bar")
    if hov and ui.pressed():
      ui.consumeClick()
      a.toolBarHidden = false
      a.saveLayout()
  else:
    ui.roundedRect(rect(r.x + 1, r.y + 3, r.w, r.h), colShadow, 6)
    ui.roundedRect(r, colPanel, 6)
    ui.roundedBorder(r, colBorder, 6)
    let geo = a.geo != nil
    let cols = a.toolBarCols
    let side = a.toolBarButtonSide.float32
    let step = side + ToolBarGap
    let iconName = $toolBarIconSize(side.int)
    let x0 = r.x + ToolBarPad
    var col = 0
    var y = r.y + ToolBarPad
    proc nextRow() =
      if col > 0: y += step
      col = 0
    proc btn(id, icon, tip: string, enabled: bool, toggled = false): bool =
      if col == cols:
        col = 0
        y += step
      let br = rect(x0 + col.float32 * step, y, side, side)
      inc col
      if toggled: ui.rect(br, colAccentDim)
      ui.iconButton(id, br, icon & iconName, tip, enabled, toggled, clickFocus = false)
    proc tool(t: Tool, icon, tip: string, needsGeo: bool) =
      if btn("tb." & $t, icon, tip, (not needsGeo) or geo, a.tool == t): a.setTool(t)
    tool(toolSelect, "cursor", "No tool: click selects, drag moves the selection or draws a brush (W)", false)
    tool(toolRotate, "rotate", "Rotate tool (R)", false)
    tool(toolScale, "scale", "Scale tool (T)", false)
    nextRow()
    tool(toolVertex, "vertex", "Vertex tool (V)", true)
    tool(toolEdge, "edge", "Edge tool (E)", true)
    tool(toolFace, "face", "Face tool (F)", true)
    nextRow()
    ui.rect(rect(x0 + 2, y + 3, r.w - 2 * ToolBarPad - 4, 1), colSeparator)
    y += ToolBarSepH
    tool(toolBrush, "cube", "Brush tool: build a brush from points (B)", true)
    tool(toolClip, "scissors", "Clip tool (C)", true)
    tool(toolSpin, "spinextrude", "Spin extrude: turn the selected faces around an anchor, in segments", true)
    tool(toolArray, "array", "Array: copies of the selection in a row out to an end point", false)
    nextRow()
    y += step
    if btn("tb.dup", "duplicate", "Duplicate (Ctrl+D)", a.hasSelection):
      a.duplicateSelection(vec3(0, 0, 0), flash = true)
    if btn("tb.fliph", "fliph", "Flip horizontally (Ctrl+F)", a.hasSelection):
      discard a.runMenu("Flip horizontally")
    if btn("tb.flipv", "flipv", "Flip vertically (Ctrl+Alt+F)", a.hasSelection):
      discard a.runMenu("Flip vertically")
    nextRow()
    y += step
    if btn("tb.uvlock", "uvlock", "UV lock (U): textures move with geometry", true, a.uvLock):
      a.toggleUvLock()
    if btn("tb.localaxes", "localaxes", "Local axes (L): the move arrows and rotate rings follow " &
           "the selected object's own rotation and Shift+drag moves a face along its normal; off, both " &
           "stay on the world's axes", true, a.gizmoLocal):
      a.toggleGizmoLocal()
    if btn("tb.snap", "magnet", "Snap to grid (Alt+0)", true, a.snap): a.snap = not a.snap
    if btn("tb.multisnap", "multisnap", "Multisurface snapping: with several faces selected, a " &
           "Ctrl+Shift+drag cut snaps to their parallel edges", true, a.multiSnap):
      a.toggleMultiSnap()
    nextRow()
    # The grid size, a row of its own.
    let gr = rect(x0, y, cols.float32 * step - ToolBarGap, side)
    var gridItems: seq[string]
    for g in GridSizes: gridItems.add &"Grid {g:g}"
    let room = if gr.w >= 48: gr.w - 21 else: gr.w - 4
    var label = &"Grid {a.grid:g}"
    if ui.textSize(label).x > room: label = &"{a.grid:g}"
    let font = if ui.textSize(label).x <= room: FontMain else: FontSmall
    let gi = a.dropdown("tb.grid", gr, label, gridItems, clickFocus = false, font = font, compact = true)
    if gi >= 0: a.gridIndex = gi
    ui.tip(gr, "Grid size (+ larger, - smaller)")

  # Its grips: the right edge for 1 to 3 buttons a row (all the way left
  # hides it), the bottom edge for its buttons' size, the corner for both.
  let g = ToolBarGrip
  let shown = if r.w > 0: r
              else: (let s = toolBarSize(1, a.toolBarButtonSide); rect(body.x + 8, a.toolBarTop, s.x, s.y))
  let cornerR = rect(shown.x + shown.w - 3 * g, shown.y + shown.h - 3 * g, 4 * g, 4 * g)
  let rightR = rect(shown.x + shown.w - g, shown.y + 6, 2 * g, shown.h - 6 - 3 * g)
  let bottomR = rect(shown.x + 6, shown.y + shown.h - g, shown.w - 6 - 3 * g, 2 * g)
  let free = r.w > 0 and a.splitDrag.len == 0 and a.drag.kind == dkNone and not a.press.active and
             a.openDropdown.len == 0
  let hovered = if not free: "" elif ui.hover(cornerR): "toolbar.corner"
                elif ui.hover(rightR): "toolbar.right" elif ui.hover(bottomR): "toolbar.bottom" else: ""
  let active = if a.splitDrag.startsWith("toolbar."): a.splitDrag else: hovered
  if r.w > 0:
    # The corner's grip: three short diagonal lines.
    let gc = if active == "toolbar.corner": colAccent else: colTextDisabled
    for k in 1 .. 3:
      let d = k.float32 * 3
      ui.uiLine(vec2(r.x + r.w - 3 - d, r.y + r.h - 3), vec2(r.x + r.w - 3, r.y + r.h - 3 - d), gc, 1)
  let lineCol = if a.splitDrag.len > 0: colAccent else: colAccentHover
  case active
  of "toolbar.right":
    wantCursor = ResizeLeftRightCursor
    if r.w > 0: ui.rect(rect(r.x + r.w - 2, r.y + 6, 3, r.h - 12), lineCol)
  of "toolbar.bottom":
    wantCursor = ResizeUpDownCursor
    ui.rect(rect(r.x + 6, r.y + r.h - 2, r.w - 12, 3), lineCol)
  of "toolbar.corner":
    wantCursor = if a.splitDrag.len > 0: ClosedHandCursor else: OpenHandCursor
  else: discard
  if hovered.len > 0 and ui.pressed():
    ui.consumeClick()
    a.splitDrag = hovered
    a.toolBarDragCols = a.toolBarColumns
    a.toolBarDragButton = a.toolBarButton
    a.toolBarDragStep = a.toolBarButtonSide.float32 + ToolBarGap
  if a.splitDrag.startsWith("toolbar."):
    if a.splitDrag in ["toolbar.right", "toolbar.corner"]:
      # By the spacing the drag began with: the size the columns give the
      # buttons (the corner's height, the view's fit) mustn't feed back into
      # the columns, or the two flip each other every frame.
      let c = int(floor((ui.mouse.x - shown.x - ToolBarPad + ToolBarGap) / a.toolBarDragStep + 0.5))
      a.toolBarDragCols = clamp(c, 0, ToolBarMaxCols)
    if a.splitDrag in ["toolbar.bottom", "toolbar.corner"]:
      a.toolBarDragButton = toolBarButtonFor(max(1, a.toolBarCols), ui.mouse.y - shown.y)
    if not ui.window.buttonDown[MouseLeft]:
      # Hidden, it keeps its size for the arrow to bring back.
      let hides = a.splitDrag in ["toolbar.right", "toolbar.corner"] and a.toolBarDragCols == 0
      if hides: a.toolBarHidden = true
      elif a.splitDrag in ["toolbar.right", "toolbar.corner"]: a.toolBarColumns = a.toolBarDragCols
      # (what it shows: dragged past the view's bottom, the size that fits)
      if not hides and a.splitDrag in ["toolbar.bottom", "toolbar.corner"]: a.toolBarButton = a.toolBarButtonSide
      a.splitDrag = ""
      a.saveLayout()

# --- tool options strip -----------------------------------------------------------------

proc parseVec(s: string): (bool, Vec3) =
  let parts = strutils.splitWhitespace(s.replace(",", " "))
  if parts.len != 3: return
  try: (true, vec3(evalMath(parts[0]), evalMath(parts[1]), evalMath(parts[2])))
  except CatchableError: (false, vec3(0, 0, 0))

# --- ratio locks ---------------------------------------------------------------------------
# Every vector field (not a color) has a lock: on, changing one of its values
# in any way (typed, worked out, stepped with the wheel or Up/Down, by a
# viewport handle that edits the same value) scales the others with it, so
# their ratio holds. The lock is the field's, for every object (ratio keys
# below), and is kept with the layout.

const
  PoseLockKeys = ["Position", "Rotation", "Scale"]   ## Objects' pose rows (PoseKind order).
  FaceShiftLock* = "Face Shift"
  FaceScaleLock* = "Face Scale"
  LockW = 24'f32   ## The lock button, at the right of a row's name column.

proc fieldLockKey(tag: string, fld: ObjectField): string =
  ## A vector field's ratio key: the same field of every object of that type.
  tag & " " & stripIndices(fld.path) & (if fld.attr.len > 0: " ." & fld.attr else: "")

proc tripleOf(o: LevelObject, fld: ObjectField): tuple[key: string, axis: int, parts: seq[ObjectField]] =
  ## A vector kept in three number fields, one per axis: a patrol point's X, Y
  ## and Z, a particle emitter's Offset X, Y and Z, Drift's DirX, DirY and DirZ.
  ## parts in X Y Z order and fld's axis in it; no key when fld isn't one.
  if fieldType(o.tag, fld.path, fld.attr).kind != fkNumber: return
  var base, leaf: string
  if fld.attr.len > 0:
    if fld.attr notin ["X", "Y", "Z"]: return
    leaf = fld.attr
  else:
    let cut = fld.path.rfind('/')
    leaf = fld.path[cut + 1 .. ^1]
    base = fld.path[0 .. cut]
  if leaf.len == 0 or leaf[^1] notin {'X', 'Y', 'Z'}: return
  let stem = leaf[0 ..< leaf.high]
  for k, c in "XYZ":
    var found = false
    for f in o.fields:
      let hit = if fld.attr.len > 0: f.path == fld.path and f.attr == $c
                else: f.attr.len == 0 and f.path == base & stem & $c
      if hit:
        result.parts.add f
        found = true
        break
    if not found:
      result.parts.setLen 0
      return
  result.axis = "XYZ".find(leaf[^1])
  result.key = o.tag & " " & stripIndices(if fld.attr.len > 0: fld.path & " ." & stem else: base & stem) & "XYZ"

proc ratioLockButton(a: App, id, key: string, r: Rect) =
  ## A vector field's lock (see above); id is the row's, key the field's.
  let on = a.ratioLocked(key)
  if a.ui.iconButton("ratio." & id, r, if on: "lock16" else: "unlock16",
                     if on: "Ratio locked: changing one value scales the others with it. Click to unlock."
                     else: "Lock the ratio: changing one value will scale the others with it", toggled = on):
    if on: a.ratioLocks.excl key else: a.ratioLocks.incl key
    a.saveLayout()

proc lockLabel(a: App, id, key, name: string, lr: Rect, tip = "") =
  ## A vector row's name in lr, its lock at lr's right end.
  let ui = a.ui
  let nr = rect(lr.x, lr.y, lr.w - LockW, lr.h)
  ui.textIn(ui.ellipsize(name, nr.w - 6, FontSmall), nr, colTextDim, FontSmall)
  if tip.len > 0: ui.tip(nr, tip)
  a.ratioLockButton(id, key, rect(lr.x + lr.w - LockW + 1, lr.y + 2, LockW - 2, lr.h - 4))

proc lockName(a: App, id, key, name: string, x, y, w: float32, tip = ""): Rect =
  ## propName with the field's ratio lock.
  let kw = w * KeyShare
  let ind = propIndent()
  a.lockLabel(id, key, name, rect(x + ind, y, kw - ind, 26), tip)
  rect(x + kw, y, w - kw, 26)

type FieldTrail = object
  ## Properties' fields under headings, as the Classes page has them: a field
  ## at OSD/Animation/Sound shows as Sound under an Animation heading.
  scope: string        ## Fold keys start with it: the objects' type.
  parts: seq[string]   ## The headings around the last field, outermost first,
  open: seq[bool]      ## and whether each shows what's under it.
  base: int            ## propDepth outside them.

proc fieldTrail(scope: string): FieldTrail = FieldTrail(scope: "f:" & scope, base: propDepth)

proc fieldParts(path: string, tag = ""): seq[string] =
  ## A field's path as the rows name it (no OSD/, which every object has).
  ## Header/Flags (Locked, PlacedInGame...) and the type's own OSD/Flags
  ## (IsPlayer...) are told apart: Object flags, and Character flags (with
  ## the objects' type; plain Flags when they are of more than one type).
  if path == "Header/Flags": return @["Object flags"]
  if path == "OSD/Flags" and tag.len > 0 and tag != "*": return @[typeName(tag) & " flags"]
  (if path.startsWith("OSD/"): path[4 .. ^1] else: path).split('/')

proc fieldLeaf(path, attr: string, tag = ""): string =
  ## A field's row name under its headings: its own name (and attribute).
  fieldParts(path, tag)[^1] & (if attr.len > 0: " ." & attr else: "")

proc fieldName(path, attr: string, tag = ""): string =
  ## What the Properties search matches: the field's path as the rows name it.
  fieldParts(path, tag).join("/") & (if attr.len > 0: " ." & attr else: "")

proc fieldHeads(a: App, t: var FieldTrail, path: string, x: float32, y: var float32, w: float32): bool =
  ## The headings over the field at path, drawn where they begin, and propDepth
  ## for its row. False when one of them is folded: the row isn't drawn.
  var parts = fieldParts(path, t.scope[2 .. ^1])
  discard parts.pop()
  var common = 0
  while common < t.parts.len and common < parts.len and t.parts[common] == parts[common]: inc common
  t.parts.setLen common
  t.open.setLen common
  for d in common ..< parts.len:
    t.parts.add parts[d]
    if t.open.len > 0 and not t.open[^1]:
      t.open.add false   # (in a folded one: not drawn)
      continue
    propDepth = t.base + d
    t.open.add a.propHeading(t.scope & ":" & parts[0 .. d].join("/"), parts[d], x, y, w)
  propDepth = t.base + t.parts.len
  result = t.open.allIt(it)

proc close(t: var FieldTrail) =
  ## After the fields: the rows that follow are outside the headings.
  propDepth = t.base
  t.parts.setLen 0
  t.open.setLen 0

proc rowLockKey(objs: seq[LevelObject], fld: ObjectField): string =
  ## The ratio key of a typed field's row that shows a lock: a pair of
  ## numbers (a decal's DecalScale) or the X of a three-field vector.
  let ft = fieldType(objs[0].tag, fld.path, fld.attr)
  if ft.kind == fkPair: return fieldLockKey(objs[0].tag, fld)
  let t = objs[0].tripleOf(fld)
  if t.key.len > 0 and t.axis == 0: t.key else: ""

proc commitTriple(a: App, objs: seq[LevelObject], fld: ObjectField, value: string, decimals: int): bool =
  ## A three-field vector's field set on every object with its ratio locked:
  ## the other two follow, each object's from its own. False when fld isn't
  ## one or isn't locked. An object whose three aren't all numbers (a
  ## particle variable's name) only takes value.
  let t = objs[0].tripleOf(fld)
  if t.key.len == 0 or not a.ratioLocked(t.key): return false
  result = true
  let ft = fieldType(objs[0].tag, fld.path, fld.attr)
  var nv: float
  try: nv = parseFloat(value.strip)
  except ValueError: return false
  var changed: seq[LevelObject]
  var before: seq[string]
  for o in objs:
    let ot = o.tripleOf(fld)
    var sets: seq[(ObjectField, string)]
    var old: seq[float]
    for f in ot.parts:
      try: old.add parseFloat(f.value.strip)
      except ValueError: break
    if ot.key.len == 0 or old.len < 3:
      for f in o.fields:
        if f.path == fld.path and f.attr == fld.attr: sets.add (f, value)
    else:
      let v = keepRatio(old, ot.axis, nv, ft.lo, ft.hi)
      for k, f in ot.parts: sets.add (f, fmtNumber(v[k], decimals))
    var first = true
    for (f, s) in sets:
      if s == f.value: continue
      if first:
        changed.add o
        before.add o.snapshot
        first = false
      o.setField(f, s)
    o.syncFromNode()
  if changed.len > 0:
    a.push editCmd("Edit " & fld.path.split('/')[^1], changed, before)

var vecTextBefore: Table[string, string]   ## vecTextLock: each "x y z" field's text when it was focused.

proc vecTextLock(a: App, id, key: string, ev: set[EditEvent], text: var string) =
  ## A tool's "x y z" field with its ratio locked: when one number was changed,
  ## the other two follow it (several changed: taken as typed). Call right
  ## after the field, before its commit is used.
  if eeFocused in ev: vecTextBefore[id] = text
  if eeCommitted notin ev: return
  if a.ratioLocked(key):
    let (ok0, v0) = parseVec(vecTextBefore.getOrDefault(id, text))
    let (ok1, v1) = parseVec(text)
    if ok0 and ok1:
      var (axis, n) = (-1, 0)
      for i in 0 .. 2:
        if v0[i] != v1[i]: (axis, n) = (i, n + 1)
      if n == 1: text = fmtVec(keepRatio(v0, axis, v1[axis]))
  vecTextBefore[id] = text

proc toolLock(a: App, id, key: string, x: var float32, y: float32) =
  ## A tool's "x y z" field's lock, after it on the strip.
  a.ratioLockButton(id, key, rect(x - 4, y, 24, 24))
  x += 24

proc setFov(a: App, degrees: float) =
  for i in 0 .. 3:
    if a.views[i].cam.kind == vk3D: a.views[i].cam.fovY = degrees.float32.degToRad

const
  OverlaysColorId = "overlays.gridcolor"

proc drawOverlays(a: App, anchor: Rect) =
  ## Blender's Viewport Overlays popover, under its button in a view header: the grid's look
  ## (the same config values as View > Settings > View > Grid, saved as they
  ## change), Entity directions, the 3D camera's FOV and near clip, and the Poly count.
  ## A click outside it or Esc closes it.
  let ui = a.ui
  const
    Pad = 10'f32
    LabelW = 78'f32
    ValueW = 46'f32
    RowH = 28'f32
    W = 300'f32
  let h = Pad + 26 + RowH * 5 + 8 + 26 + RowH + 8 + 26 + RowH * 2 + 8 + 26 + RowH + Pad - 6
  var box = rect(anchor.x + anchor.w - W, anchor.y + anchor.h + 4, W, h)
  box.x = max(4'f32, box.x)
  let pb = pickerBox()
  let overPicker = pb.w > 0 and ui.mouse.inside(pb)
  let inside = ui.mouse.inside(box)
  let w = ui.window
  if a.modalOpen:
    a.overlaysOpen = false
  elif not eyedropperActive() and not eyedropperJustEnded() and not inside and not overPicker and
       not ui.mouse.inside(anchor) and
       (w.buttonPressed[MouseLeft] or w.buttonPressed[MouseRight] or w.buttonPressed[MouseMiddle]):
    # Closes it and goes on to what's under it.
    a.overlaysOpen = false
  elif w.buttonPressed[KeyEscape] and ui.focusId.len == 0 and pb.w == 0 and not eyedropperJustEnded():
    a.overlaysOpen = false
    ui.captured = true   # the Esc only closes it
  if not a.overlaysOpen: return
  let c = addr a.cfg
  let wasHit = ui.popupHit
  ui.popupHit = overPicker   # its own widgets take the mouse, unless the picker is over them
  ui.popupRect = box
  ui.sk.pushLayer(PopupsLayer)
  ui.sk.pushRawClipRect(rect(0, 0, ui.size.x, ui.size.y))   # It may reach past the Viewport panel.
  ui.hitClips.add rect(0, 0, ui.size.x, ui.size.y)
  ui.rect(rect(box.x + 3, box.y + 3, box.w, box.h), colShadow)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  let x = box.x + Pad
  let iw = box.w - 2 * Pad
  var y = box.y + Pad
  proc label(s: string) = ui.textIn(s, rect(x, y, LabelW, 24), colText)
  proc slider(id, name: string, value: var float, lo, hi, step: float, shown: string, tip: string) =
    label name
    let sr = rect(x + LabelW + 6, y, iw - LabelW - ValueW - 18, 24)   # room for the knob at both ends
    if ui.slider(id, sr, value, lo, hi, step): a.overlaysUnsaved = true
    ui.textIn(shown, rect(x + iw - ValueW, y, ValueW, 24), colTextDim, h = RightAlign)
    ui.tip(rect(x, y, iw, 24), tip)
    y += RowH
  ui.groupHeader(vec2(x, y), iw, "Grid")
  y += 26
  var show = a.showGrid
  if ui.checkbox("overlays.show", vec2(x, y), "Show grid", show): a.showGrid = show
  ui.textIn("0", rect(x, y, iw, 22), colTextDisabled, FontSmall, h = RightAlign)
  y += RowH
  label "Color"
  if not pickerOpen(OverlaysColorId): a.fieldText[OverlaysColorId] = fmtRgb(c.gridColor)
  let app = a
  let target = ColorTarget(
    live: proc(col: RGB) =
      for i in 0 .. 2: app.cfg.gridColor[i] = clamp(col[i], 0, 255)
      app.overlaysUnsaved = true,
    done: proc(changed: bool) = discard)
  let ev = ui.colorField(OverlaysColorId, rect(x + LabelW, y, iw - LabelW, 24), a.fieldText[OverlaysColorId], target)
  if eeCommitted in ev:
    let (ok, col) = parseColor(a.fieldText[OverlaysColorId])
    if ok: target.live(col)
  y += RowH
  slider("overlays.opacity", "Opacity", c.gridOpacity, 0, 1, 0.01, $int(round(c.gridOpacity * 100)) & "%",
         "How strong the grid lines are, in the 2D and 3D views")
  slider("overlays.thickness", "Thickness", c.gridThickness, MinGridThickness, MaxGridThickness, 0.5,
         &"{c.gridThickness:.1f}", "Line width in pixels, in the 2D and 3D views")
  var on3D = c.gridColor3D
  if ui.checkbox("overlays.color3d", vec2(x, y), "Color on the 3D faces too", on3D):
    c.gridColor3D = on3D
    a.overlaysUnsaved = true
  ui.tip(rect(x, y, iw, 22), "Off: the 3D grid is black or white, whichever shows on each texture " &
    "(TrenchBroom's choice)")
  y += RowH + 8
  ui.groupHeader(vec2(x, y), iw, "Objects")
  y += 26
  var dirs = a.showDirections
  if ui.checkbox("overlays.directions", vec2(x, y), "Entity directions", dirs): a.showDirections = dirs
  ui.tip(rect(x, y, iw, 22), "Arrows showing where characters, flags and other entities face")
  y += RowH + 8
  ui.groupHeader(vec2(x, y), iw, "Camera")
  y += 26
  let fovBefore = c.fov
  slider("overlays.fov", "FOV", c.fov, 30, 120, 1, $int(c.fov) & "°",
         "Vertical field of view of the 3D views (View > Settings > View > FOV). " &
         "Shift+wheel zooms one view; Ctrl+Alt+Z goes back to this")
  if c.fov != fovBefore: a.setFov(c.fov)
  let nearShown = if abs(c.nearClip - round(c.nearClip)) < 0.05: $int(round(c.nearClip))
                  else: &"{c.nearClip:.1f}"
  slider("overlays.nearclip", "Near clip", c.nearClip, MinNearClip, MaxNearClip, 0.1, nearShown,
         "How close to the 3D camera things start to show, in world units (Oni's own is 2). " &
         "Higher sees through walls you're close to; lower can make far faces flicker")
  y += 8
  ui.groupHeader(vec2(x, y), iw, "Statistics")
  y += 26
  var polys = a.showPolyCount
  if ui.checkbox("overlays.polycount", vec2(x, y), "Poly count", polys): a.showPolyCount = polys
  ui.tip(rect(x, y, iw, 22), "Vertices, edges, tris and quads in the view's top right corner: " &
    "selected / in the level as Build makes it (hidden things left out)")
  discard ui.hitClips.pop()
  ui.sk.popClipRect()
  ui.sk.popLayer()
  ui.popupHit = wasHit
  let mine = ui.activeId.startsWith("overlays.")
  if (inside and not overPicker) or mine:
    ui.captured = true   # the views under it don't take the mouse
    if inside and not overPicker and ui.window.buttonPressed[MouseLeft]: ui.consumeClick()
  if a.overlaysUnsaved and not mine and not pickerOpen(OverlaysColorId):
    a.overlaysUnsaved = false
    try: a.cfg.save()
    except CatchableError as e: a.say("Couldn't save the settings: " & e.msg, true)

proc polyCount(a: App): tuple[sel, total: PolyCount]

proc drawPolyCount(a: App) =
  ## Blender's Statistics overlay, in the top right corner of the 3D view (else
  ## of the first view showing): "Vertices 8/1,234", then Edges, Tris and Quads,
  ## selected / in the level as Build makes it. Below the tool options row (and
  ## its hint) where they'd meet. Only text, so clicks go through to the view.
  a.polyCountRect = rect(0, 0, 0, 0)   # a slice slider goes under it (sliceBarRect)
  if not a.showPolyCount or a.proj == nil: return
  var view = -1
  for i in 0 .. 3:
    if a.views[i].rect.w < 2: continue
    if view < 0 or a.views[i].cam.kind == vk3D and a.views[view].cam.kind != vk3D: view = i
  if view < 0: return
  let ui = a.ui
  let b = a.views[view].viewBody
  let (s, t) = a.polyCount
  proc n(x: int): string = insertSep($x, ',')
  let rows = [("Vertices", &"{n(s.verts)}/{n(t.verts)}"), ("Edges", &"{n(s.edges)}/{n(t.edges)}"),
              ("Tris", &"{n(s.tris)}/{n(t.tris)}"), ("Quads", &"{n(s.quads)}/{n(t.quads)}")]
  var labelW, valueW: float32
  for (l, v) in rows:
    labelW = max(labelW, ui.textSize(l).x)
    valueW = max(valueW, ui.textSize(v).x)
  let lineH = ui.textSize("Ag").y + 2
  let w = labelW + 16 + valueW
  let right = b.x + b.w - 12
  var y = b.y + 10
  for r in [a.toolRowRect, a.toolHintRect]:
    if r.w > 0 and r.x + r.w > right - w and r.x < right and r.y + r.h + 6 > y: y = r.y + r.h + 6
  if w + 24 > b.w or y + lineH * rows.len.float32 > b.y + b.h: return
  a.polyCountRect = rect(right - w, y, w, lineH * rows.len.float32)
  for (l, v) in rows:
    let vw = ui.textSize(v).x
    for (dx, col) in [(1'f32, colShadow), (0'f32, colText)]:
      ui.text(l, vec2(right - w + dx, y + dx), col)
      ui.text(v, vec2(right - vw + dx, y + dx), col)
    y += lineH

proc faded(c: ColorRGBX, f: float32): ColorRGBX =
  ## A premultiplied color at f of its opacity.
  rgbx(uint8(c.r.float32 * f), uint8(c.g.float32 * f), uint8(c.b.float32 * f), uint8(c.a.float32 * f))

proc drawLoadLines(a: App) =
  ## What loads in the background, in the view the Poly count goes in, at its
  ## place (under it while it's shown): "Loading particles.....30%" (waiting
  ## before its turn), then "Loading particles.....done" for LoadLineHold
  ## seconds, fading out until LoadLineGone. Only text, so clicks go through.
  a.loadLinesRect = rect(0, 0, 0, 0)
  let now = epochTime()
  a.loadsEnded.keepItIf(now - it.at < LoadLineGone)
  if a.proj == nil or (a.loads.len == 0 and a.loadsEnded.len == 0): return
  var lines: seq[tuple[text: string, col: ColorRGBX, f: float32]]
  for l in a.loads:
    lines.add ("Loading " & l.loadName & "....." & (if l.job == nil: "waiting" else: $l.loadPercent & "%"),
               colText, 1'f32)
  for e in a.loadsEnded:
    let f = clamp(float32(LoadLineGone - (now - e.at)), 0, 1)   # 1 until LoadLineHold, then down to 0
    lines.add ("Loading " & e.name & "....." & (if e.failed: "failed" else: "done"),
               (if e.failed: colError else: colText), f)
  var view = -1
  for i in 0 .. 3:
    if a.views[i].rect.w < 2: continue
    if view < 0 or a.views[i].cam.kind == vk3D and a.views[view].cam.kind != vk3D: view = i
  if view < 0: return
  let ui = a.ui
  let b = a.views[view].viewBody
  let lineH = ui.textSize("Ag").y + 2
  var w = 0'f32
  for l in lines: w = max(w, ui.textSize(l.text).x)
  let right = b.x + b.w - 12
  var y = b.y + 10
  for r in [a.toolRowRect, a.toolHintRect]:
    if r.w > 0 and r.x + r.w > right - w and r.x < right and r.y + r.h + 6 > y: y = r.y + r.h + 6
  if a.polyCountRect.w > 0: y = a.polyCountRect.y + a.polyCountRect.h + lineH / 2
  if w + 24 > b.w or y + lineH * lines.len.float32 > b.y + b.h: return
  a.loadLinesRect = rect(right - w, y, w, lineH * lines.len.float32)
  for l in lines:
    let x = right - ui.textSize(l.text).x
    ui.text(l.text, vec2(x + 1, y + 1), colShadow.faded(l.f))
    ui.text(l.text, vec2(x, y), l.col.faded(l.f))
    y += lineH

proc drawSliceBars(a: App) =
  ## Each Top, Front and Side view's slice slider, down its right edge
  ## (viewtools.sliceBarRect), with two knobs (appstate's 2D view slices):
  ## the top one, dragged down, hides what lies nearest the viewer; the bottom
  ## one, dragged up, what lies farthest; what's between them shows and takes
  ## clicks. Its range is the level's depth; the red mark beside it is the
  ## selection's. A knob follows the mouse (Shift: a quarter as far), on the
  ## grid while snapping, never past the other; a click off the knobs brings
  ## the nearer one there, and the wheel moves that one a grid step. Right
  ## click: a knob goes back to its end, elsewhere a menu with Reset (both).
  ## A second click on the same spot soon after shows everything again.
  let ui = a.ui
  a.sliceHot = -1
  if a.proj == nil: return
  let viewBusy = a.drag.kind != dkNone or a.press.active
  for vi in 0 .. 3:
    let r = a.sliceBarRect(vi)
    if r.w <= 0: continue
    let kind = a.views[vi].cam.kind
    let id = "slice." & $vi
    let (lo, hi) = a.sliceRange(kind)
    let (y0, y1) = (r.y + SliceKnobH / 2 + 4, r.y + r.h - SliceKnobH / 2 - 4)
    proc yOf(d: float32): float32 =
      ## Where depth d sits on the bar (no near cut: the top, no far cut: the bottom).
      if d == Inf: y0 elif d == -Inf: y1 else: y0 + clamp((hi - d) / (hi - lo), 0, 1) * (y1 - y0)
    proc depthAt(y: float32): float32 = hi - clamp((y - y0) / max(y1 - y0, 1), 0, 1) * (hi - lo)
    proc put(far: bool, d: float32) =
      ## A cut at depth d: on the grid while snapping, never past the other
      ## cut, gone at its own end of the bar.
      var v = d
      if a.snap: v = round(v / a.grid) * a.grid
      if far:
        v = min(v, min(a.slice2D[kind], hi))
        a.sliceFar2D[kind] = if v <= lo + 1e-4: -Inf.float32 else: v
      else:
        v = max(v, max(a.sliceFar2D[kind], lo))
        a.slice2D[kind] = if v >= hi - 1e-4: Inf.float32 else: v
    let (nearY, farY) = (yOf(a.slice2D[kind]), yOf(a.sliceFar2D[kind]))
    proc nearerFar(y: float32): bool =
      ## Whether the far knob is the one nearer y (on top of each other: the
      ## one on y's side).
      y >= (nearY + farY) / 2
    proc knobAt(y: float32): int =
      ## The knob at height y: 0 the near one, 1 the far one, -1 neither.
      let onNear = abs(y - nearY) <= SliceKnobH / 2 + 3
      let onFar = abs(y - farY) <= SliceKnobH / 2 + 3
      if onNear and onFar: (if nearerFar(y): 1 else: 0)
      elif onNear: 0
      elif onFar: 1
      else: -1
    let hov = ui.hover(r) and not viewBusy
    if hov and ui.pressed():
      ui.consumeClick()
      let now = epochTime()
      if a.sliceClick.view == vi and now - a.sliceClick.time < 0.4 and abs(ui.mouse.y - a.sliceClick.y) <= 4:
        a.slice2D[kind] = Inf
        a.sliceFar2D[kind] = -Inf
        a.sliceClick = (0.0, -1, 0'f32)
      else:
        a.sliceClick = (now, vi, ui.mouse.y)
        ui.activeId = id
        let k = knobAt(ui.mouse.y)
        if k >= 0:
          # It stays where it is under the mouse and follows it from there.
          a.sliceDrag = (k == 1, (if k == 1: farY else: nearY), ui.mouse.y)
        else:
          # Off the knobs: the nearer one comes to the mouse.
          let far = nearerFar(ui.mouse.y)
          a.sliceDrag = (far, ui.mouse.y, ui.mouse.y)
          put(far, depthAt(ui.mouse.y))
    let active = ui.activeId == id
    if active and ui.down() and ui.mouse.y != a.sliceDrag.lastY:
      # Shift: a quarter as far as the mouse, from wherever the knob is.
      a.sliceDrag.y += (ui.mouse.y - a.sliceDrag.lastY) * (if a.window.shiftDown: 0.25'f32 else: 1)
      a.sliceDrag.lastY = ui.mouse.y
      put(a.sliceDrag.far, depthAt(a.sliceDrag.y))
    if hov and not ui.scrollConsumed and ui.wheelNotches != 0:
      # A notch down moves the nearer knob a grid step down.
      let far = nearerFar(ui.mouse.y)
      let cur = if far: a.sliceFar2D[kind] else: a.slice2D[kind]
      put(far, (if cur == Inf: hi elif cur == -Inf: lo else: cur) - ui.wheelNotches * a.grid)
      ui.scrollConsumed = true
    if hov and ui.pressed(MouseRight):
      case knobAt(ui.mouse.y)
      of 0: a.slice2D[kind] = Inf
      of 1: a.sliceFar2D[kind] = -Inf
      else:
        a.ctx = CtxMenu(pos: ui.mouse, view: vi, face: -1, slice: true)
        a.menuSys.openContext(ui.mouse)
    if hov or active:
      a.sliceHot = vi
      wantCursor = ResizeUpDownCursor
    # Drawing: what the cuts hide in the accent color, the knobs over it.
    let (near, far) = (a.slice2D[kind], a.sliceFar2D[kind])
    let (ny, fy) = (yOf(near), yOf(far))
    let cx = floor(r.x + r.w / 2)
    ui.roundedRect(rect(r.x + 1, r.y + 2, r.w, r.h), colShadow, 5)
    ui.roundedRect(r, colPanel, 5)
    ui.roundedBorder(r, if hov or active: colAccent else: colBorder, 5)
    ui.rect(rect(cx - 2, y0, 4, y1 - y0), colTrack)
    if near < Inf: ui.rect(rect(cx - 2, y0, 4, ny - y0), colAccent)
    if far > -Inf: ui.rect(rect(cx - 2, fy, 4, y1 - fy), colAccent)
    let (sok, slo, shi) = a.selectionBounds
    if sok:
      let (d0, d1) = (kind.depth(slo), kind.depth(shi))
      let (ya, yb) = (yOf(max(d0, d1)), yOf(min(d0, d1)))
      ui.rect(rect(cx - 7, ya - 1, 3, max(yb - ya, 0) + 2), pm(255, 70, 70, 220))
    let hovered = if hov and not active: knobAt(ui.mouse.y) else: -1
    let dragged = if active: (if a.sliceDrag.far: 1 else: 0) else: -1
    # The one the mouse has drawn last, over the other.
    let order = if dragged == 0 or hovered == 0: [1, 0] else: [0, 1]
    for k in order:
      let (y, cut) = if k == 0: (ny, near < Inf) else: (fy, far > -Inf)
      let col = if k == hovered or k == dragged: colWhite elif cut: colAccent else: colTextDim
      ui.roundedRect(rect(cx - 8, y - SliceKnobH / 2, 16, SliceKnobH), col, 3)
    # Their positions, left of the bar, kept apart when the knobs meet.
    var labels: seq[tuple[text: string, y: float32, cut: bool]]
    for (k, y, d, cut) in [(0, ny, near, near < Inf), (1, fy, far, far > -Inf)]:
      if cut or dragged == k:
        let text = if cut: sliceLabel(kind, d) else: "No cut"
        labels.add (text, y, cut)
    if labels.len == 2 and labels[1].y - labels[0].y < 20:
      let mid = (labels[0].y + labels[1].y) / 2
      labels[0].y = mid - 10
      labels[1].y = mid + 10
    for l in labels:
      let sz = ui.textSize(l.text, FontSmall) + vec2(10, 4)
      ui.chip(l.text, vec2(r.x - 4 - sz.x / 2, l.y), pm(20, 22, 26, 225), if l.cut: colAccent else: colTextDim)
    let (axis, sign) = kind.sliceAxis
    let (front, back) = if kind == vkTop: ("above", "below")
                        else: ("in front (toward " & (if sign > 0: "+" else: "-") & axis & ")", "behind")
    if not active:
      ui.tip(r, "Slice: the top knob, dragged down, hides what's " & front & "; the bottom one, dragged " &
                "up, what's " & back & ". What's between them shows and takes clicks. Shift+drag moves " &
                "a knob 4× finer, the wheel the nearer one a grid step. Right-click a knob to put it " &
                "back, elsewhere for Reset. The red mark is the selection's depth")

proc sliceTree(a: App, vi: int): MenuNode =
  ## Right click on a 2D view's slice slider, off its knobs: Reset (both cuts).
  result = newMenuRoot()
  if vi notin 0 .. 3 or a.views[vi].cam.kind == vk3D: return
  let k = a.views[vi].cam.kind
  result.item("Reset", enabled = a.slice2D[k] < Inf or a.sliceFar2D[k] > -Inf,
              action = proc() =
                a.slice2D[k] = Inf
                a.sliceFar2D[k] = -Inf)

const ToolRowRight = 10'f32   ## Room after the controls, at the row's right end.

proc drawToolOptions*(a: App) =
  ## The row floating at the top of the tool bar's view, right of it: settings for the current tool
  ## (TrenchBroom's info bar), nothing else. As wide as its controls (measured as they're drawn, used
  ## from the next frame), no wider than its view leaves it.
  let ui = a.ui
  let r = a.toolRowRect
  if r.w <= 0: return
  let maxW = a.toolRowMaxW
  ui.roundedRect(rect(r.x + 1, r.y + 3, r.w, r.h), colShadow, 6)
  ui.roundedRect(r, colPanel, 6)
  ui.roundedBorder(r, colBorder, 6)
  var x = r.x + 10
  let y = r.y + 4
  proc label(s: string) =
    ui.text(s, vec2(x, y + 5), colTextDim, FontSmall)
    x += ui.textSize(s, FontSmall).x + 8
  proc button(id, s: string): bool =
    let w = ui.textSize(s).x + 24
    result = ui.textButton(id, rect(x, y, w, 24), s)
    x += w + 6
  proc gap() =
    x += 6
    ui.rect(rect(x, y + 5, 1, 14), colSeparator)
    x += 13
  var hintText = ""
  proc hint(s: string) =
    ## Drawn in its own row under this one (after the controls), so a hint
    ## that changes never moves them.
    hintText = s
  ui.pushClip(rect(r.x, r.y, max(0'f32, r.w - ToolRowRight), r.h))
  case a.tool
  of toolSelect:
    proc toggle(id, icon, tip: string, on: bool, size = 20): bool =
      ## A toolbar-style toggle button (TrenchBroom's bitmap toggle buttons).
      let r = rect(x, y, 26, 24)
      if on: ui.rect(r, colAccentDim)
      result = ui.iconButton(id, r, icon & $size, tip, true, on, clickFocus = false)
      x += 28
    label "Shape"
    for s in ShapeKind:
      if toggle("opt.shape." & $s.ord, "shape" & ($s).toLowerAscii, $s, a.shape == s, 24):
        a.shape = s
    gap()
    if toggle("opt.shapegroup", "group",
              "Group the created brushes if the shape consists of more than one brush", a.shapeGroup):
      a.toggleShapeGroup()
    x += 4
    proc inertField(r: Rect, s: string) =
      ## A field that takes nothing (Qt's disabled spin box).
      ui.rect(r, colBackground)
      ui.border(r, colBorder)
      ui.textIn(s, rect(r.x + 6, r.y, r.w - 12, r.h), colTextDisabled)
    case a.shape
    of shCylinder:
      # TrenchBroom's DrawShapeToolCylinderShapeExtensionPage.
      gap()
      label "Axis"
      let axr = rect(x, y, 56, 24)
      let ax = a.dropdown("opt.shapeaxis", axr, ["X", "Y", "Z"][a.shapeAxis], @["X", "Y", "Z"])
      if ax >= 0: a.shapeAxis = ax
      ui.tip(axr, "The axis the cylinder runs along (Y is up)")
      x += 64
      label "Sides"
      if a.shapeCircle == cmScalable:
        var counts: seq[string]
        for n in ScalableSides: counts.add $n
        let p = a.dropdown("opt.precision", rect(x, y, 64, 24), counts[a.shapePrecision], counts)
        if p >= 0: a.shapePrecision = p
        x += 72
      else:
        discard ui.numberField("opt.sides", rect(x, y, 72, 24), a.shapeSides, 1, 3, 96)
        x += 80
      for m in CircleMode:
        let icon = case m
                   of cmEdgeAligned: "circleedge"
                   of cmVertexAligned: "circlevertex"
                   of cmScalable: "circlescalable"
        # 24 pixels, as TrenchBroom's: at 20 the octagons look round.
        if toggle("opt.circle." & $m.ord, icon, $m, a.shapeCircle == m, 24):
          let c = a.shapeCircleOf.convertCircle(m)
          a.shapeCircle = c.mode
          a.shapeSides = c.sides.float
          a.shapePrecision = c.precision
      gap()
      discard ui.checkbox("opt.hollow", vec2(x, y + 1), "Hollow", a.shapeHollow)
      x += 32 + ui.textSize("Hollow").x
      label "Thickness"
      if a.shapeHollow:
        discard ui.numberField("opt.thickness", rect(x, y, 72, 24), a.shapeThickness, 1, 0.125, 128,
                               decimals = -1)
      else:
        inertField(rect(x, y, 72, 24), fmtNumber(a.shapeThickness, -1))
      x += 80
      # Not TrenchBroom's: each end as a triangle fan (Blender's cap fill).
      # Hollow cylinders have no round ends to fill, so it waits greyed out.
      gap()
      const FanLabel = "Triangle fan"
      let fanR = rect(x, y, 24 + ui.textSize(FanLabel).x, 24)
      if a.shapeHollow:
        let box = rect(x, y + 4, 16, 16)
        ui.rect(box, colPanelRaised)
        ui.border(box, colBorder)
        if a.shapeFan: ui.icon("check16", box.xy + box.wh / 2, colTextDisabled)
        ui.textIn(FanLabel, rect(x + 24, y + 1, fanR.w, 22), colTextDisabled)
        ui.tip(fanR, "Triangle fan: for solid cylinders (Hollow is on)")
      else:
        discard ui.checkbox("opt.fan", vec2(x, y + 1), FanLabel, a.shapeFan)
        ui.tip(fanR, "Each end made of triangles around its middle, one per side, " &
                     "instead of one face")
      x += fanR.w + 8
    of shCone:
      label "Sides"
      discard ui.numberField("opt.sides", rect(x, y, 100, 24), a.shapeSides, 1, 3, 96)
      x += 108
    of shStairs:
      label "Steps"
      discard ui.numberField("opt.steps", rect(x, y, 100, 24), a.shapeSteps, 1, 1, 64)
      x += 108
      label "Climb"
      let clr = rect(x, y, 116, 24)
      let cl = a.dropdown("opt.climb", clr, ClimbNames[a.shapeClimb], @ClimbNames)
      if cl >= 0: a.shapeClimb = cl
      ui.tip(clr, "Which way the steps go up. Longer side: along the box's longer side, " &
                  "toward where the drag went")
      x += 124
    of shCuboid: discard
    if a.shape != shCuboid:
      # TrenchBroom's addApplyButton: enabled while something is selected.
      gap()
      if a.canApplyShape:
        let tipR = rect(x, y, ui.textSize("Apply").x + 24, 24)
        if button("opt.shapeapply", "Apply"): a.applyShapeParameters()
        ui.tip(tipR, &"Replace the selection with a {($a.shape).toLowerAscii} filling its bounds")
      else:
        let w = ui.textSize("Apply").x + 24
        ui.rect(rect(x, y, w, 24), colPanelRaised)
        ui.border(rect(x, y, w, 24), colBorder)
        ui.textIn("Apply", rect(x, y, w, 24), colTextDisabled, h = CenterAlign)
        x += w + 6
    gap()
    label "Move objects by"
    let ev = ui.textField("opt.moveby", rect(x, y, 140, 24), a.moveBy, "x y z")
    a.vecTextLock("opt.moveby", "Tool Move by", ev, a.moveBy)
    x += 148
    a.toolLock("opt.moveby", "Tool Move by", x, y)
    if button("opt.moveapply", "Apply") or (eeCommitted in ev and ui.window.buttonPressed[KeyEnter]):
      let (ok, d) = parseVec(a.moveBy)
      if ok: a.moveSelection(d)
  of toolBrush:
    label "Brush tool"
    if button("opt.asmcreate", "Create (Enter)"): a.createAssembled()
    if button("opt.asmclear", "Clear (Esc)"): a.assemblePoints.setLen 0
    hint &"{a.assemblePoints.len} point(s). Click faces to place points (on the grid in 2D views), double-click a face for its corners, drag on a face for a rectangle, Shift+drag a polygon to raise it."
  of toolVertex, toolEdge, toolFace:
    label &"{a.tool} tool"
    hint &"{a.selHandles.len} handle(s) selected. Click or drag handles; drag empty space to lasso (Ctrl toggles); Delete removes corners from brushes."
  of toolClip:
    for (s, side) in [("Keep front", sideFront), ("Keep both", sideBoth), ("Keep back", sideBack)]:
      if ui.radioButton("opt.clip." & s, vec2(x, y + 1), s, a.clipSide == side): a.clipSide = side
      x += ui.textSize(s).x + 34
    gap()
    # One toggle per world axis: the cut's tilt along it flattened, for points
    # and double-clicked faces alike. All three would leave no plane, so the
    # last one waits greyed out while two are on.
    label "Lock tilt"
    let locked = a.clipAxisLock.countIt(it)
    for k, n in ["X", "Y", "Z"]:
      let r = rect(x, y, 24 + ui.textSize(n).x, 24)
      if locked == 2 and not a.clipAxisLock[k]:
        let box = rect(x, y + 4, 16, 16)
        ui.rect(box, colPanelRaised)
        ui.border(box, colBorder)
        ui.textIn(n, rect(x + 24, y + 1, r.w, 22), colTextDisabled)
        ui.tip(r, "Lock tilt: two axes at most, or no plane is left")
      else:
        discard ui.checkbox("opt.cliplock." & n, vec2(x, y + 1), n, a.clipAxisLock[k])
        ui.tip(r, (case k
          of 0: "Lock tilt along X: the cut runs parallel to the X axis"
          of 1: "Lock tilt along Y: the cut stands upright (parallel to Y, the up axis)"
          else: "Lock tilt along Z: the cut runs parallel to the Z axis") &
          ", through the start or end edge picked next to it")
      x += r.w + 8
    # Where the straightened cut goes: through the face's (or points') start
    # or end edge, drawn in the view. Nothing to pick while no axis is on.
    for (s, atEnd) in [("Start edge", false), ("End edge", true)]:
      let rr = rect(x, y, ui.textSize(s).x + 22, 24)
      if ui.radioButton("opt.clipedge." & s, vec2(x, y + 1), s, a.clipAtEnd == atEnd, enabled = locked > 0):
        a.clipAtEnd = atEnd
      ui.tip(rr, if locked == 0: s & ": turn on a Lock tilt axis first"
                 else: s & ": the straightened cut goes through the face's " &
                       (if atEnd: "end" else: "start") & " edge (lit blue), so the whole face is on one side")
      x += ui.textSize(s).x + 34
    if button("opt.clipapply", "Apply (Enter)"): a.applyClip()
    if button("opt.clipreset", "Reset"): a.resetClip()
    if a.clipLockedFlat: hint "Lock tilt leaves no plane for this cut: turn an axis off."
    else: hint "Click 2 or 3 points (on faces in 3D), or drag to place 2; drag points to move them; double-click a face to clip along it."
  of toolSpin:
    # Enter in these fields only commits them, not Apply too.
    if ui.focusId in ["opt.spinanchor", "opt.spinangle#field", "opt.spinsegments#field", "opt.spinrings#field",
                      "opt.spinrise#field"] and
       (ui.window.buttonPressed[KeyEnter] or ui.window.buttonPressed[NumpadEnter]):
      ui.navTaken.incl {KeyEnter, NumpadEnter}
    label "Anchor"
    if ui.focusId != "opt.spinanchor":
      a.spinAnchorText = if a.spinAnchorSet: fmtVec(a.spinAnchor) else: ""
    let ev = ui.textField("opt.spinanchor", rect(x, y, 140, 24), a.spinAnchorText, "click a corner")
    a.vecTextLock("opt.spinanchor", "Tool Spin anchor", ev, a.spinAnchorText)
    if eeCommitted in ev:
      let (ok, c) = parseVec(a.spinAnchorText)
      if ok: a.setSpinAnchor(c)
    x += 148
    a.toolLock("opt.spinanchor", "Tool Spin anchor", x, y)
    label "Axis"
    let axr = rect(x, y, 56, 24)
    let ax = a.dropdown("opt.spinaxis", axr, ["X", "Y", "Z"][a.spinAxis], @["X", "Y", "Z"])
    if ax >= 0: a.spinAxis = ax
    ui.tip(axr, "The world axis through the anchor the faces turn around (Y is up)")
    x += 64
    label "Angle"
    discard ui.numberField("opt.spinangle", rect(x, y, 72, 24), a.spinAngle, 15, 1, MaxSpinAngle,
                           decimals = -1)
    x += 80
    label "Segments"
    discard ui.numberField("opt.spinsegments", rect(x, y, 64, 24), a.spinSegments, 1, 1,
                           MaxSpinSegments.float)
    x += 72
    label "Rings"
    let rr = rect(x, y, 56, 24)
    discard ui.numberField("opt.spinrings", rr, a.spinRings, 1, 1, MaxSpinRings.float)
    ui.tip(rr, "Cuts each face into this many strips out from the axis before turning it, so it spins " &
           "into that many rings: a spun floor gets corners every so far out from the middle, where the " &
           "baked light can show a lamp's pool and shadows instead of streaks along each wedge. 1 = the face whole.")
    x += 64
    label "Rise"
    let rsr = rect(x, y, 64, 24)
    discard ui.numberField("opt.spinrise", rsr, a.spinRise, 1, -4096, 4096, decimals = -1)
    ui.tip(rsr, "How much higher each segment sits than the one before, along the axis (negative: lower), " &
           "for spiral or corner staircases: spin a step's face and each segment comes out one step up. " &
           "0 = all at the same height.")
    x += 72
    block:
      let r = rect(x, y, 26, 24)
      if a.shapeGroup: ui.rect(r, colAccentDim)
      if ui.iconButton("opt.spingroup", r, "group20", "Group the created brushes if there are several " &
                       "(when the faces' pieces aren't in a group already)", true, a.shapeGroup,
                       clickFocus = false):
        a.toggleShapeGroup()
      x += 32
    block:
      let r = rect(x, y, 26, 24)
      if a.spinInner: ui.rect(r, colAccentDim)
      if ui.iconButton("opt.spininner", r, "eyeoff20", "Inner faces invisible: the faces nobody can see " &
                       "once it's spun get the Invisible flag (where the segments meet, and the faces " &
                       "they turned from)", true, a.spinInner, clickFocus = false):
        a.spinInner = not a.spinInner
        a.saveLayout()
      x += 32
    block:
      let cr = rect(x, y + 1, 22 + ui.textSize("Carve").x, 22)
      if ui.checkbox("opt.spincarve", vec2(x, y + 1), "Carve", a.spinCarve): discard
      ui.tip(cr, "Carve the spin out of the brushes it goes into instead of adding it: each is cut into " &
             "wedges through the axis where the segments meet, and each wedge loses only its own " &
             "segments, so the cuts match the spin's. Needs the anchor in the spun faces' plane.")
      x += cr.w + 8
    gap()
    let (pv, err) = a.spinPreview
    if pv != nil:
      if button("opt.spinapply", "Apply (Enter)"): a.applySpin()
      let cv = a.spinCarvePreview
      if cv.carved != nil:
        hint &"Carves {cv.targets} brush(es) into {cv.carved.pieces.len} piece(s). Shift+click faces; click or drag the anchor."
      else:
        hint &"{pv.pieces.len} brush(es). Shift+click faces; click or drag the anchor (corners snap), arrows nudge it."
    else:
      let w = ui.textSize("Apply (Enter)").x + 24
      ui.rect(rect(x, y, w, 24), colPanelRaised)
      ui.border(rect(x, y, w, 24), colBorder)
      ui.textIn("Apply (Enter)", rect(x, y, w, 24), colTextDisabled, h = CenterAlign)
      x += w + 6
      if err.len > 0: hint err
  of toolArray:
    # Enter in these fields only commits them, not Apply too.
    if ui.focusId in ["opt.arrayend", "opt.arraycopies#field", "opt.arraycells#field"] and
       (ui.window.buttonPressed[KeyEnter] or ui.window.buttonPressed[NumpadEnter]):
      ui.navTaken.incl {KeyEnter, NumpadEnter}
    label "End point"
    if ui.focusId != "opt.arrayend":
      a.arrayEndText = if a.arrayEndSet: fmtVec(a.arrayEnd) else: ""
    let ev = ui.textField("opt.arrayend", rect(x, y, 140, 24), a.arrayEndText, "click a point")
    a.vecTextLock("opt.arrayend", "Tool Array end", ev, a.arrayEndText)
    if eeCommitted in ev:
      let (ok, c) = parseVec(a.arrayEndText)
      if ok: a.setArrayEnd(c)
    x += 148
    a.toolLock("opt.arrayend", "Tool Array end", x, y)
    label "Copies"
    let cr = rect(x, y, 64, 24)
    discard ui.numberField("opt.arraycopies", cr, a.arrayCopies, 1, 1, MaxArrayCopies.float)
    ui.tip(cr, "How many copies go towards the end point, the selection not counted: the last " &
           "one's base (its bottom, under its middle) is on the end point, the others evenly between " &
           "(with Fixed distance: each one Cells grid cells past the one before)")
    x += 72
    block:
      const s = "Fixed distance"
      let fr = rect(x, y + 1, 22 + ui.textSize(s).x, 22)
      if ui.checkbox("opt.arrayfixed", vec2(x, y + 1), s, a.arrayFixed): a.saveLayout()
      ui.tip(fr, "Each copy a fixed number of grid cells (Cells) past the one before, from the same " &
             "point of one to the same point of the next, instead of spread out to the end point: the " &
             "end point only gives the way they go, and they go on past it if they need to")
      x += fr.w + 8
    label "Cells"
    let clr = rect(x, y, 56, 24)
    if a.arrayFixed:
      discard ui.numberField("opt.arraycells", clr, a.arrayCells, 1, 1, MaxArrayCells)
      ui.tip(clr, &"Grid cells from each copy to the next ({fmtNum(a.arrayCells.float32 * a.grid)} units " &
             &"at grid {fmtNum(a.grid)})")
    else:
      ui.rect(clr, colPanelRaised)
      ui.border(clr, colBorder)
      ui.textIn($a.arrayCells.int, rect(clr.x + 6, clr.y, clr.w - 6, clr.h), colTextDisabled)
      ui.tip(clr, "Cells: turn on Fixed distance first")
    x += 64
    block:
      let sr = rect(x, y + 1, 22 + ui.textSize("Snap to grid").x, 22)
      if ui.checkbox("opt.arraysnap", vec2(x, y + 1), "Snap to grid", a.arraySnap): a.saveLayout()
      ui.tip(sr, "Each copy moved the least it takes to put its nearest edges on the grid lines " &
             "(left or right, bottom or top, front or back), not its middle")
      x += sr.w + 8
    block:
      const s = "Force snap start and end to grid"
      let sr = rect(x, y + 1, 22 + ui.textSize(s).x, 22)
      if a.arraySnap:
        if ui.checkbox("opt.arraysnapends", vec2(x, y + 1), s, a.arraySnapEnds): a.saveLayout()
        ui.tip(sr, "The selection's nearest edges go onto the grid lines too (it moves there in the " &
               "same step), and the end point onto the nearest grid point")
      else:
        let box = rect(x, y + 4, 16, 16)
        ui.rect(box, colPanelRaised)
        ui.border(box, colBorder)
        ui.textIn(s, rect(x + 24, y + 1, sr.w, 22), colTextDisabled)
        ui.tip(sr, s & ": turn on Snap to grid first")
      x += sr.w + 8
    gap()
    let plan = a.arrayPlan
    if plan.err.len == 0:
      if button("opt.arrayapply", "Apply (Enter)"): a.applyArray()
      let n = plan.offsets.len
      hint &"{n} cop" & (if n == 1: "y" else: "ies") &
           (if a.arrayFixed: &", {a.arrayCells.int} cells ({fmtNum(a.arrayCells.float32 * a.grid)} units) apart" else: "") &
           (if plan.shift.length >= 1e-6: &", the selection moves {fmtVec(plan.shift)} onto the grid" else: "") &
           ". Click or drag the end point (corners snap), arrows nudge it; Ctrl+click adds or removes what's copied."
    else:
      let w = ui.textSize("Apply (Enter)").x + 24
      ui.rect(rect(x, y, w, 24), colPanelRaised)
      ui.border(rect(x, y, w, 24), colBorder)
      ui.textIn("Apply (Enter)", rect(x, y, w, 24), colTextDisabled, h = CenterAlign)
      x += w + 6
      hint plan.err
  of toolRotate:
    label "Center"
    if ui.focusId != "opt.rotcenter": a.rotCenterText = fmtVec(a.rotCenter)
    let ev = ui.textField("opt.rotcenter", rect(x, y, 140, 24), a.rotCenterText, "x y z")
    a.vecTextLock("opt.rotcenter", "Tool Rotate center", ev, a.rotCenterText)
    if eeCommitted in ev:
      let (ok, c) = parseVec(a.rotCenterText)
      if ok: a.rotCenter = c
    x += 148
    a.toolLock("opt.rotcenter", "Tool Rotate center", x, y)
    if button("opt.rotreset", "Reset"): a.resetRotateCenter()
    gap()
    label "Rotate objects"
    # Negative turns the other way; decimals as typed (-1: every place it has).
    discard ui.numberField("opt.angle", rect(x, y, 100, 24), a.rotateAngle, 15, -360, 360, decimals = -1)
    x += 108
    label "degs about"
    let ax = a.dropdown("opt.rotaxis", rect(x, y, 56, 24), ["X", "Y", "Z"][a.rotAxis], @["X", "Y", "Z"])
    if ax >= 0: a.rotAxis = ax
    x += 64
    label "axis"
    if button("opt.rotapply", "Apply"):
      var axis = vec3(0, 0, 0)
      axis[a.rotAxis] = 1
      a.rotateKeyed(axis, 1, "Rotate")
  of toolScale:
    if a.objScaleShown:
      label "Scale furniture by"
      if a.objScaleText.len == 0: a.objScaleText = "1 1 1"
      let ev = ui.textField("opt.objscale", rect(x, y, 140, 24), a.objScaleText, "x y z")
      a.vecTextLock("opt.objscale", "Tool Scale furniture by", ev, a.objScaleText)
      x += 148
      a.toolLock("opt.objscale", "Tool Scale furniture by", x, y)
      if button("opt.objscaleapply", "Apply"):
        let (ok, v) = parseVec(a.objScaleText)
        if ok and v.x > 0 and v.y > 0 and v.z > 0: a.scaleObjects(v)
      hint "Drag a handle to scale along the furniture's own axis (Shift: all three), the middle square for all three."
    else:
      label "Scale objects"
      let mode = a.dropdown("opt.scalemode", rect(x, y, 104, 24),
                            if a.scaleBySize: "to size" else: "by factors", @["to size", "by factors"])
      if mode >= 0: a.scaleBySize = mode == 0
      x += 112
      let (okb, lo, hi) = a.selectionBounds
      if a.scaleText.len == 0 or (ui.focusId != "opt.scale" and okb and a.scaleBySize):
        a.scaleText = if okb and a.scaleBySize: fmtVec(hi - lo) else: "1 1 1"
      let ev = ui.textField("opt.scale", rect(x, y, 140, 24), a.scaleText, "x y z")
      a.vecTextLock("opt.scale", "Tool Scale objects", ev, a.scaleText)
      x += 148
      a.toolLock("opt.scale", "Tool Scale objects", x, y)
      if button("opt.scaleapply", "Apply") and okb:
        let (ok, v) = parseVec(a.scaleText)
        if ok:
          var f = v
          if a.scaleBySize:
            for i in 0 .. 2: f[i] = if hi[i] - lo[i] > 1e-4: v[i] / (hi[i] - lo[i]) else: 1
          a.scaleSelection(f)
      hint "Drag the handles: Shift scales proportionally, Alt from the center."
  ui.popClip()
  # Its width for the next frame: the controls drawn, and the right end's.
  let w = min(x - r.x + ToolRowRight - 8, maxW)
  if abs(w - a.toolRowW) > 0.5:
    a.toolRowW = w
    a.animUntil = max(a.animUntil, epochTime() + 0.1)   # (a frame or two more, to show it)
  # The hint row: as wide as its text, at most the view's room, cut short
  # with "…" there and whole in a tip.
  let hw = if hintText.len == 0: 0'f32 else: min(ui.textSize(hintText, FontSmall).x + 20, maxW)
  if abs(hw - a.toolHintW) > 0.5:
    a.toolHintW = hw
    a.animUntil = max(a.animUntil, epochTime() + 0.1)
  let hr = a.toolHintRect
  if hintText.len > 0 and hr.w > 0:
    ui.roundedRect(rect(hr.x + 1, hr.y + 3, hr.w, hr.h), colShadow, 6)
    ui.roundedRect(hr, colPanel, 6)
    ui.roundedBorder(hr, colBorder, 6)
    let room = hr.w - 20
    var t = hintText
    if ui.textSize(t, FontSmall).x > room:
      ui.tip(hr, hintText)
      while t.runeLen > 1 and ui.textSize(t & "…", FontSmall).x > room: t = t.runeSubStr(0, t.runeLen - 1)
      t &= "…"
    ui.text(t, vec2(hr.x + 10, hr.y + 5), colTextDim, FontSmall)

# --- dividers ---------------------------------------------------------------------------------

var shownCursor = ArrowCursor

proc divider*(a: App, id: string, r: Rect, vertical: bool): (bool, float32) =
  ## A draggable bar between two panes. Returns true and the mouse position
  ## (along the drag axis, adjusted for where it was grabbed) while dragged.
  let ui = a.ui
  let active = a.splitDrag == id
  let hov = not active and a.splitDrag.len == 0 and ui.hover(r) and a.drag.kind == dkNone and
            not a.press.active
  if hov or active: wantCursor = if vertical: ResizeLeftRightCursor else: ResizeUpDownCursor
  ui.rect(r, colPanel)
  # A visible line (wider while hovered or dragged) with a grip in the middle.
  let t = if active or hov: 4'f32 else: 2'f32
  let line = if vertical: rect(r.x + (r.w - t) / 2, r.y, t, r.h) else: rect(r.x, r.y + (r.h - t) / 2, r.w, t)
  ui.rect(line, if active: colAccent elif hov: colAccentHover else: colTextDisabled)
  let gripCol = if active or hov: colOnAccent else: colTextDim
  for i in -2 .. 2:
    let o = i.float32 * 6
    let g = if vertical: rect(r.x + r.w / 2 - 1, r.y + r.h / 2 + o - 1, 2, 2)
            else: rect(r.x + r.w / 2 + o - 1, r.y + r.h / 2 - 1, 2, 2)
    if (vertical and r.h > 40) or (not vertical and r.w > 40): ui.rect(g, gripCol)
  if hov and ui.pressed():
    a.splitDrag = id
    a.splitGrab = if vertical: ui.mouse.x - (r.x + r.w / 2) else: ui.mouse.y - (r.y + r.h / 2)
    ui.consumeClick()
  if active:
    if not ui.window.buttonDown[MouseLeft]: a.splitDrag = ""
    else: return (true, (if vertical: ui.mouse.x else: ui.mouse.y) - a.splitGrab)

proc applyCursor*(a: App) =
  if wantCursor != shownCursor:
    shownCursor = wantCursor
    a.window.cursor = Cursor(kind: wantCursor)

# --- inspector: map -----------------------------------------------------------------------

type PieceInfo = tuple[faces: int, texture: string, world: bool]
var pieceInfoCache: tuple[version: int, geo: Geometry, info: seq[PieceInfo]]

include scriptpanel

proc pieceInfo(a: App): seq[PieceInfo] =
  if a.geo == nil: return
  if pieceInfoCache.geo == a.geo and pieceInfoCache.version == a.geo.version: return pieceInfoCache.info
  result = newSeq[PieceInfo](a.geo.pieces.len)
  for f in a.geo.faces:
    if f.piece < 0 or f.piece >= result.len: continue
    inc result[f.piece].faces
    if result[f.piece].texture.len == 0 and not (f.isMarkerFace or f.isInvisibleFace): result[f.piece].texture = f.texture
    if f.objectId == -1: result[f.piece].world = true
  pieceInfoCache = (a.geo.version, a.geo, result)

type TreeRow = object
  layer: string          ## Layer key (GEOM or an object tag).
  depth: int             ## 0 layer or top collection, then collections, groups and members, nested.
  obj: LevelObject
  piece: int32
  group: int32           ## A group row: the group (its members of this layer under it).
  cls: string            ## A class a Particle object spawns (a.classes key): not an object.
  fold: string           ## A Particle object or spawned class with spawned classes under it.
  coll: int32            ## A collection row: the collection (a.colls id).
  home: int32            ## The collection the row is in (0: in its layer, or at the top).
  scope: string          ## In a collection: "C#<id>|", which a group row's fold key starts with.

proc foldKey(row: TreeRow): string =
  ## What a.expanded holds for an open layer, collection, group or spawn row ("" for the rest).
  if row.fold.len > 0: row.fold
  elif row.coll != 0: "C#" & $row.coll
  elif row.depth == 0: row.layer
  elif row.group != 0: row.scope & row.layer & "/" & $row.group
  else: ""

proc isMember(row: TreeRow): bool = row.depth > 0 and row.group == 0 and row.cls.len == 0 and row.coll == 0

proc rowKey(row: TreeRow): string =
  ## Names the row from one frame to the next.
  if row.coll != 0: "c" & $row.coll
  elif row.cls.len > 0: "s" & row.scope & row.fold & "|" & row.cls
  elif row.depth == 0: "L" & row.layer
  elif row.group != 0: "g" & row.scope & row.layer & "/" & $row.group
  elif row.obj != nil: "o" & $cast[int](row.obj)
  else: "p" & $row.piece

proc openClass(a: App, name: string): LevelObject

proc spawnKids(a: App, key: string): seq[string] =
  ## The classes key's particles create, by emitter or on collision (a.classes keys).
  let c = a.openClass(key)
  if c == nil: return
  var names: seq[string]
  let ems = c.node.child("Emitters")
  if ems != nil:
    for em in ems:
      if em.kind == xnElement and em.child("Class") != nil: names.add em.child("Class").innerText
  for (_, act) in c.node.classActions:
    if act.tag == "CollisionEffect" and act.child("Effect") != nil: names.add act.child("Effect").innerText
  for n in names:
    let k = ParticlePrefix & n.strip.toLowerAscii
    if k != ParticlePrefix and k notin result: result.add k

proc openRowGroup(a: App, row: TreeRow): bool =
  ## A member row clicked: only the groups around it are open, so it's selected
  ## alone rather than as its closed group. True if the open groups changed.
  if row.obj == nil: a.openTo(a.pieceGroup(row.piece))
  elif a.visible(row.obj) and row.obj.layer notin a.layerLocked: a.openTo(a.objGroup(row.obj))
  else: false


proc withSounds(a: App, what: string, play: proc()) =
  ## Runs play now, or once level 0's sounds are extracted (the first preview).
  if hasSoundCache():
    play()
  else:
    if not a.loading("sounds"): a.say("Level 0's sounds are read first: the " & what & " plays after")
    a.loadSounds(play)

proc previewMusic(a: App, realtime = false) =
  ## Plays the project's track (realtime: as Realtime preview's level music).
  let p = a.proj
  a.withSounds("music", proc() =
    if p != a.proj or p.music.len == 0: return
    try: playMusic(p.music, p.musicVolume, realtime)
    except CatchableError as e: a.say(e.msg, true))

proc soundLevel(o: LevelObject): (float, float) =
  ## A Sound object's volume and pitch as Oni plays them: the field OniSplit
  ## calls Pitch is its volume, and Volume is never read (soundscene.nim).
  ## Nothing on the object shifts the pitch.
  result = (1.0, 1.0)
  for f in o.fields:
    try:
      if f.path == "OSD/Pitch": result[0] = parseFloat(f.value.strip)
    except ValueError: discard

proc soundClass(o: LevelObject): string =
  ## A Sound object's Class (the ambient it plays).
  for f in o.fields:
    if f.path == "OSD/Class" and f.attr.len == 0: return f.value.strip

proc previewSound(a: App, ambient: string, o: LevelObject) =
  ## Plays a Sound object's ambient (or ambient, one of its Class choices) at
  ## its level; again stops it.
  if soundPlaying(ambient):
    stopSound()
    return
  a.soundObj = o
  a.soundClass = o.soundClass
  a.withSounds("sound", proc() =
    let (vol, pitch) = o.soundLevel
    try: playSound(ambient, vol, pitch)
    except CatchableError as e: a.say(e.msg, true))

proc previewClassSound(a: App, name: string, impulse: bool) =
  ## Plays a class's sound (or one of its choices) as recorded; again stops it.
  if soundPlaying(name):
    stopSound()
    return
  a.soundObj = nil
  a.withSounds("sound", proc() =
    try: playSound(name, 1, 1, impulse)
    except CatchableError as e: a.say(e.msg, true))

proc levelFog(a: App): tuple[fog: Fog, far: float32, file: string, found: bool]

proc updateFog(a: App) =
  ## Realtime preview's fog in the 3D views: the fog the level starts with
  ## (Properties, Level: set there, else main()'s, else Oni's default).
  if a.rend == nil: return
  if not (a.realtime and a.proj != nil and ppFog in a.previewParts):
    a.rend.fog.on = false
    return
  let own = a.levelFog
  let f = if a.proj.fog.custom: a.proj.fog else: own.fog
  a.rend.fog = FogLook(on: true, color: vec3(f.color[0], f.color[1], f.color[2]), start: f.start,
                       finish: f.finish, near: FogNearPlane, far: own.far)

proc updateRealtime*(a: App) =
  ## Realtime preview's sound, every frame: the visible Sound objects play as
  ## they would in the game, heard from the 3D camera (soundscene.nim), and the
  ## level music starts as when the level loads. Its fog is set for the views.
  a.updateFog()
  if a.musicUndone:
    # Undo or redo changed the track: a preview (not Realtime's music) follows, as on a pick.
    a.musicUndone = false
    if musicPlaying() and a.realtimeMusic.len == 0 and a.proj != nil:
      if a.proj.music.len > 0: a.previewMusic() else: stopMusic()
  setPreviewGains(a.previewMusicVolume, a.previewSoundVolume)
  let on = a.realtime and a.proj != nil
  let sounds = on and ppSounds in a.previewParts
  let music = if on and ppMusic in a.previewParts: a.proj.music else: ""
  if a.sceneKey.len > 0 and (not on or (not sounds and a.sceneKey == "playing")):
    stopSoundScene()
    a.sceneKey = ""
  if music != a.realtimeMusic and a.realtimeMusic.len > 0:
    stopMusic()
    a.realtimeMusic = ""
  if not sounds and music.len == 0: return
  if not hasSoundCache():
    # The first time, level 0's sounds are extracted (then this picks them up).
    if a.sceneKey != "extracting":
      a.sceneKey = "extracting"
      a.withSounds("realtime sounds", proc() = discard)
    return
  if music != a.realtimeMusic:
    a.realtimeMusic = music
    a.previewMusic(realtime = true)
  if not sounds: return
  a.sceneKey = "playing"
  try: a.updateSoundScene()
  except CatchableError as e:
    a.say(e.msg, true)
    a.previewParts.excl ppSounds   # the rest of the preview carries on
    stopSoundScene()
    a.sceneKey = ""

proc editedClasses(a: App): HashSet[string]

proc editedParticleXml(a: App): Table[string, string] =
  ## The project's versions of particle classes: as open now, else as saved.
  for n in a.editedClasses:
    if not n.startsWith(ParticlePrefix): continue
    let plain = n[ParticlePrefix.len .. ^1]
    let o = a.classes.getOrDefault(n)
    try:
      result[plain] = if o != nil: "<Oni>" & $o.node & "</Oni>" else: readFile(a.proj.particlePath(plain))
    except IOError: discard

proc updateParticles*(a: App) =
  ## Realtime preview's particles, every frame: the level's Particle objects
  ## run their classes (particlesim.nim) and the 3D views draw them.
  ## Objects played from the particle panel run with or without it, and so
  ## do decals: in the game they're part of the walls, one quad each here.
  if a.proj == nil:
    a.particlePlaying.clear()
    a.particlePlayNext.setLen 0
    a.particleHaltNext.setLen 0
  let live = a.realtime and a.proj != nil and ppParticles in a.previewParts
  # What the trigger volumes start runs, as if the player had walked in (sync
  # starts an object over when this changes).
  a.particleScriptTags = if live: a.trgvStartedTags else: initHashSet[string]()
  var sources = if a.proj != nil: a.particleSources else: @[]
  if not live: sources.keepItIf(it.decal or it.id in a.particlePlaying)
  if live != a.particleWasLive:
    # Realtime preview turned on or off: what ran without it starts over.
    a.particleWasLive = live
    a.particleRestart = true
    if a.particleSim != nil: a.particleSim.held.clear()
  if a.particleSim != nil and (a.proj == nil or a.particleSimDir != a.proj.oniDir):
    # Another project: its own decal textures.
    a.particleSim = nil
    a.rend.sprites.setLen 0
    a.rend.particleTris.setLen 0
  if sources.len == 0 and not live and a.particlePlaying.len == 0:
    if a.particleSim != nil:
      a.particleSim = nil
      a.rend.sprites.setLen 0
      a.rend.particleTris.setLen 0
    return
  if not hasParticleCache():
    # The first time, level 0's particle classes are extracted.
    if not a.particleAutoBuild: a.loadParticles()
    return
  let now = epochTime()
  if a.particleSim == nil:
    a.particleSim = newParticleSim()
    a.particleSimDir = a.proj.oniDir
    a.particleStaleCheck = true
    a.particleEditKey = ""
    a.particleEditStamp = (-1, -1, -1)
    a.particleClock = now
    let dir = levelTextureDir(a.proj.oniDir)
    if fileExists(dir / "done"): a.particleSim.levelTextures = dir
  let stamp = (a.pushCount, a.undoStack.len, a.redoStack.len)
  if stamp != a.particleEditStamp:
    a.particleEditStamp = stamp
    let edited = a.editedParticleXml
    if $edited != a.particleEditKey:
      a.particleEditKey = $edited
      a.particleSim.setEditedClasses(edited)
      a.particleRestart = true
  a.particleSim.loop = a.particleLoop
  if a.particleRestart:
    a.particleSim.reset(sources)
    a.particleRestart = false
  else:
    a.particleSim.sync(sources)
  for src in sources:
    if src.id in a.particlePlayNext: a.particleSim.play(src)
  for id in a.particleHaltNext: a.particleSim.halt(id)
  a.particlePlayNext.setLen 0
  a.particleHaltNext.setLen 0
  a.particleSim.step(now - a.particleClock, a.geo, now)
  a.particleClock = now
  # Stopped ones stay until what they emitted has finished.
  for id in a.particlePlaying.toSeq:
    if id notin a.particleSim.played and not a.particleSim.alive(id): a.particlePlaying.excl id
  let cam = a.camera3D
  let camPos = if cam != nil: cam.pos else: vec3(0, 0, 0)
  a.rend.sprites = a.particleSim.sprites(camPos)
  a.rend.particleTris = a.particleSim.triangles(camPos)
  # Decal textures are the level's own (placing a game decal copies its texture
  # into oni/): each one there is extracted once, whenever it turns up.
  # Ones extracted before and changed since (a picture imported again) are
  # extracted again: looked for with a new sim and after an import.
  let sim = a.particleSim
  if (sim.missingTextures.len > 0 or a.particleStaleCheck) and not a.busy and
     now - a.particleLevelCheckAt > 0.5:
    a.particleLevelCheckAt = now
    let oniDir = a.proj.oniDir
    var stale: seq[string]
    if a.particleStaleCheck:
      a.particleStaleCheck = false
      stale = staleLevelTextures(oniDir)
    var names = stale
    for n in sim.missingTextures:
      if oniDir & "|" & n notin a.particleLevelTried and fileExists(oniDir / "TXMP" & n & ".oni"): names.add n
    if names.len > 0:
      for n in names: a.particleLevelTried.incl oniDir & "|" & n
      try:
        a.startJob(levelTextureJob(a.cfg, oniDir, names, particleDir() / "level.log"), proc() =
          let dir = levelTextureDir(oniDir)
          for n in stale:
            for f in walkFiles(dir / "TXMP" & n & "*.tga"): discard a.rend.reloadTexture(f)
          if a.particleSim != nil and a.particleSimDir == oniDir:
            a.particleSim.levelTextures = dir
            a.particleSim.forgetTextures(stale)
            a.particleSim.forgetMissingTextures())
      except CatchableError as e: a.say(e.msg, true)

proc musicRow(a: App, x: float32, y: var float32, w: float32) =
  ## Music started when the level loads, and its volume.
  let ui = a.ui
  var items = @["None"]
  for t in MusicTracks: items.add t
  let vr = a.propName("Music", x, y, w, "Plays from the moment the level loads (one of level 0's tracks)")
  let mi = a.dropdown("map.music", rect(vr.x, y, vr.w - 30, 26),
                      if a.proj.music.len > 0: a.proj.music else: "None", items)
  if mi >= 0:
    let before = a.proj.projSettings
    a.proj.music = if mi == 0: "" else: MusicTracks[mi - 1]
    a.editProject("Change Music", before)
    # A preview follows the pick.
    if musicPlaying():
      if a.proj.music.len > 0: a.previewMusic() else: stopMusic()
  let playing = musicPlaying()
  if ui.iconButton("map.musicplay", rect(vr.x + vr.w - 26, y, 26, 26),
                   if playing: "stop16" else: "play16",
                   if playing: "Stop the preview" else: "Listen to this track",
                   a.proj.music.len > 0 or playing):
    if playing: stopMusic() else: a.previewMusic()
  y += 30
  if a.proj.music.len > 0:
    let r = a.propName("Volume", x, y, w)
    var v = a.proj.musicVolume
    if ui.slider("map.musicvol", rect(r.x, y + 4, r.w - 44, 18), v, 0, 1, 0.05):
      let before = a.proj.projSettings
      a.proj.musicVolume = v
      a.editProject("Change Music Volume", before, merge = "map.musicvol")
      setMusicVolume(v)
    ui.textIn(&"{int(round(a.proj.musicVolume * 100))}%", rect(r.x + r.w - 40, y, 40, 26),
              colTextDim, FontSmall, h = RightAlign)
    y += 30

proc skyGradeRows(a: App, x: float32, y: var float32, w: float32) =
  ## The sky's brightness, blend mode and tint: live in the 3D view. Its images
  ## stay as they are, and Build applies these to copies of them.
  let ui = a.ui
  let p = a.proj
  let r = a.propName("Sky brightness", x, y, w, "Brightness of the sky, before the tint.")
  var v = p.skyGrade.brightness.float
  if ui.slider("map.skybright", rect(r.x, y + 4, r.w - 44, 18), v, 0, 2, 0.05):
    let before = p.projSettings
    p.skyGrade.brightness = v.float32
    a.editProject("Change Sky Brightness", before, merge = "map.skybright")
  ui.textIn(&"{int(round(p.skyGrade.brightness * 100))}%", rect(r.x + r.w - 40, y, 40, 26), colTextDim)
  y += 30
  var names: seq[string]
  for n in SkyBlendNames: names.add n
  let br = a.propName("Sky blend", x, y, w, "How the tint mixes with the sky. None leaves the tint out.")
  let picked = a.dropdown("map.skyblend", br, SkyBlendNames[p.skyGrade.blend], names)
  if picked >= 0:
    let before = p.projSettings
    p.skyGrade.blend = SkyBlend(picked)
    a.editProject("Change Sky Blend", before)
  y += 30
  const id = "map.skytint"
  if ui.focusId != id and not pickerOpen(id): a.fieldText[id] = fmtRgb(p.skyGrade.tint)
  var before: ProjSettings
  var started = false
  let target = ColorTarget(
    live: proc(c: RGB) =
      if not started:
        before = p.projSettings
        started = true
      p.skyGrade.tint = c
      p.save(),
    done: proc(changed: bool) =
      if not started or p != a.proj: return
      if changed: a.editProject("Change Sky Tint", before)
      else:
        p.skyGrade.tint = before.skyGrade.tint
        p.save())
  let tr = a.propName("Sky tint", x, y, w, "The color the sky blend mixes in.")
  let ev = ui.colorField(id, tr, a.fieldText[id], target)
  if eeCommitted in ev:
    let (ok, c) = parseColor(a.fieldText[id])
    if ok:
      let old = p.projSettings
      p.skyGrade.tint = c
      a.editProject("Change Sky Tint", old)
  y += 30

var scriptFogSeen: tuple[at: float, dir: string, fog: tuple[fog: Fog, far: float32, file: string, found: bool]]

proc levelFog(a: App): tuple[fog: Fog, far: float32, file: string, found: bool] =
  ## The fog the level's main() sets (and its far plane), read again every two seconds.
  let now = epochTime()
  if scriptFogSeen.dir != a.proj.dir or now - scriptFogSeen.at > 2:
    scriptFogSeen = (now, a.proj.dir, a.proj.scriptFog)
  scriptFogSeen.fog

proc fogRows(a: App, x: float32, y: var float32, w: float32) =
  ## The fog the level starts with (BSL's gl_fog_* variables, which Oni puts back
  ## to its defaults at every level unload). Shown from the level's main() until
  ## it's changed here; then Build sets it at the top of the built main().
  let ui = a.ui
  let p = a.proj
  let own = a.levelFog
  let shown = if p.fog.custom: p.fog else: own.fog
  proc change(label, merge: string, edit: proc(f: var Fog)) =
    let before = p.projSettings
    var f = shown
    f.custom = true
    edit(f)
    p.fog = f
    a.editProject(label, before, merge)
  if not a.propHeading("fog", "Fog", x, y, w): return
  inc propDepth
  defer: dec propDepth
  const id = "map.fogcolor"
  proc rgbOf(f: Fog): RGB = [int(round(f.color[0] * 255)), int(round(f.color[1] * 255)), int(round(f.color[2] * 255))]
  if ui.focusId != id and not pickerOpen(id): a.fieldText[id] = fmtRgb(shown.rgbOf)
  var before: ProjSettings
  var started = false
  let target = ColorTarget(
    live: proc(c: RGB) =
      if not started:
        before = p.projSettings
        started = true
      var f = (if p.fog.custom: p.fog else: a.levelFog.fog)
      f.custom = true
      for k in 0 .. 2: f.color[k] = c[k].float32 / 255
      p.fog = f
      p.save(),
    done: proc(changed: bool) =
      if not started or p != a.proj: return
      if changed: a.editProject("Change Fog Color", before)
      else:
        p.fog = before.fog
        p.save())
  let cr = a.propName("Color", x, y, w, "What the distance fades into (0-255 here; Oni's gl_fog_red, green and blue " &
                      "take 0-1). Bungie's levels use dark grays and black.")
  let ev = ui.colorField(id, cr, a.fieldText[id], target)
  if eeCommitted in ev:
    let (ok, c) = parseColor(a.fieldText[id])
    if ok and c != shown.rgbOf:
      change("Change Fog Color", "", proc(f: var Fog) =
        for k in 0 .. 2: f.color[k] = c[k].float32 / 255)
  y += 30
  template depthRow(rowName, rowId, rowTip: string, rowValue: float32, rowStart: bool) {.dirty.} =
    block:
      let r = a.propName(rowName, x, y, w, rowTip)
      const DistW = 92'f32
      var v = rowValue.float
      if ui.numberField(rowId, rect(r.x, y, r.w - DistW, 26), v, 0.001, 0, 1, 3):
        let nv = v.float32
        change(if rowStart: "Change Fog Start" else: "Change Fog End", rowId, proc(f: var Fog) =
          if rowStart: f.start = nv else: f.finish = nv)
      let d = fogDistance(rowValue, own.far)
      let dist = if d >= own.far: "far plane" else: &"~{int(round(d))} units"
      ui.textIn(dist, rect(r.x + r.w - DistW + 6, y, DistW - 6, 26), colTextDim, FontSmall)
      ui.tip(rect(r.x + r.w - DistW, y, DistW, 26), &"How far from the camera that is, with the far plane at " &
             &"{int(own.far)} (gs_farclipplane_set) and Oni's near plane at {int(FogNearPlane)}")
      y += 30
  depthRow("Start", "map.fogstart", "Where the fog begins: Oni's projected depth, 0 at the camera, 1 at the far " &
           "plane (gl_fog_start). Bungie's levels use 0.975 to 0.995.", shown.start, true)
  depthRow("End", "map.fogend", "Where the fog is complete, as the start (gl_fog_end). Oni's default is 1, " &
           "the far plane.", shown.finish, false)
  if p.fog.custom:
    let br = rect(x + w * KeyShare, y, min(w * (1 - KeyShare), 160), 26)
    if ui.textButton("map.fogreset", br, if own.found: "Use the script's" else: "Use Oni's default"):
      let before = p.projSettings
      p.fog = Fog()
      a.editProject("Reset Fog", before)
    ui.tip(br, if own.found: "Leave the fog to main() in " & own.file & " again" else: "Leave the fog at Oni's default again")
    y += 32
    a.propNote("Build sets this fog at the start of the level's main()" &
               (if own.found: &" and turns off main()'s own fog lines in the built copy ({own.file} is left as it is)."
                else: "."), x, y, w)
  elif own.found:
    a.propNote("As main() in " & own.file & " sets it. A change here takes over when you Build.", x, y, w)
  else:
    a.propNote("Oni's default: nothing in the level's scripts sets the fog.", x, y, w)

proc lightingRows(a: App, x: float32, y: var float32, w: float32) =
  ## Baked lighting: ambient color, soft shadows, light bounces, automatic or manual baking, Bake light.
  let ui = a.ui
  var n, on = 0
  for o in a.objects:
    if o.tag in LightTags:
      inc n
      if o.lightOn: inc on
  let count = if on == n: &"{n} light(s)" else: &"{on} of {n} lights on"
  const id = "map.ambient"
  if ui.focusId != id and not pickerOpen(id): a.fieldText[id] = fmtRgb(a.proj.ambient)
  let p = a.proj
  # The picker sets the color as it goes; closing it leaves one undo step.
  var before: ProjSettings
  var started = false
  let target = ColorTarget(
    live: proc(c: RGB) =
      if not started:
        before = p.projSettings
        started = true
      p.ambient = c
      p.save(),
    done: proc(changed: bool) =
      if not started or p != a.proj: return
      if changed: a.editProject("Change Ambient Light", before)
      else:
        p.ambient = before.ambient
        p.save())
  let vr = a.propName("Ambient", x, y, w, "Light every face gets before the lights' light.")
  let ev = ui.colorField(id, vr, a.fieldText[id], target)
  if eeCommitted in ev:
    let (ok, c) = parseColor(a.fieldText[id])
    if ok:
      let before = p.projSettings
      p.ambient = c
      a.editProject("Change Ambient Light", before)
  y += 30
  var soft = a.proj.softShadows
  let sr = a.propName("Soft shadows", x, y, w, "How many units around a corner it takes its light from: " &
    "shadows get soft edges, which corners can show, where hard ones come out in steps. 0 = hard. Baking gets slower.")
  if ui.numberField("map.soft", sr, soft, 1, 0, 32):
    let before = a.proj.projSettings
    a.proj.softShadows = soft
    a.editProject("Change Soft Shadows", before)
  y += 30
  var fitLight = a.proj.fitLight
  let fr = a.propName("Fit light to faces", x, y, w, "On: the bake measures the light across big faces, " &
    "not only at their corners, and picks the corner colors that show it best: no bright or dark wedges " &
    "from one corner, and no seams where faces in the same plane meet. Off: each corner gets the light " &
    "at its own spot. Baking gets slower.")
  if ui.checkbox("map.fitlight", vec2(fr.x, y + 2), "", fitLight):
    let before = a.proj.projSettings
    a.proj.fitLight = fitLight
    a.editProject(if fitLight: "Turn On Fit Light to Faces" else: "Turn Off Fit Light to Faces", before)
  y += 30
  var bounces = a.proj.bounces.float
  let nr = a.propName("Light bounces", x, y, w, "Indirect light: how many times the lights' light bounces " &
    "off the faces to light what's around them (a lit floor lights the walls and ceiling over it). " &
    "0 = none. The ambient color doesn't bounce. Each bounce adds less light than the one before.")
  if ui.numberField("map.bounces", nr, bounces, 1, 0, MaxBounces.float):
    let before = a.proj.projSettings
    a.proj.bounces = clamp(int(round(bounces)), 0, MaxBounces)
    a.editProject("Change Light Bounces", before, "map.bounces")
  y += 30
  var strength = a.proj.bounceStrength
  let gr = a.propName("Bounce strength", x, y, w, "Times the bounced light. 1 = what the faces give back: " &
    "their textures' average color times their tint. Above 1 brightens it, 0 turns it off.")
  if ui.numberField("map.bouncestrength", gr, strength, 0.05, 0, MaxBounceStrength, 2):
    let before = a.proj.projSettings
    a.proj.bounceStrength = strength
    a.editProject("Change Bounce Strength", before, "map.bouncestrength")
  y += 30
  var tinted = a.proj.bounceTint
  let cr = a.propName("Colored bounces", x, y, w, "On: bounced light takes the color of the faces it bounces " &
    "off (a red wall casts red light). Off: only their brightness, so it keeps the lights' colors.")
  if ui.checkbox("map.bouncetint", vec2(cr.x, y + 2), "", tinted):
    let before = a.proj.projSettings
    a.proj.bounceTint = tinted
    a.editProject(if tinted: "Turn On Colored Bounces" else: "Turn Off Colored Bounces", before)
  y += 30
  var auto = a.proj.autoBake
  let br = a.propName("Bake automatically", x, y, w, "On: every change to a light, the ambient color " &
    "or the geometry rebakes the vertex lighting right away. Off: it changes only when you press Bake " &
    "light. Baking replaces the vertex colors of every visible face, including the level's original lighting.")
  if ui.checkbox("map.autobake", vec2(br.x, y + 2), "", auto):
    a.setAutoBake(auto)
  y += 30
  var autoBounce = a.proj.autoBounce
  let ir = a.propName("Indirect light", x, y, w, "With Bake automatically on: on, every " &
    "automatic bake works out the bounced light too; off, automatic bakes give the lights' direct light " &
    "only (fast on big levels) and the bounced light comes with Bake light.")
  if ui.checkbox("map.autobounce", vec2(ir.x, y + 2), "Calculate automatically", autoBounce):
    a.setAutoBounce(autoBounce)
  y += 30
  let stale = a.geo != nil and (a.bakeKey != a.lightingKey or a.indirectStale)
  let lr = a.propName("Lighting", x, y, w)
  if a.proj.autoBake and a.indirectStale and not a.proj.autoBounce:
    if ui.textButton("map.bake", rect(lr.x, y, 96, 26), "Bake light", primary = true):
      a.bakeLights()
    let st = count & " · indirect light not baked since the last change"
    let tr = rect(lr.x + 102, y, lr.w - 102, 26)
    ui.textIn(ui.ellipsize(st, tr.w, FontSmall), tr, colTextDim, FontSmall)
    ui.tip(tr, st)
  elif not a.proj.autoBake:
    if ui.textButton("map.bake", rect(lr.x, y, 96, 26), "Bake light", primary = stale):
      a.bakeLights()
    let st = if a.geo == nil: "No editable geometry"
             elif stale: count & " · not baked since the last change"
             else: count & " · baked"
    let tr = rect(lr.x + 102, y, lr.w - 102, 26)
    ui.textIn(ui.ellipsize(st, tr.w, FontSmall), tr, colTextDim, FontSmall)
    ui.tip(tr, st)
  else:
    ui.textIn(ui.ellipsize(count & " · baked as you edit", lr.w, FontSmall), lr, colText, FontSmall)
  y += 30

proc stickyRows(rows: seq[TreeRow], scroll, rowH, h: float32): seq[(int, float32)] =
  ## The open parents scrolled past the top of a list of rows, outermost first,
  ## with their y in it: each holds the place under its parent until the last
  ## of its contents gets there, then leaves with them. One row stays free.
  var last = rows.len
  while (result.len + 2).float32 * rowH <= h:
    let depth = result.len
    let slot = depth.float32 * rowH
    var p = int((scroll + slot) / rowH)
    if p >= last or rows[p].depth < depth: break
    while rows[p].depth > depth: dec p
    var stop = p + 1
    while stop < rows.len and rows[stop].depth > depth: inc stop
    if stop == p + 1 or p.float32 * rowH - scroll >= slot: break
    result.add (p, min(slot, stop.float32 * rowH - scroll - rowH))
    last = stop

proc openSpawned(a: App, key: string) =
  ## Opens a spawned class in Classes. The object selected stays selected, without
  ## taking the page back to its own class.
  if not a.classParticles:
    a.classOther = a.className
    a.classParticles = true
  a.className = key
  let sel = a.selection
  if sel.len == 1: a.classFor = sel[0]
  a.showPanel(pkClasses)

proc mapMatch(q, name: string, id: int): bool =
  ## The Map tab's search (q stripped, lower case): "#N" is the object with
  ## id N; anything else is a part of the name, and a plain number an id too.
  if q.len == 0: return true
  if q[0] == '#':
    let n = q[1 .. ^1].strip
    if n.len == 0: return id >= 0
    try: return id >= 0 and parseInt(n) == id
    except ValueError: return false
  if q in name.toLowerAscii: return true
  if id >= 0 and q.allCharsInSet(Digits):
    try: return parseInt(q) == id
    except ValueError: discard

proc mapOwnMatch(a: App, q: string, m: TreeRow): bool =
  ## A member whose own name (or #id) the Map tab's search q finds.
  if m.obj != nil: mapMatch(q, m.obj.label, m.obj.id)
  else: mapMatch(q, "Piece " & $m.piece & (if a.geo.pieces[m.piece].brush: " (brush)" else: ""), -1)

proc mapGroupHits(a: App, q: string): HashSet[int32] =
  ## The groups whose name holds the Map tab's search q, and the groups inside
  ## them: such a group shows with everything in it.
  if q.len == 0: return
  var low: Table[int32, bool]   # group -> its name holds q
  for g in a.groups: low[g.id] = q in g.name.toLowerAscii
  for g in a.groups:
    var p = g.id
    var guard = 0
    while p != 0 and guard < 1000:
      if low.getOrDefault(p):
        result.incl g.id
        break
      let i = a.groupAt(p)
      if i < 0: break
      p = a.groups[i].parent
      inc guard

proc mapFound(a: App, q: string, m: TreeRow, groupHit: HashSet[int32],
              objGid: Table[LevelObject, int32]): bool =
  ## A member the Map tab's search shows (all of them without one): by its own
  ## name, or as it's in a group whose name the search finds.
  if q.len == 0: return true
  if a.mapOwnMatch(q, m): return true
  if groupHit.len > 0:
    let g = if m.obj != nil: objGid.getOrDefault(m.obj) else: a.pieceGroup(m.piece)
    return g in groupHit

var mapToggle: tuple[on: bool, col: int, value: bool, before: VisState, done: HashSet[string], lastY: float32]
  ## A press on a Map row's eye (col 0) or lock (1): rows the mouse goes over while it's
  ## held get the same value; one undo step when it's let go.
var mapFold: tuple[on, open: bool, done: HashSet[string], lastY: float32]
  ## A press on a Map row's fold arrow: the arrows of the rows the mouse goes over while
  ## it's held open (or close) as that first one did.
var mapDrag: tuple[pressed, moving: bool, key: string, at: Vec2, reselect: proc(),
                   objs: seq[LevelObject], pieces: seq[int32], colls: seq[int32],
                   groups: seq[int32], ownObjs: seq[LevelObject], ownPieces: seq[int32]]
  ## A press on a Map row's name: dragged, it carries what the row stands for (or the
  ## selection, if the row is in it) into a collection or a group. objs and pieces:
  ## everything it carries; groups: the groups carried whole, ownObjs and ownPieces
  ## the rest, which change group by themselves. reselect: what a click on a
  ## selected row does once let go without dragging (select it alone).
var collRenameText: string       ## The name being typed for a.collRename.
var collRenameFresh: bool        ## Its field takes the keyboard when next drawn.
var collScrollTo: int32          ## The Map tab scrolls to this collection's row next frame.

const CollRenameId = "map.collname"

proc pickThing(a: App, o: LevelObject, pc: int32, on: bool) =
  ## Selects (on) or deselects an object (or, o nil, a piece) from the Map tab.
  ## What the views can't select (hidden, locked) is selected on the tab only.
  if o != nil:
    if not on:
      o.selected = false
      a.mapExtra.excl o
    elif a.pickable(o): o.selected = true
    elif not a.groupLocked(a.objGroup(o)): a.mapExtra.incl o
  elif a.geo != nil and pc >= 0 and pc < a.geo.pieces.len:
    if not on:
      a.selPieces.excl pc
      a.mapExtraPieces.excl pc
    elif a.pieceSelectable(pc): a.selPieces.incl pc
    elif not a.groupLocked(a.pieceGroup(pc)): a.mapExtraPieces.incl pc

proc mapSelMembers(a: App): (seq[LevelObject], seq[int32]) =
  ## What's selected, the Map tab's own selection included: objects and the level's pieces.
  for o in a.objects:
    if o.selected or o in a.mapExtra: result[0].add o
  let info = a.pieceInfo
  for pc in a.selPieces + a.mapExtraPieces:
    if pc >= 0 and pc < info.len and info[pc].world: result[1].add pc
  result[1].sort

proc startCollRename(a: App, id: int32) =
  if a.collAt(id) < 0: return
  a.collRename = id
  collRenameText = a.collName(id)
  collRenameFresh = true
  collScrollTo = id

proc renameCollection(a: App, id: int32, name: string) =
  let i = a.collAt(id)
  let name = name.strip
  if i < 0 or name.len == 0 or name == a.colls[i].name: return
  let before = a.visState
  a.colls[i].name = name
  a.pushVisibility("Rename Collection", before)

proc newCollection(a: App, parent: int32, objs: seq[LevelObject] = @[], pieces: seq[int32] = @[]) =
  ## A new collection in parent (0: the top level), holding objs and pieces;
  ## its name is ready to type.
  if a.proj == nil: return
  let before = a.visState
  let id = a.addCollection(parent)
  if objs.len + pieces.len > 0: a.putInCollection(objs, pieces, id)
  a.mapFilter = ""   # or it may not show
  var c = parent
  while c != 0 and a.collAt(c) >= 0:
    a.expanded.incl "C#" & $c
    c = a.collParent(c)
  a.expanded.incl "C#" & $id
  a.pushVisibility(if objs.len + pieces.len > 0: "Move to New Collection" else: "New Collection", before)
  a.startCollRename(id)

proc moveToCollection(a: App, objs: seq[LevelObject], pieces: seq[int32], id: int32) =
  if objs.len + pieces.len == 0: return
  let before = a.visState
  a.putInCollection(objs, pieces, id)
  if id != 0: a.expanded.incl "C#" & $id
  a.pushVisibility(if id == 0: "Remove from Collection" else: "Move to Collection", before)

proc selectCollContents(a: App, id: int32, add = false) =
  ## A collection's row clicked: it and everything in it selected.
  if not add: a.clearSelection()
  a.groupPicked = 0
  a.collsPicked.incl id
  let (objs, pieces) = a.collMembers(id)
  for o in objs: a.pickThing(o, -1, true)
  for pc in pieces: a.pickThing(nil, pc, true)

proc deleteCollectionStep(a: App, id: int32) =
  let i = a.collAt(id)
  if i < 0: return
  let (name, up) = (a.colls[i].name, a.colls[i].parent)
  let before = a.visState
  a.deleteCollection(id)
  a.pushVisibility("Delete Collection", before)
  a.say(&"Deleted the collection {name}: what it held is " &
        (if up != 0: "in " & a.collName(up) & " now" else: "in no collection now"))

proc foldSelectItems(a: App, root: MenuNode) =
  ## On a row that folds: what it holds added to the selection, or taken out.
  let c = a.ctx
  if not c.mapFold: return
  let (objs, pieces, coll, group) = (c.mapObjs, c.mapPieces, c.mapColl, c.mapGroup)
  let any = objs.len + pieces.len > 0
  root.sep()
  root.item("Select All", enabled = any, action = proc() =
    if a.selFaces.len > 0: a.clearSelection()
    if coll != 0: a.collsPicked.incl coll
    for o in objs: a.pickThing(o, -1, true)
    for pc in pieces: a.pickThing(nil, pc, true))
  root.item("Deselect All", enabled = any, action = proc() =
    if coll != 0: a.collsPicked.excl coll
    if group != 0 and a.groupPicked == group: a.groupPicked = 0
    for o in objs: a.pickThing(o, -1, false)
    for pc in pieces: a.pickThing(nil, pc, false))

proc mapContextTree(a: App, coll, home: int32): MenuNode =
  ## Right click on the Map tab's list: on a collection, or on anything else
  ## (home: the collection that row is in).
  result = newMenuRoot()
  let root = result
  if coll != 0:
    root.item("New Collection Inside", action = proc() = a.newCollection(coll))
    root.item("Rename", "F2", action = proc() = a.startCollRename(coll))
    root.item("Select Contents", action = proc() = a.selectCollContents(coll))
    root.sep()
    root.item("Delete Collection", action = proc() = a.deleteCollectionStep(coll))
    a.foldSelectItems(root)
    return
  let (objs, pieces) = a.mapSelMembers
  let some = objs.len + pieces.len > 0
  root.item("New Collection", action = proc() = a.newCollection(home))
  root.item("Move to New Collection", enabled = some, action = proc() = a.newCollection(home, objs, pieces))
  let sub = root.sub("Move to Collection")
  proc collItem(id: int32, label: string) =
    sub.item(label, enabled = some, action = proc() = a.moveToCollection(objs, pieces, id))
  proc walk(parent: int32, depth: int) =
    if depth > 50: return
    for c in a.collChildren(parent):
      collItem(c, repeat("    ", depth) & a.collName(c))
      walk(c, depth + 1)
  walk(0, 0)
  if a.colls.len > 0: sub.sep()
  collItem(0, "No Collection")
  a.foldSelectItems(root)

type MapRows = ref object
  ## The Map tab's rows and what its drawing asks about them, made by
  ## buildMapRows.
  info: seq[PieceInfo]
  allMembers: seq[TreeRow]
  foundCounts: CountTable[string]
  deep: Table[int32, seq[TreeRow]]
  layers: seq[(string, string, int, string)]
  rows: seq[TreeRow]
  groupMembers: Table[(string, int32), seq[TreeRow]]
  groupHit: HashSet[int32]   ## while searching: the groups shown for their name (mapGroupHits)

var mapRowsCache: tuple[key: Hash, rows: MapRows]

proc mapRowsKey(a: App, query: string): Hash =
  ## Everything the Map tab's rows are made from, as one number. Like
  ## TrenchBroom's layer list, which is rebuilt when the document changes
  ## rather than every frame: the rows are made again only when this changes.
  ## Edits, undo and redo bump objEpoch; the rest is looked at directly, as
  ## folds, collections, a search and drags change it without an undo step.
  var h = hash(query) !& objEpoch !& a.classes.len !& ord(a.busy)
  let filtering = query.len > 0
  if a.geo != nil:
    h = h !& cast[int](a.geo) !& a.geo.version !& a.geo.pieces.len
    for p in a.geo.pieces:
      h = h !& p.coll.int !& p.group.int
      if filtering: h = h !& ord(p.brush)
  h = h !& a.objects.len
  for o in a.objects:
    h = h !& cast[int](o) !& o.coll.int !& hash(o.layer)
    if filtering: h = h !& hash(o.label) !& o.id
    elif o.tag == "PART": h = h !& hash(o.node.xpath("OSD/Class").str)
  h = h !& a.groups.len
  for g in a.groups:
    h = h !& g.id.int !& g.parent.int !& hash(g.name) !& g.objs.len
    for o in g.objs: h = h !& cast[int](o)
  h = h !& a.colls.len
  for c in a.colls: h = h !& c.id.int !& c.parent.int !& hash(c.name)
  var folds: Hash   # the same set in any order
  for k in a.expanded: folds = folds +% hash(k)
  !$(h !& folds !& a.expanded.len)

proc buildMapRows(a: App, query: string, newSearch: bool, objGid: Table[LevelObject, int32]): MapRows =
  ## The Map tab's rows: collections first, then the layers, groups as folds
  ## in them, as far as a.expanded opens them. A new search opens the folds
  ## holding a match.
  let filtering = query.len > 0
  let info = a.pieceInfo
  # Collections first (any type in each), then the layers: geometry, then one
  # per object type, with what's in no collection.
  var collIds: HashSet[int32]
  for c in a.colls: collIds.incl c.id
  proc homeOf(c: int32): int32 = (if c in collIds: c else: 0)
  var allMembers: seq[TreeRow]
  for pc, pi in info:
    if pi.world: allMembers.add TreeRow(layer: GeometryLayer, piece: pc.int32, home: homeOf(a.geo.pieces[pc].coll))
  for o in a.objects: allMembers.add TreeRow(layer: o.layer, obj: o, piece: -1, home: homeOf(o.coll))
  var counts: CountTable[string]
  for o in a.objects: counts.inc o.layer
  var tags = toSeq(counts.keys)
  tags.sort(proc(x, y: string): int = cmp(typeName(x), typeName(y)))
  let layerOrder = @[GeometryLayer] & tags
  let groupHit = a.mapGroupHits(query)
  proc found(m: TreeRow): bool = a.mapFound(query, m, groupHit, objGid)
  var worldCount = 0
  var foundCounts, looseFound: CountTable[string]   # while searching: matches, and those in no collection
  var looseByLayer: Table[string, seq[TreeRow]]
  var collDirect: Table[int32, seq[TreeRow]]       # members directly in each collection
  var deep: Table[int32, seq[TreeRow]]             # ...and in the collections inside it too
  var collFound: HashSet[int32]                    # while searching: collections holding a match
  proc markFound(c: int32) =
    var c = c
    var guard = 0
    while c != 0 and guard < 1000:
      collFound.incl c
      c = a.collParent(c)
      inc guard
  for m in allMembers:
    if m.layer == GeometryLayer: inc worldCount
    let hit = filtering and m.found
    if hit: foundCounts.inc m.layer
    if m.home == 0:
      looseByLayer.mgetOrPut(m.layer, @[]).add m
      if hit: looseFound.inc m.layer
      continue
    collDirect.mgetOrPut(m.home, @[]).add m
    if hit: markFound(m.home)
    var c = m.home
    var guard = 0
    while c != 0 and guard < 1000:
      deep.mgetOrPut(c, @[]).add m
      c = a.collParent(c)
      inc guard
  if filtering:
    for c in a.colls:
      if query in c.name.toLowerAscii: markFound(c.id)
  var layers: seq[(string, string, int, string)]
  if not filtering or looseFound[GeometryLayer] > 0: layers.add (GeometryLayer, "Geometry", worldCount, "pieces")
  for t in tags:
    if not filtering or looseFound[t] > 0: layers.add (t, typeName(t), counts[t], "objects")
  proc scopeOf(home: int32): string = (if home == 0: "" else: "C#" & $home & "|")
  # Groups are folds inside each layer (or collection), before its loose members;
  # a group shows the members it holds there, groups inside it first.
  var kids: Table[int32, seq[int32]]
  for g in a.groups: kids.mgetOrPut(g.parent, @[]).add g.id
  # Each name lowered once, not per comparison (hundreds of groups, every frame).
  var lowName: Table[int32, string]
  for g in a.groups: discard lowName.hasKeyOrPut(g.id, g.name.toLowerAscii)
  for k in kids.mvalues:
    k.sort(proc(x, y: int32): int = cmp(lowName.getOrDefault(x), lowName.getOrDefault(y)))
  var rows: seq[TreeRow]
  var groupMembers: Table[(string, int32), seq[TreeRow]]   # scope & layer, group -> its members there, nested too
  proc addMembers(key, scope: string, home: int32, members: seq[TreeRow], depth: int) =
    ## The rows of one layer's members (in a layer, or in a collection): their
    ## groups as folds, then the loose ones.
    var direct: Table[int32, seq[TreeRow]]
    for m in members:
      var m = m
      m.scope = scope
      let g = if m.obj != nil: objGid.getOrDefault(m.obj) else: a.pieceGroup(m.piece)
      direct.mgetOrPut(if a.groupAt(g) >= 0: g else: 0, @[]).add m
    for gid, ms in direct:
      var g = gid
      var guard = 0
      while g != 0 and guard < 1000:
        groupMembers.mgetOrPut((scope & key, g), @[]).add ms
        let i = a.groupAt(g)
        g = if i >= 0: a.groups[i].parent else: 0
        inc guard
    # While searching: the groups holding a match, nested too. A new search opens
    # them, as a selection made in the views does; a group found by its name
    # stays closed, unless something in it is found by its own name.
    var foundGroups, openGroups: HashSet[int32]
    if filtering:
      for gid, ms in direct:
        if not ms.anyIt(it.found): continue
        let own = ms.anyIt(a.mapOwnMatch(query, it))
        var g = gid
        var guard = 0
        while g != 0 and a.groupAt(g) >= 0 and guard < 1000:
          foundGroups.incl g
          if own or g notin groupHit: openGroups.incl g
          g = a.groups[a.groupAt(g)].parent
          inc guard
      if newSearch:
        for g in openGroups: a.expanded.incl scope & key & "/" & $g
    proc spawnRows(cls, fold: string, depth: int, above: seq[string]) =
      ## What cls spawns. A class already above is left out, as classes can loop.
      for k in a.spawnKids(cls):
        if k in above: continue
        var r = TreeRow(layer: key, depth: depth, piece: -1, cls: k, home: home, scope: scope)
        let path = above & k
        if a.spawnKids(k).anyIt(it notin path) and depth < 10: r.fold = fold & "/" & k
        rows.add r
        if r.fold.len > 0 and r.fold in a.expanded: spawnRows(k, r.fold, depth + 1, path)
    proc emit(gid: int32, depth: int) =
      for c in kids.getOrDefault(gid):
        if (scope & key, c) notin groupMembers or (filtering and c notin foundGroups): continue
        let gr = TreeRow(layer: key, depth: depth, piece: -1, group: c, home: home, scope: scope)
        rows.add gr
        if gr.foldKey in a.expanded: emit(c, depth + 1)
      for m in direct.getOrDefault(gid):
        if not m.found: continue
        var m = m
        m.depth = depth
        let root = if m.obj != nil and m.obj.tag == "PART" and not filtering:
                     ParticlePrefix & m.obj.node.xpath("OSD/Class").str.strip.toLowerAscii
                   else: ""
        if root.len > 0 and a.spawnKids(root).len > 0: m.fold = "PART/#" & $m.obj.id
        rows.add m
        if m.fold in a.expanded and m.fold.len > 0: spawnRows(root, m.fold, depth + 1, @[root])
    emit(0, depth)
  proc emitColl(c: int32, depth: int) =
    if filtering and c notin collFound: return
    let row = TreeRow(coll: c, depth: depth, piece: -1, home: a.collParent(c))
    if filtering and newSearch: a.expanded.incl row.foldKey
    rows.add row
    if row.foldKey notin a.expanded or depth > 50: return
    for k in a.collChildren(c): emitColl(k, depth + 1)
    var byLayer: Table[string, seq[TreeRow]]
    for m in collDirect.getOrDefault(c): byLayer.mgetOrPut(m.layer, @[]).add m
    for key in layerOrder:
      if key in byLayer: addMembers(key, scopeOf(c), c, byLayer[key], depth + 1)
  for c in a.collChildren(0): emitColl(c, 0)
  for layer in layers:
    let key = layer[0]
    rows.add TreeRow(layer: key, depth: 0, piece: -1)
    if filtering and newSearch: a.expanded.incl key
    if key notin a.expanded: continue
    addMembers(key, "", 0, looseByLayer.getOrDefault(key), 1)
  MapRows(info: info, allMembers: move allMembers, foundCounts: foundCounts, deep: move deep,
          layers: layers, rows: move rows, groupMembers: move groupMembers, groupHit: groupHit)

proc drawMapTab(a: App, r: Rect) =
  let ui = a.ui
  a.pruneMapSelection()
  ui.sectionTitle(rect(r.x, r.y, r.w, 26), "Layers")
  # New collection: inside the one collection selected, else at the top.
  let plusR = rect(r.x + 8 + ui.textSize("Layers", FontSmall).x + 6, r.y + 3, 20, 20)
  if a.proj != nil and ui.iconButton("map.newcoll", plusR, "plus16",
                                     "New collection: a folder for sorting objects and pieces of any type. " &
                                     "Drag rows onto it to put them in", focusable = false):
    a.newCollection(if a.collsPicked.len == 1: toSeq(a.collsPicked)[0] else: 0)
  # The search, at the right of the header. Ctrl+F goes to it with the mouse
  # over the tab, or the list focused and the mouse off the views (there it flips).
  const FilterId = "map.filter"
  let fx0 = plusR.x + plusR.w + 22   # the magnifier left of it
  let fw = clamp(r.x + r.w - 4 - fx0, 0, 240)
  let fr = rect(r.x + r.w - 4 - fw, r.y + 2, fw, 22)
  let w = a.window
  if w.ctrl and not w.alt and not w.shiftDown and w.buttonPressed[KeyF] and fw > 0 and
     (ui.focusId.len == 0 or ui.focusId == FilterId) and
     (ui.mouse.inside(r) or (ui.navId == "map.layers" and not ui.mouse.inside(a.viewsArea))):
    ui.focusId = FilterId
    ui.navId = FilterId
    ui.focusFresh = true
    ui.navTaken.incl KeyF
  var selectFound = false
  if fw > 40:
    let wasFocused = ui.focusId == FilterId
    let enter = wasFocused and (w.buttonPressed[KeyEnter] or w.buttonPressed[NumpadEnter])
    let esc = wasFocused and w.buttonPressed[KeyEscape]
    ui.icon("search16", vec2(fr.x - 11, fr.y + fr.h / 2), colTextDim)
    discard ui.textField(FilterId, fr, a.mapFilter, "Name or #id")
    ui.tip(fr, "Shows the rows whose name holds this, or the object with this #id (Ctrl+F). " &
                "Enter selects what it finds; Escape clears it.")
    if esc or enter: ui.navTaken.incl {KeyEscape, KeyEnter, NumpadEnter}   # not the views' too
    if esc: a.mapFilter = ""
    if enter:
      selectFound = true
      ui.enterUsed = true
  let query = a.mapFilter.strip.toLowerAscii
  let filtering = query.len > 0
  let list = rect(r.x, r.y + 26, r.w, max(0'f32, r.h - 26))
  # Collections first (any type in each), then the layers: geometry, then one
  # per object type, with what's in no collection.
  var collIds: HashSet[int32]
  for c in a.colls: collIds.incl c.id
  proc homeOf(c: int32): int32 = (if c in collIds: c else: 0)
  let newSearch = query != a.mapFilterSeen
  a.mapFilterSeen = query
  proc scopeOf(home: int32): string = (if home == 0: "" else: "C#" & $home & "|")
  proc openHome(home: int32) =
    var c = home
    var guard = 0
    while c != 0 and guard < 1000:
      a.expanded.incl "C#" & $c
      c = a.collParent(c)
      inc guard
  # Groups are folds inside each layer (or collection), before its loose members;
  # a group shows the members it holds there, groups inside it first.
  var objGid: Table[LevelObject, int32]
  for g in a.groups:
    for o in g.objs: objGid[o] = g.id
  if a.mapReveal != nil:
    # The folds around the object shown from elsewhere open.
    let home = homeOf(a.mapReveal.coll)
    if home == 0: a.expanded.incl a.mapReveal.layer else: openHome(home)
    var g = objGid.getOrDefault(a.mapReveal)
    while g != 0 and a.groupAt(g) >= 0:
      a.expanded.incl scopeOf(home) & a.mapReveal.layer & "/" & $g
      g = a.groups[a.groupAt(g)].parent
  # A selection made elsewhere (the views, undo...): the Map tab opens the folds
  # it's in and goes to it. A group selected whole stays a closed row.
  var facePieces: HashSet[int32]
  if a.geo != nil:
    for fi in a.selFaces:
      if fi in 0 .. a.geo.faces.high: facePieces.incl a.geo.faces[fi].piece
  let selNow = a.currentSel
  let jump = not sameSel(selNow, a.mapSeen)
  if jump:
    var whole: Table[int32, bool]
    # One pass over the level for every group asked about (a select all asks
    # about hundreds), and each place revealed once, not once per piece.
    var scan: GroupScan
    var scanned = false
    var revealed: HashSet[(string, int32, int32)]
    proc wholeGroup(g: int32): bool =
      if g notin whole:
        if not scanned:
          scan = a.groupScan
          scanned = true
        let (objs, pieces) = a.members(scan, g)
        whole[g] = (objs.len + pieces.len > 0) and objs.allIt(it.selected) and
                   pieces.allIt(it in a.selPieces)
      whole[g]
    proc reveal(layer: string, home, gid: int32) =
      if revealed.containsOrIncl((layer, home, gid)): return
      if home == 0: a.expanded.incl layer else: openHome(home)
      let scope = scopeOf(home)
      var chain: seq[int32]   # innermost first
      var g = gid
      while g != 0 and a.groupAt(g) >= 0 and chain.len < 1000:
        chain.add g
        g = a.groups[a.groupAt(g)].parent
      var stop = chain.len
      for k in countdown(chain.high, 0):
        if chain[k].wholeGroup:
          stop = k
          break
      for k in min(stop + 1, chain.len) .. chain.high: a.expanded.incl scope & layer & "/" & $chain[k]
      if stop == chain.len:
        for k in chain: a.expanded.incl scope & layer & "/" & $k
    proc pieceHome(pc: int32): int32 =
      if a.geo != nil and pc >= 0 and pc < a.geo.pieces.len: homeOf(a.geo.pieces[pc].coll) else: 0
    for o in selNow.objs: reveal(o.layer, homeOf(o.coll), objGid.getOrDefault(o))
    for pc in selNow.pieces: reveal(GeometryLayer, pieceHome(pc), a.pieceGroup(pc))
    for pc in facePieces: reveal(GeometryLayer, pieceHome(pc), a.pieceGroup(pc))
  # The rows, made again only when what they show changed (mapRowsKey). After
  # the folds opened above; a new search opens folds while they're made.
  if newSearch or mapRowsCache.rows == nil or a.mapRowsKey(query) != mapRowsCache.key:
    mapRowsCache.rows = a.buildMapRows(query, newSearch, objGid)
    mapRowsCache.key = a.mapRowsKey(query)
  let mr = mapRowsCache.rows
  template info: untyped = mr.info
  template allMembers: untyped = mr.allMembers
  template deep: untyped = mr.deep
  template layers: untyped = mr.layers
  template rows: untyped = mr.rows
  template groupMembers: untyped = mr.groupMembers
  template foundCounts: untyped = mr.foundCounts
  proc found(m: TreeRow): bool = a.mapFound(query, m, mr.groupHit, objGid)
  proc countText(key: string, n: int, unit: string): string =
    ## "12 objects", or while searching "3 of 12 objects".
    if not filtering: return &"{n} {unit}"
    &"{foundCounts[key]} of {n} {unit}"
  let links = a.affectedLinks
  let rowH = 22'f32
  if a.treeAnchorKey.len > 0 and
     not (a.treeAnchor in 0 ..< rows.len and rows[a.treeAnchor].rowKey == a.treeAnchorKey):
    # The Shift+click anchor is the row last clicked, wherever folds moved it to
    # (looked for only when it isn't where it was: thousands of rows a frame).
    a.treeAnchor = -1
    for i, row in rows:
      if row.rowKey == a.treeAnchorKey:
        a.treeAnchor = i
        break
  if filtering and newSearch:
    a.layersScroll = 0
    a.layersCursor = 0
    for i, row in rows:
      if row.isMember or row.group in mr.groupHit:
        a.layersCursor = i
        break
  if selectFound and filtering:
    # Enter in the search: what it found becomes the selection, framed in the views.
    a.clearSelection()
    a.groupPicked = 0
    for row in rows:
      if row.isMember: a.pickThing(row.obj, row.piece, true)
      elif row.group != 0 and row.group in mr.groupHit:
        # A group found by its name, closed or not: what it holds there.
        for m in mr.groupMembers.getOrDefault((row.scope & row.layer, row.group)):
          a.pickThing(m.obj, m.piece, true)
    if a.hasSelection: a.frameSelection()
  if a.mapReveal != nil:
    # Scrolled to the row of an object shown from elsewhere (the Scripts panel's Ctrl+click).
    for i, row in rows:
      if row.obj == a.mapReveal:
        a.layersCursor = i
        a.treeAnchor = i
        a.layersScroll = i.float32 * rowH - list.h / 2
    a.mapReveal = nil
  if collScrollTo != 0:
    # A collection just made or being renamed: in sight.
    for i, row in rows:
      if row.coll == collScrollTo:
        a.layersCursor = i
        let top = i.float32 * rowH
        let above = row.depth.float32 * rowH
        if top - above < a.layersScroll or top + rowH > a.layersScroll + list.h: a.layersScroll = top - list.h / 2
    collScrollTo = 0
  proc memberSelected(m: TreeRow): bool =
    if m.obj != nil: m.obj.selected or m.obj in a.mapExtra
    else: m.piece in a.selPieces or m.piece in a.mapExtraPieces or m.piece in facePieces
  if jump:
    proc memberSel(m: TreeRow): bool =
      if m.obj != nil: m.obj.selected else: m.piece in a.selPieces or m.piece in facePieces
    var target = -1
    for i, row in rows:
      let hit = if row.depth == 0 or row.coll != 0: false
                elif row.group != 0:
                  let ms = groupMembers.getOrDefault((row.scope & row.layer, row.group))
                  ms.len > 0 and ms.allIt(it.memberSel)
                else: row.memberSel
      if hit:
        target = i
        break
    if target >= 0:
      a.layersCursor = target
      a.treeAnchor = target
      let top = target.float32 * rowH
      let above = rows[target].depth.float32 * rowH   # its parents stick over this much
      if top - above < a.layersScroll or top + rowH > a.layersScroll + list.h: a.layersScroll = top - list.h / 2
  # The member count is a column after the widest layer name; lock and eye sit at the right.
  var countW, nameColW = 0'f32
  for (key, name, n, unit) in layers:
    countW = max(countW, ui.textSize(countText(key, n, unit), FontSmall).x)
    nameColW = max(nameColW, ui.textSize(name).x)
  if ui.hover(list) and not ui.scrollConsumed:
    a.layersScroll += ui.wheelNotches * rowH * 3
    if ui.wheelNotches != 0: ui.scrollConsumed = true
  ui.scrollArea("map.layers", list, a.layersScroll)
  ui.pushClip(list)
  ui.scrollIntoView(a.layersScroll)
  a.layersScroll = clamp(a.layersScroll, 0, max(0, rows.len.float32 * rowH - list.h))
  # One Tab stop: Up/Down move through the rows, Left/Right fold a layer,
  # Space/Enter fold it or select the member.
  let listFocused = ui.tabStop("map.layers", list)
  let first = int(a.layersScroll / rowH)
  # --- eyes and locks -------------------------------------------------------------------------
  proc rowMembers(row: TreeRow): seq[TreeRow] =
    ## The members a collection, group or member row stands for.
    if row.coll != 0: deep.getOrDefault(row.coll)
    elif row.group != 0: groupMembers.getOrDefault((row.scope & row.layer, row.group))
    elif row.isMember: @[row]
    else: @[]
  proc memberFlag(m: TreeRow, col: int): bool =
    if m.obj != nil: (if col == 0: not a.visible(m.obj) else: m.obj.locked)
    elif a.geo != nil and m.piece >= 0 and m.piece < a.geo.pieces.len:
      (if col == 0: a.geo.pieces[m.piece].hidden else: a.geo.pieces[m.piece].locked)
    else: false
  proc rowState(row: TreeRow, col: int): (bool, bool) =
    ## Whether all and whether any of what row stands for is hidden (col 0) or locked (1).
    if row.coll == 0 and row.depth == 0:
      let on = if col == 0: row.layer in a.layerHidden else: row.layer in a.layerLocked
      return (on, on)
    let ms = rowMembers(row)
    var all = ms.len > 0
    var some = false
    for m in ms:
      let f = memberFlag(m, col)
      all = all and f
      some = some or f
    (all, some)
  proc rowSelected(row: TreeRow): bool =
    if row.coll != 0: row.coll in a.collsPicked
    elif row.group != 0:
      let ms = rowMembers(row)
      ms.len > 0 and ms.allIt(memberSelected(it))
    elif row.isMember: memberSelected(row)
    else: false
  var piecesTouched = false
  proc setMember(m: TreeRow, col: int, v: bool) =
    if m.obj != nil:
      if col != 0: m.obj.locked = v
      elif v:
        m.obj.hidden = true
        m.obj.shown = false
      else: a.ensureVisible(m.obj)   # in a hidden layer: shown on its own
    elif a.geo != nil and m.piece >= 0 and m.piece < a.geo.pieces.len:
      if col == 0: a.geo.pieces[m.piece].hidden = v else: a.geo.pieces[m.piece].locked = v
      piecesTouched = true
  proc setRow(row: TreeRow, col: int, v: bool) =
    if row.cls.len > 0: return
    if row.coll == 0 and row.depth == 0:
      if col == 0:
        if v:
          a.layerHidden.incl row.layer
          # Hiding a layer hides what was shown on its own in it too (TrenchBroom's
          # hideNodes: downgradeShownToInherit).
          for o in a.objects:
            if o.layer == row.layer: o.shown = false
        else: a.layerHidden.excl row.layer
        if row.layer == GeometryLayer: piecesTouched = true
      elif v: a.layerLocked.incl row.layer
      else: a.layerLocked.excl row.layer
      return
    for m in rowMembers(row): setMember(m, col, v)
  proc settleToggles() =
    if piecesTouched and a.geo != nil: a.geo.bump()
    piecesTouched = false
    a.settleMapSelection()
  proc startToggle(i, col: int, v: bool) =
    ## A press on row i's eye or lock: it, or every selected row if it's one of
    ## them, gets v; the rows dragged over next get it too.
    let row = rows[i]
    mapToggle = (on: true, col: col, value: v, before: a.visState, done: initHashSet[string](), lastY: ui.mouse.y)
    mapToggle.done.incl row.rowKey
    if row.coll != 0 and row.coll in a.collsPicked:
      for c in toSeq(a.collsPicked):
        for m in deep.getOrDefault(c): setMember(m, col, v)
    elif (row.isMember or row.group != 0) and rowSelected(row):
      let (objs, pieces) = a.mapSelMembers
      for o in objs: setMember(TreeRow(obj: o, piece: -1), col, v)
      for pc in pieces: setMember(TreeRow(piece: pc), col, v)
    else: setRow(row, col, v)
    settleToggles()
  proc startFold(i: int) =
    ## A press on row i's fold arrow: it opens or closes, and so do the rows' arrows
    ## the mouse goes over next.
    let fk = rows[i].foldKey
    a.layersCursor = i
    mapFold = (on: true, open: fk notin a.expanded, done: initHashSet[string](), lastY: ui.mouse.y)
    mapFold.done.incl fk
    if mapFold.open: a.expanded.incl fk else: a.expanded.excl fk
  proc toggles(i: int, rr: Rect, what: string): float32 =
    ## Row i's eye and lock at its right. Returns where the eye starts.
    let row = rows[i]
    let lockR = rect(rr.x + rr.w - 24, rr.y + 1, 20, 20)
    let eyeR = rect(lockR.x - 20, rr.y + 1, 20, 20)
    for col in 0 .. 1:
      let (all, some) = rowState(row, col)
      let tr = if col == 0: eyeR else: lockR
      let hov = ui.hover(tr) and ui.mouse.inside(list) and not mapDrag.moving and not mapToggle.on and
                not mapFold.on
      if hov: ui.rect(tr, colHover)
      let icon = if col == 0: (if all: "eyeoff16" else: "eye16") else: (if all: "lock16" else: "unlock16")
      let c = if col == 1 and all: colAccent
              elif some and not all: colTextDim
              elif hov: colWhite
              else: colText
      ui.icon(icon, tr.xy + tr.wh / 2, c)
      let verb = if col == 0: (if all: "Show" else: "Hide") else: (if all: "Unlock" else: "Lock")
      ui.tip(tr, verb & (if what.len > 0: " " & what else: "") &
             ". Drag up or down to do the same to the rows the mouse goes over; on a selected row, " &
             "it does it to everything selected")
      if hov and ui.pressed():
        ui.consumeClick()
        startToggle(i, col, not all)
    eyeR.x
  proc pressRow(row: TreeRow) =
    ## A press on a row's name: a drag from here carries it into a collection.
    mapDrag.pressed = true
    mapDrag.moving = false
    mapDrag.key = row.rowKey
    mapDrag.at = ui.mouse
  proc pickRange(i: int) =
    ## Shift+click: every row from the last one clicked to row i, closed groups
    ## and collections whole (with Ctrl, added to the selection).
    if not ui.window.ctrl: a.clearSelection()
    elif a.selFaces.len > 0: a.selFaces.clear()
    a.groupPicked = 0
    for k in min(a.treeAnchor, i) .. max(a.treeAnchor, i):
      let r = rows[k]
      if r.coll != 0: a.selectCollContents(r.coll, add = true)
      elif r.group != 0:
        let gi = a.groupAt(r.group)
        if gi >= 0 and not a.groupLocked(a.groups[gi].parent):
          let (objs, pieces) = a.members(r.group)
          for o in objs: a.pickThing(o, -1, true)
          for pc in pieces: a.pickThing(nil, pc, true)
      elif r.isMember: a.pickThing(r.obj, r.piece, true)
  proc shiftRange(): bool =
    ui.window.shiftDown and a.treeAnchor >= 0 and a.treeAnchor < rows.len
  var renameDrawn = false
  proc drawRow(i: int, rr: Rect) =
    let row = rows[i]
    let hov = ui.hover(rr) and ui.mouse.inside(list)
    if row.coll != 0:
      # A collection: folds its collections, then its members by type.
      let c = row.coll
      let picked = c in a.collsPicked
      let open = row.foldKey in a.expanded
      let indent = row.depth.float32 * 14
      ui.rect(rr, if picked: colAccentDim elif hov: colHover else: colPanelRaised)
      ui.foldArrow(open, vec2(rr.x + 10 + indent, rr.y + rowH / 2))
      let (allHidden, _) = rowState(row, 0)
      ui.icon("collection16", vec2(rr.x + 27 + indent, rr.y + rowH / 2),
              if allHidden: colTextDisabled else: colTextDim)
      let eyeX = toggles(i, rr, "collection")
      let nx = rr.x + 40 + indent
      let room = eyeX - nx - 6
      if a.collRename == c:
        renameDrawn = true
        if collRenameFresh:
          ui.focusId = CollRenameId
          ui.navId = CollRenameId
          ui.focusFresh = true
          collRenameFresh = false
        let editing = ui.focusId == CollRenameId
        let esc = editing and ui.window.buttonPressed[KeyEscape]
        if editing: ui.navTaken.incl {KeyEscape, KeyEnter, NumpadEnter}
        let ev = ui.textField(CollRenameId, rect(nx - 4, rr.y + 1, max(40'f32, room + 4), rowH - 2), collRenameText)
        if eeCommitted in ev:
          if not esc: a.renameCollection(c, collRenameText)
          a.collRename = 0
          ui.enterUsed = true
      else:
        let name = a.collName(c)
        let n = deep.getOrDefault(c).len
        let detail = if n == 1: "1 item" else: &"{n} items"
        let nameW = min(ui.textSize(name, FontSmall).x, room)
        ui.textIn(ui.ellipsize(name, room, FontSmall), rect(nx, rr.y, room, rowH),
                  if allHidden: colTextDisabled else: colText, FontSmall)
        let dw = max(0, room - nameW - 8)
        ui.textIn(ui.ellipsize(detail, dw, FontSmall), rect(nx + nameW + 8, rr.y, dw, rowH), colTextDim, FontSmall)
      let hit = rect(rr.x + indent, rr.y, 20, rowH)
      let body = rect(hit.x + hit.w, rr.y, eyeX - hit.x - hit.w, rowH)
      if ui.hover(hit) and ui.pressed() and ui.mouse.inside(list):
        ui.consumeClick()
        startFold(i)
      elif a.collRename != c and ui.hover(body) and ui.pressed() and ui.mouse.inside(list):
        ui.consumeClick()
        a.layersCursor = i
        if ui.countClick("tree.c" & $c) >= 2:
          a.treeAnchor = i
          a.startCollRename(c)   # a double-click names it, as in Blender
          return
        if shiftRange(): pickRange(i)
        elif ui.window.ctrl:
          a.treeAnchor = i
          if picked:
            a.collsPicked.excl c
            let (objs, pieces) = a.collMembers(c)
            for o in objs: a.pickThing(o, -1, false)
            for pc in pieces: a.pickThing(nil, pc, false)
          else: a.selectCollContents(c, add = true)
        else:
          a.treeAnchor = i
          if picked: mapDrag.reselect = proc() = a.selectCollContents(c)
          else: a.selectCollContents(c)
        pressRow(row)
      return
    if row.depth == 0:
      let key = row.layer
      var name, unit: string
      var n: int
      for (k, nm, c, u) in layers:
        if k == key: (name, n, unit) = (nm, c, u)
      let hidden = key in a.layerHidden
      let open = key in a.expanded
      ui.rect(rr, if hov: colHover else: colPanelRaised)
      ui.foldArrow(open, vec2(rr.x + 10, rr.y + rowH / 2))
      let eyeX = toggles(i, rr, "layer")
      if key != GeometryLayer:
        # The type's color, as the Entity tab's browser marks it.
        let col = LevelObject(tag: key).look.col
        ui.rect(rect(rr.x + 22, rr.y + 6, 10, 10), rgbx(col[0], col[1], col[2], 255))
      let nx = rr.x + 38
      let countR = rect(min(nx + nameColW + 10, eyeX - 8 - countW), rr.y, countW, rowH)
      ui.textIn(ui.ellipsize(name, countR.x - nx - 6), rect(nx, rr.y, countR.x - nx - 6, rowH),
                if hidden: colTextDisabled else: colText)
      ui.textIn(countText(key, n, unit), countR, colTextDim, FontSmall, h = RightAlign)
      let hit = rect(rr.x, rr.y, 20, rowH)
      let body = rect(rr.x + 20, rr.y, eyeX - rr.x - 20, rowH)
      if ui.hover(hit) and ui.pressed():
        ui.consumeClick()
        startFold(i)
      elif ui.hover(body) and ui.pressed():
        ui.consumeClick()
        a.layersCursor = i
        if ui.countClick("layer." & key) >= 2:
          # Double-click: select everything in the layer (what's hidden on this tab only).
          if not ui.window.ctrl: a.clearSelection()
          a.groupPicked = 0
          for m in allMembers:
            if m.layer == key and m.found: a.pickThing(m.obj, m.piece, true)
        else:
          if open: a.expanded.excl key else: a.expanded.incl key
      return
    let indent = float32(row.depth - 1) * 14
    if row.group != 0:
      # A group: folds its members of this layer; a click selects the group.
      let gi = a.groupAt(row.group)
      let ms = rowMembers(row)
      let allSel = ms.len > 0 and ms.allIt(memberSelected(it))
      let (allHidden, _) = rowState(row, 0)
      let open = row.foldKey in a.expanded
      ui.rect(rr, if allSel: colAccentDim elif hov: colHover else: colPanel)
      if gi >= 0 and a.groups[gi].link in links:
        # Linked to the selection: an edit there reaches this group too.
        ui.dashedBorder(rect(rr.x + 1, rr.y + 1, rr.w - 2, rr.h - 2), colAccent, 4, 3)
      ui.foldArrow(open, vec2(rr.x + 24 + indent, rr.y + rowH / 2))
      ui.icon("folder16", vec2(rr.x + 42 + indent, rr.y + rowH / 2), if allHidden: colTextDisabled else: colTextDim)
      let eyeX = toggles(i, rr, "group")
      let gid = "grp." & row.scope & row.layer & "." & $row.group
      let n = a.linkedCount(row.group)
      let name = a.groupName(row.group)
      let detail = $ms.len & (if n > 1: &" · linked ×{n}" else: "")
      var nx = rr.x + 54 + indent
      if row.home != 0:
        # In a collection, beside other types: the type's color.
        let col = (if row.layer == GeometryLayer: [uint8 160, 160, 160, 255] else: LevelObject(tag: row.layer).look.col)
        ui.rect(rect(nx, rr.y + 6, 10, 10), rgbx(col[0], col[1], col[2], 255))
        nx += 16
      let room = eyeX - nx - 6
      let nameW = min(ui.textSize(name, FontSmall).x, room)
      ui.textIn(ui.ellipsize(name, room, FontSmall), rect(nx, rr.y, room, rowH),
                if allHidden: colTextDisabled else: colText, FontSmall)
      let dw = max(0, room - nameW - 8)
      ui.textIn(ui.ellipsize(detail, dw, FontSmall), rect(nx + nameW + 8, rr.y, dw, rowH), colTextDim, FontSmall)
      let hit = rect(rr.x + 14 + indent, rr.y, 20, rowH)
      let body = rect(hit.x + hit.w, rr.y, eyeX - hit.x - hit.w, rowH)
      if ui.hover(hit) and ui.pressed() and ui.mouse.inside(list):
        ui.consumeClick()
        startFold(i)
      elif ui.hover(body) and ui.pressed() and ui.mouse.inside(list):
        ui.consumeClick()
        a.layersCursor = i
        let dbl = ui.countClick("tree." & gid) >= 2
        let group = row.group
        proc pick(add: bool) =
          # The groups around this row are the open ones, so it selects as one.
          let opened = gi >= 0 and a.openTo(a.groups[gi].parent)
          let on = opened or not (add and allSel)
          if not add or a.selFaces.len > 0: a.clearSelection()
          a.groupPicked = if on: group else: 0
          if gi >= 0 and not a.groupLocked(a.groups[gi].parent):
            let (objs, pieces) = a.members(group)
            for o in objs: a.pickThing(o, -1, on)
            for pc in pieces: a.pickThing(nil, pc, on)
        if shiftRange() and not dbl: pickRange(i)
        elif allSel and not ui.window.ctrl and not dbl:
          a.treeAnchor = i
          mapDrag.reselect = proc() = pick(false)
        else:
          a.treeAnchor = i
          pick(ui.window.ctrl)
        if dbl: a.frameSelection()
        pressRow(row)
      return
    if row.cls.len > 0:
      # A class the object spawns: it isn't in the level, so a click opens the class.
      let name = row.cls.classLabel
      let open = row.fold in a.expanded
      ui.rect(rr, if a.classParticles and a.className == row.cls: colAccentDim elif hov: colHover else: colPanel)
      if row.fold.len > 0:
        ui.foldArrow(open, vec2(rr.x + 18 + indent, rr.y + rowH / 2))
      let nx = rr.x + 30 + indent
      let c = a.classes.getOrDefault(row.cls)
      let emitter = c != nil and c.node.xpath("Appearance/Invisible").str.strip == "true"
      let detail = if emitter: "emitter" else: "spawned"
      let dw = ui.textSize(detail, FontSmall).x
      let room = rr.x + rr.w - 12 - dw - 8 - nx
      ui.textIn(ui.ellipsize(name, room, FontSmall), rect(nx, rr.y, room, rowH), colText, FontSmall)
      ui.textIn(detail, rect(rr.x + rr.w - 12 - dw, rr.y, dw, rowH), colTextDim, FontSmall)
      ui.tip(rr, "Made by the effect while it runs, not placed in the level. Click to open it in Classes.")
      if ui.hover(rr) and ui.pressed() and ui.mouse.inside(list):
        ui.consumeClick()
        a.layersCursor = i
        if row.fold.len > 0 and ui.mouse.x < nx: startFold(i)
        else: a.openSpawned(row.cls)
      return
    # A member: a geometry piece or an object.
    let sel = memberSelected(row)
    let hiddenM = memberFlag(row, 0)
    ui.rect(rr, if sel: colAccentDim elif hov: colHover else: colPanel)
    let eyeX = toggles(i, rr, "")
    let id = if row.obj != nil: "obj." & $cast[int](row.obj) else: "pc." & $row.piece
    var name, detail: string
    if row.obj != nil:
      name = row.obj.label
      detail = "#" & $row.obj.id
    else:
      let pi = info[row.piece]
      name = "Piece " & $row.piece & (if a.geo.pieces[row.piece].brush: " (brush)" else: "")
      detail = &"{pi.faces} faces" & (if pi.texture.len > 0: " · " & pi.texture else: "")
    if row.obj != nil:
      let col = row.obj.look.col
      ui.rect(rect(rr.x + 28 + indent, rr.y + 6, 10, 10), rgbx(col[0], col[1], col[2], 255))
    let nx = rr.x + 44 + indent
    let room = eyeX - nx - 6
    let nameW = min(ui.textSize(name, FontSmall).x, room)
    ui.textIn(ui.ellipsize(name, room, FontSmall), rect(nx, rr.y, room, rowH),
              if hiddenM: colTextDisabled else: colText, FontSmall)
    let dw = max(0, room - nameW - 8)
    ui.textIn(ui.ellipsize(detail, dw, FontSmall), rect(nx + nameW + 8, rr.y, dw, rowH), colTextDim, FontSmall)
    if row.fold.len > 0:
      # Its fold arrow; the rest of the row selects as ever.
      let open = row.fold in a.expanded
      let ar = rect(rr.x + 10 + indent, rr.y, 18, rowH)
      ui.foldArrow(open, vec2(ar.x + 8, rr.y + rowH / 2))
      ui.tip(ar, "What this effect spawns")
      if ui.hover(ar) and ui.pressed() and ui.mouse.inside(list):
        ui.consumeClick()
        startFold(i)
        return
    let body = rect(rr.x, rr.y, eyeX - rr.x, rowH)
    if ui.hover(body) and ui.pressed() and ui.mouse.inside(list):
      ui.consumeClick()
      a.layersCursor = i
      let dbl = ui.countClick("tree." & id) >= 2
      proc only() =
        # This row alone.
        discard a.openRowGroup(row)
        a.clearSelection()
        a.groupPicked = 0
        a.pickThing(row.obj, row.piece, true)
        a.treeAnchor = i
      if shiftRange():
        discard a.openRowGroup(row)
        pickRange(i)
      elif ui.window.ctrl:
        let opened = a.openRowGroup(row)
        a.groupPicked = 0
        if a.selFaces.len > 0: a.clearSelection()
        a.pickThing(row.obj, row.piece, opened or not sel)
        a.treeAnchor = i
      elif sel and not dbl:
        # Maybe the start of a drag of everything selected: this row alone only
        # once it's let go without dragging.
        mapDrag.reselect = only
      else: only()
      if dbl: a.frameSelection()
      pressRow(row)
  # Parents scrolled out stick to the top; the rest scroll out of sight (and
  # reach) under them.
  let stuck = stickyRows(rows, a.layersScroll, rowH, list.h)
  var below = list.y
  for (_, y) in stuck: below = max(below, list.y + y + rowH)
  let rest = rect(list.x, below, list.w, list.y + list.h - below)
  ui.pushClip(rest)
  for i in first ..< min(rows.len, first + int(list.h / rowH) + 2):
    if not stuck.anyIt(it[0] == i):
      drawRow(i, rect(list.x, list.y + i.float32 * rowH - a.layersScroll, list.w, rowH))
  ui.popClip()
  var stuckTop = list.y
  for (i, y) in stuck:
    let rr = rect(list.x, list.y + y, list.w, rowH)
    if rr.y + rowH <= stuckTop: continue   # gone behind its parent
    ui.pushClip(rect(list.x, stuckTop, list.w, rr.y + rowH - stuckTop))
    drawRow(i, rr)
    ui.popClip()
    stuckTop = rr.y + rowH
  if stuck.len > 0: ui.rect(rect(list.x, below - 1, list.w, 1), colBorder)
  if filtering and rows.len == 0:
    ui.textIn("Nothing named like that, nor with that #id", rect(list.x + 10, list.y + 6, list.w - 20, 20),
              colTextDim, FontSmall)
  if a.collRename != 0 and not renameDrawn and not collRenameFresh:
    a.collRename = 0   # scrolled or folded away: the name stays as it was
  proc rowTop(i: int): float32 =
    for (k, y) in stuck:
      if k == i: return list.y + y
    list.y + i.float32 * rowH - a.layersScroll
  proc rowAtY(y: float32): int =
    ## The row at y in the list (a stuck one where it covers the rest), or -1.
    if y < list.y or y >= list.y + list.h: return -1
    for (k, sy) in stuck:
      if y >= list.y + sy and y < list.y + sy + rowH: return k
    let i = int(floor((y - list.y + a.layersScroll) / rowH))
    if i >= 0 and i < rows.len: i else: -1
  # The eye or lock pressed: the rows the mouse goes over get the same.
  if mapToggle.on:
    if ui.down():
      let (y0, y1) = (mapToggle.lastY, ui.mouse.y)
      let steps = max(1, int(abs(y1 - y0) / (rowH / 2)))
      for s in 0 .. steps:
        let k = rowAtY(y0 + (y1 - y0) * s.float32 / steps.float32)
        if k < 0 or rows[k].cls.len > 0: continue
        let key = rows[k].rowKey
        if key in mapToggle.done: continue
        mapToggle.done.incl key
        setRow(rows[k], mapToggle.col, mapToggle.value)
      settleToggles()
      mapToggle.lastY = y1
    else:
      mapToggle.on = false
      let verb = if mapToggle.col == 0: (if mapToggle.value: "Hide" else: "Show")
                 else: (if mapToggle.value: "Lock" else: "Unlock")
      a.pushVisibility(verb & " Objects", mapToggle.before)
  # A fold arrow pressed: the arrows the mouse goes over open or close the same.
  if mapFold.on:
    if ui.down():
      let (y0, y1) = (mapFold.lastY, ui.mouse.y)
      let steps = max(1, int(abs(y1 - y0) / (rowH / 2)))
      for s in 0 .. steps:
        let k = rowAtY(y0 + (y1 - y0) * s.float32 / steps.float32)
        if k < 0: continue
        let fk = rows[k].foldKey
        if fk.len == 0 or fk in mapFold.done: continue
        mapFold.done.incl fk
        if mapFold.open: a.expanded.incl fk else: a.expanded.excl fk
      mapFold.lastY = y1
    else: mapFold.on = false
  # Drag and drop: rows into collections, collections into or beside each other.
  var dropLabel = ""
  if mapDrag.pressed and not mapDrag.moving and ui.down() and (ui.mouse - mapDrag.at).length > 4:
    var src = -1
    for i, row in rows:
      if row.rowKey == mapDrag.key:
        src = i
        break
    mapDrag.objs.setLen 0
    mapDrag.pieces.setLen 0
    mapDrag.colls.setLen 0
    mapDrag.groups.setLen 0
    mapDrag.ownObjs.setLen 0
    mapDrag.ownPieces.setLen 0
    proc directGroup(o: LevelObject, pc: int32): int32 =
      if o != nil: objGid.getOrDefault(o) else: a.pieceGroup(pc)
    proc carryGroup(gid: int32) =
      ## Group gid whole, whatever is open.
      mapDrag.groups.add gid
      let (objs, pieces) = a.members(gid)
      mapDrag.objs = objs
      for pc in pieces:
        if pc >= 0 and pc < info.len and info[pc].world: mapDrag.pieces.add pc
    proc carrySelection() =
      ## The selection: closed groups it holds whole go as groups, the rest by itself.
      (mapDrag.objs, mapDrag.pieces) = a.mapSelMembers
      let objSet = mapDrag.objs.toHashSet
      let pieceSet = mapDrag.pieces.toHashSet
      var unitOfG: Table[int32, int32]
      var whole: Table[int32, bool]
      proc unitWhole(g: int32): int32 =
        ## The closed group a thing directly in g goes with, if all of it is carried.
        if g == 0: return 0
        if not unitOfG.hasKey(g): unitOfG[g] = a.unitOf(g)
        let u = unitOfG[g]
        if u == 0: return 0
        if not whole.hasKey(u):
          let (mo, mp) = a.members(u)
          whole[u] = mo.allIt(it in objSet) and mp.allIt(it in pieceSet)
          if whole[u]: mapDrag.groups.add u
        if whole[u]: u else: 0
      for o in mapDrag.objs:
        if unitWhole(directGroup(o, -1)) == 0: mapDrag.ownObjs.add o
      for pc in mapDrag.pieces:
        if unitWhole(directGroup(nil, pc)) == 0: mapDrag.ownPieces.add pc
    if src >= 0:
      let row = rows[src]
      if row.coll != 0:
        if row.coll in a.collsPicked:
          for c in a.colls:
            if c.id notin a.collsPicked: continue
            var p = c.parent
            var inPicked = false
            var guard = 0
            while p != 0 and guard < 1000:
              if p in a.collsPicked: inPicked = true
              p = a.collParent(p)
              inc guard
            if not inPicked: mapDrag.colls.add c.id   # one inside another goes with it
        else: mapDrag.colls.add row.coll
      elif row.group != 0:
        # The group the row is, even where the selection holds a closed group
        # around it or the group itself is open.
        if rowSelected(row) and a.unitOf(row.group) == row.group: carrySelection()
        else: carryGroup(row.group)
      elif row.isMember:
        # The thing alone where it's in a closed group (selected with it).
        if rowSelected(row) and a.unitOf(directGroup(row.obj, row.piece)) == 0: carrySelection()
        elif row.obj != nil:
          mapDrag.objs.add row.obj
          mapDrag.ownObjs.add row.obj
        else:
          mapDrag.pieces.add row.piece
          mapDrag.ownPieces.add row.piece
    if mapDrag.objs.len + mapDrag.pieces.len + mapDrag.colls.len > 0:
      mapDrag.moving = true
      mapDrag.reselect = nil
    else: mapDrag.pressed = false
  var drop: tuple[ok: bool, into, before, after: int32, row: int, regroup: bool, group: int32]
  var dropLevelX = -1'f32   # snapped out of a group by the mouse's x: where the line under the row starts
  if mapDrag.moving and ui.mouse.inside(list):
    let i = rowAtY(ui.mouse.y)
    drop = (ok: true, into: 0'i32, before: 0'i32, after: 0'i32, row: i, regroup: false, group: 0'i32)
    # Onto a group's row: into that group; onto a thing's: into its group; onto a
    # layer's: out of every group. Collections' rows leave groups as they are.
    let grouping = mapDrag.groups.len + mapDrag.ownObjs.len + mapDrag.ownPieces.len > 0
    if i >= 0:
      let row = rows[i]
      if row.coll != 0:
        let f = (ui.mouse.y - rowTop(i)) / rowH
        let shut = row.foldKey notin a.expanded
        if mapDrag.colls.len > 0 and f < 0.25: (drop.before, drop.into) = (row.coll, a.collParent(row.coll))
        elif mapDrag.colls.len > 0 and f > 0.75 and shut: (drop.after, drop.into) = (row.coll, a.collParent(row.coll))
        else: drop.into = row.coll
      else:
        drop.into = row.home
        if grouping and row.cls.len == 0:
          drop.regroup = true
          var g = if row.depth == 0: 0'i32
                  elif row.group != 0: row.group
                  elif row.obj != nil: objGid.getOrDefault(row.obj)
                  else: a.pieceGroup(row.piece)
          if g != 0 and a.groupAt(g) < 0: g = 0
          # Near the left edge: out of the group, one group further out for each
          # indent step left of it (a group's row at depth d: its fold arrow ends
          # 14 + d*14 in, where its members' names start).
          var d = if row.group != 0: row.depth else: row.depth - 1
          var guard = 0
          while g != 0 and ui.mouse.x < list.x + 14 + d.float32 * 14 and guard < 1000:
            let gi = a.groupAt(g)
            g = if gi >= 0: a.groups[gi].parent else: 0
            dec d
            inc guard
          drop.group = g
          if g != (if row.group != 0: row.group elif row.depth == 0: 0'i32
                   elif row.obj != nil: objGid.getOrDefault(row.obj) else: a.pieceGroup(row.piece)):
            dropLevelX = list.x + 14 + d.float32 * 14   # snapped out: marked from here
    for c in mapDrag.colls:
      if drop.into != 0 and a.collInside(drop.into, c): drop.ok = false
    var groupInside = false
    if drop.regroup and drop.group in mapDrag.groups: drop.regroup = false   # onto its own row
    elif drop.regroup and not a.canDropIntoGroup(mapDrag.groups, drop.group):
      drop.ok = false
      groupInside = true
    var regroups = false   # whether the drop changes any group
    if drop.regroup:
      for g in mapDrag.groups:
        let gi = a.groupAt(g)
        if gi >= 0 and a.groups[gi].parent != drop.group: regroups = true
      for o in mapDrag.ownObjs:
        if objGid.getOrDefault(o) != drop.group: regroups = true
      for pc in mapDrag.ownPieces:
        if a.pieceGroup(pc) != drop.group: regroups = true
    var recolls = false   # whether it moves anything between collections
    for o in mapDrag.objs:
      if o.coll != drop.into: recolls = true
    for pc in mapDrag.pieces:
      if a.geo.pieces[pc].coll != drop.into: recolls = true
    let n = mapDrag.objs.len + mapDrag.pieces.len + mapDrag.colls.len
    let what = if n == 1: "1 item" else: &"{n} items"
    dropLabel =
      if groupInside: "A group can't go inside itself"
      elif not drop.ok: "A collection can't go inside itself"
      elif regroups:
        (if drop.group != 0: &"{what}: into group {a.groupName(drop.group)}" else: &"{what}: out of groups") &
          (if not recolls: ""
           elif drop.into != 0: &", in {a.collName(drop.into)}"
           else: ", out of collections")
      elif drop.before != 0: &"{what}: before {a.collName(drop.before)}"
      elif drop.after != 0: &"{what}: after {a.collName(drop.after)}"
      elif drop.into != 0: &"{what}: into {a.collName(drop.into)}"
      elif mapDrag.objs.len + mapDrag.pieces.len > 0: &"{what}: out of collections"
      else: &"{what}: to the top"
    # Where it goes: the collection's row framed, or a line between two.
    if drop.ok:
      if drop.before != 0 or drop.after != 0:
        let y = clamp(rowTop(i) + (if drop.after != 0: rowH - 1 else: -1), list.y, list.y + list.h - 2)
        ui.rect(rect(list.x + 4, y, list.w - 8, 2), colAccent)
      elif drop.into != 0:
        for k in first ..< min(rows.len, first + int(list.h / rowH) + 2):
          if rows[k].coll == drop.into: ui.border(rect(list.x + 1, rowTop(k), list.w - 2, rowH), colAccent, 2)
        for (k, _) in stuck:
          if rows[k].coll == drop.into: ui.border(rect(list.x + 1, rowTop(k), list.w - 2, rowH), colAccent, 2)
      if regroups and dropLevelX >= 0 and i >= 0:
        # Out of the group under the mouse: a line under its row from the level it goes to.
        let y = clamp(rowTop(i) + rowH - 1, list.y, list.y + list.h - 2)
        ui.rect(rect(dropLevelX, y, max(8'f32, list.x + list.w - 4 - dropLevelX), 2), colAccent)
      if regroups:
        # The group's rows framed (in every layer it shows in), or the layer's.
        for k in first ..< min(rows.len, first + int(list.h / rowH) + 2):
          if (drop.group != 0 and rows[k].group == drop.group) or (drop.group == 0 and k == i and rows[k].depth == 0):
            ui.border(rect(list.x + 1, rowTop(k), list.w - 2, rowH), colAccent, 2)
        for (k, _) in stuck:
          if (drop.group != 0 and rows[k].group == drop.group) or (drop.group == 0 and k == i and rows[k].depth == 0):
            ui.border(rect(list.x + 1, rowTop(k), list.w - 2, rowH), colAccent, 2)
  if mapDrag.pressed and not ui.down():
    if mapDrag.moving and drop.ok and ui.mouse.inside(list):
      let before = a.visState
      let geoBefore = if drop.regroup and a.geo != nil: a.geo.clone else: nil
      var after = drop.after
      for c in mapDrag.colls:
        if c == drop.before or c == drop.after: continue
        if drop.before != 0: discard a.moveCollection(c, drop.into, before = drop.before)
        elif after != 0:
          discard a.moveCollection(c, drop.into, after = after)
          after = c
        else: discard a.moveCollection(c, drop.into)
      a.putInCollection(mapDrag.objs, mapDrag.pieces, drop.into)
      if drop.into != 0: openHome(drop.into)
      if drop.regroup and a.dropIntoGroup(mapDrag.groups, mapDrag.ownObjs, mapDrag.ownPieces, drop.group):
        a.pushRegroup(if drop.group != 0: "Move to Group" else: "Remove from Group", geoBefore, before)
        # What was dragged stays selected in its new place, the target's fold open.
        if drop.group != 0 and drop.row >= 0 and drop.row < rows.len:
          let r = rows[drop.row]
          var g = drop.group
          var guard = 0
          while g != 0 and a.groupAt(g) >= 0 and guard < 1000:
            a.expanded.incl r.scope & r.layer & "/" & $g
            g = a.groups[a.groupAt(g)].parent
            inc guard
        a.clearSelection()
        a.groupPicked = if mapDrag.groups.len == 1 and mapDrag.ownObjs.len + mapDrag.ownPieces.len == 0:
                          mapDrag.groups[0] else: 0
        for o in mapDrag.objs: a.pickThing(o, -1, true)
        for pc in mapDrag.pieces: a.pickThing(nil, pc, true)
      else:
        a.pushVisibility(if mapDrag.colls.len > 0 and mapDrag.objs.len + mapDrag.pieces.len == 0: "Move Collections"
                         elif drop.into == 0: "Remove from Collection"
                         else: "Move to Collection", before)
    elif not mapDrag.moving and mapDrag.reselect != nil:
      mapDrag.reselect()
    mapDrag.pressed = false
    mapDrag.moving = false
    mapDrag.reselect = nil
  if mapDrag.moving or mapToggle.on or mapFold.on:
    # Held past the list's top or bottom: it scrolls.
    if ui.mouse.y < list.y + 4: a.layersScroll -= rowH / 2
    elif ui.mouse.y > list.y + list.h - 4: a.layersScroll += rowH / 2
    a.animUntil = max(a.animUntil, epochTime() + 0.1)
  # Right click: collections' menu (a row not selected is selected first, as a click does).
  if ui.hover(list) and ui.pressed(MouseRight) and not mapDrag.moving and not mapToggle.on and
     not mapFold.on:
    let i = rowAtY(ui.mouse.y)
    var coll, home = 0'i32
    if i >= 0:
      let row = rows[i]
      a.layersCursor = i
      if row.coll != 0: coll = row.coll
      else:
        home = row.home
        if row.isMember and not rowSelected(row):
          discard a.openRowGroup(row)
          a.clearSelection()
          a.groupPicked = 0
          a.pickThing(row.obj, row.piece, true)
          a.treeAnchor = i
    a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, mapMenu: true, mapColl: coll, mapHome: home)
    if i >= 0:
      # A layer, collection or group: Select All and Deselect All for what it holds.
      let row = rows[i]
      if row.coll != 0:
        a.ctx.mapFold = true
        (a.ctx.mapObjs, a.ctx.mapPieces) = a.collMembers(row.coll)
      elif row.depth == 0:
        a.ctx.mapFold = true
        for m in allMembers:
          if m.layer == row.layer and m.found:
            if m.obj != nil: a.ctx.mapObjs.add m.obj else: a.ctx.mapPieces.add m.piece
      elif row.group != 0:
        a.ctx.mapFold = true
        a.ctx.mapGroup = row.group
        let gi = a.groupAt(row.group)
        if gi >= 0 and not a.groupLocked(a.groups[gi].parent):
          (a.ctx.mapObjs, a.ctx.mapPieces) = a.members(row.group)
    a.menuSys.openContext(ui.mouse)
  var rowRects = newSeq[Rect](rows.len)
  for i in 0 ..< rows.len:
    rowRects[i] = rect(list.x, list.y + i.float32 * rowH - a.layersScroll, list.w, rowH)
  if ui.listNav("map.layers", list, rowRects, a.layersCursor, horizontal = false):
    # Clear of the parents that will stick over it.
    let cr = rowRects[a.layersCursor]
    let above = rows[a.layersCursor].depth.float32 * rowH
    ui.revealArea(rect(cr.x, cr.y - above, cr.w, cr.h + above))
  if listFocused and a.layersCursor in 0 ..< rows.len:
    let c = a.layersCursor
    let row = rows[c]
    let fk = row.foldKey
    let open = fk.len > 0 and fk in a.expanded
    let pin = stuck.filterIt(it[0] == c)
    if pin.len > 0: ui.cursorRing(rect(list.x, list.y + pin[0][1], list.w, rowH))
    else:
      ui.pushClip(rest)
      ui.cursorRing(rowRects[c])
      ui.popClip()
    if ui.navKey("map.layers", KeyLeft):
      if open: a.expanded.excl fk
      elif row.depth > 0:
        var k = c
        while k > 0 and rows[k].depth >= row.depth: dec k
        a.layersCursor = k
    if ui.navKey("map.layers", KeyRight) and fk.len > 0: a.expanded.incl fk
    if ui.navKey("map.layers", KeyF2) and row.coll != 0: a.startCollRename(row.coll)
    if ui.navActivate("map.layers"):
      if row.cls.len > 0: a.openSpawned(row.cls)
      elif fk.len > 0 and row.obj == nil:
        if open: a.expanded.excl fk else: a.expanded.incl fk
      elif row.obj != nil:
        discard a.openRowGroup(row)
        a.clearSelection()
        a.pickThing(row.obj, -1, true)
      else:
        discard a.openRowGroup(row)
        a.clearSelection()
        a.pickThing(nil, row.piece, true)
      a.treeAnchor = c
  for (i, y) in stuck:
    if rows[i].foldKey notin a.expanded:
      # Folded while stuck: the row stays where it is rather than jump out of sight.
      a.layersScroll = i.float32 * rowH - y
      break
  ui.popClip()
  ui.scrollbar("map.layers", list, a.layersScroll, rows.len.float32 * rowH)
  if dropLabel.len > 0:
    # What a drop there does, by the mouse.
    let sz = vec2(ui.textSize(dropLabel, FontSmall).x + 14, 22)
    var p = vec2(ui.mouse.x + 14, ui.mouse.y + 12)
    p.x = clamp(p.x, 4, max(4'f32, ui.size.x - sz.x - 4))
    ui.sk.pushLayer(PopupsLayer)
    ui.rect(rect(p, sz), colPopup)
    ui.border(rect(p, sz), if drop.ok: colBorder else: colError)
    ui.textIn(dropLabel, rect(p.x + 7, p.y, sz.x - 14, sz.y), if drop.ok: colText else: colError, FontSmall)
    ui.sk.popLayer()
  a.mapSeen = a.currentSel   # What was clicked here isn't a jump next frame.
  a.treeAnchorKey = if a.treeAnchor in 0 ..< rows.len: rows[a.treeAnchor].rowKey else: ""

proc drawLevelInfo(a: App, r: Rect) =
  ## Properties with nothing selected: the level's own settings.
  let ui = a.ui
  if a.proj == nil: return
  let x = r.x + 10
  let w = r.w - 20
  a.scrolledRows("props.level", r, a.levelScroll,
                 proc(y0: float32): float32 =
    var y = y0
    var title = a.proj.title
    let tr = a.propName("Name", x, y, w, "The level's name in Oni's Custom Game list")
    discard ui.textField("map.title", tr, title)
    if title != a.proj.title:
      let before = a.proj.projSettings
      a.proj.title = title
      a.editProject("Rename Level", before, merge = "map.title")
    y += 30
    var skyItems = @["None"]
    for s in Skies: skyItems.add s
    for s in a.proj.levelSkies: skyItems.add s   # the level's own (an AE map's)
    for s in a.proj.customSkies: skyItems.add s
    skyItems.add "Import custom sky..."
    let sr = a.propName("Sky", x, y, w, "The skybox. A custom one comes from a folder with its six pictures (the bottom " &
                        "is optional and needs Arklite), or from one picture with Run > Add-Ons > Skybox Converter")
    let si = a.dropdown("map.sky", sr, if a.proj.sky.len > 0: a.proj.sky else: "None", skyItems)
    if si == skyItems.high:
      if a.dialog == nil:
        a.dialog = startDialog(dkOpenDir, "sky", "Folder with the sky's pictures", a.cfg.importDir("sky"))
    elif si >= 0:
      let before = a.proj.projSettings
      a.proj.sky = if si == 0: "" else: skyItems[si]
      a.editProject("Change Sky", before)
    y += 30
    if a.proj.sky.len > 0: a.skyGradeRows(x, y, w)
    a.musicRow(x, y, w)
    a.lightingRows(x, y, w)
    a.fogRows(x, y, w)
    if a.proj.scratch: a.propText("Source", "Made in Catwalk", x, y, w)
    else: a.propText("Source", &"Level {a.proj.levelNumber} ({a.proj.source})", x, y, w)
    a.propText("Environment", a.proj.envName, x, y, w)
    a.propText("Project folder", a.proj.dir, x, y, w, a.proj.dir)
    a.propText("Builds to", a.cfg.customLevels / a.proj.folder, x, y, w, a.cfg.customLevels / a.proj.folder)
    y)

# --- inspector: entity ---------------------------------------------------------------------

var propsContent: float32   ## Properties' object page: the content height this frame (its scrollbar).

proc commitField(a: App, o: LevelObject, f: ObjectField, value: string) =
  let v = evalField(f.value, value)
  if v == f.value: return
  if o.tag == ParticleTag and v.strip.len == 0 and
     eventParam(f.path).isVarParam:
    a.say("This action needs a variable: an empty one stops the build", true)
    return
  let before = @[o.snapshot]
  o.setField(f, v)
  o.syncFromNode()
  a.push editCmd("Edit " & f.path.split('/')[^1], @[o], before)

proc commitFieldAll(a: App, objs: seq[LevelObject], f: ObjectField, value: string) =
  ## One typed value for every selected object; arithmetic is evaluated
  ## against each object's own value.
  var changed: seq[LevelObject]
  var before: seq[string]
  for o in objs:
    for ofl in o.fields:
      if ofl.path != f.path or ofl.attr != f.attr: continue
      let v = evalField(ofl.value, value)
      if v != ofl.value:
        changed.add o
        before.add o.snapshot
        o.setField(ofl, v)
        o.syncFromNode()
      break
  if changed.len > 0:
    a.push editCmd("Edit " & f.path.split('/')[^1], changed, before)

proc isVecField(fld: ObjectField): bool =
  ## An XYZ value (a sound's Box Min and Max, a door's Center, a trigger
  ## volume's Size, a patrol point's Point): edited as three number fields.
  ## Colors stay text.
  if fld.path.endsWith("Color") or fld.attr.endsWith("Color"): return false
  let parts = strutils.splitWhitespace(fld.value)
  if parts.len != 3: return false
  for p in parts:
    try: discard parseFloat(p)
    except ValueError: return false
  true

proc isColorField(fld: ObjectField): bool =
  ## Colors ("R G B", 0–255): a flag's, a trigger's laser, a light's.
  fld.attr.len == 0 and fld.path.endsWith("Color")

proc colorTarget(a: App, objs: seq[LevelObject], fld: ObjectField, suffix = ""): ColorTarget =
  ## The color picker sets the field on every object as it goes; closing it
  ## leaves one undo step. suffix follows the color (a particle color's alpha).
  var before: seq[string]
  let label = "Edit " & fld.path.split('/')[^1]
  ColorTarget(
    live: proc(c: RGB) =
      if before.len == 0: before = snapshotObjects(objs)
      for o in objs:
        o.setField(fld, fmtRgb(c) & suffix)
        o.syncFromNode(),
    done: proc(changed: bool) =
      if before.len == 0: return
      if changed: a.push editCmd(label, objs, before)
      else:
        for i, o in objs: o.restore(before[i]))

proc furnitureTintTarget(a: App, objs: seq[LevelObject]): ColorTarget =
  ## The color picker tints the furnitures' faces as it goes; closing it
  ## leaves one undo step, or puts the old tints back.
  var before: Geometry
  var old: seq[(int, array[3, uint8])]
  ColorTarget(
    live: proc(c: RGB) =
      if before == nil:
        before = a.geo.clone
        for o in objs:
          for fi in a.ownedFaces(o): old.add (fi, a.geo.faces[fi].tint)
      for o in objs: discard a.setObjectTint(o, c),
    done: proc(changed: bool) =
      if before == nil: return
      if changed: a.push geoCmd("Tint", before, a.geo)
      else:
        for (fi, t) in old: a.geo.faces[fi].tint = t
        a.geo.bump())

proc tintValues(a: App, objs: seq[LevelObject]): seq[string] =
  ## The Tint row's values for the faces objs own, as colorField's placeholder
  ## reads them: one when every face has the same tint, else the first face's
  ## and, for each channel that differs anywhere, one tint where it differs (so
  ## the row blanks exactly those channels, however many faces there are).
  var first: array[3, uint8]
  var have = false
  var odd: array[3, int] = [-1, -1, -1]   # A face whose channel k differs from first's.
  for o in objs:
    for fi in a.ownedFaces(o):
      let t = a.geo.faces[fi].tint
      if not have:
        first = t
        have = true
        continue
      for k in 0 .. 2:
        if odd[k] < 0 and t[k] != first[k]: odd[k] = fi
  if not have: return
  result.add fmtRgb([first[0].int, first[1].int, first[2].int])
  for k in 0 .. 2:
    if odd[k] >= 0:
      let t = a.geo.faces[odd[k]].tint
      let s = fmtRgb([t[0].int, t[1].int, t[2].int])
      if s notin result: result.add s

proc tintRow(a: App, objs: seq[LevelObject], id: string, x: float32, y: var float32, w: float32) =
  ## Furniture's Tint row (one or several): the tint of the faces they own;
  ## a channel that differs shows blank, and typing it sets only that channel.
  let ui = a.ui
  let tints = a.tintValues(objs)
  if id notin a.fieldText or ui.focusId != id: a.fieldText[id] = if tints.len == 1: tints[0] else: ""
  let tr = a.propName("Tint", x, y, w,
    if objs.len > 1: "The color of the geometry these furnitures own: the light their faces get " &
      "is multiplied by it, in the views and the game (the Face tab's Tint, for all their faces). " &
      "A channel that differs between them is blank; typing it sets only that channel. 255 255 255 = none."
    else: "The color of the geometry this furniture owns: the light its faces get is multiplied " &
      "by it, in the views and the game (the Face tab's Tint, for all its faces). 255 255 255 = none.")
  let ev = ui.colorField(id, tr, a.fieldText[id], a.furnitureTintTarget(objs),
                         if tints.len > 1: tints.join(";") else: "")
  if eeCommitted in ev:
    let (ok, c) = parseColor(a.fieldText[id])
    if ok:
      let before = a.geo.clone
      var changed = false
      for o in objs:
        if a.setObjectTint(o, c, colorComponent): changed = true
      if changed: a.push geoCmd("Tint", before, a.geo)
  y += 30

proc furnitureFlagRows(a: App, objs: seq[LevelObject], id: string, x: float32, y: var float32, w: float32) =
  ## Furniture's Surface flags (one or several): the Face tab's flags for every
  ## face they own; a flag only some of those faces have shows as mixed.
  let ui = a.ui
  var any, all: uint32
  all = not 0'u32
  for o in objs:
    let (oa, ol) = a.objectFlags(o)
    any = any or oa
    all = all and ol
  var shown: seq[int]
  for i, (name, bit, desc) in EditableFlags:
    if matchesFilter(a.fieldFilter, name, "") or matchesFilter(a.fieldFilter, "Surface flags", ""): shown.add i
  if shown.len == 0: return
  if not a.propHeading("surfaceflags", "Surface flags", x, y, w): return
  inc propDepth
  defer: dec propDepth
  let ind = propIndent()
  let cellW = (w - ind - 10) / 2
  for k, i in shown:
    let (name, bit, desc) = EditableFlags[i]
    var v = (all and bit) != 0
    let cx = x + ind + (k mod 2).float32 * (cellW + 10)
    if ui.checkbox(id & "." & name, vec2(cx, y + 1), ui.ellipsize(name, cellW - 24), v,
                   mixed = (any and bit) != 0 and (all and bit) == 0):
      let before = a.geo.clone
      var changed = false
      for o in objs:
        if a.setObjectFlag(o, bit, v): changed = true
      if changed: a.push geoCmd(name, before, a.geo)
    ui.tip(rect(cx, y, cellW, 26), name & ": " & desc &
      (if objs.len > 1: " (Every face these furnitures own.)" else: " (Every face this furniture owns.)"))
    if k mod 2 == 1 or k == shown.high: y += 28

proc commitColor(a: App, objs: seq[LevelObject], fld: ObjectField, text: string, suffix = "") =
  ## A color typed into the field, in any form parseColor takes, stored as "R G B".
  if text.strip.len == 0: return
  let (ok, c) = parseColor(text)
  if not ok:
    a.say("Not a color: " & text & " (use R G B, #RRGGBB or hsv(H, S, V))", true)
    return
  if objs.len == 1: a.commitField(objs[0], fld, fmtRgb(c) & suffix)
  elif colorComponent in 0 .. 2:
    # One channel: the others keep each object's own.
    let ch = colorComponent
    var changed: seq[LevelObject]
    var before: seq[string]
    for o in objs:
      for ofl in o.fields:
        if ofl.path != fld.path or ofl.attr != fld.attr: continue
        var (vok, v) = parseColor(ofl.value)
        if not vok: v = c
        if v[ch] != c[ch] or not vok:
          changed.add o
          before.add o.snapshot
          v[ch] = c[ch]
          o.setField(ofl, fmtRgb(v))
          o.syncFromNode()
        break
    if changed.len > 0:
      a.push editCmd("Edit " & fld.path.split('/')[^1], changed, before)
  else: a.commitFieldAll(objs, fld, fmtRgb(c))

proc commitVecAll(a: App, objs: seq[LevelObject], f: ObjectField, axis: int, value: float32) =
  ## Sets one component of an XYZ field on every object, keeping the others' own
  ## (ratio locked: each object's others scale with its own).
  let locked = a.ratioLocked(fieldLockKey(objs[0].tag, f))
  var changed: seq[LevelObject]
  var before: seq[string]
  for o in objs:
    for ofl in o.fields:
      if ofl.path != f.path or ofl.attr != f.attr: continue
      var v = parseVec3(ofl.value)
      if v[axis] != value:
        changed.add o
        before.add o.snapshot
        if locked: v = keepRatio(v, axis, value, -100000, 100000)
        else: v[axis] = value
        o.setField(ofl, fmtVec3(v))
        o.syncFromNode()
      break
  if changed.len > 0:
    a.push editCmd("Edit " & f.path.split('/')[^1], changed, before)

proc vecFields(a: App, id: string, x, y, w: float32, v: var Vec3,
               mixed = [false, false, false], lockKey = ""): int =
  ## Three number fields (X Y Z) side by side in w, stepping by the grid. Returns the
  ## component changed, or -1; with lockKey's ratio locked, v's others follow it.
  result = -1
  let cw = (w - 4) / 3
  for i in 0 .. 2:
    var f = v[i].float
    let rr = rect(x + i.float32 * (cw + 2), y, cw, 26)
    if a.ui.numberField(&"{id}.{i}", rr, f, a.grid.float, -100000, 100000, 2, axis = i, mixed = mixed[i]):
      if lockKey.len > 0 and a.ratioLocked(lockKey): v = keepRatio(v, i, f.float32, -100000, 100000)
      else: v[i] = f.float32
      result = i

const
  NumberBoxW = 96'f32   ## A number's box: fits -1000000.25.
  NameBoxW = 220'f32    ## A name's box (a class, a sound, a script, a tag): about 25 characters.
  BoxPad = 20'f32       ## Room around the text in a box.

proc fieldBoxW(a: App, o: LevelObject, fld: ObjectField, room: float32, values: seq[string]): float32 =
  ## How wide o's field's box is in the Properties and Classes panels: as wide
  ## as what it takes, not all the room the row has, so the wheel over the panel
  ## scrolls it instead of stepping numbers. A longer value (of any of values,
  ## the selected objects' own) widens it, up to room.
  let ui = a.ui
  var fit = 0'f32
  for v in values: fit = max(fit, ui.textSize(v.strip).x + BoxPad)
  let ft = objectFieldType(o, fld.path, fld.attr)
  result =
    case ft.kind
    of fkNumber: max(NumberBoxW, fit)
    of fkPair: NumberBoxW * 2 + 2
    of fkToggle, fkColor, fkFlags: room
    of fkText, fkSound, fkTexture:
      let words = boxWords(o, fld.path, fld.attr)
      if words.len == 0: max(NameBoxW, fit)
      else:
        for wd in words: fit = max(fit, ui.textSize(wd).x + BoxPad)
        max(NumberBoxW, fit)
  result = min(result, room)

proc typedField(a: App, id: string, r: Rect, objs: seq[LevelObject], fld: ObjectField,
                uniq: seq[string]): bool =
  ## A field that takes a number, on/off or a pair of numbers (fieldtypes.nim), in r,
  ## for every object in objs; uniq is their values, more than one when they differ.
  ## False for a text field (nothing drawn).
  let ft = fieldType(objs[0].tag, fld.path, fld.attr)
  if ft.kind notin {fkNumber, fkToggle, fkPair}: return false
  result = true
  let ui = a.ui
  let mixed = uniq.len > 1
  proc parse(s: string): float =
    try: parseFloat(s.strip) except ValueError: 0
  let decimals = if ft.whole: 0 else: -2   # Every digit the value has.
  case ft.kind
  of fkText, fkColor, fkFlags, fkSound, fkTexture: discard
  of fkNumber:
    var v = parse(uniq[0])
    var s = uniq[0]
    if ui.numberField(id, r, v, ft.step, ft.lo, ft.hi, decimals, mixed = mixed,
                      free = if ft.free: s.addr else: nil):
      let value = if ft.free: s else: fmtNumber(v, decimals)
      if not a.commitTriple(objs, fld, value, decimals): a.commitFieldAll(objs, fld, value)
  of fkToggle:
    let word = uniq[0].strip in ["true", "false"]   # A particle class's.
    var on = uniq[0].strip notin ["", "0", "false"]
    if ui.checkbox(id, vec2(r.x, r.y + 2), "", on, mixed):
      a.commitFieldAll(objs, fld, if word: $on elif on: "1" else: "0")
  of fkPair:
    # Each component set on its own, keeping the other one each object has
    # (ratio locked: scaling each object's other one with its own).
    let locked = a.ratioLocked(fieldLockKey(objs[0].tag, fld))
    let cw = (r.w - 2) / 2
    for i in 0 .. 1:
      var vals: seq[float]
      for u in uniq:
        let p = strutils.splitWhitespace(u)
        vals.add (if i < p.len: parse(p[i]) else: 0)
      var v = vals[0]
      let rr = rect(r.x + i.float32 * (cw + 2), r.y, cw, r.h)
      if ui.numberField(&"{id}.{i}", rr, v, ft.step, ft.lo, ft.hi, -1, axis = i,
                        mixed = vals.anyIt(it != vals[0])):
        var changed: seq[LevelObject]
        var before: seq[string]
        for o in objs:
          for ofl in o.fields:
            if ofl.path != fld.path or ofl.attr != fld.attr: continue
            var p = strutils.splitWhitespace(ofl.value)
            while p.len < 2: p.add "0"
            var nums: seq[float]
            for q in p[0 .. 1]: nums.add parse(q)
            if locked:
              let k = keepRatio(nums, i, v, ft.lo, ft.hi)
              p[0] = fmtNumber(k[0], -1)
              p[1] = fmtNumber(k[1], -1)
            else: p[i] = fmtNumber(v, -1)
            let s = p.join(" ")
            if s != ofl.value:
              changed.add o
              before.add o.snapshot
              o.setField(ofl, s)
              o.syncFromNode()
            break
        if changed.len > 0:
          a.push editCmd("Edit " & fld.path.split('/')[^1], changed, before)
  if ft.tip.len > 0: ui.tip(r, ft.tip)

# --- field dropdowns ---------------------------------------------------------------------
# A focused Entity tab field lists what the game accepts there (fieldchoices.nim):
# DropRows at a time, the rest behind a scroll. Typing filters the list; a click,
# or Up/Down then Enter, picks a value.

const
  DropRows = 12
  DropRowH = 22'f32
  SoundButtonW = 22'f32   ## A Sound object's Class rows: the preview button.

proc fieldChoices(a: App, o: LevelObject, fld: ObjectField): seq[Choice] =
  if a.catalog == nil: a.catalog = newCatalog()
  if a.proj != nil: a.catalog.refresh(a.cfg.gameData, a.proj.dir)
  a.catalog.choices(o, fld.path, fld.attr, fld.value, a.objects, a.presets)

proc dropFilter(a: App, text: string) =
  ## Until the field is edited every row shows; then the rows holding each typed word.
  if a.drop.filter == text: return
  a.drop.filter = text
  a.drop.visible.setLen 0
  let words = if text == a.drop.base: @[] else: strutils.splitWhitespace(text.toLowerAscii)
  for i, c in a.drop.items:
    if words.len > 0 and c.hint: continue
    if c.command:
      a.drop.visible.add i
      continue
    let hay = (c.value & " " & c.note).toLowerAscii
    if words.allIt(it in hay): a.drop.visible.add i
  a.drop.hi = -1
  a.drop.scroll = 0

proc openDrop(a: App, id: string, items: seq[Choice], text: string) =
  ## Shows the list with the field's value highlighted.
  let ui = a.ui
  a.drop = FieldDrop(id: id, items: items, base: text, filter: "\0", hi: -1)
  a.dropFilter(text)
  for k, i in a.drop.visible:
    if not items[i].hint and items[i].value == text:
      a.drop.hi = k
      break
  a.drop.scroll = clamp(a.drop.hi - DropRows div 2, 0, max(0, a.drop.visible.len - DropRows))
  for c in items:
    let w = if c.hint: ui.textSize(c.value, FontSmall).x
            else: ui.textSize(c.value).x + (if c.note.len > 0: ui.textSize(c.note, FontSmall).x + 16 else: 0)
    a.drop.width = max(a.drop.width, w + 18)

proc messageField(a: App, id: string, x, y, w: float32, text: var string,
                  placeholder = ""): (set[EditEvent], float32) =
  ## A console's ActivationMessage: its name and keys on one row, then a text
  ## area as wide as the panel. Returns the area's events and the rows' height.
  let ui = a.ui
  ui.textIn("ActivationMessage", rect(x, y, w, 22), colTextDim, FontSmall)
  ui.tip(rect(x, y, w, 22), "Text shown on screen when the player uses the console " &
         "(Oni's console text page). The console must be active (Flags: InitialActive).")
  ui.textIn("Enter: new line · Ctrl+Enter: done", rect(x, y, w, 22), colTextDisabled, FontSmall,
            h = RightAlign)
  let h = ui.textAreaHeight(text, w)
  (ui.textArea(id, rect(x, y + 22, w, h), text, placeholder), 22 + h + 8)

proc runDropCommand(a: App) =
  ## A command row was picked: the list closes, then it runs.
  let cmd = a.drop.command
  a.ui.focusId = ""
  a.drop.id = ""
  if cmd != nil: cmd()

proc dropShown(a: App, r: Rect, left: float32, text: var string, pick: proc(v: string), right = 0'f32) =
  ## The open list wants drawing this frame; handles its keys (Enter takes the
  ## highlighted row). It starts under the field and grows right up to right,
  ## then left up to left (right 0: only left, from the field's right edge).
  let ui = a.ui
  a.drop.live = true
  a.drop.anchor = r
  a.drop.left = left
  a.drop.right = right
  a.drop.pick = pick
  let w = a.window
  # Escape ends editing (the field commits it) with the value it had, and
  # only that: captured keeps the view shortcuts from also deselecting.
  if w.buttonPressed[KeyEscape]:
    text = a.drop.base
    ui.captured = true
  a.dropFilter(text)
  let n = a.drop.visible.len
  if n == 0: return
  var step = 0
  if w.buttonPressed[KeyDown]: step = 1
  if w.buttonPressed[KeyUp]: step = -1
  if w.buttonPressed[KeyPageDown]: step = DropRows
  if w.buttonPressed[KeyPageUp]: step = -DropRows
  if step != 0:
    let dir = sgn(step)
    var k = if a.drop.hi < 0: (if step > 0: -1 else: n) else: a.drop.hi
    k = clamp(k + step, 0, n - 1)
    while k in 0 ..< n and a.drop.items[a.drop.visible[k]].hint: k += dir
    if k notin 0 ..< n:
      # Only hints that way: the nearest value the other way.
      k = clamp(k, 0, n - 1)
      while k in 0 ..< n and a.drop.items[a.drop.visible[k]].hint: k -= dir
    if k in 0 ..< n:
      a.drop.hi = k
      if k < a.drop.scroll: a.drop.scroll = k
      if k >= a.drop.scroll + DropRows: a.drop.scroll = k - DropRows + 1
  if (w.buttonPressed[KeyEnter] or w.buttonPressed[NumpadEnter]) and a.drop.hi in 0 ..< n:
    let c = a.drop.items[a.drop.visible[a.drop.hi]]
    if c.command:
      # The field keeps its value (Enter commits it unchanged).
      text = a.drop.base
      a.runDropCommand()
    else:
      text = c.value

proc dropField(a: App, id: string, r: Rect, left: float32, text: var string,
               o: LevelObject, fld: ObjectField, pick: proc(v: string), right = 0'f32) =
  ## Call before the field's textField: shows the list of o's field while the
  ## field is focused and handles its keys (Enter takes the highlighted row).
  ## left and right: as far as the list may grow (dropShown).
  let ui = a.ui
  if ui.focusId != id: return
  if a.drop.id != id:
    var items = a.fieldChoices(o, fld)
    let ft0 = objectFieldType(o, fld.path, fld.attr)
    let ambientList = (o.tag == "SNDG" and fld.path == "OSD/Class" and fld.attr.len == 0) or
                      (ft0.kind == fkSound and not ft0.impulse)
    if ambientList:
      items.insert(Choice(value: "Right-click a sound to duplicate it as your own ambient", hint: true), 0)
    if ft0.kind == fkSound:
      # Your own audio file, imported as rec_cw_<name> and put in this field.
      items.insert(Choice(value: "Import sound...", note: "a file of yours, as " & RecordingPrefix &
                          ImportedSoundPrefix & "<name>", command: true), 0)
    a.openDrop(id, items, text)
    a.drop.ambients = ambientList
    if o.tag == "SNDG" and fld.path == "OSD/Class" and fld.attr.len == 0:
      a.drop.sound = o
      a.drop.width += SoundButtonW
    if ft0.kind == fkSound:
      a.drop.soundField = true
      a.drop.impulse = ft0.impulse
      a.drop.width += SoundButtonW
      let app = a
      let target = o
      a.drop.command = proc() = app.importSoundInto(target, pick)
    # Build needs a picked recording's WAV (its channel count).
    if (a.drop.sound != nil or a.drop.soundField) and not hasSoundCache():
      a.withSounds("sounds", proc() = discard)
  a.dropShown(r, left, text, pick, right)

proc followSound(a: App) =
  ## A Sound object's preview follows its Class and level, and stops once
  ## it's no longer selected.
  if not soundPlaying() or a.soundObj == nil: return
  if not (a.soundObj.selected or a.propsLock.kind == plObjects and a.soundObj in a.propsLock.objs) or
     a.soundObj notin a.objects:
    stopSound()
    a.soundObj = nil
    return
  let (vol, pitch) = a.soundObj.soundLevel
  # A new Class (picked, typed, wheeled, undone) plays instead of the old one.
  let cls = a.soundObj.soundClass
  if cls != a.soundClass:
    a.soundClass = cls
    if cls.len == 0:
      stopSound()
      return
    try: playSound(cls, vol, pitch)
    except CatchableError as e:
      stopSound()
      a.say(e.msg, true)
    return
  setSoundLevel(vol, pitch)

proc drawFieldDrop(a: App) =
  ## Draws the list a field asked for this frame, over everything else.
  let ui = a.ui
  a.followSound()
  if not a.drop.live:
    a.drop.id = ""
    return
  a.drop.live = false
  let taken = ui.captured   # A menu over the list (its right-click one) has the mouse.
  let n = a.drop.visible.len
  let bar = n > DropRows
  let ar = a.drop.anchor
  let right = max(a.drop.right, ar.x + ar.w)
  let w = clamp(a.drop.width + (if bar: 12 else: 0), ar.w, max(ar.w, right - a.drop.left))
  let h = max(1, min(DropRows, n)).float32 * DropRowH + 6
  var box = rect(clamp(ar.x, min(a.drop.left, ar.x), right - w), ar.y + ar.h + 2, w, h)
  if box.y + box.h > ui.size.y - 4 and ar.y - h - 2 >= 0: box.y = ar.y - h - 2
  ui.popupRect = box
  if ui.popupHit:
    ui.captured = true
    if bar and not ui.scrollConsumed:
      a.drop.scroll += int(round(ui.wheelNotches * 3))
      ui.scrollConsumed = true
  let track = rect(box.x + box.w - 10, box.y + 3, 6, box.h - 6)
  let thumbH = if bar: max(24'f32, track.h * DropRows / n.float32) else: track.h
  if bar:
    if ui.popupHit and ui.window.buttonPressed[MouseLeft] and
       ui.mouse.inside(rect(track.x - 3, track.y, track.w + 6, track.h)):
      ui.activeId = "fielddrop.bar"
    if ui.activeId == "fielddrop.bar" and ui.down():
      let t = (ui.mouse.y - track.y - thumbH / 2) / max(1'f32, track.h - thumbH)
      a.drop.scroll = int(round(t * (n - DropRows).float32))
  a.drop.scroll = clamp(a.drop.scroll, 0, max(0, n - DropRows))
  var picked, played = -1
  var command = false
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(box.x + 3, box.y + 3, box.w, box.h), colShadow)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  let listW = box.w - (if bar: 14 else: 6)
  if n == 0:
    ui.textIn("No match: Enter keeps what you typed", rect(box.x + 9, box.y + 3, listW - 6, DropRowH),
              colTextDisabled, FontSmall)
  for row in 0 ..< min(DropRows, n - a.drop.scroll):
    let k = a.drop.scroll + row
    let c = a.drop.items[a.drop.visible[k]]
    var rr = rect(box.x + 3, box.y + 3 + row.float32 * DropRowH, listW, DropRowH)
    if c.hint:
      ui.textIn(ui.ellipsize(c.value, rr.w - 12, FontSmall), rect(rr.x + 6, rr.y, rr.w - 12, rr.h),
                colTextDim, FontSmall)
      continue
    let over = ui.popupHit and not taken and ui.mouse.inside(rr) and ui.activeId != "fielddrop.bar"
    if k == a.drop.hi: ui.rect(rr, colAccentDim)
    elif over: ui.rect(rr, colHover)
    if c.command:
      # An action, not a value: no preview button, its name in the accent colour.
      # Its name first: the note gets what's left, if that's enough to read.
      let nameW = ui.textSize(c.value).x + 12
      let noteW = min(rr.w - 12 - nameW, ui.textSize(c.note, FontSmall).x + 14)
      ui.textIn(ui.ellipsize(c.value, rr.w - 12), rect(rr.x + 6, rr.y, rr.w - 12, rr.h), colAccent)
      if noteW >= 60:
        ui.textIn(ui.ellipsize(c.note, noteW - 14, FontSmall), rect(rr.x + rr.w - noteW, rr.y, noteW - 6, rr.h),
                  colTextDim, FontSmall, h = RightAlign)
      if over and ui.window.buttonPressed[MouseLeft]: command = true
      continue
    if (a.drop.sound != nil or a.drop.soundField) and c.value.len > 0:
      # Listen to this choice; the row's text moves right of the button.
      let pb = rect(rr.x, rr.y, SoundButtonW, rr.h)
      let on = soundPlaying(c.value)
      let overB = over and ui.mouse.inside(pb)
      if overB: ui.rect(pb, if ui.down(): colPressed else: colHover)
      ui.icon(if on: "stop16" else: "play16", pb.xy + pb.wh / 2,
              if on: colAccent elif overB: colWhite else: colTextDim)
      if overB and ui.window.buttonPressed[MouseLeft]: played = k
      rr = rect(rr.x + SoundButtonW - 4, rr.y, rr.w - SoundButtonW + 4, rr.h)
    let noteW = if c.note.len > 0: min(rr.w * 0.5, ui.textSize(c.note, FontSmall).x) + 14 else: 0'f32
    if c.value.len == 0:
      ui.textIn("(empty)", rect(rr.x + 6, rr.y, rr.w - 12 - noteW, rr.h), colTextDisabled)
    else:
      ui.textIn(ui.ellipsize(c.value, rr.w - 12 - noteW), rect(rr.x + 6, rr.y, rr.w - 12 - noteW, rr.h), colText)
    if c.note.len > 0:
      ui.textIn(ui.ellipsize(c.note, noteW - 14, FontSmall), rect(rr.x + rr.w - noteW, rr.y, noteW - 6, rr.h),
                colTextDim, FontSmall, h = RightAlign)
    if over and ui.window.buttonPressed[MouseLeft] and played != k: picked = k
    if over and a.drop.ambients and c.value.len > 0 and ui.window.buttonPressed[MouseRight]:
      a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, ambient: c.value, ambientPick: a.drop.pick)
      a.ctxPending = true
  if bar:
    let ty = track.y + (track.h - thumbH) * a.drop.scroll.float32 / (n - DropRows).float32
    ui.rect(track, colTrack)
    ui.rect(rect(track.x, ty, track.w, thumbH),
            if ui.activeId == "fielddrop.bar": colAccent else: colTextDisabled)
  ui.sk.popLayer()
  if ui.popupHit and ui.window.buttonPressed[MouseLeft]: ui.consumeClick()
  if command: a.runDropCommand()
  if played >= 0:
    let v = a.drop.items[a.drop.visible[played]].value
    if a.drop.soundField: a.previewClassSound(v, a.drop.impulse)
    else: a.previewSound(v, a.drop.sound)
  if picked >= 0:
    let pick = a.drop.pick
    let v = a.drop.items[a.drop.visible[picked]].value
    ui.focusId = ""
    a.drop.id = ""
    if pick != nil: pick(v)

proc recordingPitchRow(a: App, id: string, x: float32, y: var float32, kw, w: float32,
                       o: LevelObject, fld: ObjectField, impulse: bool) =
  ## Under a sound field holding a single recording: its pitch in this map.
  ## 1 is how Oni plays it. It changes speed along with pitch, as Oni's does.
  let ui = a.ui
  let (rec, pitch) = splitRecording(fld.value)
  let r = rect(x + kw, y, w - kw, 26)
  let ind = propIndent()   # (under the field's headings, as it is)
  ui.textIn(ui.ellipsize("Recording pitch", kw - ind - 6, FontSmall), rect(x + ind, y, kw - ind, 26), colTextDim, FontSmall)
  var v = pitch
  if ui.numberField(id & ".pitch", r, v, 0.05, RecordingPitchMin, RecordingPitchMax, 2):
    let playing = soundPlaying(fld.value)
    let value = recordingValue(rec, v)
    a.commitField(o, fld, value)
    # A Sound object's preview follows its Class by itself.
    if playing and o.tag != "SNDG": a.previewClassSound(value, impulse)
  ui.tip(r, "Speed and pitch of this recording in this map: 1 plays it as Oni does, 2 is an octave up " &
            "and twice as fast. The campaign doesn't change.")
  y += 30

proc pickOne(a: App, o: LevelObject, fld: ObjectField): proc(v: string) =
  ## Per field, so the closure doesn't share the field loop's variable.
  result = proc(v: string) = a.commitField(o, fld, v)

proc pickAll(a: App, sel: seq[LevelObject], fld: ObjectField): proc(v: string) =
  result = proc(v: string) = a.commitFieldAll(sel, fld, v)

proc isLightAnimField(path: string): bool =
  ## Fields the animation editor shows; its Sound ones are ordinary fields.
  path.startsWith("OSD/Animation") and not path.startsWith("OSD/Animation/Sound")

proc drawLightObjAnims(a: App, objs: seq[LevelObject], x: float32, y: var float32, w: float32)

proc offLightSoundField(o: LevelObject, path: string): bool =
  ## A light's sound field its SoundKind doesn't use: an impact has no radii (the
  ## impulse has its own). Both take a pitch range.
  o.tag in LightTags and not o.lightSoundAmbient and
    path in ["OSD/Animation/SoundMinRadius", "OSD/Animation/SoundMaxRadius"]

type PoseKind = enum pkPosition, pkRotation, pkScale

proc poseOf(o: LevelObject, k: PoseKind): Vec3 =
  case k
  of pkPosition: o.pos
  of pkRotation: o.rot
  of pkScale: o.scale

proc multiPoseRow(a: App, sel: seq[LevelObject], k: PoseKind, x: float32, y: var float32, w: float32) =
  ## Position, Rotation or Scale of several objects: an axis whose value differs
  ## is blank, and typing it sets that axis on all of them (each keeps its
  ## other axes); the geometry they own follows.
  let ui = a.ui
  let title = ["Position", "Rotation", "Scale"][k.ord]
  let tip = case k
    of pkPosition: "Where they are. An axis that differs between them is blank; typing it " &
                   "puts them all there on that axis."
    of pkRotation: "Their rotation, in degrees. An axis that differs between them is blank; " &
                   "typing it sets that axis on all of them."
    of pkScale: "Size along each furniture's own X, Y and Z (1: as made). Oni has no furniture " &
                "scale: Catwalk scales the geometry they own, and the level is built with it. " &
                "An axis that differs between them is blank."
  let vr = a.lockName("mprop." & title, PoseLockKeys[k.ord], title, x, y, w, tip)
  let locked = a.ratioLocked(PoseLockKeys[k.ord])
  let cw = (vr.w - 4) / 3
  let v0 = sel[0].poseOf(k)
  for i in 0 .. 2:
    let mixed = sel.anyIt(it.poseOf(k)[i] != v0[i])
    var f = v0[i].float
    let rr = rect(vr.x + i.float32 * (cw + 2), y, cw, 26)
    let step = case k
      of pkPosition: a.grid.float
      of pkRotation: 15.0
      of pkScale: 0.1
    if k == pkScale: f = parseFloat($v0[i])   # 0.001, not 0.0010000000474.
    if ui.numberField(&"mprop.{title}.{i}", rr, f, step, -100000, 100000,
                      (case k
                       of pkRotation: 1
                       of pkScale: -1   # As many places as it has: 0.001 is a model made in mm.
                       else: 2), axis = i, mixed = mixed):
      var val = f.float32
      if k == pkScale: val = clamp(val, MinScale, MaxScale)   # As setScale stores it.
      var changed: seq[LevelObject]
      for o in sel:
        if o.poseOf(k)[i] != val: changed.add o
      if changed.len > 0:
        # Taken only now: a level's geometry is too big to copy every frame.
        let before = snapshotObjects(changed)
        let geoBefore = if changed.anyIt(a.hasGeometry(it)): a.geo.clone else: nil
        for o in changed:
          var v = o.poseOf(k)
          if not locked: v[i] = val
          elif k == pkScale: v = keepRatio(v, i, val, MinScale, MaxScale)
          else: v = keepRatio(v, i, val, -100000, 100000)
          case k
          of pkPosition: a.setPose(o, v, o.rot)
          of pkRotation: a.setPose(o, o.pos, v)
          of pkScale: a.setScale(o, v)
        a.push editCmd(["Move", "Rotate", "Scale"][k.ord], changed, before, geoBefore, a.geo)
  y += 30

var crossFields: Table[string, bool]   ## drawMultiFields, several types: field key -> same meaning in each.
var crossSel: seq[LevelObject]

proc sameMeaning(a: App, sel: seq[LevelObject], fld: ObjectField): bool =
  ## Several types that all have fld: whether it's the same property in each,
  ## the same input with the same values to pick from (every object's Flags,
  ## yes; a character's Class and a particle's Class, no). Worked out once per
  ## selection.
  if crossSel != sel:
    crossSel = sel
    crossFields.clear()
  let key = fld.path & "@" & fld.attr
  if key in crossFields: return crossFields[key]
  result = true
  let ft = objectFieldType(sel[0], fld.path, fld.attr)
  var tags: seq[string]
  for o in sel:
    if objectFieldType(o, fld.path, fld.attr) != ft or
       isScriptField(o.tag, fld) != isScriptField(sel[0].tag, fld):
      result = false
      break
    if o.tag notin tags: tags.add o.tag
  if result:
    proc values(o: LevelObject): seq[string] =
      for c in a.fieldChoices(o, fld): result.add c.value & "\t" & c.note
    let first = values(sel[0])
    for t in tags[1 .. ^1]:
      for o in sel:
        if o.tag == t:
          if values(o) != first: result = false
          break
      if not result: break
  crossFields[key] = result

proc drawMultiFields(a: App, sel: seq[LevelObject], props: Rect) =
  ## Several objects: the properties they all have. Position and Rotation,
  ## Scale and Tint when they're all furniture, and the fields they share (of
  ## several types, those that mean the same in each). A field whose values
  ## differ is blank, with the values (joined by ';') as placeholder; typing a
  ## value sets it on all of them.
  let ui = a.ui
  if a.fieldSel != sel:
    a.fieldSel = sel
    a.fieldText.clear()
    a.propsScroll = 0
  var y = props.y + 8 - a.propsScroll
  let x = props.x + 10
  let w = props.w - 20
  let sameType = sel.allIt(it.tag == sel[0].tag)
  let allLights = sel.allIt(it.tag in LightTags)
  a.propText("Selected", &"{sel.len} objects", x, y, w)
  if not sameType:
    var order: seq[string]
    var counts: CountTable[string]
    for o in sel:
      let t = typeName(o.tag)
      if t notin order: order.add t
      counts.inc t
    for t in order: a.propText(t, $counts[t], x, y, w)
  var shown = 0
  for k in PoseKind:
    if k == pkScale and not sel.allIt(it.canScale): continue
    if not matchesFilter(a.fieldFilter, ["Position", "Rotation", "Scale"][k.ord], ""): continue
    a.multiPoseRow(sel, k, x, y, w)
    inc shown
  if sel.allIt(a.canTint(it)) and matchesFilter(a.fieldFilter, "Tint", ""):
    a.tintRow(sel, "mprop.tint", x, y, w)
    inc shown
  # Fields every object has, in the first one's order, with each object's value.
  var values: Table[string, seq[string]]
  for o in sel:
    for fld in o.fields: values.mgetOrPut(fld.path & "@" & fld.attr, @[]).add fld.value
  var trail = fieldTrail(if sameType: sel[0].tag else: "*")
  for fld in sel[0].fields:
    if allLights and fld.path.isLightAnimField: continue   # drawLightObjAnims
    if sel.allIt(it.offLightSoundField(fld.path)): continue
    let key = fld.path & "@" & fld.attr
    let vals = values.getOrDefault(key)
    if vals.len != sel.len: continue
    if not sameType and not a.sameMeaning(sel, fld): continue
    var uniq: seq[string]
    for v in vals:
      if v notin uniq: uniq.add v
    let mixed = uniq.len > 1
    let id = "mprop." & key
    if key notin a.fieldText or ui.focusId != id: a.fieldText[key] = if mixed: "" else: fld.value
    let name = fieldName(fld.path, fld.attr, trail.scope[2 .. ^1])
    if not matchesFilter(a.fieldFilter, name, uniq.join(" ")): continue
    inc shown
    if not a.fieldHeads(trail, fld.path, x, y, w): continue
    let leaf = fieldLeaf(fld.path, fld.attr, trail.scope[2 .. ^1])
    let ind = propIndent()
    if fld.path == MessageField and fld.attr.len == 0:
      let (ev, h) = a.messageField(id, x, y, w, a.fieldText[key],
                                   if mixed: "(different messages)" else: "")
      if eeCommitted in ev and not (mixed and a.fieldText[key].len == 0):
        a.commitFieldAll(sel, fld, a.fieldText[key])
      y += h
      continue
    if fld.isVecField:
      var v = parseVec3(fld.value)
      var mix = [false, false, false]
      for s in uniq:
        let u = parseVec3(s)
        for i in 0 .. 2:
          if u[i] != v[i]: mix[i] = true
      let kw = w * 0.42
      a.lockLabel(id, fieldLockKey(sel[0].tag, fld), leaf, rect(x + ind, y, kw - ind, 26),
                  if mixed: uniq.join(";") else: "")
      let k = a.vecFields(id, x + kw, y, w - kw, v, mix)
      if k >= 0: a.commitVecAll(sel, fld, k, v[k])
      y += 30
      continue
    if fld.isColorField:
      let kw = w * 0.42
      ui.textIn(ui.ellipsize(leaf, kw - ind - 6, FontSmall), rect(x + ind, y, kw - ind, 26), colTextDim, FontSmall)
      if mixed: ui.tip(rect(x + ind, y, kw - ind, 26), uniq.join(";"))
      let ev = ui.colorField(id, rect(x + kw, y, w - kw, 26), a.fieldText[key], a.colorTarget(sel, fld),
                             if mixed: uniq.join(";") else: "")
      if eeCommitted in ev: a.commitColor(sel, fld, a.fieldText[key])
      y += 30
      continue
    let kw = w * 0.42
    if a.typedField(id, rect(x + kw, y, a.fieldBoxW(sel[0], fld, w - kw, uniq), 26), sel, fld, uniq):
      let lk = rowLockKey(sel, fld)
      if lk.len > 0: a.lockLabel(id, lk, leaf, rect(x + ind, y, kw - ind, 26), if mixed: uniq.join(";") else: "")
      else:
        ui.textIn(ui.ellipsize(leaf, kw - ind - 6, FontSmall), rect(x + ind, y, kw - ind, 26), colTextDim, FontSmall)
        if mixed: ui.tip(rect(x + ind, y, kw - ind, 26), uniq.join(";"))
      y += 30
      continue
    let row = rect(x, y, w, 26)
    let scriptField = isScriptField(sel[0].tag, fld)
    let fr = rect(x + kw, y, a.fieldBoxW(sel[0], fld, w - kw - (if scriptField: 30 else: 0), uniq), 26)
    if row.y + row.h <= props.y or row.y >= props.y + props.h:
      discard ui.tabStop(id, fr, edit = true)  # Out of sight: Tab still gets there.
    else:
      ui.textIn(ui.ellipsize(leaf, kw - ind - 6, FontSmall), rect(x + ind, y, kw - ind, 26), colTextDim, FontSmall)
      if scriptField:
        a.scriptFieldButton(id & ".go", rect(fr.x + fr.w + 4, y, 26, 26), if mixed: "" else: uniq[0])
      let joined = uniq.join(";")
      if mixed: ui.tip(fr, joined)
      a.dropField(id, fr, x, a.fieldText[key], sel[0], fld, a.pickAll(sel, fld), x + w)
      let ev = ui.textField(id, fr, a.fieldText[key], if mixed: joined else: "")
      # A mixed field left blank keeps each object's own value.
      if eeCommitted in ev and not (mixed and a.fieldText[key].len == 0):
        a.commitFieldAll(sel, fld, a.fieldText[key])
    y += 30
  trail.close()
  if allLights:
    let before = y
    a.drawLightObjAnims(sel, x, y, w)
    if y != before: inc shown
  if sel.allIt(a.canTint(it)):
    let y0 = y
    a.furnitureFlagRows(sel, "mprop.flag", x, y, w)
    if y != y0: inc shown
  if shown == 0:
    ui.textIn(if a.fieldFilter.strip.len > 0: "No field matches" else: "No property they all have",
              rect(x, y, w, 22), colTextDim, FontSmall)
    y += 28
  let contentH = y + a.propsScroll - props.y
  if ui.hover(props) and not ui.scrollConsumed:
    a.propsScroll += ui.wheelNotches * RowH * 3
  a.propsScroll = clamp(a.propsScroll, 0, max(0, contentH - props.h + 20))
  propsContent = contentH + 20

proc placeAtView(a: App): Vec3 =
  ## Where the entity browser puts new objects: the point the active view
  ## looks at; in 2D at the depth of the latest selection's far side (its
  ## bottom in the Top view, as viewtools.onReference), moved into the view's
  ## slice when that would hide it.
  let vi = clamp(a.activeView, 0, 3)
  let cam = a.views[vi].cam
  if cam.kind != vk3D:
    let (lo, hi) = a.referenceBounds
    let k = cam.kind
    var p = a.snapV(a.focus2D)
    p = p - k.axes.toViewer * (k.depth(p) - min(k.depth(lo), k.depth(hi)))
    return p + a.intoSlice(vi, p, p)
  let b = a.views[vi].viewBody
  let hit = a.pickAt(vi, b.xy + b.wh / 2)
  if hit.kind != hkNone: return a.snapV(hit.point)
  a.snapV(cam.pos + cam.forward * 200)

proc placePreset(a: App, p: Preset): LevelObject =
  ## A click (or Enter) in the entity browser: p placed where the active view
  ## looks (placeAtView); in 2D its box then sits on the latest selection's
  ## far side, where a drag from the browser puts it (viewtools.onReference).
  let vi = clamp(a.activeView, 0, 3)
  let (lo, hi) = a.referenceBounds   # before the new object becomes the selection
  result = a.addPreset(p, a.placeAtView)
  if result == nil or a.views[vi].cam.kind == vk3D: return
  let o = result
  let q = a.onReference(vi, o, o.pos, lo, hi)
  if q == o.pos: return
  a.setPose(o, q, o.rot)
  # The create step ends where the object is now (with its geometry).
  if a.undoStack.len > 0 and o in a.undoStack[^1].objs:
    if a.undoStack[^1].geoAfter != nil: a.undoStack[^1].geoAfter = a.geo.clone
    a.amendLast()

proc importModels*(a: App, files: seq[string], at = vec3(0, 0, 0), atGiven = false, credit = "",
                   asGeometry = false, inward = -1) =
  ## Model files (File > Import > Models, MCP import_model) become furniture
  ## (or, asGeometry, pieces of the level's own geometry) placed where the
  ## active view looks (or at at), side by side along X when there are
  ## several, and selected. credit: theirs, for Third-party licenses.txt
  ## (credits.nim); "" = none. inward: an InwardAction for faces hidden in
  ## the model's own closed parts (Inward Faces), -1 = none.
  if a.busy or a.proj == nil:
    a.say("Busy: import the models once the current job ends", true)
    return
  if a.geo == nil:
    a.say("This project has no editable geometry, so it can't take " &
          (if asGeometry: "models" else: "furniture"), true)
    return
  let models = files.filterIt(it.isModelFile)
  if models.len < files.len:
    a.say("Not models Catwalk reads (" & ModelFormats.join(", ") & "): " &
          files.filterIt(not it.isModelFile).mapIt(it.extractFilename).join(", "), true)
  if models.len == 0: return
  let start = if atGiven: at else: a.placeAtView
  let app = a
  let credit = cleanCredit(credit)
  var names: seq[string]
  for f in models: names.add a.creditedClass(className(f), credit)
  a.startJob(importModelsJob(a.cfg, a.proj, models, names = names, onDone = proc(rs: seq[ImportedModel]) =
    var objs: seq[LevelObject]
    var pieces: seq[int32]
    var x = 0'f32
    var notes: seq[string]
    var warn = false
    for i, r0 in rs:
      var r = r0
      r.credit = credit
      var inwardMsg = ""
      if inward >= 0:
        let action = InwardAction(inward)
        let n = r.geo.applyInward(r.geo.inwardModelFaces, action)
        if action == iaRemove:
          r.geo.compact()
          r.faces -= n
        inwardMsg = inwardNote(n, action)
      if credit.len > 0:
        app.proj.credits[r.name] = Credit(text: credit, file: r.file.extractFilename)
        try: app.proj.save()
        except CatchableError: discard
      if i > 0: x += rs[i - 1].size.x / 2 + 5 + r.size.x / 2
      if asGeometry:
        let pc = app.addImportedGeometry(r, start + vec3(x, 0, 0))
        if pc < 0: return
        pieces.add pc
      else:
        let o = app.addImportedModel(r, start + vec3(x, 0, 0))
        if o == nil: return
        objs.add o
      # Kept in the entity browser, to place again here or in other levels.
      try: discard saveImported(r, app.proj.imagesDir)
      except CatchableError as e: r.warnings.add "not in the Entity Browser (" & e.msg & ")"
      var note = &"{r.name} ({r.faces} faces, {r.size.x.round.int} x {r.size.y.round.int} x {r.size.z.round.int} units)"
      if r.dropped > 0: note.add &", {r.dropped} faces with no area left out"
      if inwardMsg.len > 0: note.add ", " & inwardMsg
      for w in r.warnings: note.add ", " & w
      if r.warnings.len > 0: warn = true
      notes.add note
    app.refreshCollections()
    if "custom" notin app.proj.textureCollections:
      app.proj.textureCollections.add "custom"
      app.proj.save()
    app.refreshImported()
    app.browserOpen.incl ImportedGroup
    app.clearSelection()
    for o in objs: o.selected = true
    for pc in pieces: app.selPieces.incl pc
    app.say((if asGeometry: "Imported as level geometry: " else: "Imported as furniture: ") &
            notes.join("; "), warning = warn)))

proc drawCornerAnims(a: App, corners: seq[(int, int)], baked: array[4, uint8], x: float32,
                     y: var float32, w: float32)
proc editCornerAnims(a: App, corners: seq[(int, int)], label: string, change: proc(m: var CornerAnim))

proc importTbMap*(a: App, file: string, scale: float32, textureDir = "", inward = -1) =
  ## A TrenchBroom map (File > Import > TrenchBroom map, MCP import_map)
  ## becomes brushes and groups where the map has them (tbmap.nim), selected,
  ## and the views go to them. inward: an InwardAction for its inward faces
  ## (Inward Faces), -1 = none.
  if a.busy or a.proj == nil:
    a.say("Busy: import the map once the current job ends", true)
    return
  if a.geo == nil:
    a.say("This project has no editable geometry, so it can't take a map", true)
    return
  let app = a
  a.startJob(importTbMapJob(a.proj, file, scale, textureDir, onDone = proc(r: TbImport) =
    let pieces = app.addTbMap(r, inward)
    if pieces.len == 0: return
    app.refreshCollections()
    if "custom" notin app.proj.textureCollections:
      app.proj.textureCollections.add "custom"
      app.proj.save()
    app.clearSelection()
    for pc in pieces:
      if not app.geo.pieces[pc].hidden: app.selPieces.incl pc
    app.expandGroupSelection()
    app.frameSelection()
    var note = &"Imported {file.extractFilename}: {r.brushes} brushes, {r.faces} faces, " &
               &"{r.groups.len} groups, {r.textures.len} textures"
    if r.hidden > 0: note.add &"; {r.hidden} brushes on hidden layers are hidden (and left out of the build)"
    if r.omitted > 0: note.add &"; {r.omitted} brushes on layers omitted from export left out"
    if r.empty > 0: note.add &"; {r.empty} brushes that enclose nothing left out"
    if r.missing.len > 0:
      note.add "; no picture found for " & r.missing.join(", ") & " (checkered stand-ins under their names)"
    if inward >= 0:
      note.add "; " & inwardNote(app.inwardDone, InwardAction(inward))
      if app.inwardLeft > 0:
        note.add &" ({app.inwardLeft} more left alone: not inward in every linked copy of their group)"
    for w in r.warnings: note.add "; " & w
    app.say(note, warning = r.missing.len > 0 or r.warnings.len > 0 or r.empty > 0)))

proc setCornerColors(a: App, corners: seq[(int, int)], label: string, ch: int, c: RGB) =
  ## Sets the corners' baked color (channel ch, or all of them for -1). Repeats
  ## of the same edit on the same corners merge into one undo step, like faceEdit.
  let key = corners.mapIt(it[0] * 4096 + it[1])
  let u = a.faceUndo
  let merge = u.label == label and u.geo == a.geo and u.version == a.geo.version and
              u.faces == key and u.depth == a.undoStack.len and a.undoStack.len > 0 and
              a.cleanAt != a.undoStack.len and a.redoStack.len == 0 and
              a.undoStack[^1].geoBefore != nil
  let before = if merge: nil else: a.geo.clone
  for (fi, k) in corners:
    for i in 0 .. 2:
      if ch < 0 or ch == i: a.geo.faces[fi].colors[k][i] = uint8(clamp(c[i], 0, 255))
  a.geo.bump()
  if merge: a.amendLast()
  else: a.push geoCmd(label, before, a.geo)
  a.faceUndo = (label, a.geo, a.geo.version, a.undoStack.len, key)

proc drawVertexColors(a: App, x, y0, w: float32): float32 =
  ## Properties in the vertex/edge/face tools: the baked light color of the
  ## selected corners, on every selected face that has a corner there.
  ## Returns where the rows end.
  let ui = a.ui
  let keys = a.selectedCornerKeys
  var corners: seq[(int, int)]     # (face, corner index)
  for fi in a.selectedFaceSet:
    let f = a.geo.faces[fi]
    for k, v in f.verts:
      if k < f.colors.len and pkey(a.geo.points[v]) in keys: corners.add (fi, k)
  corners.sort
  var y = y0
  a.propText("Selected", &"{a.selHandles.len} handle(s) · {corners.len} face corner(s)", x, y, w)
  if corners.len == 0:
    a.propNote("The selected handles touch no face corners.", x, y, w)
    return y
  # Vertex color: the corners' baked light color.
  var uniq: seq[string]
  for (fi, k) in corners:
    let c = a.geo.faces[fi].colors[k]
    let t = fmtRgb([c[0].int, c[1].int, c[2].int])
    if t notin uniq and uniq.len < 32: uniq.add t
  var text = if uniq.len == 1: uniq[0] else: ""
  let vr = a.propName("Vertex color", x, y, w, "Baked light color of the selected corners (0–255). " &
    "Hidden in the Unlit and Solid render modes. A face's Shade sets all its corners.")
  let app = a
  let target = ColorTarget(
    live: proc(c: RGB) = app.setCornerColors(corners, "Vertex color", -1, c),
    done: proc(changed: bool) = discard)
  let ev = ui.colorField("vert.color", vr, text, target, if uniq.len > 1: uniq.join(";") else: "")
  if eeCommitted in ev:
    let (ok, c) = parseColor(text)
    if ok: a.setCornerColors(corners, "Vertex " & ["red", "green", "blue"][max(0, colorComponent)],
                             colorComponent, c)
  y += 30
  # Unlit factor: how far the corners ignore their light (shownColor).
  var unlit = a.geo.faces[corners[0][0]].animAt(corners[0][1]).unlit.float
  var unlitMixed = false
  for (fi, k) in corners:
    if a.geo.faces[fi].animAt(k).unlit.float != unlit: unlitMixed = true
  let ur = a.propName("Unlit factor", x, y, w, "0 = lit by its color, 1 = its color at full brightness " &
    "(255 0 0 stays 255 0 0, gray and black go white). Applies to its animations too, in the views, " &
    "the game and on top of baked light.")
  if ui.numberField("vert.unlit", rect(ur.x, y, ur.w - 30, 26), unlit, 0.05, 0, 1,
                    decimals = 2, live = true, mixed = unlitMixed):
    let v = unlit.float32
    a.editCornerAnims(corners, "Unlit factor", proc(m: var CornerAnim) = m.unlit = v)
  # What the views and the game multiply the texture by: the baked color brightened.
  let sc = a.geo.faces[corners[0][0]].shownColor(corners[0][1])
  let ssr = rect(ur.x + ur.w - 26, y, 26, 26)
  ui.rect(ssr, colBorder)
  ui.rect(rect(ssr.x + 1, ssr.y + 1, ssr.w - 2, ssr.h - 2), pm(sc[0].int, sc[1].int, sc[2].int))
  ui.tip(ssr, &"Shown: {sc[0]} {sc[1]} {sc[2]}. The texture is multiplied by this, so a corner " &
    "never gets brighter than its texture: 255 0 0 shows only the texture's red.")
  y += 30
  # Corners that override the lights keep the color set here when lights bake.
  var nManual = 0
  for (fi, k) in corners:
    if a.geo.faces[fi].animAt(k).manual: inc nManual
  var manual = nManual == corners.len
  let mr = a.propName("Override lights", x, y, w, "On: Bake light leaves these corners' color (and " &
    "animation) as set here; the lights' light and their animations skip them. Off: the next bake relights them.")
  if ui.checkbox("vert.manual", vec2(mr.x, y + 2), "", manual,
                 mixed = nManual > 0 and nManual < corners.len):
    let on = manual
    a.editCornerAnims(corners, if on: "Override lights" else: "Use lights", proc(m: var CornerAnim) =
      m.manual = on)
  y += 30
  let c = a.geo.faces[corners[0][0]].colors[corners[0][1]]
  a.drawCornerAnims(corners, c, x, y, w)
  y

proc editCornerAnims(a: App, corners: seq[(int, int)], label: string, change: proc(m: var CornerAnim)) =
  ## Applies change to the corners' animation. Repeats of the same edit on the
  ## same corners (live typing, the color picker) merge into one undo step.
  let key = corners.mapIt(it[0] * 4096 + it[1])
  let u = a.faceUndo
  let merge = u.label == label and u.geo == a.geo and u.version == a.geo.version and
              u.faces == key and u.depth == a.undoStack.len and a.undoStack.len > 0 and
              a.cleanAt != a.undoStack.len and a.redoStack.len == 0 and
              a.undoStack[^1].geoBefore != nil
  let before = if merge: nil else: a.geo.clone
  for (fi, k) in corners:
    var m = a.geo.faces[fi].animAt(k)
    change(m)
    a.geo.faces[fi].setAnim(k, m)
  a.geo.bump()
  if merge: a.amendLast()
  else: a.push geoCmd(label, before, a.geo)
  a.faceUndo = (label, a.geo, a.geo.version, a.undoStack.len, key)

type AnimEdit = proc(label: string, change: proc(m: var CornerAnim))

const AnimPresets = [
  ("Candle", "A soft, restless glow: small smooth dips.",
   CornerAnim(mode: amFlicker, interp: aiSmooth, period: 0.12, low: 0, high: 0.35, faultLen: 1)),
  ("Failing", "Works, then now and then sputters for a moment: a tube about to go.",
   CornerAnim(mode: amFlicker, interp: aiStep, period: 0.05, low: 0.5, high: 1, stability: 0.85, faultLen: 0.8)),
  ("Dying", "Mostly out, with short bursts of light.",
   CornerAnim(mode: amFlicker, interp: aiStep, period: 0.07, low: 0.6, high: 1, stability: 0.25, faultLen: 2)),
  ("Alarm", "Fades out and back, steadily.",
   CornerAnim(mode: amPulse, interp: aiSmooth, period: 1.5, low: 0, high: 1, faultLen: 1))]
  ## Starting points for the light animation block: Candle goes toward half
  ## the base color, the others toward black.

proc drawLightAnim(a: App, idp: string, m0: CornerAnim, mixed: bool, base: array[3, uint8],
                   forLight: bool, x: float32, y: var float32, w: float32, edit: AnimEdit) =
  ## Light animation, the same for selected corners (Vertex tool) and lights
  ## (Entity tab): flicker or pulse between the base color (a corner's baked
  ## color, a light's Color) and another one, in the game (Arklite). m0 is
  ## the first one's; edit changes them all.
  let ui = a.ui
  let what = if forLight: "light" else: "corner"
  let baseName = if forLight: "its Color" else: "the baked color"
  if not a.propHeading("lightanim", "Light animation" & (if mixed: " (mixed: shows the first)" else: ""), x, y, w):
    return
  inc propDepth
  defer: dec propDepth
  const modes = [("Off", amNone), ("Pulse", amPulse), ("Flicker", amFlicker)]
  var modeName = "Off"
  for (name, mode) in modes:
    if m0.mode == mode: modeName = name
  let mr = a.propName("Mode", x, y, w, "Off: the " & what & " keeps " & baseName & ". " &
    "Pulse: fades to the other color and back once per period. Flicker: a random level between " &
    baseName & " and the other color every period (ones with the same period, offset and seed flicker together).")
  let mi = a.dropdown(idp & ".mode", mr, modeName, modes.mapIt(it[0]))
  if mi >= 0 and modes[mi][1] != m0.mode:
    let mode = modes[mi][1]
    let fromOff = m0.mode == amNone
    let dim = [uint8(base[0].int div 5), uint8(base[1].int div 5), uint8(base[2].int div 5)]
    edit("Light animation", proc(m: var CornerAnim) =
      if fromOff or m.period <= 0: m = m.withDefaults(mode, dim)
      else: m.mode = mode)
  y += 30
  # Presets: the whole animation but its offset and seed (which keep neighbours apart).
  var presetTip = "Sets every setting below but Offset and Seed."
  for (name, desc, pm) in AnimPresets: presetTip.add " " & name & ": " & desc
  let pr = a.propName("Preset", x, y, w, presetTip)
  let pk = a.dropdown(idp & ".preset", pr, "Choose...", AnimPresets.mapIt(it[0]))
  if pk >= 0:
    let (name, _, pm) = AnimPresets[pk]
    let color = if name == "Candle": [base[0] div 2, base[1] div 2, base[2] div 2] else: [0'u8, 0, 0]
    edit("Light animation preset", proc(m: var CornerAnim) =
      let manual = m.manual
      let offset = m.offset
      let seed = m.seed
      m = pm
      m.color = color
      m.manual = manual
      m.offset = offset
      m.seed = seed)
  y += 30
  let foot = if forLight: "Plays in the game with Arklite, on the corners its light reaches once baked, " &
                          "and in Catwalk with Realtime preview on."
             else: "Plays in the game with Arklite, and in Catwalk with Realtime preview on."
  if m0.mode == amNone:
    a.propNote(foot, x, y, w)
    return

  let id = idp & ".color"
  let mc = [m0.color[0].int, m0.color[1].int, m0.color[2].int]
  if ui.focusId != id and not pickerOpen(id): a.fieldText[id] = fmtRgb(mc)
  let target = ColorTarget(
    live: proc(c: RGB) =
      edit("Light animation color", proc(m: var CornerAnim) =
        m.color = [uint8(clamp(c[0], 0, 255)), uint8(clamp(c[1], 0, 255)), uint8(clamp(c[2], 0, 255))]),
    done: proc(changed: bool) = discard)
  let cr = a.propName("Other color", x, y, w, "The color the " & what & " goes to" &
    (if forLight: " (times Intensity)" else: "") & "; " & baseName & " is the other end.")
  let ev = ui.colorField(id, cr, a.fieldText[id], target)
  if eeCommitted in ev:
    let (ok, c) = parseColor(a.fieldText[id])
    if ok: target.live(c)
  y += 30

  template numRow(tLabel, tKey, tTip: string, tValue: float32, tStep, tLo, tHi: float, tDecimals: int,
                  tSet: proc(m: var CornerAnim, v: float32)) =
    let vr = a.propName(tLabel, x, y, w, tTip)
    var v = tValue.float
    if ui.numberField(idp & "." & tKey, vr, v, tStep, tLo, tHi, decimals = tDecimals, live = true):
      let f = v.float32
      let setter = tSet
      edit("Light animation " & tKey, proc(m: var CornerAnim) = setter(m, f))
    y += 30
  numRow("Period (s)", "period", if m0.mode == amPulse: "Seconds for one pulse, there and back."
                                 else: "Seconds between flicker changes.",
         m0.period, 0.05, 0.01, 600, 2, proc(m: var CornerAnim, v: float32) = m.period = v)
  numRow("Offset (s)", "offset", "Shifts the timing so neighbouring lights don't move in step.",
         m0.offset, 0.05, -600, 600, 2, proc(m: var CornerAnim, v: float32) = m.offset = v)

  # Range: how far toward the other color, as two fields on one row.
  let rr = a.propName("Range", x, y, w, "How far toward the other color it goes, from Min to Max: " &
    "0 is " & baseName & ", 1 the other color. " &
    (if m0.mode == amPulse: "A pulse goes from Min to Max and back."
     else: "Each flicker step picks a level between them."))
  let half = (rr.w - 2) / 2
  var lo = m0.low.float
  if ui.numberField(idp & ".min", rect(rr.x, y, half, 26), lo, 0.05, 0, 1, decimals = 2, live = true):
    let f = lo.float32
    edit("Light animation range", proc(m: var CornerAnim) =
      m.low = f
      m.high = max(m.high, f))
  ui.tip(rect(rr.x, y, half, 26), "Min: the least it goes toward the other color.")
  var hi = m0.high.float
  if ui.numberField(idp & ".max", rect(rr.x + half + 2, y, half, 26), hi, 0.05, 0, 1, decimals = 2, live = true):
    let f = hi.float32
    edit("Light animation range", proc(m: var CornerAnim) =
      m.high = f
      m.low = min(m.low, f))
  ui.tip(rect(rr.x + half + 2, y, half, 26), "Max: the most it goes toward the other color.")
  y += 30

  if m0.mode == amFlicker:
    numRow("Seed", "seed", "Picks the random pattern: " & what & "s with different seeds flicker and fail " &
           "at different moments, with the same settings.",
           m0.seed.float32, 1, 0, MaxAnimSeed.float, 0, proc(m: var CornerAnim, v: float32) = m.seed = v.uint32)
    # A malfunctioning light: it works (base color) most of the time, and fails in runs.
    numRow("Stability", "stability", "Share of the time the " & what & " works normally, at " & baseName &
           ": 0 flickers all the time, 0.9 fails now and then. Fault length sets how long each run lasts.",
           m0.stability, 0.05, 0, 1, 2, proc(m: var CornerAnim, v: float32) = m.stability = v)
    if m0.stability > 0:
      numRow("Fault (s)", "fault length", "Seconds each run lasts: a failure (flickering), or a stretch " &
             "working. Short: brief sputters; long: it goes out for a while. At least one period.",
             m0.faultLen, 0.1, 0, 600, 2, proc(m: var CornerAnim, v: float32) = m.faultLen = v)

  const interps = [("Smooth", aiSmooth), ("Linear", aiLinear), ("Step", aiStep)]
  var interpName = "Smooth"
  for (name, interp) in interps:
    if m0.interp == interp: interpName = name
  let ir = a.propName("Interpolation", x, y, w, "Smooth: eases in and out of each change. " &
    "Linear: changes at a steady rate. Step: jumps at once (a hard flicker, or a blink for Pulse).")
  let ii = a.dropdown(idp & ".interp", ir, interpName, interps.mapIt(it[0]))
  if ii >= 0:
    let interp = interps[ii][1]
    edit("Light animation interpolation", proc(m: var CornerAnim) = m.interp = interp)
  y += 30
  a.propNote(foot, x, y, w)

proc drawCornerAnims(a: App, corners: seq[(int, int)], baked: array[4, uint8], x: float32,
                     y: var float32, w: float32) =
  ## Light animation of the selected corners (drawLightAnim).
  let m0 = a.geo.faces[corners[0][0]].animAt(corners[0][1])
  var mixed = false
  for (fi, k) in corners:
    if a.geo.faces[fi].animAt(k) != m0: mixed = true
  a.drawLightAnim("vert.anim", m0, mixed, [baked[0], baked[1], baked[2]], false, x, y, w,
                  proc(label: string, change: proc(m: var CornerAnim)) = a.editCornerAnims(corners, label, change))

proc editLightAnims(a: App, objs: seq[LevelObject], label: string, change: proc(m: var CornerAnim)) =
  ## Applies change to the lights' Animation. Repeats of the same edit on the
  ## same lights (live typing, the color picker) merge into one undo step.
  let merge = a.undoStack.len > 0 and a.undoStack[^1].kind == ckEdit and a.undoStack[^1].label == label and
              a.undoStack[^1].objs == objs and a.cleanAt != a.undoStack.len and a.redoStack.len == 0
  let before = if merge: @[] else: snapshotObjects(objs)
  for o in objs:
    var m = o.lightAnim
    change(m)
    o.setLightAnim(m)
  if merge:
    for i, o in objs: a.undoStack[^1].after[i] = o.snapshot
    a.amendLast()
  else: a.push editCmd(label, objs, before)

proc drawLightObjAnims(a: App, objs: seq[LevelObject], x: float32, y: var float32, w: float32) =
  ## The Animation of the selected lights (drawLightAnim), in place of its fields.
  if not matchesFilter(a.fieldFilter, "Light animation Animation", ""): return
  let m0 = objs[0].lightAnim
  var mixed = false
  for o in objs:
    if o.lightAnim != m0: mixed = true
  var base = [255'u8, 255, 255]
  let c = strutils.splitWhitespace(objs[0].node.xpath("OSD/Color").str)
  if c.len == 3:
    for i in 0 .. 2:
      try: base[i] = uint8(clamp(parseFloat(c[i]), 0, 255))
      except ValueError: discard
  a.drawLightAnim("light.anim." & $objs[0].id, m0, mixed, base, true, x, y, w,
                  proc(label: string, change: proc(m: var CornerAnim)) = a.editLightAnims(objs, label, change))

proc openClass(a: App, name: string): LevelObject =
  ## Character class name as the project has it, loaded the first time; nil
  ## when level 0 has no such class or its classes aren't extracted yet.
  ## A particle class only the project has (an imported decal's) opens too;
  ## its classOrig is "": there are no game values to go back to.
  if name in a.classes: return a.classes[name]
  let particle = name.startsWith(ParticlePrefix)
  let plain = if particle: name[ParticlePrefix.len .. ^1] else: name
  let ownOnly = particle and a.proj != nil and plain.len > 0 and
                not fileExists(originalParticlePath(plain)) and fileExists(a.proj.particlePath(plain))
  if a.proj == nil or name.len == 0 or
     (if particle: not ownOnly and (not hasParticleCache() or not fileExists(originalParticlePath(plain)))
      else: not hasClassCache() or not fileExists(originalClassPath(plain))): return nil
  try:
    let o = if particle: loadParticle(a.proj, plain) else: loadClass(a.proj, plain)
    a.classOrig[name] = if ownOnly: "" elif particle: originalParticle(plain) else: originalClass(plain)
    a.files.add o.file
    result = o
  except CatchableError as e:
    a.say("Could not read class " & name & ": " & e.msg, true)
  a.classes[name] = result   # nil after an error: not tried again

proc editedClasses(a: App): HashSet[string] =
  ## Classes whose values differ from level 0's, now.
  if not a.classOnDiskRead and a.proj != nil:
    a.classOnDiskRead = true
    try:
      a.classOnDisk = a.proj.editedClasses.toHashSet
      for n in a.proj.editedParticles: a.classOnDisk.incl ParticlePrefix & n
    except CatchableError: discard
    a.classMarkStamp = (-1, -1, -1)
  let stamp = (a.pushCount, a.undoStack.len, a.redoStack.len)
  if stamp != a.classMarkStamp:
    a.classMarkStamp = stamp
    a.classMarks = a.classOnDisk
    for n, o in a.classes:
      if o == nil: continue
      if o.snapshot != a.classOrig[n]: a.classMarks.incl n else: a.classMarks.excl n
  a.classMarks

proc nothingSelected(a: App): bool =
  ## No object, piece, face or vertex handle: Properties shows the level.
  a.selection.len == 0 and a.selPieces.len == 0 and a.selFaces.len == 0 and a.selHandles.len == 0

proc showClassOf(a: App, o: LevelObject)

var filterHeights: Table[string, int]   ## Texture name -> pixels high, for textures texSizes doesn't list.

proc filterHeight(a: App, name: string): int =
  ## The texture's height in pixels: its filter's sizes show in them. A decal's
  ## or particle's texture is found where the views read it; DefaultFilterHeight
  ## when it's nowhere.
  if name in a.texSizes: return max(1, a.texSizes[name][1])
  if name in filterHeights: return filterHeights[name]
  result = DefaultFilterHeight
  var dirs = @[particleDir() / "textures"]
  if a.proj != nil: dirs.add levelTextureDir(a.proj.oniDir)
  block found:
    for d in dirs:
      for f in [d / "TXMP" & name & ".tga", d / "TXMP" & name & "_000.tga"]:
        if not fileExists(f): continue
        try:
          var head = newString(18)
          let fh = open(f)
          let n = fh.readBuffer(head[0].addr, 18)
          fh.close()
          if n == 18:
            result = max(1, tgaSize(head)[1])
            break found
        except CatchableError: discard
  filterHeights[name] = result

proc filterRows(a: App, name: string, x: float32, y: var float32, w: float32) =
  ## The texture's filter (texfilter.nim): scan lines and a sweep line drawn over
  ## it wherever it's used, in the views and the game (Arklite). Sizes show in the
  ## texture's pixels. Saved with the level's settings (project.json), so an edit
  ## is undone like theirs.
  if a.proj == nil or name.len == 0: return
  let ui = a.ui
  let p = a.proj
  let h = a.filterHeight(name)
  let hf = h.float
  var yy = y
  if not a.propHeading("filter", "Filter · " & name, x, yy, w, "Lines drawn over the texture " & name &
                       ": every face, decal and model that uses it shows them, here and in the game (Arklite)"):
    y = yy
    return
  inc propDepth
  defer: dec propDepth
  var cur = TexFilter(lines: defaultLines(h), sweep: defaultSweep(h))
  if name in p.texFilters: cur = p.texFilters[name]
  else: (cur.lines.on, cur.sweep.on) = (false, false)
  proc edit(label, merge: string, change: proc(f: var TexFilter)) =
    let before = p.projSettings
    var f = cur
    change(f)
    p.texFilters[name] = f
    cur = f
    a.editProject(label, before, merge)
  for sweep in [false, true]:
    let isSweep = sweep
    let e = if isSweep: cur.sweep else: cur.lines
    let what = if isSweep: "Sweep line" else: "Scan lines"
    let k = "tf." & name & (if isSweep: ".sweep" else: ".lines")
    proc setE(f: var TexFilter, change: proc(e: var FilterEffect)) =
      if isSweep: change(f.sweep) else: change(f.lines)
    let tip = (if isSweep: "One line that crosses the texture, then waits before the next pass. "
               else: "Evenly spaced lines that drift along the texture. ") &
      "On the texture (" & name & "): every face, decal and model that uses it shows it, here and " &
      "in the game (Arklite draws it)."
    # Its heading, folded while it's off unless opened by hand; its box (right of it) turns it on.
    let fk = "filter/" & (if isSweep: "sweep" else: "lines")
    let top = yy + 4
    let open = a.propHeading(fk, what, x, yy, w, tip, folded = not e.on, right = w * KeyShare - 4)
    var on = e.on
    if ui.checkbox(k & ".on", vec2(x + w * KeyShare, top - 1), "", on):
      let v = on
      edit((if v: "Turn on " else: "Turn off ") & what.toLowerAscii, "", proc(f: var TexFilter) =
        setE(f, proc(e: var FilterEffect) = e.on = v))
      a.propFolds.del fk   # (open while it's on, folded while it's off)
    ui.tip(rect(x + w * KeyShare, top, 22, 20), "Turns the " & what.toLowerAscii & " on or off")
    if not open: continue
    inc propDepth
    defer: dec propDepth
    let dr = a.propName("Direction", x, yy, w, "Down: from the picture's top to its bottom. Up: the other way.")
    let picked = a.dropdown(k & ".dir", dr, (if e.down: "Down" else: "Up"), @["Down", "Up"])
    if picked >= 0:
      let d = picked == 0
      edit(what & " direction", "", proc(f: var TexFilter) =
        setE(f, proc(e: var FilterEffect) = e.down = d))
    yy += 30
    proc num(label, key, tip: string, value, scale, step, lo, hi: float, decimals: int,
             setv: proc(e: var FilterEffect, v: float)) =
      let r = a.propName(label, x, yy, w, tip)
      var v = value * scale
      if ui.numberField(key, r, v, step, lo, hi, decimals, live = true):
        let nv = v / scale
        # One undo step while the field is being typed in (numberField focuses id#field).
        edit(what & " " & label.split(" (")[0].toLowerAscii, key & "#field", proc(f: var TexFilter) =
          setE(f, proc(e: var FilterEffect) = setv(e, nv)))
      yy += 30
    if not isSweep:
      num("Spacing (px)", k & ".spacing", "From one line to the next, in the texture's pixels (" & $h & " high)",
          e.spacing, hf, 1, 1, 4096, 2, proc(e: var FilterEffect, v: float) = e.spacing = v)
    num("Thickness (px)", k & ".thick", "The line's solid middle, in the texture's pixels; 0 = only its soft edge",
        e.thickness, hf, 1, 0, 4096, 2, proc(e: var FilterEffect, v: float) = e.thickness = v)
    num("Feather (px)", k & ".feather", "The soft edge on each side of the line, in the texture's pixels; 0 = a hard edge",
        e.feather, hf, 1, 0, 4096, 2, proc(e: var FilterEffect, v: float) = e.feather = v)
    num("Speed (px/s)", k & ".speed", (if isSweep: "How fast the line crosses, in the texture's pixels a second"
        else: "How fast the lines drift, in the texture's pixels a second; 0 = they stand still"),
        e.speed, hf, 1, (if isSweep: 0.1 else: 0), 100000, 2, proc(e: var FilterEffect, v: float) = e.speed = v)
    if isSweep:
      num("Interval (s)", k & ".interval", "Seconds from the line leaving the texture to the next pass",
          e.interval, 1, 0.5, 0, 3600, 2, proc(e: var FilterEffect, v: float) = e.interval = v)
    # Color: typed channels, or the picker (live; one undo step when it closes).
    block:
      let cid = k & ".color"
      if ui.focusId != cid and not pickerOpen(cid): a.fieldText[cid] = fmtRgb(e.color)
      var before: ProjSettings
      var started = false
      let target = ColorTarget(
        live: proc(c: RGB) =
          if not started:
            before = p.projSettings
            started = true
          var f = p.texFilters.getOrDefault(name, cur)
          if isSweep: f.sweep.color = c else: f.lines.color = c
          p.texFilters[name] = f
          p.save(),
        done: proc(changed: bool) =
          if not started or p != a.proj: return
          if changed: a.editProject(what & " color", before)
          else:
            p.texFilters = before.texFilters
            p.save())
      let cr = a.propName("Color", x, yy, w, "The line's color, mixed in by the layer mode")
      let ev = ui.colorField(cid, cr, a.fieldText[cid], target)
      if eeCommitted in ev:
        let (ok, c) = parseColor(a.fieldText[cid])
        if ok:
          edit(what & " color", "", proc(f: var TexFilter) =
            setE(f, proc(e: var FilterEffect) = e.color = c))
      yy += 30
    num("Opacity", k & ".opacity", "How much of the layer mode's result shows where the line is: 0 = none, 1 = all",
        e.opacity, 1, 0.05, 0, 1, 2, proc(e: var FilterEffect, v: float) = e.opacity = v)
    var modes: seq[string]
    for m in FilterBlend: modes.add FilterBlendNames[m]
    let mr = a.propName("Layer mode", x, yy, w, "How the line's color mixes with the texture: Normal paints it " &
      "over, Add brightens, Multiply darkens, Screen lightens, Overlay adds contrast, Difference inverts")
    let mp = a.dropdown(k & ".blend", mr, FilterBlendNames[e.blend], modes)
    if mp >= 0:
      let m = FilterBlend(mp)
      edit(what & " layer mode", "", proc(f: var TexFilter) =
        setE(f, proc(e: var FilterEffect) = e.blend = m))
    yy += 30
  y = yy

proc drawObjectsPage(a: App, r: Rect, sel: seq[LevelObject]) =
  ## Properties for objects (the selection, or what the lock keeps): the type
  ## as the header, then one row per property (several: the properties they
  ## share, drawMultiFields).
  let ui = a.ui
  propSearching = a.fieldFilter.strip.len > 0   # (every heading open: what matches shows)
  var props = r
  # Above the scrolled fields, so it stays put while they scroll.
  discard ui.textField("entity.fieldFilter", rect(props.x + 8, props.y + 6, props.w - 16, 26),
                       a.fieldFilter, "Search fields...")
  props = rect(props.x, props.y + 38, props.w, max(0'f32, props.h - 38))
  propsContent = 0
  ui.scrollArea("props", props, a.propsScroll)
  ui.pushClip(props)
  ui.scrollIntoView(a.propsScroll)
  if sel.len > 1:
    a.fieldObj = nil
    a.drawMultiFields(sel, props)
  else:
    a.fieldSel = @[]
    let o = sel[0]
    if a.fieldObj != o:
      a.fieldObj = o
      a.fieldText.clear()
      a.propsScroll = 0
    var y = props.y + 8 - a.propsScroll
    let x = props.x + 10
    let w = props.w - 20
    a.propText("Name", o.label & "   #" & $o.id, x, y, w)
    if o.tag == "CHAR":
      # Health a character starts with: its class's plus AdditionalHealth
      # (ONrGameState_NewCharacter, 0x4dac50; at least 1).
      let cls = o.node.xpath("OSD/Class").str.strip
      let co = a.openClass(cls)
      var line = cls
      if co != nil:
        let base = co.node.xpath("Health").str.strip
        let add = o.node.xpath("OSD/AdditionalHealth").str.strip
        try: line = &"{max(1, parseInt(base) + parseInt(add))} ({base} + {add})"
        except ValueError: discard
      let vr = a.propName("Health", x, y, w, "Health it starts with: its class's Health plus " &
                          "AdditionalHealth. The difficulty setting scales it further.")
      let lr = rect(vr.x, vr.y, vr.w - 92, vr.h)
      ui.textIn(ui.ellipsize(line, lr.w - 6, FontSmall), lr, colText, FontSmall)
      let br = rect(vr.x + vr.w - 88, y, 88, 26)
      if ui.textButton("entity.editClass", br, "Edit class"):
        a.showPanel(pkClasses)
        a.showClassOf(o)
      ui.tip(br, "Edit " & cls & ", the values every character of that class starts with")
      y += 30
    if o.tag == "PART":
      let cls = o.node.xpath("OSD/Class").str.strip
      let vr = a.propName("Behavior", x, y, w, "Lifetime, look, emitters and everything else this class does")
      let br = rect(vr.x, y, min(vr.w, 88), 26)
      if ui.textButton("entity.editParticle", br, "Edit class"):
        a.showPanel(pkClasses)
        a.showClassOf(o)
      ui.tip(br, "Edit " & cls & " for this level: every Particle object of that class changes")
      y += 30
      # A decal's Unlit: its class's DecalFullBrightness (Appearance), the
      # game's only switch for it, so every decal of the class follows.
      let co = if o.isDecal: a.openClass(ParticlePrefix & cls.toLowerAscii) else: nil
      let full = if co != nil: co.node.xpath("Appearance/DecalFullBrightness") else: nil
      if full != nil:
        var on = full.innerText.strip == "true"
        let vr = a.propName("Unlit", x, y, w, "Drawn at full brightness, without the wall's light. " &
          "It's set on the class (" & cls & "): every decal of that class changes, here and in the game.")
        if ui.checkbox("entity.decalUnlit." & $o.id, vec2(vr.x, y + 2), "", on):
          let before = @[co.snapshot]
          full.setText(if on: "true" else: "false")
          co.file.dirty = true
          a.push editCmd((if on: "Make decal unlit" else: "Make decal lit"), @[co], before)
        y += 30
      # Its texture's filter (on the texture: every decal and face with it shows it).
      if o.isDecal and sel.len == 1:
        let tex = decalInfo(cls).texture
        if tex.len > 0: a.filterRows(tex, x, y, w)
    if a.hasGeometry(o): a.propText("Geometry", "Owns level geometry (moves with it)", x, y, w)
    if o.tag in LightTags:
      var on = o.lightOn
      let vr = a.propName("Enabled", x, y, w, "Off: the bake leaves this light out (it stays in the " &
        "project). With Bake automatically on, flip it to compare the lighting with and without it.")
      if ui.checkbox("entity.lightOn." & $o.id, vec2(vr.x, y + 2), "", on):
        let before = @[o.snapshot]
        var e = o.node.xpath("OSD/Enabled")
        if e == nil:
          e = newElement("Enabled")
          o.node.xpath("OSD").insert(e, 0)
        e.setText(if on: "1" else: "0")
        o.file.dirty = true
        a.push editCmd((if on: "Enable " else: "Disable ") & typeName(o.tag), @[o], before)
      y += 30
    proc vecRow(title: string, v: var Vec3, step: float, isRot: bool, tip = "", decimals = 2,
                lo = -100000'f32, hi = 100000'f32): bool =
      ## decimals -1: as many places as the value has (Scale: 0.001). Ratio
      ## locked (the lock by the name): the other two follow a changed one.
      let vr = a.lockName(&"prop.{title}.{o.id}", title, title, x, y, w, tip)
      let cw = (vr.w - 4) / 3
      for i in 0 .. 2:
        var f = if decimals < 0: parseFloat($v[i]) else: v[i].float   # 0.001, not 0.0010000000474.
        let rr = rect(vr.x + i.float32 * (cw + 2), y, cw, 26)
        if ui.numberField(&"prop.{title}.{i}.{o.id}", rr, f, step, -100000, 100000,
                          (if isRot: 1 else: decimals), axis = i):
          if a.ratioLocked(title): v = keepRatio(v, i, f.float32, lo, hi)
          else: v[i] = f.float32
          result = true
      y += 30
    var p = o.pos
    var rr = o.rot
    let posChanged = matchesFilter(a.fieldFilter, "Position", "") and
                     vecRow("Position", p, a.grid.float, false)
    let rotChanged = matchesFilter(a.fieldFilter, "Rotation", "") and
                     vecRow("Rotation", rr, 15, true)
    if posChanged or rotChanged:
      # Taken only now (o and the geometry haven't changed yet): a level's
      # geometry is too big to copy every frame.
      let objBefore = @[o.snapshot]
      let geoBefore = if a.hasGeometry(o): a.geo.clone else: nil
      a.setPose(o, p, rr)
      a.push editCmd(if posChanged: "Move" else: "Rotate", @[o], objBefore, geoBefore, a.geo)
    if o.canScale and matchesFilter(a.fieldFilter, "Scale", ""):
      var sc = o.scale
      if vecRow("Scale", sc, 0.1, false, "Size along the furniture's own X, Y and Z (1: as made). " &
                "Oni has no furniture scale: Catwalk scales the geometry it owns, and the level is " &
                "built with it. Scale tool (T): drag the gizmo.", decimals = -1, lo = MinScale, hi = MaxScale):
        let objBefore = @[o.snapshot]
        let geoBefore = if a.hasGeometry(o): a.geo.clone else: nil
        a.setScale(o, sc)
        a.push editCmd("Scale", @[o], objBefore, geoBefore, a.geo)
    if a.canTint(o) and matchesFilter(a.fieldFilter, "Tint", ""):
      a.tintRow(@[o], "entity.tint." & $o.id, x, y, w)
    # Key / value table (furniture's Surface flags come after it).
    var shown = 0
    var trail = fieldTrail(o.tag)
    for fld in o.fields:
      let key = fld.path & "@" & fld.attr
      let name = fieldName(fld.path, fld.attr, o.tag)
      if o.tag in LightTags and fld.path.isLightAnimField: continue   # drawLightObjAnims
      if o.offLightSoundField(fld.path): continue
      if not matchesFilter(a.fieldFilter, name, fld.value): continue
      inc shown
      if not a.fieldHeads(trail, fld.path, x, y, w): continue
      let leaf = fieldLeaf(fld.path, fld.attr, o.tag)
      let ind = propIndent()
      if fld.path == MessageField and fld.attr.len == 0:
        if key notin a.fieldText or ui.focusId != "prop." & key: a.fieldText[key] = fld.value
        let (ev, h) = a.messageField("prop." & key, x, y, w, a.fieldText[key])
        if eeCommitted in ev: a.commitField(o, fld, a.fieldText[key])
        y += h
        continue
      if fld.isVecField:
        var v = parseVec3(fld.value)
        let kw = w * 0.42
        let lk = fieldLockKey(o.tag, fld)
        a.lockLabel(&"prop.{key}.{o.id}", lk, leaf, rect(x + ind, y, kw - ind, 26))
        if a.vecFields(&"prop.{key}.{o.id}", x + kw, y, w - kw, v, lockKey = lk) >= 0:
          a.commitField(o, fld, fmtVec3(v))
        y += 30
        continue
      if fld.isColorField:
        let kw = w * 0.42
        let id = &"prop.{key}.{o.id}"
        if key notin a.fieldText or ui.focusId != id: a.fieldText[key] = fld.value
        ui.textIn(ui.ellipsize(leaf, kw - ind - 6, FontSmall), rect(x + ind, y, kw - ind, 26), colTextDim, FontSmall)
        let ev = ui.colorField(id, rect(x + kw, y, w - kw, 26), a.fieldText[key], a.colorTarget(@[o], fld))
        if eeCommitted in ev: a.commitColor(@[o], fld, a.fieldText[key])
        y += 30
        continue
      let kw = w * 0.42
      if o.tag in LightTags and fld.path == "OSD/Enabled" and fld.attr.len == 0:
        dec shown   # The Enabled box above.
        continue
      if a.typedField(&"prop.{key}.{o.id}", rect(x + kw, y, a.fieldBoxW(o, fld, w - kw, @[fld.value]), 26),
                      @[o], fld, @[fld.value]):
        let lk = rowLockKey(@[o], fld)
        if lk.len > 0: a.lockLabel(&"prop.{key}.{o.id}", lk, leaf, rect(x + ind, y, kw - ind, 26))
        else: ui.textIn(ui.ellipsize(leaf, kw - ind - 6, FontSmall), rect(x + ind, y, kw - ind, 26), colTextDim, FontSmall)
        y += 30
        continue
      if key notin a.fieldText or ui.focusId != "prop." & key: a.fieldText[key] = fld.value
      let row = rect(x, y, w, 26)
      let soundClass = o.tag == "SNDG" and fld.path == "OSD/Class" and fld.attr.len == 0
      let scriptField = isScriptField(o.tag, fld)
      let fr = rect(x + kw, y, a.fieldBoxW(o, fld, w - kw - (if soundClass or scriptField: 30 else: 0),
                                           @[fld.value]), 26)
      if row.y + row.h <= props.y or row.y >= props.y + props.h:
        discard ui.tabStop("prop." & key, fr, edit = true)  # Out of sight: Tab still gets there.
      else:
        ui.textIn(ui.ellipsize(leaf, kw - ind - 6, FontSmall), rect(x + ind, y, kw - ind, 26), colTextDim, FontSmall)
        if scriptField:
          a.scriptFieldButton("prop.go." & key, rect(fr.x + fr.w + 4, y, 26, 26), a.fieldText[key])
        if soundClass:
          let on = soundPlaying(fld.value)
          if ui.iconButton("prop.soundplay", rect(fr.x + fr.w + 4, y, 26, 26),
                           if on: "stop16" else: "play16",
                           if on: "Stop the preview" else: "Listen to this sound as the game plays it",
                           fld.value.len > 0 or on):
            a.previewSound(fld.value, o)
          # The wheel steps through the Class choices (a playing preview follows).
          if ui.hover(fr) and ui.scroll() != 0:
            let dir = if ui.scroll() > 0: 1 else: -1
            ui.scrollConsumed = true
            var vals: seq[string]
            for c in a.fieldChoices(o, fld):
              if not c.hint and c.value.len > 0 and c.value notin vals: vals.add c.value
            if vals.len > 0:
              let cur = (if fld.value.strip.startsWith(RecordingPrefix):
                           recordingValue(splitRecording(fld.value).name, 1)
                         else: fld.value.strip).toLowerAscii
              var k = -1
              for i, v in vals:
                if v.toLowerAscii == cur: k = i
              k = if k < 0: (if dir > 0: 0 else: vals.high) else: clamp(k + dir, 0, vals.high)
              if ui.focusId == "prop." & key:
                ui.focusId = ""
                a.drop.id = ""
              a.fieldText[key] = vals[k]
              a.commitField(o, fld, vals[k])
        a.dropField("prop." & key, fr, x, a.fieldText[key], o, fld, a.pickOne(o, fld), x + w)
        let ev = ui.textField("prop." & key, fr, a.fieldText[key])
        if eeCommitted in ev: a.commitField(o, fld, a.fieldText[key])
      if soundClass and fld.value.strip.startsWith(RecordingPrefix):
        y += 30
        a.recordingPitchRow("prop." & key, x, y, kw, w, o, fld, false)
        y -= 30   # The field's own row is added below.
      y += 30
    trail.close()
    if o.tag in LightTags:
      let before = y
      a.drawLightObjAnims(@[o], x, y, w)
      if y != before: inc shown
    if a.canTint(o):
      let before = y
      a.furnitureFlagRows(@[o], "entity.flag." & $o.id, x, y, w)
      if y != before: inc shown
    if shown == 0:
      ui.textIn("No field matches", rect(x, y, w, 22), colTextDim, FontSmall)
      y += 28
    # After the fields, so a wheel over a number field steps it instead.
    # Measured before the wheel moves propsScroll (y was laid out with the old one).
    let contentH = y + a.propsScroll - props.y
    if ui.hover(props) and not ui.scrollConsumed:
      a.propsScroll += ui.wheelNotches * RowH * 3
    a.propsScroll = clamp(a.propsScroll, 0, max(0, contentH - props.h + 20))
    propsContent = contentH + 20
  ui.popClip()
  ui.scrollbar("props", props, a.propsScroll, propsContent)

proc presetLayer(p: Preset): string =
  ## The layer a preset's object goes in: decals have their own heading.
  if p.tag == "PART":
    for (path, v) in p.fields:
      if path == "OSD/Class" and decalInfo(v).decal: return DecalLayer
  p.tag

proc drawEntityBrowser(a: App, br: Rect) =
  ## Presets in collapsible groups: drag one into a view, or click to place it.
  let ui = a.ui
  let tiles = a.entityPreview > 0
  if tiles and a.libraryLoading == nil and not a.presetsCurrent and hasPreviews(): a.loadPresets()
  let lib = a.libraryLoading
  let rendering = tiles and not hasPreviews() and libraryBusyElsewhere()
  ui.sectionTitle(rect(br.x, br.y, br.w, 26),
    if rendering: "Another Catwalk is building the entity library..."
    else: "Drag into a view, or click to place")
  const SliderW = 84'f32
  discard ui.textField("entity.filter", rect(br.x + 8, br.y + 32, br.w - SliderW - 28, 26), a.entityFilter, "Search...")
  # Preview size, like TrenchBroom's: all the way left is the compact list.
  let sr = rect(br.x + br.w - SliderW - 12, br.y + 32, SliderW, 26)
  discard ui.slider("entity.preview", sr, a.entityPreview, 0, 1, 0.125)
  ui.tip(sr, "Preview size")
  # The library on its way: its furniture, consoles, doors, triggers and previews.
  var top = br.y + 64
  if lib != nil:
    a.progressBar(rect(br.x + 10, top + 2, br.w - 20, 6), lib.loadProgress)
    ui.textIn(ui.ellipsize(lib.loadState, br.w - 20, FontSmall), rect(br.x + 10, top + 10, br.w - 20, 18),
              colTextDim, FontSmall)
    top += 32
  let list = rect(br.x, top, br.w, br.y + br.h - top)
  let filter = a.entityFilter.strip.toLowerAscii
  var groups: seq[string]
  var members: Table[string, seq[int]]
  for i, p in a.presets:
    if not p.matches(filter): continue
    if p.group notin members: groups.add p.group
    members.mgetOrPut(p.group, @[]).add i
  # Groups under their category's heading (the category of the group's first entry).
  proc groupCategory(g: string): int = categoryIndex(presetLayer(a.presets[members[g][0]]))
  groups.sort(proc(x, y: string): int = cmp(groupCategory(x), groupCategory(y)))   # stable
  const CatH = 24'f32
  const HeadH = 24'f32
  const LabelH = 18'f32
  # List: two columns of names. Tiles: square previews with the name below.
  let tile = if tiles: 56'f32 + (ThumbSize - 56).float32 * ((a.entityPreview - 0.125) / 0.875).float32
             else: 0'f32
  let cols = if tiles: max(1, int((list.w - 8) / (tile + 4))) else: 2
  # Tiles share out the row's spare width; the preview stays square, centered.
  let cw = if tiles: (list.w - 8 - (cols - 1).float32 * 4) / cols.float32 else: (list.w - 12) / cols.float32
  let cellH = if tiles: tile + LabelH + 4 else: 26'f32
  # Layout first (for the scroll range), drawing below.
  var contentH = 0'f32
  for gi, g in groups:
    if gi == 0 or groupCategory(g) != groupCategory(groups[gi - 1]): contentH += CatH
    contentH += HeadH + 2
    if g in a.browserOpen or filter.len > 0:
      contentH += ((members[g].len + cols - 1) div cols).float32 * cellH + 4
  contentH += 40 + 32   # the library's button, then Import decal images
  if ui.hover(list) and not ui.scrollConsumed:
    a.entityScroll += ui.wheelNotches * 26 * 3
    if ui.wheelNotches != 0: ui.scrollConsumed = true
  ui.scrollArea("entity.list", list, a.entityScroll)
  ui.pushClip(list)
  ui.scrollIntoView(a.entityScroll)
  a.entityScroll = clamp(a.entityScroll, 0, max(0, contentH - list.h))
  # One Tab stop: the arrow keys move through group headers and entries,
  # Space/Enter fold a group or place the entry.
  let listFocused = ui.tabStop("entity.list", list)
  var navItems: seq[Rect]
  var navPreset: seq[int]   # -1: a group header
  var navGroup: seq[string]
  let inList = ui.mouse.inside(list)
  var wanted: seq[Preset]   # Visible previews not loaded yet.
  var y = list.y + 2 - a.entityScroll
  for gi, g in groups:
    let cat = groupCategory(g)
    if gi == 0 or cat != groupCategory(groups[gi - 1]):
      let cr = rect(list.x + 8, y, list.w - 16, CatH)
      if cr.y + cr.h > list.y and cr.y < list.y + list.h:
        ui.textIn(if cat < Categories.len: Categories[cat].name else: "Other", cr, colAccent, FontSmall,
                  v = BottomAlign)
      y += CatH
    let open = g in a.browserOpen or filter.len > 0
    let hr = rect(list.x + 4, y, list.w - 8, HeadH)
    let hk = navItems.len
    navItems.add hr
    navPreset.add -1
    navGroup.add g
    if hr.y + hr.h > list.y and hr.y < list.y + list.h:
      let hov = ui.hover(hr) and inList
      ui.rect(hr, if hov: colHover else: colPanelRaised)
      ui.foldArrow(open, vec2(hr.x + 10, hr.y + HeadH / 2))
      ui.textIn(g, rect(hr.x + 22, hr.y, hr.w - 22, HeadH), colText, FontSmall)
      let tw = ui.textSize(g, FontSmall).x
      ui.textIn($members[g].len, rect(hr.x + 30 + tw, hr.y, hr.w, HeadH), colTextDim, FontSmall)
      if hov and ui.pressed() and filter.len == 0:
        ui.consumeClick()
        a.entityCursor = hk
        if open: a.browserOpen.excl g else: a.browserOpen.incl g
    y += HeadH + 2
    if not open: continue
    let ids = members[g]
    for k, i in ids:
      let p = a.presets[i]
      let cell = rect(list.x + 4 + (k mod cols).float32 * (cw + 4), y + (k div cols).float32 * cellH, cw, cellH - 2)
      let ck = navItems.len
      navItems.add cell
      navPreset.add i
      navGroup.add g
      let visible = cell.y + cell.h > list.y and cell.y < list.y + list.h
      let hov = visible and ui.hover(cell) and inList
      if visible:
        let col = LevelObject(tag: presetLayer(p)).look.col
        let typeCol = rgbx(col[0], col[1], col[2], 255)
        let showNote = p.tag == "SNDG"
        ui.rect(cell, if hov: colHover else: colPanelRaised)
        if tiles:
          let img = rect(cell.x + (cw - tile) / 2, cell.y, tile, tile)
          let key = a.previewKey(p)
          if key.len > 0 and key in ui.sk.atlas.entries:
            let e = ui.sk.atlas.entries[key]
            ui.sk.drawQuad(img.xy + vec2(2, 2), vec2(tile - 4, tile - 4), vec2(e.x.float32, e.y.float32),
                           vec2(e.width.float32, e.height.float32), rgbx(255, 255, 255, 255))
          else:
            if key.len > 0: wanted.add p
            # No model: the type's color, as the views draw the object.
            let b = tile * 0.3
            ui.rect(rect(img.x + (tile - b) / 2, img.y + (tile - b) / 2, b, b), typeCol)
          if showNote:
            let badge = rect(img.x + img.w - 21, img.y + 2, 19, 19)
            ui.roundedRect(badge, colPanel, 3)
            ui.icon("music16", badge.xy + badge.wh / 2, colAccent)
          ui.textIn(ui.ellipsize(p.label, cell.w - 6, FontSmall), rect(cell.x + 3, cell.y + tile, cell.w - 6, LabelH),
                    colText, FontSmall, h = CenterAlign)
        else:
          if showNote: ui.icon("music16", vec2(cell.x + 11, cell.y + cell.h / 2), colAccent)
          else: ui.rect(rect(cell.x + 6, cell.y + 7, 10, 10), typeCol)
          ui.textIn(ui.ellipsize(p.label, cell.w - 26, FontSmall), rect(cell.x + 22, cell.y, cell.w - 22, cell.h),
                    colText, FontSmall)
        var tip = p.label
        if p.detail.len > 0: tip.add " · " & p.detail
        if not p.generic: tip.add " (" & typeName(presetLayer(p)) & ")"
        if p.imported.len > 0: tip.add ". Right click to remove it from the browser"
        elif p.prefab.len > 0: tip.add ", with its geometry"
        if hov and p.tag == "PART":
          let sounds = a.particleSounds(p.presetClass)
          if sounds.len > 0: tip.add "\nSounds: " & sounds.join(", ")
        ui.tip(cell, tip)
      if hov and ui.pressed() and a.proj != nil:
        ui.consumeClick()
        a.entityCursor = ck
        a.browserPress = (i, ui.mouse)
      if hov and p.imported.len > 0 and ui.pressed(MouseRight):
        a.entityCursor = ck
        a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, importedModel: p.imported)
        a.menuSys.openContext(ui.mouse)
      if a.browserPress[0] == i and ui.window.buttonDown[MouseLeft] and
         (ui.mouse - a.browserPress[1]).length > 4:
        # Dragged out of the browser: the object follows the mouse in the views.
        a.browserPress = (-1, vec2(0, 0))
        a.startPlacing(p)
      elif a.browserPress[0] == i and ui.window.buttonReleased[MouseLeft]:
        a.browserPress = (-1, vec2(0, 0))
        if hov:
          if a.placePreset(p) != nil:
            a.say "Placed " & (if p.generic: "a new " & typeName(p.tag) else: p.label)
    y += ((ids.len + cols - 1) div cols).float32 * cellH + 4
  # A press that ended without placing anything (released elsewhere) is over.
  if not ui.window.buttonDown[MouseLeft]: a.browserPress = (-1, vec2(0, 0))
  # Furniture, consoles, doors and triggers come from the game files.
  let lb = rect(list.x + 8, y + 6, list.w - 16, 26)
  if lb.y < list.y + list.h:
    let label = if not hasLibrary(): "Build furniture, consoles, doors and triggers"
                elif not hasPreviews(): "Rebuild the entity library for model previews"
                else: "Rebuild the entity library"
    if ui.textButton("entity.library", lb, label, primary = not hasLibrary()) and lib == nil:
      a.buildLibrary()
    ui.tip(lb, if lib != nil: "Under way: " & lib.loadState
               else: "Takes them, with their geometry and textures, from levels 0 and 1 and the levels " &
                     "of the Texture Collections you use, in the background (about 15 s)")
  else:
    discard ui.tabStop("entity.library", lb)  # Out of sight: Tab still gets there.
  let db = rect(list.x + 8, lb.y + 32, list.w - 16, 26)
  if db.y < list.y + list.h:
    if ui.textButton("entity.decals", db, "Import decal images...") and a.proj != nil and not a.busy:
      a.pickDecalImages()
    ui.tip(db, "Make decals from pictures (PNG, JPG, TGA...): each becomes a decal of this project, " &
               "under Imported decals. Also in File > Import")
  else:
    discard ui.tabStop("entity.decals", db)
  discard ui.listNav("entity.list", list, navItems, a.entityCursor)
  if listFocused and a.entityCursor in 0 ..< navItems.len:
    let c = a.entityCursor
    ui.cursorRing(navItems[c])
    if ui.navActivate("entity.list"):
      let g = navGroup[c]
      if navPreset[c] < 0:
        if filter.len == 0:
          if g in a.browserOpen: a.browserOpen.excl g else: a.browserOpen.incl g
      elif a.proj != nil:
        let p = a.presets[navPreset[c]]
        if a.placePreset(p) != nil:
          a.say "Placed " & (if p.generic: "a new " & typeName(p.tag) else: p.label)
  ui.popClip()
  ui.scrollbar("entity.list", list, a.entityScroll, contentH)
  # After drawing: the atlas can't change while this frame's quads point into it.
  if wanted.len > 0: a.loadPreviews(wanted)

proc readClasses(a: App) =
  a.classAutoBuild = true
  let app = a
  a.startLoad("classes", "Reading level 0's character classes", proc(): Job =
      classCacheJob(app.cfg, classCacheDir().parentDir / "classes.log"),
    proc() =
      app.classList = classNames()
      app.say &"Read {app.classList.len} character classes from level 0")

proc classLabel(name: string): string =
  ## A class's name as shown (classes.nim).
  if name.startsWith(ParticlePrefix): name[ParticlePrefix.len .. ^1] else: name

proc flagGrid(a: App, id: string, list: Rect, x: float32, y: var float32, w: float32, defs: seq[FlagDef],
              on: seq[bool], other: var string, otherTip: string, showOther = true): (int, bool) =
  ## Toggles in as many columns as fit, then an Other field for what they
  ## don't cover. Returns the toggled index (-1) and whether Other was committed.
  result = (-1, false)
  let ui = a.ui
  const CellH = 24'f32
  let cols = max(1, int(w / 145))
  let cw = w / cols.float32
  for i, d in defs:
    let cell = rect(x + (i mod cols).float32 * cw, y + (i div cols).float32 * CellH, cw, CellH)
    if cell.y + CellH <= list.y or cell.y >= list.y + list.h:
      discard ui.tabStop(id & "." & d.name, cell)  # Out of sight: Tab still gets there.
      continue
    var v = on[i]
    if ui.checkbox(id & "." & d.name, cell.xy, ui.ellipsize(d.label, cw - 30), v): result[0] = i
    ui.tip(cell, d.tip & " (" & d.name & ")")
  y += ((defs.len + cols - 1) div cols).float32 * CellH + 2
  if not showOther: return
  let fr = rect(x + 52, y, w - 52, 26)
  if y + 26 <= list.y or y >= list.y + list.h:
    discard ui.tabStop(id & ".other", fr, edit = true)
  else:
    ui.textIn("Other", rect(x, y, 50, 26), colTextDim, FontSmall)
    ui.tip(rect(x, y, 50, 26), otherTip)
    if eeCommitted in ui.textField(id & ".other", fr, other, "none"): result[1] = true
  y += 30

proc splitFlags(value: string, defs: seq[FlagDef]): (int, string) =
  ## A flag field's value (names, or one number): the bits defs cover, and the rest.
  let tokens = strutils.splitWhitespace(value.replace(",", " "))
  var mask = 0
  for d in defs: mask = mask or d.bit
  if tokens.len == 1:
    try:
      let n = parseInt(tokens[0])
      return (n and mask, if (n and not mask) != 0: $(n and not mask) else: "")
    except ValueError: discard
  var rest: seq[string]
  for t in tokens:
    block found:
      for d in defs:
        if d.name == t:
          result[0] = result[0] or d.bit
          break found
      rest.add t
  result[1] = rest.join(" ")

proc joinFlags(bits: int, other: string, defs: seq[FlagDef]): (bool, string) =
  ## The other way. Other takes numbers, in decimal or 0x: OniSplit reads names
  ## or one number, never both, so any bit without a name turns the value into one.
  var b = bits
  var numbers = 0
  for t in strutils.splitWhitespace(other.replace(",", " ")):
    block one:
      for d in defs:
        if cmpIgnoreCase(d.name, t) == 0:
          b = b or d.bit
          break one
      try: numbers = numbers or (if t.toLowerAscii.startsWith("0x"): parseHexInt(t) else: parseInt(t))
      except ValueError: return (false, t)
  if numbers != 0: return (true, $(b or numbers))
  var names: seq[string]
  for d in defs:
    if (b and d.bit) != 0: names.add d.name
  (true, names.join(" "))

proc drawFlagGroup(a: App, o: LevelObject, group: string, fields: seq[ObjectField], list: Rect,
                   x: float32, y: var float32, w: float32) =
  ## The on/off elements of a particle class's Properties, Options or Appearance.
  let ui = a.ui
  var defs: seq[FlagDef]
  var on: seq[bool]
  for d in flagGroup(group):
    for f in fields:
      if f.path == group & "/" & d.name and f.attr.len == 0 and
         matchesFilter(a.classFieldFilter, group & " " & d.name & " " & d.label & " " & d.tip, ""):
        defs.add d
        on.add f.value.strip == "true"
  let allowed = otherFlagNames(group)
  var extras: seq[string]
  for f in fields:
    if f.attr.len == 0 and isOtherFlag(f.path) and f.path.startsWith(group & "/") and
       f.value.strip == "true": extras.add f.path[group.len + 1 .. ^1]
  let key = group & "#other"
  let id = "cprop." & group
  if ui.focusId != id & ".other": a.classText[key] = extras.join(" ")
  let (toggled, committed) = a.flagGrid(id, list, x, y, w, defs, on, a.classText[key],
    "Other flag names OniSplit reads here, separated by spaces: " & allowed.join(", ") & ". " &
    "OniSplit has no way to set other bits of these flags.",
    showOther = matchesFilter(a.classFieldFilter, group & " other", ""))
  if toggled >= 0:
    for f in fields:
      if f.path == group & "/" & defs[toggled].name and f.attr.len == 0:
        a.commitField(o, f, if on[toggled]: "false" else: "true")
  if committed:
    var names: seq[string]
    for t in strutils.splitWhitespace(a.classText[key].replace(",", " ")):
      var hit = ""
      for n in allowed:
        if cmpIgnoreCase(n, t) == 0: hit = n
      if hit.len == 0:
        a.say(t & " isn't a flag OniSplit reads in " & group & " (Build would fail). It takes: " &
              allowed.join(", "), true)
        return
      if hit notin names: names.add hit
    if names.sorted != extras.sorted:
      let before = @[o.snapshot]
      o.setFlagElements(group, allowed, names)
      a.push editCmd("Edit " & group, @[o], before)

proc drawColorRow(a: App, o: LevelObject, fld: ObjectField, key, id: string, fr: Rect, left: float32) =
  ## A particle color: R G B (and an alpha when it has one), or a variable's name.
  let ui = a.ui
  const BtnW = 34'f32
  let parts = strutils.splitWhitespace(fld.value)
  var isColor = parts.len in 3 .. 4
  for p in parts:
    try: discard parseFloat(p)
    except ValueError: isColor = false
  let btn = rect(fr.x + fr.w - BtnW, fr.y, BtnW, fr.h)
  if isColor and key notin a.classAsText:
    let alpha = parts.len == 4
    let suffix = if alpha: " " & parts[3] else: ""
    const AlphaW = 40'f32
    let cr = rect(fr.x, fr.y, fr.w - BtnW - 2 - (if alpha: AlphaW + 2 else: 0), fr.h)
    a.classText[key] = parts[0 .. 2].join(" ")
    let ev = ui.colorField(id, cr, a.classText[key], a.colorTarget(@[o], fld, suffix))
    if eeCommitted in ev: a.commitColor(@[o], fld, a.classText[key], suffix)
    if alpha:
      var v = try: parseFloat(parts[3]) except ValueError: 255.0
      let ar = rect(cr.x + cr.w + 2, fr.y, AlphaW, fr.h)
      if ui.numberField(id & ".alpha", ar, v, 8, 0, 255, 0):
        a.commitField(o, fld, parts[0 .. 2].join(" ") & " " & $int(v))
      ui.tip(ar, "Alpha (0–255)")
    if ui.textButton(id & ".var", btn, "Var"):
      a.classAsText.incl key
      ui.focusId = id
      ui.focusFresh = true
    ui.tip(btn, "Use one of the class's color variables instead of a color")
  else:
    let tr = rect(fr.x, fr.y, fr.w - BtnW - 2, fr.h)
    let pick = proc(v: string) =
      a.classAsText.excl key
      a.commitField(o, fld, v)
    a.dropField(id, tr, left, a.classText[key], o, fld, pick)
    if eeCommitted in ui.textField(id, tr, a.classText[key]):
      a.classAsText.excl key
      a.commitField(o, fld, a.classText[key])
    if ui.textButton(id & ".rgb", btn, "RGB"):
      a.classAsText.excl key
      if not isColor: a.commitField(o, fld, "255 255 255")
    ui.tip(btn, "Use a color instead of a variable")

proc spawnedClasses(a: App): seq[tuple[key: string, depth: int]] =
  ## The classes the open class creates, and theirs, each once: an emitter's
  ## Lifetime only says how long it emits, so these say how long what it made lasts.
  const MaxShown = 40
  var seen: HashSet[string]
  var found: seq[tuple[key: string, depth: int]]
  proc walk(from_key: string, depth: int) =
    for key in a.spawnKids(from_key):
      if key in seen or found.len >= MaxShown: continue
      seen.incl key
      if a.openClass(key) == nil: continue
      found.add (key, depth)
      walk(key, depth + 1)
  seen.incl a.className
  walk(a.className, 0)
  found

proc classParents(a: App, key: string): seq[string] =
  ## The particle classes that create key, sorted. Level 0's links, with what the
  ## classes open or edited here say now.
  let stamp = (a.pushCount, a.undoStack.len, a.redoStack.len)
  if stamp != a.classParentStamp:
    a.classParentStamp = stamp
    if a.level0Spawns.len == 0: a.level0Spawns = particleSpawns()
    for k in a.editedClasses:
      if k.startsWith(ParticlePrefix): discard a.openClass(k)
    var links = a.level0Spawns
    for k in toSeq(a.classes.keys):
      if k.startsWith(ParticlePrefix) and a.classes[k] != nil: links[k] = a.spawnKids(k)
    a.classParentMap.clear()
    for parent, kids in links:
      for kid in kids:
        if kid != parent: a.classParentMap.mgetOrPut(kid, @[]).add parent
    for parents in a.classParentMap.mvalues: parents.sort()
  a.classParentMap.getOrDefault(key)

proc classChain(a: App, key: string): seq[string] =
  ## key's ancestors, outermost first, when nobody came down to it from one: the
  ## way up from a class this level's Particle objects use, or else the first
  ## parents up to a class nothing creates.
  var used: HashSet[string]
  for ob in a.objects:
    if ob.tag == "PART": used.incl ParticlePrefix & ob.node.xpath("OSD/Class").str.strip.toLowerAscii
  var seen = [key].toHashSet
  proc up(k: string): seq[string] =
    if k in used: return @[k]
    for p in a.classParents(k):
      if p in seen: continue
      seen.incl p
      let path = up(p)
      if path.len > 0: return path & k
  var path = up(key)
  if path.len > 0: path.setLen(path.len - 1)   # up() ended it with key.
  else:
    var k = key
    var climbed = [key].toHashSet
    while true:
      let next = a.classParents(k).filterIt(it notin climbed)
      if next.len == 0: break
      k = next[0]
      climbed.incl k
      path.insert(k, 0)
  path

proc checkClassTrail(a: App) =
  ## classTrail stays while it leads to the open class; any other way of opening
  ## a class gets a new one.
  let cut = a.classTrail.find(a.className)
  if cut >= 0: a.classTrail.setLen(cut)
  var fits = a.classTrail.deduplicate.len == a.classTrail.len and
             (a.classTrail.len > 0 or a.classParents(a.className).len == 0)
  var child = a.className
  for i in countdown(a.classTrail.high, 0):
    if a.classTrail[i] notin a.classParents(child): fits = false
    child = a.classTrail[i]
  if not fits: a.classTrail = a.classChain(a.className)

proc drawClassTrail(a: App, x: float32, y: var float32, w: float32) =
  ## The open particle class's ancestors as arrows running into it, on as many
  ## rows as they take. Arrows are drawn last to first: each point sits in the
  ## notch of the next one.
  let ui = a.ui
  const
    H = 24'f32
    Tip = 10'f32
    Gap = 3'f32
    Pad = 8'f32
    AltW = 16'f32
  a.checkClassTrail()
  if a.classTrail.len == 0:
    ui.textIn("No particle class spawns this one", rect(x, y, w, 20), colTextDim, FontSmall)
    y += 26
    return
  let crumbs = a.classTrail & a.className
  type Crumb = object
    r: Rect
    others: seq[string]
  var laid = newSeq[Crumb](crumbs.len)
  var cx = x
  var cy = y
  for i, key in crumbs:
    if i < crumbs.high:
      laid[i].others = a.classParents(crumbs[i + 1]).filterIt(it != key)
    let front = if i > 0: Tip else: 0
    let side = if laid[i].others.len > 0: AltW else: 0
    let bw = min(ui.textSize(key.classLabel, FontSmall).x + Pad * 2 + front + side, w - Tip)
    if cx > x and cx + bw + Tip > x + w:
      cx = x
      cy += H + 4
    laid[i].r = rect(cx.floor, cy, bw.ceil, H)
    cx = laid[i].r.x + laid[i].r.w + Gap
  for i in countdown(crumbs.high, 0):
    let key = crumbs[i]
    let c = laid[i]
    let last = i == crumbs.high
    let front = if i > 0: Tip else: 0
    let side = if c.others.len > 0: AltW else: 0
    let id = "class.crumb." & key
    let body = rect(c.r.x, c.r.y, c.r.w - side, H)
    let hov = not last and ui.hover(body)
    let fill = if last: colAccent elif hov: colAccentDim else: colBorder
    ui.rect(c.r, fill)
    if i > 0: ui.icon("crumbtip", vec2(c.r.x + Tip / 2, c.r.y + H / 2), colPanel)
    ui.icon("crumbtip", vec2(c.r.x + c.r.w + Tip / 2, c.r.y + H / 2), fill)
    let tr = rect(c.r.x + front + Pad - (if i > 0: 2 else: 0), c.r.y, c.r.w - front - side - Pad, H)
    ui.textIn(ui.ellipsize(key.classLabel, tr.w, FontSmall), tr, if last: colOnAccent else: colText, FontSmall)
    if last:
      ui.tip(c.r, "The class open here")
      continue
    var open = false
    let focused = ui.tabStop(id, body)
    ui.tip(body, "Spawns " & crumbs[i + 1].classLabel & ". Click to open " & key.classLabel & ".")
    if hov and ui.pressed():
      ui.consumeClick()
      open = true
    if focused:
      ui.cursorRing(body)
      if ui.navActivate(id): open = true
    if open:
      a.classTrail.setLen(i)
      a.className = key
    if side > 0:
      let names = c.others.mapIt(it.classLabel).join(", ")
      if ui.iconButton(id & ".others", rect(c.r.x + c.r.w - AltW, c.r.y + 2, AltW, H - 4), "expand16",
                       crumbs[i + 1].classLabel & " is also spawned by " & names & ". Click to follow one of those.",
                       focusable = false):
        a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, classParentsOf: crumbs[i + 1])
        a.ctxPending = true
  y = cy + H + 8

const NoFieldsRow = "-"   ## Last path segment of a row that only brings out its headings.

proc eventRows(o: LevelObject): seq[ObjectField] =
  ## A particle class's fields, its events and actions in the order they count. An
  ## event or action with no value gets a row too, so its heading shows.
  let all = o.fields
  for f in all:
    if not f.path.startsWith("Events/"): result.add f
  let start = result.len
  for e in EventDefs:
    let en = o.node.eventOf(e.name)
    if en == nil: continue
    let ep = "Events/" & e.name
    var any = false
    for c in en:
      if c.kind != xnElement: continue
      any = true
      let ap = ep & "/" & en.actionKey(c)
      let n = result.len
      for f in all:
        if f.path.startsWith(ap & "/"): result.add f
      if result.len == n: result.add ObjectField(path: ap & "/" & NoFieldsRow)
    if not any: result.add ObjectField(path: ep & "/" & NoFieldsRow)
  if result.len == start: result.add ObjectField(path: "Events/" & NoFieldsRow)

proc applyClassXml(a: App, o: LevelObject, d: var ClassXmlDraft) =
  ## Makes the XML view's text the class, if Build can use it.
  var n: XmlNode
  try: n = parseXml(d.text)
  except CatchableError as e:
    # "unknown_xml_doc(3, 7) Error: ..." -> "Line 3: ..."
    let m = e.msg.splitLines[0]
    let num = m.find('(')
    let msg = m.find(") Error: ")
    d.error = if num >= 0 and msg > num: "Line " & m[num + 1 ..< msg].split(',')[0] & ": " & m[msg + 9 .. ^1]
              else: m
    return
  d.error =
    if n.tag != o.node.tag: "The top element has to stay <" & o.node.tag & ">"
    elif n.attr("Name") != o.node.attr("Name"): "The class's Name has to stay " & o.node.attr("Name")
    elif o.tag == ParticleTag: n.checkClass
    else: ""
  if d.error.len > 0: return
  let before = @[o.snapshot]
  o.restore($n)
  a.push editCmd("Edit XML", @[o], before)
  d.base = o.snapshot
  d.text = d.base

proc drawClassXml(a: App, o: LevelObject, r: Rect) =
  ## The open class as text. What's typed stays apart from the class until Apply,
  ## and stays while the class is closed.
  let ui = a.ui
  let key = a.className
  let now = o.snapshot
  var d = a.classXmlDrafts.getOrDefault(key, ClassXmlDraft(text: now, base: now))
  if d.base != now and d.text == d.base: d = ClassXmlDraft(text: now, base: now)
  let typed = d.text != now
  const BarH = 26'f32
  var bx = r.x
  if typed:
    if ui.textButton("class.xml.apply", rect(bx, r.y, 70, BarH), "Apply", primary = true):
      a.applyClassXml(o, d)
    bx += 76
    if ui.textButton("class.xml.discard", rect(bx, r.y, 76, BarH), "Discard"):
      d = ClassXmlDraft(text: now, base: now)
    bx += 82
  let status = if d.error.len > 0: d.error
               elif d.text != now: "Not applied yet"
               else: "Same as the class"
  let sr = rect(bx, r.y, r.x + r.w - bx, BarH)
  ui.textIn(ui.ellipsize(status, sr.w, FontSmall), sr, if d.error.len > 0: colError else: colTextDim, FontSmall)
  ui.tip(sr, status)
  let area = rect(r.x, r.y + BarH + 6, r.w, r.h - BarH - 6)
  if area.h > 40:
    let before = d.text
    discard ui.textArea("class.xml." & key, area, d.text)
    if d.text != before: d.error = ""
  a.classXmlDrafts[key] = d

type RowButton = object
  ## A button on a Classes heading row (an event's or an action's): an icon and its words.
  id, icon, text, tip: string
  enabled, accent: bool   # accent: an Add, its icon and border in the accent color
  run: proc()

const RowButtonH = 24'f32

proc rowButtonW(ui: Ui, b: RowButton, withText: bool): float32 =
  if withText: 8 + 16 + 6 + ui.textSize(b.text).x + 10 else: RowButtonH + 4

proc rowButton(ui: Ui, id: string, r: Rect, b: RowButton, withText: bool): bool =
  ## Drawn as a raised, bordered button so it reads as one at a glance; without
  ## its words (a narrow panel) the words become its tooltip's first line.
  let hov = b.enabled and ui.hover(r)
  if hov and ui.pressed():
    ui.pressId = id
    ui.consumeClick()
  let col =
    if hov and ui.pressId == id and ui.down(): colPressed
    elif hov: colHover
    else: colPanelRaised
  ui.rect(r, col)
  ui.border(r, if not b.enabled: colBorder elif b.accent: colAccentDim else: colCheckBorder)
  let fg = if not b.enabled: colTextDisabled elif hov: colWhite else: colText
  let iconCol = if b.enabled and b.accent and not hov: colAccent else: fg
  if withText:
    ui.icon(b.icon, vec2(r.x + 8 + 8, r.y + r.h / 2), iconCol)
    ui.textIn(b.text, rect(r.x + 8 + 16 + 6, r.y, r.w - 8 - 16 - 6, r.h), fg)
    ui.tip(r, b.tip)
  else:
    ui.icon(b.icon, r.xy + r.wh / 2, iconCol)
    ui.tip(r, b.text & ": " & b.tip)
  if hov and ui.window.buttonReleased[MouseLeft] and ui.pressId == id:
    result = true

proc drawClassFields(a: App, o: LevelObject, props: Rect) =
  ## The open class: what it is, then its fields under their groups.
  let ui = a.ui
  if a.classTextFor != o:
    a.classTextFor = o
    a.classText.clear()
    a.classAsText.clear()
    a.classScroll = 0
    if a.soundObj == nil: stopSound()   # A preview of the last class's sound.
  let x = props.x + 10
  let w = props.w - 20
  var y = props.y + 8
  let particle = a.className.startsWith(ParticlePrefix)
  if particle: a.drawClassTrail(x, y, w)
  let plain = a.className.classLabel
  ui.text(if particle: "Particle class" else: "Character class", vec2(x, y), colAccent, FontSmall)
  y += 18
  ui.textIn(ui.ellipsize(plain, w), rect(x, y, w, 22), colText)
  y += 24
  var users = 0
  for ob in a.objects:
    if ob.tag == (if particle: "PART" else: "CHAR") and
       cmpIgnoreCase(ob.node.xpath("OSD/Class").str.strip, plain) == 0: inc users
  # A class only the project has (an imported decal's) has no game values to go back to.
  let edited = a.className in a.editedClasses and a.classOrig.getOrDefault(a.className).len > 0
  let thing = if particle: "Particle object" else: "character"
  let note = (if users == 0: "No " & thing & " in this level uses it"
              elif users == 1: "1 " & thing & " in this level uses it"
              else: &"{users} {thing}s in this level use it") & (if edited: " · edited" else: "")
  ui.textIn(ui.ellipsize(note, w - 126, FontSmall), rect(x, y, w - 126, 26), colTextDim, FontSmall)
  if edited:
    let rb = rect(x + w - 120, y, 120, 26)
    if ui.textButton("class.revert", rb, "Use game values"):
      let before = @[o.snapshot]
      o.restore(a.classOrig[a.className])
      a.push editCmd("Revert " & a.className, @[o], before)
    ui.tip(rb, "Puts back level 0's values for this class (Undo brings yours back)")
  y += 32
  if particle:
    let pb = rect(x, y, 150, 26)
    if ui.textButton("class.previewParticles", pb, "Restart in the views"):
      a.previewParts.incl ppParticles
      if a.particleSim != nil: a.particleSim.held.clear()
      if a.realtime: a.particleRestart = true
      else: a.switchRealtime()
    ui.tip(pb, "Runs the level's Particle objects from the start in the 3D views, with these values. " &
               "Edits show as you make them. Particles that wait for a script don't start here.")
    let nr = rect(x + 158, y, w - 158, 26)
    ui.textIn(ui.ellipsize("Weapons and characters keep the game's", nr.w, FontSmall), nr, colTextDim, FontSmall)
    ui.tip(nr, "Build uses this class for the level's Particle objects and for the classes they emit. " &
               "A weapon or a character that uses it keeps level 0's version.")
    y += 32
  const XmlButtonW = 50'f32
  if not a.classXml:
    discard ui.textField("class.fieldFilter", rect(x - 2, y, w + 4 - XmlButtonW - 6, 26), a.classFieldFilter, "Search fields...")
  let xb = rect(x + w - XmlButtonW, y, XmlButtonW, 26)
  if ui.textButton("class.xml", xb, "XML", primary = a.classXml): a.classXml = not a.classXml
  ui.tip(xb, "Shows the class as XML, to edit it by hand. Apply makes it the class (Undo brings the last one back).")
  y += 34
  if a.classXml:
    a.drawClassXml(o, rect(x - 2, y, w + 4, props.y + props.h - y - 8))
    return
  let list = rect(props.x, y, props.w, props.y + props.h - y)
  if list.h <= 0: return
  ui.scrollArea("class.fields", list, a.classScroll)
  ui.pushClip(list)
  ui.scrollIntoView(a.classScroll)
  y = list.y + 4 - a.classScroll
  var shown = 0
  var gridDone: HashSet[string]
  let fields = if particle: o.eventRows else: o.fields
  # The headings open above this field, outermost first, and whether one is folded.
  var trail: seq[string]
  var foldedHere = false
  var heads = 0
  var toggle = ""   # Applied after the loop: a field being left still has to commit.
  var toggleAll = false   # Shift: everything under it goes the same way.
  let searching = a.classFieldFilter.strip.len > 0
  proc folded(path: string): bool =
    not searching and (if particle: "p:" else: "c:") & path in a.classFolded
  var eventOp: proc() = nil   # Applied after the loops, like toggle.
  proc heading(path, name: string, depth: int) =
    ## An element's fields under its name, indented by how deep it is. Events and
    ## their actions also get buttons, with words, right after the name.
    y += 4
    let ind = depth.float32 * 10
    let seg = path.split('/')
    let eventRow = particle and seg[0] == "Events" and seg.len <= 3
    let def = if eventRow and seg.len == 3: actionDef(seg[2].split('[')[0]) else: nil
    let label = if eventRow and seg.len == 2 and eventDef(seg[1]).label.len > 0: eventDef(seg[1]).label
                elif def != nil: def.label
                else: name
    let info = if not eventRow: ""
               elif seg.len == 2: eventDef(seg[1]).tip
               elif def != nil: def.tip & " (" & def.name & ")"
               else: ""
    # The row's buttons, left to right.
    var btns: seq[RowButton]
    if eventRow:
      proc addMenu(what: string): proc() =
        # Opened after the menus' update: this release would close it at once.
        result = proc() =
          a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, classAdd: what)
          a.ctxPending = true
      if seg.len == 1:
        btns.add RowButton(id: "add", icon: "plus16", text: "Add event", tip: "Add an event",
                           enabled: true, accent: true, run: addMenu("+"))
      else:
        let ev = seg[1]
        let en = o.node.eventOf(ev)
        let act = if seg.len == 3 and en != nil: en.actionByKey(seg[2]) else: nil
        if seg.len == 2:
          btns.add RowButton(id: "add", icon: "plus16", text: "Add action", tip: "Add an action to this event",
                             enabled: true, accent: true, run: addMenu(ev))
          btns.add RowButton(id: "del", icon: "close16", text: "Remove event",
                             tip: "Remove this event and its actions", enabled: true,
                             run: proc() = eventOp = proc() =
                               a.editParticleEvents(o, "Remove event " & ev, proc(n: XmlNode): int = n.removeEvent(ev)))
        elif act != nil:
          var at, count = 0
          for c in en:
            if c.kind == xnElement:
              if c == act: at = count
              inc count
          if count > 1:   # The only action of its event has nowhere to move.
            btns.add RowButton(id: "up", icon: "up16", text: "Earlier", tip: "Run it earlier", enabled: at > 0,
                               run: proc() = eventOp = proc() =
                                 a.editParticleEvents(o, "Move " & act.tag, proc(n: XmlNode): int = n.moveAction(ev, act, -1)))
            btns.add RowButton(id: "down", icon: "down16", text: "Later", tip: "Run it later",
                               enabled: at < count - 1,
                               run: proc() = eventOp = proc() =
                                 a.editParticleEvents(o, "Move " & act.tag, proc(n: XmlNode): int = n.moveAction(ev, act, 1)))
          btns.add RowButton(id: "del", icon: "close16", text: "Remove action", tip: "Remove this action",
                             enabled: true,
                             run: proc() = eventOp = proc() =
                               a.editParticleEvents(o, "Remove " & act.tag, proc(n: XmlNode): int = n.removeAction(ev, act)))
    const
      BtnGap = 6'f32
      LabelGap = 12'f32
      LineGap = 4'f32
    let lineH = if btns.len > 0: RowButtonH + 2 else: 20'f32   # The name's line.
    let fullX = x - 2 + ind
    let fullW = w + 4 - ind
    # The buttons follow the name, with their words. When they don't fit beside
    # it they go on lines of their own under it; only a panel too narrow for even
    # one button with its words gets them as icons, beside the name.
    var labelW = ui.textSize(label, FontSmall).x
    var withText = true
    var rects: seq[Rect]
    if btns.len > 0:
      let wrapX = fullX + 18
      var oneLine = 0'f32
      var widest = 0'f32
      for b in btns:
        oneLine += ui.rowButtonW(b, true) + BtnGap
        widest = max(widest, ui.rowButtonW(b, true))
      if wrapX + labelW + LabelGap + oneLine - BtnGap <= fullX + fullW:
        var bx = wrapX + labelW + LabelGap
        for b in btns:
          let bw = ui.rowButtonW(b, true)
          rects.add rect(bx, y + 1, bw, RowButtonH)
          bx += bw + BtnGap
      elif wrapX + widest <= fullX + fullW:
        var bx = wrapX
        var by = y + lineH + LineGap
        for b in btns:
          let bw = ui.rowButtonW(b, true)
          if bx > wrapX and bx + bw > fullX + fullW:
            bx = wrapX
            by += RowButtonH + LineGap
          rects.add rect(bx, by, bw, RowButtonH)
          bx += bw + BtnGap
      else:
        withText = false
        var iconsW = 0'f32
        for b in btns: iconsW += ui.rowButtonW(b, false) + BtnGap
        labelW = max(0'f32, min(labelW, fullW - 18 - LabelGap - iconsW))
        var bx = wrapX + labelW + LabelGap
        for b in btns:
          let bw = ui.rowButtonW(b, false)
          rects.add rect(bx, y + 1, bw, RowButtonH)
          bx += bw + BtnGap
    var rowH = lineH
    for r in rects: rowH = max(rowH, r.y + r.h + 1 - y)
    let hr = rect(fullX, y, fullW, rowH)
    let hid = "cfold." & path & "#" & $heads
    inc heads
    let focused = ui.tabStop(hid, hr)
    if y + rowH > list.y and y < list.y + list.h:
      var onBtn = false
      for r in rects:
        if ui.hover(r): onBtn = true
      let hov = ui.hover(hr) and not onBtn
      if hov: ui.rect(hr, colHover)
      ui.foldArrow(not folded(path), vec2(hr.x + 9, y + lineH / 2))
      let besideName = rects.len > 0 and rects[0].y == y + 1
      let lw = if besideName: labelW + 2 else: hr.w - 20
      ui.textIn(ui.ellipsize(label, lw, FontSmall), rect(hr.x + 18, y, lw, lineH), colAccent, FontSmall)
      ui.tip(hr, (if info.len > 0: info & " · " else: path.replace("/", " / ") & " · ") &
                 "Shift+click: everything under it too")
      if hov and ui.pressed() and not searching:
        ui.consumeClick()
        toggle = path
        toggleAll = ui.window.shiftDown
      for i, b in btns:
        if ui.rowButton(hid & "." & b.id, rects[i], b, withText): b.run()
    if focused:
      ui.cursorRing(hr)
      if ui.navActivate(hid) and not searching:
        toggle = path
        toggleAll = ui.window.shiftDown
    y += rowH + 2
  var openKey = ""   # Applied after the loops, like toggle.
  var openTrail: seq[string]
  if particle:
    const SpawnHead = "Spawned particles"
    var spawned: seq[tuple[key: string, depth: int]]
    for (key, depth) in a.spawnedClasses:
      if matchesFilter(a.classFieldFilter, key.classLabel & " lifetime fade spawned", ""):
        spawned.add (key, depth)
    if spawned.len > 0:
      heading(SpawnHead, &"{SpawnHead} ({spawned.len})", 0)
      shown += spawned.len
    if spawned.len > 0 and not folded(SpawnHead):
      # A table: one class a row, under its parent, its two times in columns.
      const
        ColW = 64'f32
        ColGap = 4'f32
        RowStep = 28'f32
        TagGap = 6'f32
      let fadeX = x + w - ColW
      let lifeX = fadeX - ColGap - ColW
      let nameEnd = lifeX - 6
      if y + 20 > list.y and y < list.y + list.h:
        ui.textIn("Particle", rect(x + 4, y, nameEnd - x, 20), colTextDim, FontSmall)
        ui.textIn("Lasts (s)", rect(lifeX, y, ColW, 20), colTextDim, FontSmall)
        ui.textIn("Fades (s)", rect(fadeX, y, ColW, 20), colTextDim, FontSmall)
        ui.tip(rect(lifeX, y, ColW, 20), "How long each one lives. An emitter keeps emitting for that long.")
        ui.tip(rect(fadeX, y, ColW, 20), "How long it takes to fade once Lasts has run out, on top of Lasts.")
        ui.rect(rect(x, y + 20, w, 1), colBorder)
      y += 24
      var route: seq[string]   # The rows above this one that lead to it.
      for row in spawned:
        let key = row.key
        let depth = row.depth
        route.setLen(min(route.len, depth))
        let co = a.classes[key]
        let hidden = co.node.xpath("Appearance/Invisible").str.strip == "true"
        let cid = "class.spawn." & key
        var life: seq[ObjectField]
        var fades: seq[ObjectField]
        for fld in co.fields:
          if fld.path == "Options/Lifetime": life.add fld
          elif fld.path.startsWith("Events/Lifetime/") and fld.path.endsWith("/TimeToDie"): fades.add fld
        let ind = depth.float32 * 14
        let nr = rect(x + ind, y, nameEnd - x - ind, 26)
        let focused = ui.tabStop(cid, nr)
        if y + 26 > list.y and y < list.y + list.h:
          let hov = ui.hover(nr)
          if hov: ui.rect(nr, colHover)
          if depth > 0:   # Hooks it onto the row of what spawns it.
            ui.rect(rect(nr.x - 8, y - 2, 1, 15), colTextDim)
            ui.rect(rect(nr.x - 8, y + 13, 6, 1), colTextDim)
          let tag = if hidden: "emitter" else: ""
          let tagW = if hidden: ui.textSize(tag, FontSmall).x + TagGap else: 0
          let room = nr.w - 8 - tagW
          let shownName = ui.ellipsize(key.classLabel, room, FontSmall)
          ui.textIn(shownName, rect(nr.x + 4, y, room, 26), if hov: colAccent else: colText, FontSmall)
          if hidden:
            ui.textIn(tag, rect(nr.x + 4 + ui.textSize(shownName, FontSmall).x + TagGap, y, tagW, 26),
                      colTextDim, FontSmall)
          ui.tip(nr, key.classLabel & (if hidden: " draws nothing itself, it only emits. " else: " is what you see. ") &
                     "Click to open all of its fields.")
          if hov and ui.pressed():
            ui.consumeClick()
            openKey = key
            openTrail = a.classTrail & a.className & route
        if focused:
          ui.cursorRing(nr)
          if ui.navActivate(cid):
            openKey = key
            openTrail = a.classTrail & a.className & route
        route.add key
        proc timeCell(fld: ObjectField, cx: float32, tip: string) =
          let cr = rect(cx, y, ColW, 26)
          discard a.typedField("cspawn." & key & "." & fld.path & "@" & fld.attr, cr, @[co], fld, @[fld.value])
          ui.tip(cr, tip)
        proc noCell(cx: float32, tip: string) =
          let cr = rect(cx, y, ColW, 26)
          ui.textIn("none", rect(cx + 6, y, ColW - 6, 26), colTextDim, FontSmall)
          ui.tip(cr, tip)
        if life.len > 0:
          timeCell(life[0], lifeX, (if hidden: "Seconds it keeps emitting." else: "Seconds each one lives.") &
                                   " 0: it doesn't run out by itself.")
        else: noCell(lifeX, "This class has no Lifetime.")
        let fadeTip = "Seconds it takes to fade once Lasts has run out, on top of Lasts."
        if fades.len > 0: timeCell(fades[0], fadeX, fadeTip)
        else: noCell(fadeX, "This class has no Fade out action on its Lifetime event. Open it to add one.")
        y += RowStep
        for i in 1 .. fades.high:   # A few classes fade twice.
          ui.textIn("Fade " & $(i + 1), rect(lifeX, y, ColW, 26), colTextDim, FontSmall)
          timeCell(fades[i], fadeX, fadeTip)
          y += RowStep
      y += 6
  for fld in fields:
    let ft = fieldType(o.tag, fld.path, fld.attr)
    let cut = fld.path.rfind('/')
    let parent = if cut < 0: "" else: fld.path[0 ..< cut]
    if particle and fld.attr.len == 0 and isOtherFlag(fld.path): continue   # In its group's Other.
    let flagged = particle and ft.kind == fkToggle
    if flagged:
      # Every toggle of a group goes in one grid, where the first of them is.
      if parent in gridDone: continue
      gridDone.incl parent
      if not flagGroup(parent).anyIt(matchesFilter(a.classFieldFilter,
                                                   parent & " " & it.name & " " & it.label & " " & it.tip, "")) and
         not matchesFilter(a.classFieldFilter, parent & " other", ""):
        continue
    elif not matchesFilter(a.classFieldFilter, fld.path, fld.value): continue
    inc shown
    let key = fld.path & "@" & fld.attr
    let id = "cprop." & key
    let leaf = if fld.label.len > 0: fld.label
               else: (if cut < 0: fld.path else: fld.path[cut + 1 .. ^1]) &
                     (if fld.attr.len > 0: " ." & fld.attr else: "")
    let segs = if parent.len > 0: parent.split('/') else: @[]
    if segs != trail:
      # Every level gets a heading, so one click folds all of it, even a level
      # with no fields of its own. Back from a child, the parent's is repeated.
      var common = 0
      while common < min(segs.len, trail.len) and segs[common] == trail[common]: inc common
      let back = common == segs.len
      foldedHere = false
      for d in 0 ..< segs.len:
        let path = segs[0 .. d].join("/")
        if not foldedHere and (d >= common or (back and d == segs.high and not folded(path))):
          heading(path, segs[d], d)
        if folded(path): foldedHere = true
      trail = segs
    if foldedHere or fld.path.endsWith("/" & NoFieldsRow): continue
    let indent = segs.len.float32 * 10
    if flagged:
      if parent == "Properties":
        let note = "Memory per particle; over 256 bytes, Oni refuses it."
        ui.textIn(ui.ellipsize(note, w - indent, FontSmall), rect(x + indent, y, w - indent, 20), colTextDim, FontSmall)
        ui.tip(rect(x + indent, y, w - indent, 20), note)
        y += 22
      a.drawFlagGroup(o, parent, fields, list, x + indent, y, w - indent)
      continue
    let fieldPath = fld.path
    proc fieldLabel(lr: Rect) =
      ui.textIn(ui.ellipsize(leaf, lr.w - 6, FontSmall), lr, colTextDim, FontSmall)
      ui.tip(lr, fieldPath)
    if ft.kind == fkFlags:
      # Each emitter has its own; the label heads the grid.
      let (bits, rest) = splitFlags(fld.value, ft.flags)
      let keyOther = key & "#other"
      if ui.focusId != id & ".other": a.classText[keyOther] = rest
      fieldLabel(rect(x + indent, y, w - indent, 22))
      y += 22
      let (toggled, committed) = a.flagGrid(id, list, x + indent, y, w - indent, ft.flags,
        ft.flags.mapIt((bits and it.bit) != 0), a.classText[keyOther],
        "Bits without a toggle, as numbers (decimal or 0x). With any, the value is stored as one number.")
      if toggled >= 0:
        let (_, v) = joinFlags(bits xor ft.flags[toggled].bit, rest, ft.flags)
        a.commitField(o, fld, v)
      if committed:
        let (ok, v) = joinFlags(bits, a.classText[keyOther], ft.flags)
        if ok: a.commitField(o, fld, v)
        else: a.say(v & " isn't a number or a flag of this field (Build would fail)", true)
      continue
    if key notin a.classText or ui.focusId != id: a.classText[key] = fld.value
    let wide = ft.kind == fkColor
    let kw = w * (if wide: 0.24 else: 0.42)
    let side = if ft.kind in {fkSound, fkTexture}: 30'f32 else: 0   # Its button, right of the field.
    let fr = rect(x + kw, y, a.fieldBoxW(o, fld, w - kw - side, @[fld.value]), 26)
    let lr = rect(x + indent, y, kw - indent, 26)
    if ft.kind == fkColor:
      if y + 26 <= list.y or y >= list.y + list.h:
        discard ui.tabStop(id, fr, edit = true)
      else:
        fieldLabel(lr)
        a.drawColorRow(o, fld, key, id, fr, x)
    elif a.typedField(id, fr, @[o], fld, @[fld.value]):
      let lk = rowLockKey(@[o], fld)
      if lk.len > 0: a.lockLabel(id, lk, leaf, lr, fieldPath)
      else: fieldLabel(lr)
    elif y + 26 <= list.y or y >= list.y + list.h:
      discard ui.tabStop(id, fr, edit = true)  # Out of sight: Tab still gets there.
    else:
      fieldLabel(lr)
      a.dropField(id, fr, x, a.classText[key], o, fld, a.pickOne(o, fld), x + w)
      let ev = ui.textField(id, fr, a.classText[key])
      if eeCommitted in ev: a.commitField(o, fld, a.classText[key])
      let br = rect(fr.x + fr.w + 4, y, 26, 26)
      if ft.kind == fkSound:
        let on = soundPlaying(fld.value)
        if ui.iconButton(id & ".play", br, if on: "stop16" else: "play16",
                         if on: "Stop the preview" else: "Listen to this sound", fld.value.len > 0 or on):
          a.previewClassSound(fld.value, ft.impulse)
      elif ft.kind == fkTexture:
        if ui.textButton(id & ".pick", br, "..."):
          ui.focusId = id
          ui.focusFresh = true
        ui.tip(br, "Pick from the list of textures")
      if ft.kind == fkSound and fld.value.strip.startsWith(RecordingPrefix):
        y += 30
        a.recordingPitchRow(id, x, y, kw, w, o, fld, ft.impulse)
        y -= 30   # The field's own row is added below.
    y += 30
  if openKey.len > 0:
    a.className = openKey
    a.classTrail = openTrail
  if eventOp != nil: eventOp()
  if toggle.len > 0:
    let k = (if particle: "p:" else: "c:") & toggle
    let opening = k in a.classFolded
    if opening: a.classFolded.excl k else: a.classFolded.incl k
    if toggleAll:
      let under = k & "/"
      if opening:
        # Other classes can have levels this one doesn't: those open as well.
        for f in a.classFolded.toSeq:
          if f.startsWith(under): a.classFolded.excl f
      else:
        let kind = k[0 .. 1]
        for fld in fields:
          var cut = fld.path.rfind('/')
          while cut >= 0:
            let level = kind & fld.path[0 ..< cut]
            if level.startsWith(under): a.classFolded.incl level
            cut = fld.path.rfind('/', last = cut - 1)
  if shown == 0: ui.textIn("No field matches", rect(x, list.y + 8, w, 22), colTextDim, FontSmall)
  let contentH = y + a.classScroll - list.y
  if ui.hover(list) and not ui.scrollConsumed:
    a.classScroll += ui.wheelNotches * RowH * 3
  a.classScroll = clamp(a.classScroll, 0, max(0, contentH - list.h + 20))
  ui.popClip()
  ui.scrollbar("class.fields", list, a.classScroll, contentH + 20)

proc readParticles(a: App) =
  let app = a
  a.loadParticles(proc() =
    app.particleClasses = particleNames()
    app.say &"Read {app.particleClasses.len} particle classes from level 0")

proc openClassOf(a: App, o: LevelObject) =
  ## A character's or Particle object's class opens, on its side.
  a.classFor = o
  let cn = o.node.xpath("OSD/Class").str.strip
  if o.tag == "PART":
    if a.particleClasses.len == 0 and hasParticleCache(): a.particleClasses = particleNames()
    let key = ParticlePrefix & cn.toLowerAscii
    if key in a.particleClasses or
       (a.proj != nil and cn.len > 0 and fileExists(a.proj.particlePath(cn))):
      if not a.classParticles: a.classOther = a.className
      a.classParticles = true
      a.className = key
  else:
    if a.classList.len == 0 and hasClassCache(): a.classList = classNames()
    if cn in a.classList:
      if a.classParticles: a.classOther = a.className
      a.classParticles = false
      a.className = cn

proc showClassOf(a: App, o: LevelObject) =
  ## Properties' Edit class: o's class, even with the Classes tab locked
  ## (asking for it unlocks the tab).
  a.classLock = false
  a.classLockFollow = nil
  a.openClassOf(o)

proc classFollows(a: App) =
  ## The selected character or Particle object's class opens. While the tab
  ## is locked, the last one that would have opened is kept for when it's
  ## unlocked, so it then shows what the selection would have shown.
  let sel = a.selection
  if a.classLock:
    if sel.len == 1 and sel[0].tag in ["CHAR", "PART"]: a.classLockFollow = sel[0]
    return
  if a.classLockFollow != nil:
    let o = a.classLockFollow
    a.classLockFollow = nil
    if o in a.objects and not (sel.len == 1 and sel[0].tag in ["CHAR", "PART"]): a.openClassOf(o)
  if sel.len == 1 and sel[0].tag in ["CHAR", "PART"] and a.classFor != sel[0]: a.openClassOf(sel[0])

proc drawClassesPage(a: App, whole: Rect) =
  ## Character and particle classes: the open one's fields above, every class below.
  let ui = a.ui
  const SideH = 32'f32
  for (i, side) in [(0, "Characters"), (1, "Particles")]:
    let b = rect(whole.x + 8 + i.float32 * 104, whole.y + 3, 100, 26)
    if ui.textButton("class.side." & side, b, side, primary = a.classParticles == (i == 1)) and
       a.classParticles != (i == 1):
      swap(a.className, a.classOther)
      a.classParticles = i == 1
      a.classCursor = 0
      a.classListScroll = 0
  let particles = a.classParticles
  let r = rect(whole.x, whole.y + SideH, whole.w, whole.h - SideH)
  if r.h <= 0: return
  if particles:
    if not hasParticleCache():
      # Level 0's particles are extracted once, as for the realtime preview.
      if not a.particleAutoBuild and a.proj != nil: a.readParticles()
      if a.loading("particles"):
        a.loadingBar(r, "particles")
      else:
        let br = rect(r.x + (r.w - 260) / 2, r.y + r.h / 2 - 13, 260, 26)
        if ui.textButton("class.readParticles", br, "Read the particle classes from level 0", primary = true):
          a.readParticles()
      return
    if a.particleClasses.len == 0: a.particleClasses = particleNames()
  elif not hasClassCache():
    # Level 0's classes are extracted once, unasked, the first time this shows.
    if not a.classAutoBuild and a.proj != nil: a.readClasses()
    if a.loading("classes"):
      a.loadingBar(r, "classes")
    else:
      let br = rect(r.x + (r.w - 260) / 2, r.y + r.h / 2 - 13, 260, 26)
      if ui.textButton("class.read", br, "Read the character classes from level 0", primary = true):
        a.readClasses()
    return
  if not particles and a.classList.len == 0: a.classList = classNames()
  let names = if particles: a.particleClasses else: a.classList
  if a.entityBrowserH <= 0: a.entityBrowserH = 210
  a.entityBrowserH = clamp(a.entityBrowserH, 90, max(90, r.h - 120))
  const TitleH = 26'f32
  let browserH = if a.classListFolded: TitleH else: a.entityBrowserH
  let props = rect(r.x, r.y, r.w, r.h - browserH - 6)
  let o = a.openClass(a.className)
  ui.pushClip(props)
  if o == nil:
    ui.textIn(if a.className.len == 0:
                (if particles: "Pick a class below, or select a Particle object"
                 else: "Pick a class below, or select a character")
              else: "Level 0 has no class " & a.className.classLabel, props, colTextDim, h = CenterAlign)
  else:
    a.drawClassFields(o, props)
  ui.popClip()

  if not a.classListFolded:
    let (dragging, my) = a.divider("class.browser", rect(r.x, r.y + r.h - browserH - 6, r.w, 6), false)
    if dragging: a.entityBrowserH = r.y + r.h - my - 3
  let br = rect(r.x, r.y + r.h - browserH, r.w, browserH)
  if ui.foldTitle("class.listTitle", rect(br.x, br.y, br.w, TitleH),
                  (if particles: "Particle classes" else: "Character classes") & " · click one to edit it",
                  not a.classListFolded):
    a.classListFolded = not a.classListFolded
  if a.classListFolded: return
  discard ui.textField("class.filter", rect(br.x + 8, br.y + 32, br.w - 16, 26), a.classFilter, "Search classes...")
  let list = rect(br.x, br.y + 64, br.w, br.h - 64)
  var used: CountTable[string]
  for ob in a.objects:
    if particles and ob.tag == "PART": used.inc ParticlePrefix & ob.node.xpath("OSD/Class").str.strip.toLowerAscii
    elif not particles and ob.tag == "CHAR": used.inc ob.node.xpath("OSD/Class").str.strip
  let edited = a.editedClasses
  # The level's classes first.
  var rows: seq[string]
  for first in [true, false]:
    for n in names:
      if (used[n] > 0) == first and matchesFilter(a.classFilter, n.classLabel, ""): rows.add n
  const ClassRowH = 24'f32
  let contentH = rows.len.float32 * ClassRowH + 8
  if ui.hover(list) and not ui.scrollConsumed:
    a.classListScroll += ui.wheelNotches * 26 * 3
    if ui.wheelNotches != 0: ui.scrollConsumed = true
  ui.scrollArea("class.list", list, a.classListScroll)
  ui.pushClip(list)
  ui.scrollIntoView(a.classListScroll)
  a.classListScroll = clamp(a.classListScroll, 0, max(0, contentH - list.h))
  let listFocused = ui.tabStop("class.list", list)
  var nav: seq[Rect]
  let inList = ui.mouse.inside(list)
  var y = list.y + 2 - a.classListScroll
  for k, n in rows:
    let rr = rect(list.x + 4, y, list.w - 8, ClassRowH - 2)
    nav.add rr
    if rr.y + rr.h > list.y and rr.y < list.y + list.h:
      let hov = ui.hover(rr) and inList
      ui.rect(rr, if n == a.className: colAccentDim elif hov: colHover else: colPanelRaised)
      var note = ""
      if n in edited: note = "edited"
      if used[n] > 0: note.add (if note.len > 0: " · " else: "") & $used[n] & "× in level"
      let nw = if note.len > 0: ui.textSize(note, FontSmall).x + 12 else: 0'f32
      ui.textIn(ui.ellipsize(n.classLabel, rr.w - nw - 14, FontSmall), rect(rr.x + 8, rr.y, rr.w - nw - 8, rr.h),
                colText, FontSmall)
      if note.len > 0:
        ui.textIn(note, rect(rr.x + rr.w - nw, rr.y, nw - 6, rr.h),
                  if n in edited: colAccent else: colTextDim, FontSmall)
      if hov and ui.pressed():
        ui.consumeClick()
        a.classCursor = k
        a.className = n
    y += ClassRowH
  if rows.len == 0: ui.textIn("No class matches", rect(list.x + 12, list.y + 4, list.w - 24, 22), colTextDim, FontSmall)
  discard ui.listNav("class.list", list, nav, a.classCursor)
  if listFocused and a.classCursor in 0 ..< nav.len:
    ui.cursorRing(nav[a.classCursor])
    if ui.navActivate("class.list"): a.className = rows[a.classCursor]
  ui.popClip()
  ui.scrollbar("class.list", list, a.classListScroll, contentH)

# --- inspector: face -----------------------------------------------------------------------

proc applyToFaces(a: App, label: string, fn: proc(fi: int)) =
  let faces = a.selectedFaceSet
  if faces.len == 0 or a.geo == nil: return
  let before = a.geo.clone
  for fi in faces: fn(fi)
  a.geo.bump()
  a.push geoCmd(label, before, a.geo)

proc faceKey(a: App, faces: HashSet[int]): seq[int] =
  result = faces.toSeq
  result.sort

proc faceEdit(a: App, label: string, fn: proc(fi: int)) =
  ## A live edit from a Face tab field. Repeats of the same edit on the same
  ## faces (wheel steps, typing) merge into one undo step.
  let faces = a.selectedFaceSet
  if faces.len == 0 or a.geo == nil: return
  let key = a.faceKey(faces)
  let u = a.faceUndo
  let merge = u.label == label and u.geo == a.geo and u.version == a.geo.version and
              u.faces == key and u.depth == a.undoStack.len and a.undoStack.len > 0 and
              a.cleanAt != a.undoStack.len and a.redoStack.len == 0 and
              a.undoStack[^1].geoBefore != nil
  let before = if merge: nil else: a.geo.clone
  for fi in key: fn(fi)
  a.geo.bump()
  if merge: a.amendLast()
  else: a.push geoCmd(label, before, a.geo)
  a.faceUndo = (label, a.geo, a.geo.version, a.undoStack.len, key)

include uvedit

var planeFaces: seq[int]
var planeFacesFor: tuple[geo: Geometry, version: int, first: int, faces: seq[int]]

proc drawFaceProps(a: App, x, y0, w: float32): float32 =
  ## Properties for selected faces (or pieces): texture mapping, flags, script
  ## id, shade and tint. Returns where the rows end.
  let ui = a.ui
  let faces = a.selectedFaceSet
  var y = y0
  # Shows the face clicked last, or else any selected one.
  var first = a.lastFace
  if first notin faces:
    for fi in faces:
      first = fi
      break
  let f0 = a.geo.faces[first]
  a.loadThumbnails()
  let size = a.texSizeText(f0.texture)
  a.propText("Selected", &"{faces.len} face(s)", x, y, w)
  # The texture's name is a link: the Texture Browser scrolls to it.
  block:
    let vr = a.propName("Texture", x, y, w)
    let name = ui.ellipsize(f0.texture, vr.w - 4, FontSmall)
    let nw = ui.textSize(name, FontSmall).x
    let lr = rect(vr.x, vr.y, min(nw + 2, vr.w), vr.h)
    let hov = ui.hover(lr)
    ui.textIn(name, vr, (if hov: colText else: colAccent), FontSmall)
    if hov: ui.rect(rect(vr.x, vr.y + vr.h / 2 + 7, nw, 1), colText)
    if size.len > 0 and nw + 8 < vr.w:
      ui.textIn(ui.ellipsize("· " & size, vr.w - nw - 8, FontSmall),
                rect(vr.x + nw + 6, vr.y, vr.w - nw - 6, vr.h), colTextDim, FontSmall)
    ui.tip(lr, f0.texture & ": click to show it in the Texture Browser")
    if hov and ui.pressed():
      ui.consumeClick()
      a.texReveal = f0.texture
      a.showPanel(pkTextureBrowser)
    y += 30
  let key = a.faceKey(faces)
  # The texture pixels the face covers with its mapping (the size a custom
  # texture needs to fit it 1:1), and with several faces selected the same
  # over those on its plane that touch it, in its mapping.
  block:
    proc px(v: float): string =
      if abs(v - round(v)) < 0.05: $int(round(v)) else: &"{v:.1f}"
    proc aspect(pw, ph: float): string =
      ## Width to height: whole terms (3:1, 9:4) while they stay small, else
      ## one side as 1 (2.34:1, 1:1.5).
      if pw <= 0 or ph <= 0: return ""
      let (iw, ih) = (round(pw), round(ph))
      if abs(pw - iw) < 0.05 and abs(ph - ih) < 0.05 and iw >= 1 and ih >= 1:
        let g = gcd(iw.int, ih.int)
        if iw.int div g <= 16 and ih.int div g <= 16: return $(iw.int div g) & ":" & $(ih.int div g)
      proc dec(v: float): string = (&"{v:.2f}").strip(leading = false, chars = {'0'}).strip(leading = false, chars = {'.'})
      if pw >= ph: dec(pw / ph) & ":1" else: "1:" & dec(ph / pw)
    proc spanText(span: array[2, float]): string =
      if f0.texture in a.texSizes:
        let (tw, th) = a.texSizes[f0.texture]
        let (pw, ph) = (span[0] * tw.float, span[1] * th.float)
        let r = aspect(pw, ph)
        px(pw) & " × " & px(ph) & " px" & (if r.len > 0: " · " & r else: "")
      else:
        &"{span[0]:.3g} × {span[1]:.3g} repeats"
    let (ok, span) = a.geo.uvSpan([first], first)
    if ok:
      a.propText("Pixels", spanText(span), x, y, w,
                 "The texture pixels this face covers (width × height) and their aspect ratio, with its " &
                 "mapping: a texture this size fits it once, at the same scale")
    if faces.len > 1:
      if planeFacesFor.geo != a.geo or planeFacesFor.version != a.geo.version or
         planeFacesFor.first != first or planeFacesFor.faces != key:
        planeFaces = a.geo.touchingOnPlane(first, key)
        planeFacesFor = (a.geo, a.geo.version, first, key)
      if planeFaces.len > 1:
        let (pok, pspan) = a.geo.uvSpan(planeFaces, first)
        if pok:
          a.propText("Plane pixels", spanText(pspan) & &" · {planeFaces.len} faces", x, y, w,
                     "The same pixels and aspect ratio over the selected faces on this face's plane that touch it " &
                     &"({planeFaces.len} with it), measured with this face's mapping and texture size")
  a.drawUvEditor(x, y, w, faces, first)
  # Texture mapping, absolute and live: shown for the first face, an edit
  # sets that one value on every selected face.
  if a.texFramesFor.geo != a.geo or a.texFramesFor.version != a.geo.version or
     a.texFramesFor.faces != key:
    a.texFrames.clear()
    for fi in key: a.texFrames[fi] = a.geo.texFrame(fi, a.density(a.geo.faces[fi].texture))
    a.texFramesFor = (a.geo, a.geo.version, key)
  var shown = TexFrame(scale: [1.0, 1.0])
  if a.texFrames[first].ok: shown = a.texFrames[first]
  else:
    for fi in key:
      if a.texFrames[fi].ok:
        shown = a.texFrames[fi]
        break
  let names = ["Shift U", "Shift V", "Scale U", "Scale V", "Rotation°"]
  let tips = ["Offset along U, in texture repeats (0–1 wraps around)",
              "Offset along V, in texture repeats (0–1 wraps around)",
              "Texture size along U: 1 = World align's, 2 = twice as big, negative = flipped",
              "Texture size along V: 1 = World align's, 2 = twice as big, negative = flipped",
              "Texture rotation in degrees"]
  # One row per pair: Shift U/V, Scale U/V, then Rotation.
  var vr: Rect
  for i in 0 .. 4:
    case i
    of 0: vr = a.lockName("face.uv.shift", FaceShiftLock, "Shift", x, y, w,
                          "Offset in texture repeats (U, V). Arrows move textures, " &
                          "PgUp/PgDn rotate (Shift coarse, Ctrl fine).")
    of 2: vr = a.lockName("face.uv.scale", FaceScaleLock, "Scale", x, y, w,
                          "Texture size (U, V): 1 = World align's, 2 = twice as big, " &
                          "negative = flipped. Locked, the UV view's grid lines scale both ways too.")
    of 4: vr = a.propName("Rotation", x, y, w, "Texture rotation in degrees")
    else: discard
    let pw = if i == 4: vr.w else: (vr.w - 2) / 2
    let fr = rect(vr.x + (if i < 4: (i mod 2).float32 * (pw + 2) else: 0), y, pw, 26)
    ui.tip(fr, tips[i])
    var v = case i
      of 0, 1: shown.shift[i]
      of 2, 3: shown.scale[i - 2]
      else: shown.rot
    let (step, decimals) = if i < 2: (0.0625, 4) elif i < 4: (0.25, 4) else: (15.0, 2)
    # Ratio locked, a value is taken when it's done (Enter, a step), not on
    # every keystroke: "0" on the way to "0.5" would lose the ratio.
    let locked = i < 4 and a.ratioLocked(if i < 2: FaceShiftLock else: FaceScaleLock)
    if ui.numberField("face.uv." & $i, fr, v, step, -1000, 1000, decimals,
                      axis = (if i < 4: i mod 2 else: -1), live = not locked):
      if not (i in 2 .. 3 and abs(v) < 1e-4):  # No zero scale.
        let app = a
        let (val, idx) = (v, i)
        a.faceEdit(names[i], proc(fi: int) =
          let old = app.texFrames.getOrDefault(fi)
          if not old.ok: return
          var t = old
          case idx
          of 0, 1:
            if locked:
              let k = keepRatio([old.shift[0].float, old.shift[1].float], idx, val, -1000, 1000)
              t.shift = [typeof(t.shift[0])(k[0]), typeof(t.shift[0])(k[1])]
            else: t.shift[idx] = val
          of 2, 3:
            if locked:
              let k = keepRatio([old.scale[0].float, old.scale[1].float], idx - 2, val, -1000, 1000)
              if abs(k[0]) < 1e-4 or abs(k[1]) < 1e-4: return   # No zero scale.
              t.scale = [typeof(t.scale[0])(k[0]), typeof(t.scale[0])(k[1])]
            else: t.scale[idx - 2] = val
          else: t.rot = val
          app.texFrames[fi] = app.geo.setTexFrame(fi, old, t))
        a.texFramesFor.version = a.geo.version
    if i mod 2 == 1 or i == 4: y += 30
  # Script id and shade.
  let sr = a.propName("Script id", x, y, w, "For env_show and friends; 0 = none")
  var sid = f0.scriptId.float
  if ui.numberField("face.script", sr, sid, 1, int32.low.float, int32.high.float, live = true):
    let app = a
    let n = int32(sid)
    a.faceEdit("Script id", proc(fi: int) = app.geo.faces[fi].scriptId = n)
  y += 30
  var uniq: seq[string]
  for fi in key:
    let cs = a.geo.faces[fi].colors
    if cs.len == 0: continue
    let t = fmtRgb([cs[0][0].int, cs[0][1].int, cs[0][2].int])
    if t notin uniq and uniq.len < 32: uniq.add t
  var text = if uniq.len == 1: uniq[0] else: ""
  let shadeR = a.propName("Shade", x, y, w, "Baked light color of the whole face, every corner (0–255)")
  let app = a
  let target = ColorTarget(
    live: proc(c: RGB) =
      app.faceEdit("Shade", proc(fi: int) =
        for col in app.geo.faces[fi].colors.mitems:
          for ch in 0 .. 2: col[ch] = uint8(clamp(c[ch], 0, 255))),
    done: proc(changed: bool) = discard)
  let ev = ui.colorField("face.shade", shadeR, text, target, if uniq.len > 1: uniq.join(";") else: "")
  if eeCommitted in ev:
    let (ok, c) = parseColor(text)
    if ok:
      let ch = colorComponent
      a.faceEdit("Shade " & ["red", "green", "blue"][max(0, ch)], proc(fi: int) =
        for col in app.geo.faces[fi].colors.mitems:
          for k in 0 .. 2:
            if ch < 0 or ch == k: col[k] = uint8(clamp(c[k], 0, 255)))
  y += 30
  # Tint: the surface's own color, multiplied into whatever light it gets.
  var tints: seq[string]
  for fi in key:
    let t = a.geo.faces[fi].tint
    let s = fmtRgb([t[0].int, t[1].int, t[2].int])
    if s notin tints and tints.len < 32: tints.add s
  var tintText = if tints.len == 1: tints[0] else: ""
  let tintR = a.propName("Tint", x, y, w, "The surface's color: the light its corners get (lights, " &
    "ambient, shade, animations) is multiplied by it, in the views and the game. 255 255 255 = none.")
  proc setTint(fi: int, c: RGB, ch: int) =
    var t = app.geo.faces[fi].tint
    for k in 0 .. 2:
      if ch < 0 or ch == k: t[k] = uint8(clamp(c[k], 0, 255))
    app.geo.faces[fi].tint = t
  let tintTarget = ColorTarget(
    live: proc(c: RGB) = app.faceEdit("Tint", proc(fi: int) = setTint(fi, c, -1)),
    done: proc(changed: bool) = discard)
  let tev = ui.colorField("face.tint", tintR, tintText, tintTarget, if tints.len > 1: tints.join(";") else: "")
  if eeCommitted in tev:
    let (ok, c) = parseColor(tintText)
    if ok:
      let ch = colorComponent
      a.faceEdit("Tint " & ["red", "green", "blue"][max(0, ch)], proc(fi: int) = setTint(fi, c, ch))
  y += 30
  # Unlit: the whole face's unlit factor, on top of its corners' own (unlitAt).
  var unlit = f0.light.unlit.float
  var unlitMixed = false
  for fi in key:
    if a.geo.faces[fi].light.unlit.float != unlit: unlitMixed = true
  let ur = a.propName("Unlit", x, y, w, "How far the face ignores its light: 0 = lit by its corners' " &
    "colors, 1 = at full brightness, keeping their hue (255 0 0 stays 255 0 0, gray and black go white). " &
    "Adds to each corner's own Unlit factor (0.5 and 0.5 make 0.75). In the views and the game.")
  if ui.numberField("face.unlit", ur, unlit, 0.05, 0, 1, decimals = 2, live = true, mixed = unlitMixed):
    let v = unlit.float32
    a.faceEdit("Unlit", proc(fi: int) = app.geo.faces[fi].light.unlit = v)
  y += 30
  # Smooth light: the bake bends the light of smoothed neighbours together (lighting.nim smoothNormals).
  var nSmooth = 0
  for fi in key:
    if a.geo.faces[fi].light.smooth > 0: inc nSmooth
  var smooth = nSmooth == key.len
  let smr = a.propName("Smooth light", x, y, w, "On: the bake lights the face as if the surface were " &
    "curved, together with the smoothed faces it meets at up to Smooth angle: a cylinder or a curved wall " &
    "made of flat faces gets one even sweep of light instead of a band per face. Like Blender's smooth " &
    "shading and Quake's _phong. Shadows still fall as the flat faces cast them.")
  if ui.checkbox("face.smooth", vec2(smr.x, y + 2), "", smooth, mixed = nSmooth > 0 and nSmooth < key.len):
    let on = smooth
    a.applyToFaces(if on: "Smooth light on" else: "Smooth light off", proc(fi: int) =
      app.geo.faces[fi].light.smooth = if on: (if app.geo.faces[fi].light.smooth > 0: app.geo.faces[fi].light.smooth
                                               else: DefaultSmoothAngle)
                                       else: 0)
  y += 30
  if nSmooth > 0:
    var angle = DefaultSmoothAngle.float
    var angleMixed = false
    var seen = false
    for fi in key:
      let s = a.geo.faces[fi].light.smooth
      if s <= 0: continue
      if not seen:
        angle = s.float
        seen = true
      elif s.float != angle: angleMixed = true
    let sar = a.propName("Smooth angle", x, y, w, "Degrees: smoothed faces meeting at up to this angle " &
      "share their light; sharper edges stay sharp (a box's 90° corners stay crisp at the default 89). " &
      "Two faces use the smaller of their two angles.")
    if ui.numberField("face.smoothAngle", sar, angle, 1, 1, 180, decimals = 0, live = true, mixed = angleMixed):
      let v = angle.float32
      a.faceEdit("Smooth angle", proc(fi: int) =
        if app.geo.faces[fi].light.smooth > 0: app.geo.faces[fi].light.smooth = v)
    y += 30
  # Emissive: the bake lights the face's surroundings from its corners (lighting.nim).
  var nEmit = 0
  for fi in key:
    if a.geo.faces[fi].light.emissive: inc nEmit
  var emissive = nEmit == key.len
  let er = a.propName("Emissive", x, y, w, "On: the face gives light, like a lamp panel or a screen. " &
    "Bake light puts a light just in front of each of its corners (behind too when Two-sided), with " &
    "shadows, which lights everything around it but not the face itself: set Unlit to make it look bright.")
  if ui.checkbox("face.emissive", vec2(er.x, y + 2), "", emissive, mixed = nEmit > 0 and nEmit < key.len):
    let on = emissive
    a.applyToFaces(if on: "Emissive on" else: "Emissive off", proc(fi: int) =
      var l = app.geo.faces[fi].light
      l.emissive = on
      if on and l.emitColor == [0'u8, 0, 0]: l.emitColor = [255'u8, 255, 255]
      if on and l.emitRadius <= 0: l.emitRadius = DefaultEmitRadius
      app.geo.faces[fi].light = l)
  y += 30
  if nEmit > 0:
    var emits: seq[string]
    for fi in key:
      let c = a.geo.faces[fi].light.emitColor
      let s = fmtRgb([c[0].int, c[1].int, c[2].int])
      if s notin emits and emits.len < 32: emits.add s
    var emitText = if emits.len == 1: emits[0] else: ""
    let ecR = a.propName("Emissive color", x, y, w, "The light the face gives (0–255), shared out among " &
      "its corners: a small face lights its surroundings about as one light of this color would.")
    proc setEmit(fi: int, c: RGB, ch: int) =
      for k in 0 .. 2:
        if ch < 0 or ch == k: app.geo.faces[fi].light.emitColor[k] = uint8(clamp(c[k], 0, 255))
    let ecTarget = ColorTarget(
      live: proc(c: RGB) = app.faceEdit("Emissive color", proc(fi: int) = setEmit(fi, c, -1)),
      done: proc(changed: bool) = discard)
    let eev = ui.colorField("face.emitColor", ecR, emitText, ecTarget,
                            if emits.len > 1: emits.join(";") else: "")
    if eeCommitted in eev:
      let (ok, c) = parseColor(emitText)
      if ok:
        let ch = colorComponent
        a.faceEdit("Emissive " & ["red", "green", "blue"][max(0, ch)], proc(fi: int) = setEmit(fi, c, ch))
    y += 30
    var radius = f0.light.emitRadius.float
    var radiusMixed = false
    for fi in key:
      if a.geo.faces[fi].light.emitRadius.float != radius: radiusMixed = true
    let rr = a.propName("Emissive radius", x, y, w, "How far the face's light reaches from each of its " &
      "corners, in world units (a placed point light's default is 200). It fades smoothly to nothing there.")
    if ui.numberField("face.emitRadius", rr, radius, 5, 0, 10000, decimals = 1, live = true,
                      mixed = radiusMixed):
      let v = radius.float32
      a.faceEdit("Emissive radius", proc(fi: int) = app.geo.faces[fi].light.emitRadius = v)
    y += 30
  # Flags.
  if a.propHeading("surfaceflags", "Surface flags", x, y, w):
    inc propDepth
    defer: dec propDepth
    let ind = propIndent()
    let cellW = (w - ind - 10) / 2
    for i, (name, bit, desc) in EditableFlags:
      var (any, all) = (false, true)
      for fi in faces:
        if (a.geo.faces[fi].flags and bit) != 0: any = true
        else: all = false
      var v = all
      let cx = x + ind + (i mod 2).float32 * (cellW + 10)
      if ui.checkbox("face.flag." & name, vec2(cx, y + 1), ui.ellipsize(name, cellW - 24), v,
                     mixed = any and not all):
        let on = v
        a.applyToFaces(name, proc(fi: int) =
          if on: app.geo.faces[fi].flags = app.geo.faces[fi].flags or bit
          else: app.geo.faces[fi].flags = app.geo.faces[fi].flags and not bit)
      ui.tip(rect(cx, y, cellW, 26), name & ": " & desc)
      if i mod 2 == 1 or i == EditableFlags.high: y += 28
  # The texture's filter: on the texture, so every face with it shows it.
  var sameTex = true
  for fi in key:
    if a.geo.faces[fi].texture != f0.texture: sameTex = false
  if sameTex and not f0.texture.startsWith("_marker"): a.filterRows(f0.texture, x, y, w)
  y

proc pickedGroup(a: App): int32 =
  ## The group whose Map row was clicked, while the selection is still that group.
  let g = a.groupPicked
  if g == 0 or a.groupAt(g) < 0 or a.selFaces.len > 0: return 0
  for gid in [g, a.unitOf(g)]:
    if gid == 0: continue
    let (objs, pieces) = a.members(gid)
    if objs.len + pieces.len > 0 and objs.len == a.selection.len and pieces.len == a.selPieces.len and
       objs.allIt(it.selected) and pieces.allIt(it in a.selPieces): return g

proc drawGroupProps(a: App, r: Rect, gid: int32) =
  ## Properties for a group picked in the Map tab: its own name and contents.
  let ui = a.ui
  let g = a.groups[a.groupAt(gid)]
  let (x, w) = (r.x + 10, r.w - 20)
  a.scrolledRows("props.group", r, a.propsScroll,
                 proc(y0: float32): float32 =
    var y = y0
    let id = "group.name." & $gid
    if ui.focusId != id: a.groupNameText = g.name
    let vr = a.propName("Name", x, y, w, "The group's name in the Map tab and the views")
    let ev = ui.textField(id, vr, a.groupNameText)
    if eeCommitted in ev and a.groupNameText.strip.len > 0 and a.groupNameText != g.name:
      a.renameGroup(gid, a.groupNameText.strip)
    y += 30
    let spinId = "group.spin." & $gid
    if ui.focusId != spinId: a.groupSpinText = if g.spin == 0: "" else: $g.spin
    let sr = a.propName("Spin", x, y, w, "Seconds per turn around the group's center in the game, " &
                        "negative for the other way, empty for none. Particles in the group turn with it (not decals). " &
                        "New levels only; particles need Arklite.")
    if eeCommitted in ui.textField(spinId, sr, a.groupSpinText):
      let t = a.groupSpinText.strip
      try:
        let s = if t.len == 0: 0'f32 else: parseFloat(t).float32
        if s == 0 or abs(s) >= MinSpinSeconds:
          if s != g.spin: a.setGroupSpin(gid, s)
        else: a.say(&"Spin must be at least {MinSpinSeconds} seconds per turn", true)
      except ValueError: a.say("Spin takes a number of seconds per turn", true)
    y += 30
    let (objs, pieces) = a.members(gid)
    a.propText("Objects", $objs.len, x, y, w)
    a.propText("Pieces", $pieces.len, x, y, w)
    if g.parent != 0: a.propText("Inside", a.groupName(g.parent), x, y, w)
    let links = a.linkedCount(gid)
    if links > 1: a.propText("Linked copies", $links, x, y, w)
    let (ok, lo, hi) = a.groupBounds(gid)
    if ok: a.propText("Size", fmtVec(hi - lo), x, y, w)
    y += 4
    if ui.textButton("group.ungroup", rect(x, y, 96, 26), "Ungroup"):
      if a.propsLock.kind == plGroup:
        # Locked on this group, whatever is selected: it's selected (as a Map
        # tab click does) and ungrouped; the lock has nothing left to show.
        discard a.openTo(g.parent)
        a.clearSelection()
        a.groupPicked = gid
        a.selectGroup(gid)
        a.propsLock = PropsLock()
      a.ungroupSelection()
    y + 30)

proc selectionGroup(a: App, objs: seq[LevelObject], withGeometry = true): (int32, bool) =
  ## The group objs (and with geometry, the selected pieces and faces) are in
  ## (0 = none), and whether they're in different ones.
  var seen: HashSet[int32]
  for o in objs: seen.incl a.objGroup(o)
  if withGeometry:
    for pc in a.selPieces: seen.incl a.pieceGroup(pc)
    if a.geo != nil:
      for fi in a.selFaces:
        if fi in 0 .. a.geo.faces.high: seen.incl a.pieceGroup(a.geo.faces[fi].piece)
  seen.excl 0
  if seen.len == 1:
    for g in seen: return (g, false)
  (0'i32, seen.len > 1)

type PropCrumb = object
  label, tip: string
  group: int32          ## A group's crumb: the group a click selects (0: not a group's).
  level: bool           ## The Level crumb: a click selects nothing.

proc drawCrumbs(a: App, id: string, x: float32, y: var float32, w: float32,
                crumbs: seq[PropCrumb], clickable: bool): int =
  ## Arrow-shaped breadcrumbs, as the particle classes' trail (drawClassTrail),
  ## on as many rows as they take; the last is where they lead, the others
  ## clickable. The index of the one clicked, else -1. y ends under them.
  result = -1
  let ui = a.ui
  const
    H = 24'f32
    Tip = 10'f32
    Gap = 3'f32
    Pad = 8'f32
  var rs = newSeq[Rect](crumbs.len)
  var cx = x
  var cy = y
  for i, c in crumbs:
    let front = if i > 0: Tip else: 0
    let bw = min(ui.textSize(c.label, FontSmall).x + Pad * 2 + front, w - Tip)
    if cx > x and cx + bw + Tip > x + w:
      cx = x
      cy += H + 4
    rs[i] = rect(cx.floor, cy, bw.ceil, H)
    cx = rs[i].x + rs[i].w + Gap
  # Last to first: each point sits in the notch of the next one.
  for i in countdown(crumbs.high, 0):
    let c = crumbs[i]
    let cr = rs[i]
    let last = i == crumbs.high
    let live = clickable and not last
    let hov = live and ui.hover(cr)
    let fill = if last: colAccent elif hov: colAccentDim else: colBorder
    ui.rect(cr, fill)
    if i > 0: ui.icon("crumbtip", vec2(cr.x + Tip / 2, cr.y + H / 2), colPanel)
    ui.icon("crumbtip", vec2(cr.x + cr.w + Tip / 2, cr.y + H / 2), fill)
    let front = if i > 0: Tip else: 0
    let tr = rect(cr.x + front + Pad - (if i > 0: 2 else: 0), cr.y, cr.w - front - Pad, H)
    ui.textIn(ui.ellipsize(c.label, tr.w, FontSmall), tr, if last: colOnAccent else: colText, FontSmall)
    ui.tip(cr, c.tip)
    if not live: continue
    let cid = id & "." & $i
    let focused = ui.tabStop(cid, cr)
    if hov and ui.pressed():
      ui.consumeClick()
      result = i
    if focused:
      ui.cursorRing(cr)
      if ui.navActivate(cid): result = i
  y = cy + H

proc count(n: int, one, many: string): string = $n & " " & (if n == 1: one else: many)

proc typePlural(tag: string): string =
  ## "characters", "point lights", "furniture".
  let t = typeName(tag).toLowerAscii
  if t.endsWith("ure"): t else: t & "s"

proc drawProperties(a: App, r0: Rect) =
  ## What's selected, under a breadcrumb trail from the level to it: Level, the
  ## groups it's in, then the selection (an object's name, Piece 511, (13
  ## pieces)). The pages: objects, the vertex tools' handles, faces, a group
  ## picked in the Map tab, or with nothing selected the level. On the trail,
  ## Level selects nothing and a group selects that group (as the Map tab).
  let ui = a.ui
  a.drop.live = false
  propDepth = 0
  propSearching = false
  defer: a.applyPropFold()
  # Locked (the lock on its tab): what it showed then, whatever is selected now.
  let lock = a.propsLock
  type Page = enum pgGone, pgLevel, pgGroup, pgObjects, pgVertex, pgFaces
  var page = pgLevel
  var group = 0'i32       # pgGroup: its group; else the group the selection is in.
  var several = false     # ...or in more than one.
  var objs: seq[LevelObject]
  var gone: string
  case lock.kind
  of plGroup:
    if a.groupAt(lock.group) >= 0: (page, group) = (pgGroup, lock.group)
    else: (page, gone) = (pgGone, "The locked group")
  of plLevel: page = pgLevel
  of plObjects:
    objs = lock.objs.filterIt(it in a.objects)
    if objs.len == 0: (page, gone) = (pgGone, if lock.objs.len == 1: "The locked object" else: "The locked objects")
    else:
      page = pgObjects
      (group, several) = a.selectionGroup(objs, false)
  of plNone:
    let picked = a.pickedGroup
    if picked != 0: (page, group) = (pgGroup, picked)
    else:
      (group, several) = a.selectionGroup(a.selection)
      objs = a.selection
      page = if a.geo != nil and a.tool in {toolVertex, toolEdge, toolFace} and a.selHandles.len > 0: pgVertex
             elif objs.len > 0: pgObjects
             elif a.geo != nil and a.selectedFaceSet.len > 0: pgFaces
             else: pgLevel
  # The trail.
  let clickable = lock.kind == plNone
  var leaf, leafTip: string
  case page
  of pgObjects:
    if objs.len == 1:
      leaf = objs[0].label
      leafTip = typeName(objs[0].tag) & " " & leaf & "   #" & $objs[0].id
    elif objs.allIt(it.tag == objs[0].tag):
      leaf = "(" & $objs.len & " " & typePlural(objs[0].tag) & ")"
      leafTip = "The properties they share"
    else:
      leaf = "(" & $objs.len & " objects)"
      leafTip = "Objects of different types: the properties they share"
  of pgVertex:
    let n = a.selHandles.len
    leaf = "(" & (case a.tool
                  of toolVertex: count(n, "vertex", "vertices")
                  of toolEdge: count(n, "edge", "edges")
                  else: count(n, "face", "faces")) & ")"
    leafTip = "The " & $a.tool & " tool's selected handles: their vertex colors"
  of pgFaces:
    let (np, nf) = (a.selPieces.len, a.selFaces.len)
    if nf == 0 and np == 1:
      for pc in a.selPieces: leaf = "Piece " & $pc
    elif np == 0 and nf == 1:
      for fi in a.selFaces: leaf = "Face " & $fi
    else:
      var parts: seq[string]
      if np > 0: parts.add count(np, "piece", "pieces")
      if nf > 0: parts.add count(nf, "face", "faces")
      leaf = "(" & parts.join(", ") & ")"
    leafTip = count(a.selectedFaceSet.len, "face", "faces") & ": the properties they share"
  else: discard
  var crumbs = @[PropCrumb(label: "Level", level: true,
                           tip: if page == pgLevel: "The level's own settings"
                                elif clickable: "Click to select nothing and show the level's own settings"
                                else: "The level")]
  if several:
    crumbs.add PropCrumb(label: "Several groups", tip: "What's selected is in more than one group")
  elif group != 0:
    var chain: seq[int32]
    var g = group
    while g != 0 and a.groupAt(g) >= 0 and chain.len < 1000:
      chain.insert(g, 0)
      g = a.groups[a.groupAt(g)].parent
    for g in chain:
      let name = a.groupName(g)
      crumbs.add PropCrumb(label: name, group: g,
                           tip: if page == pgGroup and g == group: "Group " & name & ": its own properties"
                                elif clickable: "Group " & name & ". Click to select it and show its properties"
                                else: "Group " & name)
  if leaf.len > 0: crumbs.add PropCrumb(label: leaf, tip: leafTip)
  var y = r0.y + 6
  let hit = a.drawCrumbs("props.crumb", r0.x + 8, y, r0.w - 16, crumbs, clickable)
  y += 6
  ui.rect(rect(r0.x, y, r0.w, 1), colBorder)
  let r = rect(r0.x, y + 1, r0.w, max(0'f32, r0.y + r0.h - y - 1))
  if hit >= 0:
    # Once the frame is drawn: this frame's page goes on showing what it found.
    let c = crumbs[hit]
    let app = a
    a.afterFrame.add proc() =
      if c.level:
        app.clearSelection()
        app.groupPicked = 0
      elif c.group != 0 and app.groupAt(c.group) >= 0:
        discard app.openTo(app.groups[app.groupAt(c.group)].parent)
        app.clearSelection()
        app.groupPicked = c.group
        app.selectGroup(c.group)
  # The page.
  if page != pgObjects:
    a.fieldObj = nil
    a.fieldSel = @[]
  let (x, w) = (r.x + 10, r.w - 20)
  let app = a
  case page
  of pgGone:
    ui.textIn(gone & " no longer exists (undo brings it back); unlock to show the selection",
              rect(r.x + 10, r.y, r.w - 20, min(r.h, 80'f32)), colTextDim, FontSmall, h = CenterAlign)
  of pgLevel: a.drawLevelInfo(r)
  of pgGroup: a.drawGroupProps(r, group)
  of pgObjects: a.drawObjectsPage(r, objs)
  of pgVertex:
    a.scrolledRows("props.vertex", r, a.propsScroll, proc(y: float32): float32 =
      app.drawVertexColors(x, y, w))
  of pgFaces:
    a.scrolledRows("props.face", r, a.faceScroll, proc(y: float32): float32 =
      app.drawFaceProps(x, y, w))


var usedTex: HashSet[string]
var usedTexGeo: Geometry
var usedTexVersion = -1

proc usedTextures(a: App): HashSet[string] =
  ## The textures the level's faces use, kept until the geometry changes.
  if a.geo == nil: return
  if usedTexGeo != a.geo or usedTexVersion != a.geo.version:
    usedTex.clear()
    for fc in a.geo.faces: usedTex.incl fc.texture
    usedTexGeo = a.geo
    usedTexVersion = a.geo.version
  usedTex

proc usedTextureList(a: App, used: HashSet[string]): seq[(string, int)] =
  ## Used: every texture the level's faces use, each under the collection it
  ## comes from (the first enabled one that has it, else any that has it),
  ## enabled collections first, as the browser lists them.
  var home: Table[string, int]
  for (t, ci) in a.enabledTextures:
    if t in used and t notin home: home[t] = ci
  for ci, c in a.texCollections:
    if not c.ready: continue
    for t in c.textures:
      if t in used and t notin home: home[t] = ci
  var order: seq[int]
  for id in a.proj.textureCollections:
    for ci, c in a.texCollections:
      if c.id == id and ci notin order: order.add ci
  for ci in 0 .. a.texCollections.high:
    if ci notin order: order.add ci
  for ci in order:
    for t in a.texCollections[ci].textures:
      if home.getOrDefault(t, -1) == ci: result.add (t, ci)

proc drawTextureBrowser(a: App, br: Rect) =
  ## The enabled collections' textures: click one to apply it to the selected faces.
  let ui = a.ui
  let faces = a.selectedFaceSet
  let collR = rect(br.x + br.w - 96, br.y + 2, 92, 22)
  let cleanW = ui.textSize("Clean up unused").x + 20
  let cleanR = rect(collR.x - 4 - cleanW, br.y + 2, cleanW, 22)
  ui.sectionTitle(rect(br.x, br.y, br.w, 26),
                  ui.ellipsize("Click to apply to the selected faces", max(0'f32, cleanR.x - br.x - 12), FontSmall))
  if ui.textButton("tex.collections", collR, "Collections"): a.showPanel(pkTextureCollections)
  ui.tip(collR, "Which texture collections are listed here")
  # Drops the enabled game levels whose textures no face uses; the extracted
  # textures stay on disk, so adding one back is instant. Textures copied into
  # the level from a collection go too once no face uses them.
  if ui.textButton("tex.cleanup", cleanR, "Clean up unused") and a.proj != nil:
    let removedTex = a.dropUnusedAdopted()
    var used: HashSet[string]
    if a.geo != nil:
      for fc in a.geo.faces: used.incl fc.texture
    var dropped: seq[string]
    for c in a.texCollections:
      if (c.level > 0 or c.level == UiLevel) and c.id in a.proj.textureCollections and c.ready and
         not c.textures.anyIt(it in used):
        dropped.add c.id
    var names: seq[string]
    for c in a.texCollections:
      if c.id in dropped: names.add c.name
    if dropped.len > 0:
      a.proj.textureCollections.keepItIf(it notin dropped)
      a.proj.save()
      for id in dropped: a.collEnabled.excl id
    var said: seq[string]
    if names.len > 0: said.add "collections " & names.join(", ")
    if removedTex.len > 0: said.add "textures " & removedTex.join(", ")
    if said.len == 0:
      a.say("Nothing unused: every enabled level collection and every texture applied here is in use")
    else:
      a.say("Removed unused " & said.join("; "))
  ui.tip(cleanR, "Remove the level collections none of whose textures the level uses, and the textures " &
                 "applied from a collection that no face uses now (they stay in their collections)")
  # Narrow, the search gets a row of its own above the buttons.
  let twoRows = br.w - 356 < 160
  let by = if twoRows: br.y + 64 else: br.y + 32
  discard ui.textField("tex.filter", rect(br.x + 8, br.y + 32, (if twoRows: br.w - 16 else: br.w - 356), 26),
                       a.texFilter, "Search name or size...")
  # Their row, right-aligned (332 wide); on a narrow panel, fitted to its width.
  var bx = br.x + br.w - 340
  let k = if twoRows: clamp((br.w - 16) / 332, 0.3, 1) else: 1'f32
  if twoRows: bx = br.x + 8
  var rs: array[5, Rect]
  for i, wd in [76'f32, 56, 56, 60, 68]:
    rs[i] = rect(bx, by, wd * k, 26)
    bx += (wd + 4) * k
  let (animR, alphaR, usedR, groupR, importR) = (rs[0], rs[1], rs[2], rs[3], rs[4])
  if ui.textButton("tex.anim", animR, "Animated"): a.texAnimOnly = not a.texAnimOnly
  if a.texAnimOnly: ui.border(animR, colAccent, 2)
  ui.tip(animR, "Only animated textures: the game plays their frames (screens, goo, propellers...), " &
                "and so do the views")
  if ui.textButton("tex.alpha", alphaR, "Alpha"): a.texAlphaOnly = not a.texAlphaOnly
  if a.texAlphaOnly: ui.border(alphaR, colAccent, 2)
  ui.tip(alphaR, "Only transparent textures: ones with see-through pixels, like glass and grates")
  if ui.textButton("tex.used", usedR, "Used"): a.texUsedOnly = not a.texUsedOnly
  if a.texUsedOnly: ui.border(usedR, colAccent, 2)
  ui.tip(usedR, "The textures the level uses, under the collections they come from (enabled or not)")
  if ui.textButton("tex.group", groupR, "Group"): a.texGroup = not a.texGroup
  if a.texGroup: ui.border(groupR, colAccent, 2)
  ui.tip(groupR, "Group textures by collection")
  if ui.textButton("tex.import", importR, "Import") and a.dialog == nil and a.proj != nil:
    a.dialog = startDialog(dkOpenFiles, "textures", "Import textures", a.cfg.importDir("textures"),
                           @DirectFormats & @OniSplitFormats, "Images")
  ui.tip(importR, &"Import pictures as textures: PNG, JPG, BMP, GIF, QOI, PPM, TGA, DDS or TIFF. " &
                  &"Sides become powers of 2, at most {MaxTextureSide}.")
  let list = rect(br.x, by + 32, br.w, br.y + br.h - by - 32)
  if a.proj == nil: return
  a.loadThumbnails()
  # The Face tab's texture link: whatever hides the texture here (the search,
  # Used, Alpha, a folded group) gives way; it's scrolled to below.
  if a.texReveal.len > 0:
    let t = a.texReveal
    var ci = -1
    for (n, c) in a.enabledTextures:
      if n == t:
        ci = c
        break
    if ci < 0:
      var where = ""
      for c in a.texCollections:
        if t in c.textures:
          where = c.name
          break
      a.say(if where.len > 0: &"{t} is in {where}, which isn't enabled here: turn it on in Collections"
            else: &"{t} isn't in any texture collection", true)
      a.texReveal = ""
    else:
      let q = a.texFilter.strip.toLowerAscii
      let qs = q.replace("x", "×")
      if q.len > 0 and q notin t.toLowerAscii and qs notin a.texSizeText(t): a.texFilter = ""
      if a.texUsedOnly and t notin a.usedTextures: a.texUsedOnly = false
      if a.texAlphaOnly and not a.texAlpha.getOrDefault(t): a.texAlphaOnly = false
      if a.texAnimOnly and t notin a.texAnimated: a.texAnimOnly = false
      a.texClosed.excl a.texCollections[ci].id
  let f = a.texFilter.strip.toLowerAscii
  let used = a.usedTextures
  # The current texture: the selected faces' (red border), else the one picked.
  var current = a.currentTexture
  for fi in faces:
    current = a.geo.faces[fi].texture
    break
  var shown: seq[string]
  var shownIn: seq[int]    # Its collection.
  # Grouped: the collections with a match, in order, and how many each has.
  # A folded one keeps its heading; a search shows every group open.
  var groups: seq[int]
  var groupCount: CountTable[int]
  proc folded(ci: int): bool =
    a.texGroup and f.len == 0 and a.texCollections[ci].id in a.texClosed
  # The search also matches sizes: "256" or "128x" (an x stands for ×).
  let fs = f.replace("x", "×")
  for (t, ci) in (if a.texUsedOnly: a.usedTextureList(used) else: a.enabledTextures):
    if (f.len == 0 or f in t.toLowerAscii or (fs.len > 0 and fs in a.texSizeText(t))) and (not a.texAlphaOnly or a.texAlpha.getOrDefault(t)) and
       (not a.texAnimOnly or t in a.texAnimated):
      if groups.len == 0 or groups[^1] != ci: groups.add ci
      groupCount.inc ci
      if not folded(ci):
        shown.add t
        shownIn.add ci
  # Where everything goes at a tile size, in the list's own coordinates: a
  # new collection starts a new row under its heading.
  const HeadH = 24'f32
  proc layout(thumb: float32): (seq[Rect], seq[(float32, int)], float32) =
    let cell = thumb + 18
    let rowStep = cell + 14
    let cols = max(1, int((list.w - 8) / cell))
    var cells = newSeq[Rect](shown.len)
    var heads: seq[(float32, int)]   # (top, collection)
    var (top, col, i) = (4'f32, 0, 0)
    for gi in 0 ..< (if a.texGroup: groups.len else: 1):
      if a.texGroup:
        if col > 0: (top, col) = (top + rowStep, 0)
        heads.add (top, groups[gi])
        top += HeadH
      while i < shown.len and (not a.texGroup or shownIn[i] == groups[gi]):
        cells[i] = rect(list.x + 6 + col.float32 * cell, top, cell - 6, cell - 6)
        inc col
        if col == cols: (top, col) = (top + rowStep, 0)
        inc i
    (cells, heads, top + (if col > 0: rowStep else: 0))
  # Ctrl+wheel over the list zooms the tiles. The texture under the pointer
  # (else the nearest one) stays under it.
  var (anchor, anchorFrac, anchorAt) = (-1, 0'f32, 0'f32)
  if ui.hover(list) and not ui.scrollConsumed and ui.window.ctrlDown and ui.wheelNotches != 0:
    let (oldCells, _, _) = layout(a.texThumb)
    let m = vec2(ui.mouse.x, ui.mouse.y - list.y + a.texScroll)
    var best = Inf.float32
    for i, c in oldCells:
      let dx = max(0'f32, max(c.x - m.x, m.x - c.x - c.w))
      let dy = max(0'f32, max(c.y - m.y, m.y - c.y - c.h))
      let d = dx * dx + dy * dy
      if d < best: (best, anchor) = (d, i)
    if anchor >= 0:
      let c = oldCells[anchor]
      anchorFrac = clamp((m.y - c.y) / c.h, 0, 1)
      anchorAt = ui.mouse.y - list.y
    a.texThumb = clamp(a.texThumb * pow(1.25'f32, -ui.wheelNotches), MinTexThumb, MaxTexThumb)
    ui.scrollConsumed = true
  let thumb = a.texThumb
  let cell = thumb + 18
  var (cells, heads, contentH) = layout(thumb)
  if anchor >= 0:
    let c = cells[anchor]
    a.texScroll = c.y + anchorFrac * c.h - anchorAt
  if a.texReveal.len > 0:
    let i = shown.find(a.texReveal)
    if i >= 0:
      a.texScroll = cells[i].y + cells[i].h / 2 - list.h / 2
      a.texCursor = i
    a.texReveal = ""
  if ui.hover(list) and not ui.scrollConsumed: a.texScroll += ui.wheelNotches * cell
  ui.scrollArea("tex.list", list, a.texScroll)
  ui.pushClip(list)
  ui.scrollIntoView(a.texScroll)
  a.texScroll = clamp(a.texScroll, 0, max(0, contentH - list.h))
  for c in cells.mitems: c.y += list.y - a.texScroll
  proc apply(t: string) =
    a.currentTexture = t
    a.adoptTexture(t)
    # Picked with no face selected: new geometry gets this texture.
    if faces.len == 0 and a.faceTemplate.texture.len > 0: a.faceTemplate.texture = t
    if faces.len > 0:
      let app = a
      a.applyToFaces("Apply texture", proc(fi: int) =
        app.geo.retexture(fi, t, app.densityFn))
  # One Tab stop: the arrow keys move through the textures, Space/Enter apply one.
  let listFocused = ui.tabStop("tex.list", list)
  # Group headings: a click folds or unfolds the group.
  let inList = ui.mouse.inside(list)
  for (hy, ci) in heads:
    let y = list.y + hy - a.texScroll
    if y + HeadH < list.y or y > list.y + list.h: continue
    let hr = rect(list.x + 4, y, list.w - 8, HeadH - 4)
    let hov = inList and ui.hover(hr) and f.len == 0
    if hov: ui.rect(hr, colHover)
    let id = a.texCollections[ci].id
    let name = a.texCollections[ci].name
    let count = $groupCount[ci]
    let cw = ui.textSize(count, FontSmall).x
    ui.foldArrow(not folded(ci), vec2(hr.x + 10, hr.y + hr.h / 2))
    let nameW = max(0'f32, hr.w - 22 - cw - 16)
    let shownName = ui.ellipsize(name, nameW, FontSmall)
    ui.textIn(shownName, rect(hr.x + 22, hr.y, nameW, hr.h), colAccent, FontSmall)
    let nx = hr.x + 22 + ui.textSize(shownName, FontSmall).x + 8
    ui.textIn(count, rect(nx, hr.y, cw + 4, hr.h), colTextDim, FontSmall)
    ui.rect(rect(list.x + 8, y + HeadH - 5, list.w - 16, 1), colBorder)
    if hov and ui.pressed():
      ui.consumeClick()
      if id in a.texClosed: a.texClosed.excl id else: a.texClosed.incl id
    if hov: ui.tip(hr, if folded(ci): "Show this collection's textures" else: "Fold this collection")
  for i, t in shown:
    let r = cells[i]
    let (cx, cy) = (r.x, r.y)
    if cy + cell + 14 < list.y or cy > list.y + list.h: continue
    # TrenchBroom's borders: red for the current texture, yellow for used ones.
    if t == current: ui.rect(rect(r.x - 2, r.y - 2, r.w + 4, r.h + 4), pm(255, 60, 60))
    elif t in used: ui.rect(rect(r.x - 2, r.y - 2, r.w + 4, r.h + 4), pm(240, 200, 40))
    let key = "tex:" & t
    if key in ui.sk.atlas.entries:
      let e = ui.sk.atlas.entries[key]
      ui.sk.drawQuad(r.xy + vec2(5, 5), vec2(thumb, thumb), vec2(e.x.float32, e.y.float32),
                     vec2(e.width.float32, e.height.float32), rgbx(255, 255, 255, 255))
    else: ui.rect(r, colPanelRaised)
    # Its resolution, on a dark badge in the thumbnail's lower right corner.
    let size = a.texSizeText(t)
    if size.len > 0:
      let ts = ui.textSize(size, FontSmall)
      let badge = rect(r.x + r.w - 5 - ts.x - 6, r.y + r.h - 5 - ts.y - 1, ts.x + 6, ts.y + 1)
      ui.rect(badge, pm(0, 0, 0, 190))
      ui.text(size, vec2(badge.x + 3, badge.y), colText, FontSmall)
    # Live editing: its file is watched (upper left, on the accent color).
    let live = t in a.liveTextures
    if live:
      let ls = ui.textSize("Live", FontSmall)
      let badge = rect(r.x + 5, r.y + 5, ls.x + 6, ls.y + 1)
      ui.rect(badge, colAccent)
      ui.text("Live", vec2(badge.x + 3, badge.y), colText, FontSmall)
    # Animated: its frame count (upper right), "15 fr".
    let anim = a.texAnimated.getOrDefault(t)
    if anim.frames > 1:
      let label = $anim.frames & " fr"
      let ws = ui.textSize(label, FontSmall)
      let badge = rect(r.x + r.w - 5 - ws.x - 6, r.y + 5, ws.x + 6, ws.y + 1)
      ui.rect(badge, pm(0, 0, 0, 190))
      ui.text(label, vec2(badge.x + 3, badge.y), colText, FontSmall)
    # A filter on (texfilter.nim): "Filter" (lower left).
    let filter = if a.proj != nil: a.proj.texFilters.getOrDefault(t) else: TexFilter()
    if filter.active:
      let fs = ui.textSize("Filter", FontSmall)
      let badge = rect(r.x + 5, r.y + r.h - 5 - fs.y - 1, fs.x + 6, fs.y + 1)
      ui.rect(badge, pm(0, 0, 0, 190))
      ui.text("Filter", vec2(badge.x + 3, badge.y), colText, FontSmall)
    ui.text(ui.ellipsize(t, cell - 4, FontSmall), vec2(cx, cy + cell - 6), colTextDim, FontSmall)
    if ui.hover(r) and ui.pressed():
      ui.consumeClick()
      a.texCursor = i
      apply(t)
    if ui.hover(r) and ui.pressed(MouseRight):
      a.texCursor = i
      a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, texture: t)
      a.menuSys.openContext(ui.mouse)
    ui.tip(r, t & (if size.len > 0: " · " & size else: "") & (if t in used: " (used)" else: "") &
              (if anim.frames > 1: " · animated: " & anim.describe else: "") &
              (if filter.active: " · filter: " & filter.describe else: "") &
              (if live: " · live editing " & a.liveTextures[t].file else: ""))
  discard ui.listNav("tex.list", list, cells, a.texCursor)
  if listFocused and a.texCursor in 0 ..< shown.len:
    let c = cells[a.texCursor]
    ui.cursorRing(rect(c.x - 3, c.y - 3, c.w + 6, c.h + 6))
    if ui.navActivate("tex.list"): apply(shown[a.texCursor])
  ui.popClip()
  ui.scrollbar("tex.list", list, a.texScroll, contentH)

proc fileStamp(path: string): (Time, int64) =
  try: (getLastModificationTime(path), getFileSize(path))
  except CatchableError: (Time(), -1'i64)

proc texturesReloaded(a: App, names: seq[string]) =
  ## The textures' TGAs changed on disk: their tiles and the views' copies follow.
  for name in names:
    try: a.reloadThumbnail(name)
    except CatchableError: discard
    for p in [a.texturePath(name), a.collectionCopy(name)]:
      if p.len > 0: discard a.rend.reloadTexture(p)
  if names.len > 0: inc a.texturesChanged   # their colors bounce

proc refreshFrom(a: App, name, file: string, quiet = false): bool =
  ## Makes the texture's TGA copies from file again and shows them. False
  ## when it can't be read now; quiet: no message when it worked.
  if a.proj == nil: return
  if not fileExists(file):
    a.say("Can't refresh " & name & ": its file " & file & " is gone", true)
    return
  let copies = if file == a.textureFile(name): @[] else: a.textureOrigin(name).copies
  if copies.len > 0 and file.needsOniSplit:
    # DDS, TIFF: OniSplit reads them, in the background.
    let app = a
    let work = a.proj.buildDir / "refresh" / name
    a.startLoad("texrefresh:" & name, "Refreshing " & name, proc(): Job =
      refreshTextureJob(app.cfg, file, copies, work, app.proj.buildDir / "textures.log"),
      proc() =
        app.texturesReloaded(@[name])
        if not quiet: app.say "Refreshed " & name & " from " & file)
    return true
  try:
    for c in copies: fitPicture(file, c)
    a.texturesReloaded(@[name])
    if not quiet: a.say "Refreshed " & name & " from " & file
    result = true
  except CatchableError as e:
    a.say("Can't read " & file & " for " & name & ": " & e.msg, true)

proc startLive(a: App, name, file: string) =
  a.liveTextures[name] = LiveTexture(file: file, stamp: fileStamp(file))
  a.say "Live editing " & name & ": watching " & file

proc originOrAsk(a: App, name: string, live: bool): string =
  ## The file a texture is made from. An imported texture whose picture
  ## isn't known: the one picture named like it (kept in project.json), else
  ## "" and a file dialog asks for it; once picked, texOriginPicked does the
  ## Refresh (live false) or turns Live editing on.
  result = a.textureOrigin(name).file
  if result.len > 0: return
  let guesses = a.textureOriginGuesses(name)
  if guesses.len == 1:
    a.setTextureOrigin(name, guesses[0])
    a.say name & " is made from " & guesses[0] & " (found by its name)"
    return guesses[0]
  if a.dialog != nil:
    a.say("Close the open file dialog, then try again: Catwalk needs to ask which picture " &
          name & " is made from", true)
    return
  a.texOriginPending = (name, live)
  a.say(if guesses.len == 0: "Which picture is " & name & " made from? Catwalk didn't keep it: pick it"
        else: &"{guesses.len} pictures are named like {name}: pick the one it's made from")
  a.dialog = startDialog(dkOpenFile, "texorigin", "Picture " & name & " is made from",
                         if guesses.len > 0: guesses[0].parentDir
                         elif "textures" in a.cfg.importDirs: a.cfg.importDir("textures")
                         else: a.proj.dir,
                         @DirectFormats & @OniSplitFormats, "Pictures")

proc refreshTexture*(a: App, name: string): bool =
  ## Texture Browser's Refresh: reads the texture's file again.
  let file = a.originOrAsk(name, live = false)
  if file.len > 0: result = a.refreshFrom(name, file)

proc toggleLiveTexture*(a: App, name: string) =
  ## Texture Browser's Live editing: on, the texture's file is watched
  ## (pollLiveTextures) and read again each time it changes.
  if name in a.liveTextures:
    a.liveTextures.del name
    a.say "Live editing off for " & name
    return
  let file = a.originOrAsk(name, live = true)
  if file.len == 0: return
  if not fileExists(file):
    a.say("Can't live edit " & name & ": its file " & file & " isn't there", true)
    return
  a.startLive(name, file)

proc texOriginPicked*(a: App, file: string) =
  ## The picture asked for by originOrAsk: kept, then the Refresh or Live editing goes on.
  let (name, live) = a.texOriginPending
  a.texOriginPending = ("", false)
  if name.len == 0 or a.proj == nil: return
  a.setTextureOrigin(name, file)
  if live:
    if name notin a.liveTextures: a.startLive(name, file)
    discard a.refreshFrom(name, file, quiet = true)
  else: discard a.refreshFrom(name, file)

proc pollLiveTextures*(a: App) =
  ## Each live texture's file, looked at twice a second: a change is read
  ## once the file has stayed the same for a moment (an editor still writing
  ## it would give half a picture).
  if a.liveTextures.len == 0 or a.proj == nil: return
  let now = epochTime()
  if now - a.liveCheck < 0.5: return
  a.liveCheck = now
  var due: seq[string]
  for name, live in a.liveTextures.mpairs:
    let st = fileStamp(live.file)
    if st[1] < 0: continue   # Gone for now (an editor replacing it): wait.
    if st != live.stamp:
      live.stamp = st
      live.changedAt = now
    elif live.changedAt > 0 and now - live.changedAt >= 0.4:
      live.changedAt = 0
      due.add name
  for name, live in a.liveTextures:
    if name in due: discard a.refreshFrom(name, live.file, quiet = true)

proc readTextureSources(a: App, sources: seq[string]) =
  ## Turns picture file and folder collections into textures, in the
  ## background (again: they're read anew, as their pictures may have changed).
  if a.proj == nil: return
  let app = a
  let logPath = a.proj.buildDir / "textures.log"
  proc one(src: string) =
    a.startLoad("texsource:" & src, "Reading textures from " & src.lastPathPart, proc(): Job =
      createDir(logPath.parentDir)
      sourceTexturesJob(app.cfg, @[src], logPath),
      proc() =
        app.refreshCollections()
        let skipped = sourceTexturesDir(src) / "skipped.txt"
        if fileExists(skipped):
          app.say("Pictures left out of " & src.lastPathPart & " (they can't be read): " &
                  readFile(skipped).strip.splitLines.join("; "), true))
  for src in sources: one(src)

const UiCollectionTip = "The menu's background pictures, from level 0: main menu (Oni_startup), " &
  "splash screen, Load Game (oni_kanji) and Options. Each 640x480 picture is 6 tiles, 3 across " &
  "(256, 256, 128 wide) and 2 down (256 high; the lower tiles' bottom 32 rows are padding). " &
  "A built level only names them: Oni loads them from the player's own level 0. " &
  "They don't repeat in the game: Build moves a face's texture by whole pictures into one, and " &
  "Issues lists faces that reach past one picture (the game stretches the edge pixels there)."

proc readUiTextures*(a: App) =
  ## Extracts level 0's menu pictures for the UI backgrounds collection (quick:
  ## 24 tiles read straight from level0_Final).
  try:
    let n = extractUiTextures(a.cfg)
    if n == 0: a.say("Level 0 has no menu pictures Catwalk can read", true)
  except CatchableError as e:
    a.say("Couldn't read the menu pictures from level 0: " & e.msg, true)
  a.refreshCollections()   # Thumbnails are made again too.

proc addTextureSource*(a: App, path: string) =
  ## Texture Collections' Add file / Add folder: a picture file or a folder
  ## of them becomes a collection of this project, enabled.
  if a.proj == nil or path.len == 0: return
  let p = a.proj
  var src = path.absolutePath.normalizedPath
  if src.len > 1 and src.endsWith(DirSep): src.setLen src.len - 1
  if dirExists(src):
    if sourcePictures(src).len == 0:
      a.say(&"{src} has no pictures (PNG, JPG, BMP, GIF, QOI, PPM, TGA, DDS or TIFF); subfolders aren't read", true)
      return
  elif not fileExists(src) or not src.isPictureFile:
    a.say(src & " isn't a picture Catwalk reads (PNG, JPG, BMP, GIF, QOI, PPM, TGA, DDS or TIFF)", true)
    return
  let id = SourcePrefix & src
  if src notin p.textureSources: p.textureSources.add src
  if id notin p.textureCollections: p.textureCollections.add id
  p.save()
  a.refreshCollections()
  a.collEnabled = [id].toHashSet
  a.collAvailable.clear()
  a.readTextureSources(@[src])
  a.say("Added the texture collection " & src)

proc drawTextureCollections(a: App, r: Rect) =
  ## TrenchBroom's material collection editor: what's available above, what's
  ## enabled below, in the Texture Browser's order. Double-click moves a row;
  ## Ctrl+click selects several.
  let ui = a.ui
  if a.proj == nil: return
  let p = a.proj
  proc rowOf(id: string): int =
    for i, c in a.texCollections:
      if c.id == id: return i
    -1
  proc enable(ids: seq[string]) =
    var missing: seq[int]
    var sources: seq[string]
    var ui = false
    for id in ids:
      if id in p.textureCollections or rowOf(id) < 0: continue
      p.textureCollections.add id
      let c = a.texCollections[rowOf(id)]
      if c.level == UiLevel: ui = not c.ready
      elif c.level == PictureLevel:
        if not c.ready: sources.add c.source
      # Extracted before the library took levels this way: its classes still join.
      elif not c.ready or (c.level > 0 and libraryBuilt() and c.level notin libraryLevels()):
        missing.add c.level
    p.save()
    a.collAvailable.clear()
    a.thumbsLoaded = false
    if missing.len > 0: a.extractCollections(missing)
    if sources.len > 0: a.readTextureSources(sources)
    if ui: a.readUiTextures()
  proc disable(ids: seq[string]) =
    p.textureCollections.keepItIf(it notin ids)
    p.save()
    a.collEnabled.clear()
  proc move(dir: int) =
    # Selected rows keep their order; the first or last one can't pass the end.
    let order = if dir < 0: toSeq(0 .. p.textureCollections.high)
                else: toSeq(countdown(p.textureCollections.high, 0))
    for i in order:
      let j = i + dir
      if p.textureCollections[i] in a.collEnabled and j in 0 .. p.textureCollections.high and
         p.textureCollections[j] notin a.collEnabled:
        swap(p.textureCollections[i], p.textureCollections[j])
    p.save()
  proc list(id, title: string, area: Rect, ids: seq[string], pick: var HashSet[string],
            scroll: var float32, action: proc(ids: seq[string])) =
    ui.sectionTitle(rect(area.x, area.y, area.w, 26), title)
    let body = rect(area.x, area.y + 26, area.w, area.h - 26)
    const rowH = 24'f32
    let contentH = ids.len.float32 * rowH
    if ui.hover(body) and not ui.scrollConsumed: scroll += ui.wheelNotches * rowH * 2
    ui.scrollArea(id, body, scroll)
    scroll = clamp(scroll, 0, max(0, contentH - body.h))
    ui.pushClip(body)
    for i, cid in ids:
      let c = rowOf(cid)
      if c < 0: continue
      let col = a.texCollections[c]
      let rr = rect(body.x, body.y + i.float32 * rowH - scroll, body.w, rowH)
      let on = cid in pick
      ui.rect(rr, if on: colAccentDim elif ui.hover(rr): colHover else: colPanel)
      let n = if col.level == PictureLevel and a.loading("texsource:" & col.source): "reading..."
              elif col.level == PictureLevel and not fileExists(col.source) and not dirExists(col.source): "missing"
              elif col.ready: &"{col.textures.len} textures"
              elif col.level == PictureLevel: "not read yet"
              else: "not extracted yet"
      ui.textIn(ui.ellipsize(col.name, rr.w * 0.6), rect(rr.x + 10, rr.y, rr.w * 0.6, rowH), colText)
      ui.textIn(n, rect(rr.x + rr.w * 0.6, rr.y, rr.w * 0.4 - 10, rowH), colTextDim, FontSmall, h = RightAlign)
      if col.level == PictureLevel: ui.tip(rr, col.source)
      elif col.level == UiLevel: ui.tip(rr, UiCollectionTip)
      if ui.hover(rr) and ui.pressed():
        ui.consumeClick()
        let dbl = ui.countClick(id & cid) >= 2
        if ui.window.ctrl:
          if on: pick.excl cid else: pick.incl cid
        else:
          pick.clear()
          pick.incl cid
        if dbl:
          action(@[cid])
          break
    ui.popClip()
    ui.scrollbar(id, body, scroll, contentH)
  const BarH = 34'f32
  let fileW = ui.textSize("Add file...").x + 20
  let dirW = ui.textSize("Add folder...").x + 20
  let forgetW = ui.textSize("Forget").x + 20
  # The Available bar's buttons, on two rows when they don't fit on one.
  let twoRows = 8 + 74 + fileW + 4 + dirW + 4 + forgetW + 8 > r.w
  let bar1H = if twoRows: BarH + 30 else: BarH
  let half = (r.h - bar1H - BarH) / 2
  let upper = rect(r.x, r.y, r.w, half)
  let lower = rect(r.x, r.y + half + bar1H, r.w, half)
  var available: seq[string]
  for c in a.texCollections:
    if c.id notin p.textureCollections: available.add c.id
  list("coll.a.", "Available", upper, available, a.collAvailable, a.collScroll[0],
       proc(ids: seq[string]) = enable(ids))
  let y1 = upper.y + upper.h + 4
  var bx = r.x + 8
  if ui.textButton("coll.add", rect(bx, y1, 70, 26), "Add"):
    enable(a.collAvailable.toSeq)
  bx += 74
  var by = y1
  if twoRows: (bx, by) = (r.x + 8, y1 + 30)
  # Pictures from outside the game: one file, or every picture in a folder.
  let fileR = rect(bx, by, fileW, 26)
  if ui.textButton("coll.addfile", fileR, "Add file...") and a.dialog == nil:
    a.dialog = startDialog(dkOpenFile, "texfile", "Picture to use as textures", a.cfg.importDir("texfile"),
                           @DirectFormats & @OniSplitFormats, "Pictures")
  ui.tip(fileR, &"A picture file as a collection of its own: PNG, JPG, BMP, GIF, QOI, PPM, TGA, DDS or TIFF. " &
                &"Sides become powers of 2, at most {MaxTextureSide}.")
  bx += fileW + 4
  let dirR = rect(bx, by, dirW, 26)
  if ui.textButton("coll.adddir", dirR, "Add folder...") and a.dialog == nil:
    a.dialog = startDialog(dkOpenDir, "texfolder", "Folder of pictures to use as textures", a.cfg.importDir("texfolder"))
  ui.tip(dirR, "A folder's pictures as a collection (not its subfolders'). Reload reads them again after they change.")
  bx += dirW + 4
  var picked: seq[string]   # Selected file and folder collections among the available ones.
  for id in a.collAvailable:
    if id.startsWith(SourcePrefix) and id[SourcePrefix.len .. ^1] in p.textureSources: picked.add id[SourcePrefix.len .. ^1]
  let forgetR = rect(bx, by, forgetW, 26)
  if ui.textButton("coll.forget", forgetR, "Forget") and picked.len > 0:
    p.textureSources.keepItIf(it notin picked)
    p.save()
    a.collAvailable.clear()
    a.refreshCollections()
  ui.tip(forgetR, "Take the selected picture file and folder collections off this list " &
                  "(textures the level already uses stay)")
  list("coll.e.", "Enabled", lower, p.textureCollections, a.collEnabled, a.collScroll[1],
       proc(ids: seq[string]) = disable(ids))
  let y2 = lower.y + lower.h + 4
  var x = r.x + 8
  if ui.textButton("coll.remove", rect(x, y2, 80, 26), "Remove"): disable(a.collEnabled.toSeq)
  x += 84
  if ui.textButton("coll.up", rect(x, y2, 50, 26), "Up"): move(-1)
  x += 54
  if ui.textButton("coll.down", rect(x, y2, 60, 26), "Down"): move(1)
  x += 64
  let rr = rect(x, y2, 72, 26)
  if ui.textButton("coll.reload", rr, "Reload"):
    a.textures.setLen 0
    for f in walkFiles(p.imagesDir / "*.tga"):
      if not f.splitFile.name.startsWith("bnv_grid"): a.textures.add f.splitFile.name
    a.textures.sort
    a.refreshCollections()
    # Picture files and folders are read again: their pictures may have changed.
    var sources: seq[string]
    for id in p.textureCollections:
      if id.startsWith(SourcePrefix) and id[SourcePrefix.len .. ^1] in p.textureSources:
        sources.add id[SourcePrefix.len .. ^1]
    a.readTextureSources(sources)
    if UiCollection in p.textureCollections: a.readUiTextures()   # Level 0 may have changed.
  ui.tip(rr, "Read the textures from disk again, and the pictures of the enabled picture files and folders")

# --- sound browser ---------------------------------------------------------------------------

proc soundCatalog(a: App): Catalog

const SoundObjectGroups = {sgLoop, sgRecording}  ## What a Sound object's Class takes.

proc soundKey(value: string): string =
  ## A sound value as the Sound Browser compares them: lower case, a recording
  ## without its pitch.
  let v = value.strip
  if v.toLowerAscii.startsWith(RecordingPrefix): recordingValue(splitRecording(v).name, 1).toLowerAscii
  else: v.toLowerAscii

proc soundUses(a: App): CountTable[string] =
  ## How often each sound is named by the level's objects (Sound objects,
  ## neutral characters' speech, lights' sounds) and its music.
  if a.proj == nil: return
  let stamp = (a.pushCount, a.undoStack.len, a.redoStack.len, a.proj.music)
  if stamp != a.soundUsedStamp:
    a.soundUsedStamp = stamp
    a.soundUsed.clear()
    if a.proj.music.len > 0: a.soundUsed.inc a.proj.music.soundKey
    for o in a.objects:
      if o.tag notin ["SNDG", "NEUT"] and o.tag notin LightTags: continue
      for f in o.fields:
        if f.attr.len > 0 or f.value.strip.len == 0: continue
        var path = ""   # Without element indexes ("DialogLine[2]").
        var skip = false
        for ch in f.path:
          if ch == '[': skip = true
          elif ch == ']': skip = false
          elif not skip: path.add ch
        let named = o.tag == "SNDG" and path == "OSD/Class" or
                    o.tag == "NEUT" and path in ["OSD/Speech/Trigger", "OSD/Speech/Abort", "OSD/Speech/Enemy",
                                                 "OSD/DialogLines/DialogLine/SpeechName"] or
                    o.tag in LightTags and path == "OSD/Animation/Sound"
        if named: a.soundUsed.inc f.value.soundKey
  a.soundUsed

proc soundGroupNote(g: SoundGroup): string =
  case g
  of sgLoop: "A looping ambient: a Sound object's Class plays it"
  of sgMusic: "Music: the Map tab's level music, or BSL sound_music_start"
  of sgOnce: "An ambient played once (PlayOnce): dialogue, cutscene effects, screams; for speech fields and scripts"
  of sgImpulse: "An impulse: a one-off sound for impulse fields (hits, lights' flicker) and sound_impulse_play"
  of sgRecording: "One recording: a Sound object loops it, an impulse field plays it once"

proc previewBrowserSound(a: App, value: string, g: SoundGroup) =
  ## Plays a Sound Browser row (again: stops it). Impulses and recordings play once.
  a.previewClassSound(value, g in {sgImpulse, sgRecording})

proc soundPreset(value: string): Preset =
  Preset(group: "Sound", label: "Sound object (" & value & ")", detail: value, tag: "SNDG",
         fields: @[("OSD/Class", value)])

proc applySound(a: App, value: string, g: SoundGroup) =
  ## A Sound Browser click: the selected Sound objects play value (one undo
  ## step); with none selected, it's only picked.
  a.soundCurrent = value
  let sounds = a.selection.filterIt(it.tag == "SNDG")
  if sounds.len == 0: return
  if g notin SoundObjectGroups:
    a.say(value & ": " & soundGroupNote(g).toLowerAscii & ". A Sound object plays looping ambients and recordings.", true)
    return
  for f in sounds[0].fields:
    if f.path == "OSD/Class" and f.attr.len == 0:
      let before = a.pushCount
      a.commitFieldAll(sounds, f, value)
      if a.pushCount != before:
        a.say(&"Gave {sounds.len} Sound object(s) the sound {value}")
      return

proc placeSound(a: App, value: string) =
  if a.proj == nil: return
  if a.placePreset(soundPreset(value)) != nil: a.say "Placed a Sound object playing " & value

proc soundTree(a: App, value: string, group: SoundGroup): MenuNode =
  ## Right click on a Sound Browser row.
  result = newMenuRoot()
  let playing = soundPlaying(value)
  let fits = group in SoundObjectGroups
  let sounds = a.selection.countIt(it.tag == "SNDG")
  result.item(if playing: "Stop" else: "Play", action = proc() = a.previewBrowserSound(value, group))
  result.sep()
  result.item(if sounds > 1: &"Give the {sounds} selected Sound objects" else: "Give the selected Sound object",
              enabled = fits and sounds > 0, action = proc() = a.applySound(value, group))
  result.item("Place a Sound object", enabled = fits and a.proj != nil, action = proc() = a.placeSound(value))
  result.sep()
  result.item("Copy name", action = proc() =
    setClipboardString(value)
    a.say "Copied " & value)
  if group != sgImpulse:
    result.item("Duplicate as new ambient...", enabled = a.proj != nil and not a.busy,
                action = proc() = a.duplicateAmbient(value))
  if isProjectAmbient(value):
    result.item("Edit ambient...", enabled = not a.busy, action = proc() = a.editAmbient(value))

proc drawSoundBrowser(a: App, br: Rect) =
  ## Every sound the level can name, in folding lists: drag a looping ambient
  ## or a recording into a view to place a Sound object playing it, click one
  ## to give it to the selected Sound objects, the play button (or a double
  ## click) to listen.
  let ui = a.ui
  let importW = ui.textSize("Import").x + 20
  let importR = rect(br.x + br.w - importW - 4, br.y + 2, importW, 22)
  ui.sectionTitle(rect(br.x, br.y, br.w, 26),
                  ui.ellipsize("Drag into a view, or click to give the selected Sound objects",
                               max(0'f32, importR.x - br.x - 12), FontSmall))
  if ui.textButton("sound.import", importR, "Import") and a.dialog == nil and a.proj != nil and not a.busy:
    a.dialog = startDialog(dkOpenFiles, "sounds", "Import sounds", a.cfg.importDir("sounds"), @SoundFormats, "Sounds")
  ui.tip(importR, "Import sound files as recordings of this level (any format ffmpeg reads)")
  discard ui.textField("sound.filter", rect(br.x + 8, br.y + 32, max(40'f32, br.w - 80), 26), a.soundFilter,
                       "Search sounds...")
  let usedR = rect(br.x + br.w - 64, br.y + 32, 56, 26)
  if ui.textButton("sound.used", usedR, "Used"): a.soundUsedOnly = not a.soundUsedOnly
  if a.soundUsedOnly: ui.border(usedR, colAccent, 2)
  ui.tip(usedR, "Only the sounds the level's objects and music use")
  if a.proj == nil: return
  let list = rect(br.x, br.y + 64, br.w, max(0'f32, br.h - 64))
  let now = epochTime()
  if a.soundListAt == 0 or now - a.soundListAt > 2:
    a.soundListAt = now
    a.soundList = a.soundCatalog.soundEntries
  let used = a.soundUses
  let filter = a.soundFilter.strip
  # The current sound: the selected Sound objects' (as the Texture Browser's faces), else the one picked.
  var current = a.soundCurrent.soundKey
  for o in a.selection:
    if o.tag == "SNDG":
      current = o.soundClass.soundKey
      break
  var members: array[SoundGroup, seq[int]]
  for i, e in a.soundList:
    if a.soundUsedOnly and used[e.value.soundKey] == 0: continue
    if matchesFilter(filter, e.value, e.note): members[e.group].add i
  const HeadH = 24'f32
  const SoundRowH = 24'f32
  # Layout first (for the scroll range), drawing below.
  type Item = tuple[y: float32, group: SoundGroup, entry: int]   # entry -1: the group's header
  var items: seq[Item]
  var top = 2'f32
  for g in SoundGroup:
    if members[g].len == 0: continue
    items.add (top, g, -1)
    top += HeadH + 2
    if g in a.soundOpen or filter.len > 0:
      for i in members[g]:
        items.add (top, g, i)
        top += SoundRowH
      top += 4
  let contentH = top + 8
  if ui.hover(list) and not ui.scrollConsumed:
    a.soundScroll += ui.wheelNotches * SoundRowH * 3
    if ui.wheelNotches != 0: ui.scrollConsumed = true
  ui.scrollArea("sound.list", list, a.soundScroll)
  ui.pushClip(list)
  ui.scrollIntoView(a.soundScroll)
  a.soundScroll = clamp(a.soundScroll, 0, max(0, contentH - list.h))
  # One Tab stop: the arrow keys move through headers and sounds, Space/Enter
  # fold a list or give the sound (as a click).
  let listFocused = ui.tabStop("sound.list", list)
  let inList = ui.mouse.inside(list)
  var nav: seq[Rect]
  for k, it in items:
    let y = list.y + it.y - a.soundScroll
    let rr = rect(list.x + 4, y, list.w - 8, (if it.entry < 0: HeadH else: SoundRowH) - 2)
    nav.add rr
    if rr.y + rr.h <= list.y or rr.y >= list.y + list.h: continue
    let hov = ui.hover(rr) and inList
    let g = it.group
    if it.entry < 0:
      let open = g in a.soundOpen or filter.len > 0
      ui.rect(rr, if hov: colHover else: colPanelRaised)
      ui.foldArrow(open, vec2(rr.x + 10, rr.y + rr.h / 2))
      ui.textIn($g, rect(rr.x + 22, rr.y, rr.w - 22, rr.h), colText, FontSmall)
      let tw = ui.textSize($g, FontSmall).x
      ui.textIn($members[g].len, rect(rr.x + 30 + tw, rr.y, rr.w, rr.h), colTextDim, FontSmall)
      ui.tip(rr, soundGroupNote(g))
      if hov and ui.pressed() and filter.len == 0:
        ui.consumeClick()
        a.soundCursor = k
        if open: a.soundOpen.excl g else: a.soundOpen.incl g
      continue
    let e = a.soundList[it.entry]
    let key = e.value.soundKey
    let n = used[key]
    let on = soundPlaying(e.value)
    ui.rect(rr, if key == current: colAccentDim elif hov: colHover else: colPanelRaised)
    if ui.iconButton("sound.play." & e.value, rect(rr.x + 1, rr.y, rr.h, rr.h), if on: "stop16" else: "play16",
                     if on: "Stop the preview" else: "Listen to it", focusable = false):
      a.previewBrowserSound(e.value, g)
    var note = e.note
    if n > 0: note.add (if note.len > 0: " · " else: "") & $n & "× in level"
    let nw = if note.len > 0: min(rr.w * 0.45'f32, ui.textSize(note, FontSmall).x + 12) else: 0'f32
    let tx = rr.x + rr.h + 6
    ui.textIn(ui.ellipsize(e.value, rr.x + rr.w - nw - tx - 4, FontSmall), rect(tx, rr.y, rr.x + rr.w - nw - tx, rr.h),
              colText, FontSmall)
    if note.len > 0:
      ui.textIn(ui.ellipsize(note, nw - 6, FontSmall), rect(rr.x + rr.w - nw, rr.y, nw - 6, rr.h),
                if e.note.len > 0: colAccent else: colTextDim, FontSmall, h = RightAlign)
    ui.tip(rr, e.value & ": " & soundGroupNote(g) & (if e.note.len > 0: " (" & e.note & ")" else: ""))
    if hov and ui.pressed():
      ui.consumeClick()
      a.soundCursor = k
      a.soundPress = (true, e.value, g, ui.mouse)
      if a.soundClick.value == e.value and now - a.soundClick.at < 0.4:
        a.previewBrowserSound(e.value, g)
        a.soundClick = ("", 0.0)
      else: a.soundClick = (e.value, now)
    if hov and ui.pressed(MouseRight):
      a.soundCursor = k
      a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, sound: e.value, soundGroup: ord(g))
      a.ctxPending = true
    if a.soundPress.on and a.soundPress.value == e.value:
      if ui.window.buttonDown[MouseLeft] and (ui.mouse - a.soundPress.at).length > 4:
        # Dragged out of the browser: a Sound object follows the mouse in the views.
        a.soundPress.on = false
        if g in SoundObjectGroups: a.startPlacing(soundPreset(e.value))
        else: a.say(e.value & ": " & soundGroupNote(g).toLowerAscii &
                    ". Only looping ambients and recordings make Sound objects.", true)
      elif ui.window.buttonReleased[MouseLeft]:
        a.soundPress.on = false
        if hov: a.applySound(e.value, g)
  # A press that ended without anything (released elsewhere) is over.
  if not ui.window.buttonDown[MouseLeft]: a.soundPress.on = false
  if items.len == 0:
    ui.textIn(if a.soundList.len == 0: "No sounds: level 0 wasn't found in " & a.cfg.gameData
              elif a.soundUsedOnly and filter.len == 0: "The level's objects use no sound"
              else: "No sound matches", rect(list.x + 12, list.y + 4, list.w - 24, 22), colTextDim, FontSmall)
  discard ui.listNav("sound.list", list, nav, a.soundCursor)
  if listFocused and a.soundCursor in 0 ..< nav.len:
    ui.cursorRing(nav[a.soundCursor])
    if ui.navActivate("sound.list"):
      let it = items[a.soundCursor]
      if it.entry < 0:
        if filter.len == 0:
          if it.group in a.soundOpen: a.soundOpen.excl it.group else: a.soundOpen.incl it.group
      else: a.applySound(a.soundList[it.entry].value, it.group)
  ui.popClip()
  ui.scrollbar("sound.list", list, a.soundScroll, contentH)

# --- inspector: files ---------------------------------------------------------------------

type FileRow = object
  path: string       ## Relative to the project folder.
  name: string
  depth: int
  dir: bool
  size: int64        ## -1: not known (filter results).

proc revealFile(a: App, rel: string) =
  ## Clears the filter and selects rel in the tree, its folders opened.
  a.filesFilter = ""
  var d = rel.parentDir
  while d.len > 0 and d != ".":
    a.filesOpen.incl d
    d = d.parentDir
  a.filesSel = rel
  a.filesCursor = -1   # Found by path next frame.

proc fileContextTree(a: App, rel: string): MenuNode =
  ## Right click in the Files tab ("." = the project folder itself).
  result = newMenuRoot()
  if a.proj == nil: return
  let path = if rel == ".": a.proj.dir else: a.proj.dir / rel
  let isDir = dirExists(path)
  let shown = a.filesFilter.strip.len > 0
  if isDir and rel != ".":
    result.item(if rel in a.filesOpen: "Collapse" else: "Expand", action = proc() =
      if rel in a.filesOpen: a.filesOpen.excl rel else: a.filesOpen.incl rel)
  if not isDir and rel.isScriptFile:
    result.item("Open in the Scripts panel", action = proc() = a.openScriptAt(path, 0, 0))
    result.item("Open with the default app", action = proc() = openPath(path))
  else:
    result.item(if isDir: "Open in file manager" else: "Open", action = proc() = openPath(path))
  if rel != ".":
    result.item("Show in file manager", action = proc() = showInFolder(path))
    if shown: result.item("Reveal in tree", action = proc() = a.revealFile(rel))
  result.sep()
  result.item("Copy path", action = proc() = setClipboardString(path))
  if rel != ".": result.item("Copy relative path", action = proc() = setClipboardString(rel))
  result.sep()
  result.item("Collapse all", enabled = a.filesOpen.len > 0, action = proc() = a.filesOpen.clear())
  result.item("Refresh", action = proc() =
    a.fileCache.clear())

proc drawFilesTab(a: App, r: Rect) =
  ## The project folder as a tree, like an IDE's file panel: double-click or
  ## Enter opens a file with its default application; right click for more.
  let ui = a.ui
  if a.proj == nil:
    ui.textIn("No project open", rect(r.x, r.y + 12, r.w, 22), colTextDim, h = CenterAlign)
    return
  let root = a.proj.dir
  var y = r.y
  ui.sectionTitle(rect(r.x, y, r.w, 26), a.proj.folder)
  if ui.iconButton("files.refresh", rect(r.x + r.w - 26, y + 3, 20, 20), "loop16", "Refresh",
                   focusable = false):
    a.fileCache.clear()
  y += 30
  discard ui.textField("files.filter", rect(r.x + 8, y, r.w - 16, 26), a.filesFilter, "Search files...")
  y += 32
  let footH = 40'f32
  let list = rect(r.x, y, r.w, max(0'f32, r.y + r.h - y - footH))
  let rowH = 22'f32

  var rows: seq[FileRow]
  let f = a.filesFilter.strip.toLowerAscii
  if f.len > 0:
    a.fileCache.refreshAll(root)
    for p in a.fileCache.all:
      if f in p.toLowerAscii:
        rows.add FileRow(path: p, name: p, dir: dirExists(root / p), size: -1)
  else:
    proc addDir(rows: var seq[FileRow], rel: string, depth: int) =
      let full = if rel.len == 0: root else: root / rel
      a.fileCache.refresh(full)
      for e in a.fileCache.dirs[full].entries:
        let p = if rel.len == 0: e.name else: rel / e.name
        rows.add FileRow(path: p, name: e.name, depth: depth, dir: e.dir, size: e.size)
        if e.dir and p in a.filesOpen: rows.addDir(p, depth + 1)
    rows.addDir("", 0)
  if a.filesCursor notin 0 ..< rows.len or rows[a.filesCursor].path != a.filesSel:
    a.filesCursor = -1
    for i, row in rows:
      if row.path == a.filesSel: a.filesCursor = i

  proc toggle(row: FileRow) =
    if row.path in a.filesOpen: a.filesOpen.excl row.path else: a.filesOpen.incl row.path
  proc activate(row: FileRow) =
    if f.len > 0 and row.dir: a.revealFile(row.path); a.filesOpen.incl row.path
    elif row.dir: toggle(row)
    elif row.path.isScriptFile: a.openScriptAt(root / row.path, 0, 0)
    else: openPath(root / row.path)

  if ui.hover(list) and not ui.scrollConsumed:
    a.filesScroll += ui.wheelNotches * rowH * 3
    if ui.wheelNotches != 0: ui.scrollConsumed = true
  ui.scrollArea("files.list", list, a.filesScroll)
  ui.pushClip(list)
  ui.scrollIntoView(a.filesScroll)
  a.filesScroll = clamp(a.filesScroll, 0, max(0, rows.len.float32 * rowH + 4 - list.h))
  # One Tab stop: Up/Down move through the rows, Left/Right fold a folder (Left
  # on a file goes to its folder), Space/Enter open a file or fold a folder.
  let listFocused = ui.tabStop("files.list", list)
  var clicked = false
  let first = max(0, int(a.filesScroll / rowH))
  for i in first ..< min(rows.len, first + int(list.h / rowH) + 2):
    let row = rows[i]
    let rr = rect(list.x, list.y + i.float32 * rowH - a.filesScroll, list.w, rowH)
    let hov = ui.hover(rr)
    let sel = row.path == a.filesSel
    ui.rect(rr, if sel: colAccentDim elif hov: colHover else: colPanel)
    let x0 = rr.x + 6 + row.depth.float32 * 14
    if row.dir and f.len == 0:
      ui.foldArrow(row.path in a.filesOpen, vec2(x0 + 6, rr.y + rowH / 2))
    ui.icon(if row.dir: "folder16" else: "nofile16", vec2(x0 + 22, rr.y + rowH / 2),
            if row.dir: colAccent else: colTextDim)
    let nx = x0 + 34
    var sizeW = 0'f32
    if not row.dir and row.size >= 0:
      let st = sizeText(row.size)
      sizeW = ui.textSize(st, FontSmall).x + 10
      ui.textIn(st, rect(rr.x + rr.w - sizeW, rr.y, sizeW, rowH), colTextDim, FontSmall)
    let nameW = max(0'f32, rr.x + rr.w - sizeW - nx - 6)
    ui.textIn(ui.ellipsize(row.name, nameW, FontSmall), rect(nx, rr.y, nameW, rowH),
              if row.name.startsWith("."): colTextDim else: colText, FontSmall)
    if hov and ui.pressed():
      ui.consumeClick()
      clicked = true
      a.filesSel = row.path
      a.filesCursor = i
      let dbl = ui.countClick("files." & row.path) >= 2
      if row.dir and f.len == 0 and ui.mouse.x < x0 + 14: toggle(row)
      elif dbl: activate(row)
    if hov and ui.pressed(MouseRight):
      clicked = true
      a.filesSel = row.path
      a.filesCursor = i
      a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, file: row.path)
      a.menuSys.openContext(ui.mouse)
  if not clicked and ui.hover(list) and ui.pressed(MouseRight):
    # Below the rows: the project folder itself.
    a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, file: ".")
    a.menuSys.openContext(ui.mouse)
  var rowRects = newSeq[Rect](rows.len)
  for i in 0 ..< rows.len:
    rowRects[i] = rect(list.x, list.y + i.float32 * rowH - a.filesScroll, list.w, rowH)
  var cur = a.filesCursor
  if ui.listNav("files.list", list, rowRects, cur, horizontal = false) and cur in 0 ..< rows.len:
    a.filesCursor = cur
    a.filesSel = rows[cur].path
  if listFocused and a.filesCursor in 0 ..< rows.len:
    let c = a.filesCursor
    let row = rows[c]
    ui.cursorRing(rowRects[c])
    if ui.navKey("files.list", KeyLeft):
      if row.dir and row.path in a.filesOpen: a.filesOpen.excl row.path
      elif f.len == 0 and row.depth > 0: a.filesSel = row.path.parentDir
    if ui.navKey("files.list", KeyRight) and row.dir and f.len == 0: a.filesOpen.incl row.path
    if ui.navActivate("files.list"): activate(row)
  if rows.len == 0:
    ui.textIn(if f.len > 0: "No files match" else: "Empty folder", rect(list.x, list.y + 8, list.w, 22),
              colTextDim, FontSmall, h = CenterAlign)
  ui.popClip()
  ui.scrollbar("files.list", list, a.filesScroll, rows.len.float32 * rowH + 4)

  # The selected file's details.
  let foot = rect(r.x, list.y + list.h, r.w, footH)
  ui.rect(rect(foot.x, foot.y, foot.w, 1), colBorder)
  if a.filesSel.len > 0:
    let full = root / a.filesSel
    var info = "Not found"
    try:
      let fi = getFileInfo(full)
      let kind = if fi.kind in {pcDir, pcLinkToDir}: "Folder" else: sizeText(fi.size)
      info = kind & " · modified " & fi.lastWriteTime.local.format("yyyy-MM-dd HH:mm")
    except OSError: discard
    ui.text(ui.ellipsize(a.filesSel, r.w - 20, FontSmall), vec2(foot.x + 10, foot.y + 4), colText, FontSmall)
    ui.text(info, vec2(foot.x + 10, foot.y + 20), colTextDim, FontSmall)

proc stamp(t: float): string =
  ## The Console's and Issues list's time column.
  t.fromUnixFloat.local.format("HH:mm:ss")

proc drawConsole(a: App, body: Rect) =
  let ui = a.ui
  let lineH = 18'f32
  var lines = a.log
  if a.busy:
    for l in a.job.logTail(6).splitLines: lines.add LogLine(text: "  " & l)
  if ui.hover(body) and not ui.scrollConsumed: a.logScroll -= ui.wheelNotches * lineH * 3
  # The scrollbar counts from the top; logScroll from the newest line.
  let maxScroll = max(0, lines.len.float32 * lineH - body.h + 8)
  var fromTop = maxScroll - clamp(a.logScroll, 0, maxScroll)
  ui.scrollArea("console", body, fromTop)
  a.logScroll = maxScroll - fromTop
  ui.pushClip(body)
  var up = -a.logScroll  # logScroll grows towards older lines: the contents move down.
  ui.scrollIntoView(up)
  a.logScroll = -up
  let total = lines.len.float32 * lineH
  a.logScroll = clamp(a.logScroll, 0, max(0, total - body.h + 8))
  let bottomY = body.y + body.h - 4 + a.logScroll
  # Lines start after a time column; the running job's log tail has no time.
  let tx = body.x + 10 + ui.textSize("00:00:00", FontSmall).x + 10
  # Selection: a drag selects characters, a double-click a word (a drag then goes
  # by words), a triple-click the whole log. The time column isn't part of it.
  template wordOf(p: (int, int)): (int, int) =
    let s = lines[p[0] - a.logDropped].text
    var (b, e) = (min(p[1], max(s.len - 1, 0)), min(p[1], max(s.len - 1, 0)))
    if s.len > 0:
      let cls = charClass(s[b])
      while b > 0 and charClass(s[b - 1]) == cls: dec b
      while e < s.len and charClass(s[e]) == cls: inc e
    (b, e)
  template mousePos(): (int, int) =
    let i = clamp(floor((ui.mouse.y - bottomY) / lineH).int + lines.len, 0, lines.high)
    (i + a.logDropped, ui.textOffset(lines[i].text, ui.mouse.x - tx, FontSmall))
  if lines.len > 0 and ui.hover(body) and ui.pressed():
    ui.consumeClick()
    let clicks = ui.countClick("console")
    let p = mousePos()
    a.logDrag = clicks
    a.logPressAt = ui.mouse
    a.logLink = (-1, -1)
    if clicks == 1:
      (a.logAnchor, a.logCaret) = (p, p)
      let text = lines[p[0] - a.logDropped].text
      if a.geo != nil and ui.mouse.x >= tx - 4 and ui.mouse.x <= tx + ui.textSize(text, FontSmall).x + 4:
        a.logLink = parseFaceRef(text)
    elif clicks == 2:
      let (b, e) = wordOf(p)
      (a.logAnchor, a.logCaret, a.logWordStart, a.logWord) = ((p[0], b), (p[0], e), (p[0], b), (p[0], e))
    else:
      (a.logAnchor, a.logCaret) = ((a.logDropped, 0), (lines.high + a.logDropped, lines[^1].text.len))
  elif ui.window.buttonPressed[MouseLeft] and not ui.hover(body):
    a.logCaret = a.logAnchor
  if a.logDrag > 0:
    if not ui.down():
      if a.logLink[0] >= 0 and (ui.mouse - a.logPressAt).length <= 4: a.focusFace(a.logLink[0], a.logLink[1])
      a.logDrag = 0
    elif a.logDrag < 3 and lines.len > 0:
      wantCursor = IBeamCursor
      if ui.mouse.y < body.y: a.logScroll += lineH
      elif ui.mouse.y > body.y + body.h: a.logScroll -= lineH
      let p = mousePos()
      if a.logDrag == 1: a.logCaret = p
      else:
        let (b, e) = wordOf(p)
        # Anchored at the double-clicked word: its far end stays selected.
        if p < a.logWord: (a.logAnchor, a.logCaret) = (a.logWord, (p[0], b))
        else: (a.logAnchor, a.logCaret) = (a.logWordStart, (p[0], e))
  let selLo = min(a.logAnchor, a.logCaret)
  let selHi = max(a.logAnchor, a.logCaret)
  let hasSel = selLo != selHi
  # One Tab stop: Up/Down move through the face links, Space/Enter follow one.
  if ui.tabStop("console", body):
    let ctrl = ui.window.ctrlDown
    if ctrl and lines.len > 0 and ui.navKey("console", KeyA):
      (a.logAnchor, a.logCaret) = ((a.logDropped, 0), (lines.high + a.logDropped, lines[^1].text.len))
    if hasSel and ctrl and ui.navKey("console", KeyC):
      var copied: seq[string]
      for n in max(selLo[0], a.logDropped) .. min(selHi[0], lines.high + a.logDropped):
        let s = lines[n - a.logDropped].text
        copied.add s[(if n == selLo[0]: min(selLo[1], s.len) else: 0) ..< (if n == selHi[0]: min(selHi[1], s.len) else: s.len)]
      setClipboardString(copied.join("\n"))
    if hasSel and ui.navKey("console", KeyEscape): a.logCaret = a.logAnchor
    var links: seq[Rect]
    var refs: seq[(int, int)]
    if a.geo != nil:
      for i, l in lines:
        let (face, corner) = parseFaceRef(l.text)
        if face < 0: continue
        let y = bottomY - (lines.len - i).float32 * lineH
        links.add rect(tx - 4, y, ui.textSize(l.text, FontSmall).x + 8, lineH)
        refs.add (face, corner)
    if a.logCursor notin 0 ..< links.len: a.logCursor = links.high
    discard ui.listNav("console", body, links, a.logCursor, horizontal = false)
    if a.logCursor in 0 ..< links.len:
      ui.cursorRing(links[a.logCursor])
      if ui.navActivate("console"): a.focusFace(refs[a.logCursor][0], refs[a.logCursor][1])
  elif ui.hover(body) and ui.window.buttonPressed[MouseLeft]:
    ui.navId = "console"
  for i in countdown(lines.high, 0):
    let y = bottomY - (lines.len - i).float32 * lineH
    if y < body.y - lineH: break
    if y > body.y + body.h: continue
    if lines[i].time > 0:
      ui.text(stamp(lines[i].time), vec2(body.x + 10, y), colTextDim, FontSmall)
    let n = i + a.logDropped
    if hasSel and n >= selLo[0] and n <= selHi[0]:
      let s = lines[i].text
      let x0 = ui.textSize(s[0 ..< (if n == selLo[0]: min(selLo[1], s.len) else: 0)], FontSmall).x
      let x1 = ui.textSize(s[0 ..< (if n == selHi[0]: min(selHi[1], s.len) else: s.len)], FontSmall).x
      ui.rect(rect(tx + x0, y, x1 - x0, lineH), colAccentDim)
    let (face, _) = parseFaceRef(lines[i].text)
    if face >= 0 and a.geo != nil:
      # A link: a click (not a drag) puts that face's corner under the vertex tool.
      let sz = ui.textSize(lines[i].text, FontSmall)
      let hit = rect(tx - 4, y, sz.x + 8, lineH)
      let hot = ui.hover(hit)
      if hot:
        ui.rect(hit, colHover)
        ui.rect(rect(tx, y + sz.y, sz.x, 1), colAccentHover)
      ui.text(lines[i].text, vec2(tx, y), if hot: colAccentHover else: colAccent, FontSmall)
      continue
    ui.text(lines[i].text, vec2(tx, y), if lines[i].error: colError elif lines[i].warning: colWarning else: colTextDim, FontSmall)
    if ui.hover(rect(tx, y, body.w, lineH)) and ui.hover(body): wantCursor = IBeamCursor
  ui.popClip()
  ui.scrollbar("console", body, maxScroll - a.logScroll, total + 8)

proc drawIssues(a: App, body: Rect) =
  let ui = a.ui
  ui.scrollArea("issues", body, a.issuesScroll)
  ui.pushClip(body)
  if a.issues.len == 0:
    # Stamped with the last check (build), so a stale "no issues" is visible.
    var x = body.x + 10
    if a.issuesTime > 0:
      ui.text(stamp(a.issuesTime), vec2(x, body.y + 6), colTextDim, FontSmall)
      x += ui.textSize("00:00:00", FontSmall).x + 10
    ui.text("No issues found.", vec2(x, body.y + 6), colTextDim, FontSmall)
  # One Tab stop: Up/Down move through the issues, Space/Enter go to one.
  let listFocused = ui.tabStop("issues", body)
  if ui.hover(body) and not ui.scrollConsumed: a.issuesScroll += ui.wheelNotches * 20 * 3
  ui.scrollIntoView(a.issuesScroll)
  a.issuesScroll = clamp(a.issuesScroll, 0, max(0, a.issues.len.float32 * 20 + 8 - body.h))
  proc go(iss: Issue) =
    if iss.report.len > 0:
      showInFolder(iss.report)
    elif iss.mcpPort:
      a.openSettings()
      a.settingsPage = 0
      a.settingsPortMark = true
      ui.focusId = "settings.mcpport#field"
      ui.focusFresh = true
    elif iss.face >= 0: a.focusFace(iss.face, iss.corner)
    else:
      a.clearSelection()
      if iss.obj != nil: iss.obj.selected = true
      a.frameSelection()
  # Columns: time, severity label, text.
  let lx = body.x + 10 + ui.textSize("00:00:00", FontSmall).x + 10
  let tx = lx + ui.textSize("Warning", FontSmall).x + 12
  var rows = newSeq[Rect](a.issues.len)
  for k, iss in a.issues:
    let row = rect(body.x, body.y + 4 + k.float32 * 20 - a.issuesScroll, body.w, 20)
    rows[k] = row
    if row.y + row.h < body.y or row.y > body.y + body.h: continue
    if ui.hover(row):
      ui.rect(row, colHover)
      if ui.pressed():
        ui.consumeClick()
        a.issuesCursor = k
        go(iss)
    ui.text(stamp(iss.time), vec2(body.x + 10, row.y + 2), colTextDim, FontSmall)
    let sevCol = case iss.severity
      of sevError: colError
      of sevWarning: colWarning
      of sevInfo: colTextDim
    ui.text(capitalizeAscii($iss.severity), vec2(lx, row.y + 2), sevCol, FontSmall)
    ui.text(iss.text, vec2(tx, row.y + 2), colText, FontSmall)
  discard ui.listNav("issues", body, rows, a.issuesCursor, horizontal = false)
  if listFocused and a.issuesCursor in 0 ..< rows.len:
    ui.cursorRing(rows[a.issuesCursor])
    if ui.navActivate("issues"): go(a.issues[a.issuesCursor])
  ui.popClip()
  ui.scrollbar("issues", body, a.issuesScroll, a.issues.len.float32 * 20 + 8)

# --- properties ----------------------------------------------------------------------------

# --- dock ------------------------------------------------------------------------------------

const
  LockableTabs = {pkProperties, pkClasses}  ## Tabs with a lock: they stop following the selection.
  TabLockW = 18'f32                         ## The room the lock takes in such a tab.

proc tabRects(a: App, n: DockNode): seq[Rect] =
  ## The tabs of a panel stack, as its tab bar draws them. When they don't fit,
  ## the widest give up room first, so every tab stays in sight (its label cut short).
  var widths: seq[float32]
  for t in n.tabs: widths.add a.ui.textSize($t).x + 20 + (if t in LockableTabs: TabLockW else: 0)
  let room = n.r.w - 12
  var total = 0'f32
  for w in widths: total += w
  if total > room and widths.len > 0:
    var order = toSeq(0 ..< widths.len)
    order.sort(proc(i, j: int): int = cmp(widths[i], widths[j]))
    var left = room
    for k, i in order:
      let lock = if n.tabs[i] in LockableTabs: TabLockW else: 0'f32
      widths[i] = max(min(widths[i], left / float32(order.len - k)), lock + 24)
      left -= widths[i]
  var x = n.r.x + 6
  for w in widths:
    result.add rect(x, n.r.y, w, DockTabH)
    x += w

proc propsPage(a: App): PropsLock =
  ## What Properties shows now (its lock keeps that): a group picked in the
  ## Map tab, objects or the level; kind plNone for faces and vertex handles,
  ## which can't be locked.
  if a.propsLock.kind != plNone: return a.propsLock
  let g = a.pickedGroup
  if g != 0: return PropsLock(kind: plGroup, group: g)
  if a.geo != nil and a.tool in {toolVertex, toolEdge, toolFace} and a.selHandles.len > 0: return
  let sel = a.selection
  if sel.len > 0: return PropsLock(kind: plObjects, objs: sel)
  if a.geo != nil and a.selectedFaceSet.len > 0: return
  PropsLock(kind: plLevel)

proc tabLocked(a: App, t: PanelKind): bool =
  if t == pkProperties: a.propsLock.kind != plNone else: a.classLock

proc toggleTabLock(a: App, t: PanelKind) =
  ## The lock on a Properties or Classes tab. Unlocked, the panel shows the
  ## selection again (the Classes page follows the selected object's class).
  if t == pkProperties:
    if a.propsLock.kind != plNone:
      a.propsLock = PropsLock()
      a.propsScroll = 0
    else:
      a.propsLock = a.propsPage
  else:
    a.classLock = not a.classLock
    if a.classLock: a.classLockFollow = nil
    else: a.classFor = nil   # The selection's class opens again (classFollows).

proc tabLockTip(a: App, t: PanelKind): string =
  if t == pkProperties:
    case a.propsLock.kind
    of plNone:
      if a.propsPage.kind == plNone: "Lock: keep showing what's selected (objects, a group or the level; " &
                                     "not faces or vertices) whatever you select next"
      else: "Lock: keep showing what's selected now, whatever you select next"
    of plObjects: "Locked on " & (if a.propsLock.objs.len == 1: typeName(a.propsLock.objs[0].tag) & " #" &
                                    $a.propsLock.objs[0].id
                                  else: $a.propsLock.objs.len & " objects") &
                  ": click to show the selection again"
    of plGroup: "Locked on group " & a.groupName(a.propsLock.group) & ": click to show the selection again"
    of plLevel: "Locked on the level: click to show the selection again"
  elif a.classLock: "Locked on " & a.className.classLabel & ": click to follow the selected object's class again"
  else: "Lock: keep this class open whatever you select next"

proc dockTabBar(a: App, n: DockNode) =
  ## A stack's tabs: click one to bring it to the front, drag one to move the
  ## panel, right click the bar to add a panel to it. Properties and Classes
  ## tabs have a lock. One Tab stop; Left/Right switch tabs while it has
  ## keyboard focus.
  let ui = a.ui
  let bar = rect(n.r.x, n.r.y, n.r.w, DockTabH)
  ui.rect(bar, colPanel)
  let id = "dock." & $n.tabs[0]
  let focused = ui.tabStop(id, bar)
  if ui.navKey(id, KeyLeft): n.active = (n.active + n.tabs.len - 1) mod n.tabs.len
  if ui.navKey(id, KeyRight): n.active = (n.active + 1) mod n.tabs.len
  for k, tr in a.tabRects(n):
    let t = n.tabs[k]
    let sel = n.active == k
    let moving = a.dockDragging and a.dockPress.kind == t
    var label = tr
    if t in LockableTabs:
      label = rect(tr.x, tr.y, tr.w - TabLockW, tr.h)
      let lr = rect(tr.x + tr.w - TabLockW - 6, tr.y + (tr.h - 22) / 2, 22, 22)
      let locked = a.tabLocked(t)
      let can = locked or t == pkProperties and a.propsPage.kind != plNone or
                t == pkClasses and a.className.len > 0
      if ui.iconButton("dock.lock." & $t, lr, if locked: "lock16" else: "unlock16", a.tabLockTip(t),
                       enabled = can and not a.dockDragging, toggled = locked, focusable = false):
        a.toggleTabLock(t)
    if ui.hover(tr) and ui.pressed():
      n.active = k
      ui.navId = id
      a.dockPress = (true, t, ui.mouse)
      ui.consumeClick()
    let shown = ui.ellipsize($t, label.w - 12)
    ui.textIn(shown, label, if moving: colTextDisabled elif sel: colText else: colTextDim, h = CenterAlign)
    if shown != $t: ui.tip(label, $t)
    if sel: ui.rect(rect(tr.x + 4, tr.y + tr.h - 2, tr.w - 8, 2), colAccent)
    if sel and focused: ui.cursorRing(rect(tr.x + 1, tr.y + 2, tr.w - 2, tr.h - 4))
  ui.rect(rect(bar.x, bar.y + bar.h - 1, bar.w, 1), colBorder)
  if ui.hover(bar) and ui.pressed(MouseRight) and not a.dockDragging:
    a.ctx = CtxMenu(pos: ui.mouse, view: -1, face: -1, dockLeaf: n)
    a.ctxPending = true

proc dockTarget(a: App, area: Rect): (DockNode, DockZone, int) =
  ## Where the dragged tab would go if released now: a stack's tabs (at an
  ## index), a side of a stack, or a side of the whole layout.
  let m = a.ui.mouse
  result = (nil, dzNone, 0)
  if not m.inside(area): return
  const Edge = 16'f32
  if m.x < area.x + Edge: result = (a.dock, dzLeft, 0)
  elif m.x >= area.x + area.w - Edge: result = (a.dock, dzRight, 0)
  elif m.y < area.y + Edge: result = (a.dock, dzTop, 0)
  elif m.y >= area.y + area.h - Edge: result = (a.dock, dzBottom, 0)
  else:
    for l in a.dock.leaves:
      if not m.inside(l.r): continue
      if m.y < l.r.y + DockTabH:
        var idx = l.tabs.len
        for k, tr in a.tabRects(l):
          if m.x < tr.x + tr.w / 2:
            idx = k
            break
        result = (l, dzTabs, idx)
      else:
        let u = (m.x - l.r.x) / l.r.w
        let v = (m.y - l.r.y - DockTabH) / max(1'f32, l.r.h - DockTabH)
        let d = [u, 1 - u, v, 1 - v]
        let k = minIndex(d)
        result = if d[k] < 0.25: (l, [dzLeft, dzRight, dzTop, dzBottom][k], 0)
                 else: (l, dzTabs, l.tabs.len)
      break
  # Onto its own lone stack: nowhere to go.
  let src = a.dock.leafOf(a.dockPress.kind)
  if result[0] != nil and src == result[0] and src.tabs.len == 1: result = (nil, dzNone, 0)

proc drawDockNode(a: App, n: DockNode) =
  let ui = a.ui
  if not n.isLeaf:
    for k in n.kids: a.drawDockNode(k)
    let (dragging, p) = a.divider("dock." & $cast[int](n), n.divider, n.row)
    if dragging:
      let total = (if n.row: n.r.w else: n.r.h) - SplitW
      let start = if n.row: n.r.x else: n.r.y
      if total > 0: n.frac = clamp((p - SplitW / 2 - start) / total, 0.02, 0.98)
    return
  a.dockTabBar(n)
  let body = rect(n.r.x, n.r.y + DockTabH, n.r.w, max(0'f32, n.r.h - DockTabH))
  let kind = n.activeTab
  # The views draw themselves (before the UI): only the tool options strip here.
  if kind != pkViewport: ui.rect(body, colPanel)
  ui.pushClip(body)
  case kind
  of pkViewport:
    # Both float over the views; raised over their overlays at the frame's end.
    let mark = ui.sk.vertexMark
    # The Overlays popover, under its button in a view header (drawn after
    # the panels: last frame's), or closed when that view isn't showing.
    # It takes the mouse first and shows over the rest (raised below).
    var popover = (0, 0)
    if a.overlaysOpen:
      if a.overlaysAnchorFrame >= a.frameNo - 1:
        let start = ui.sk.vertexMark
        a.drawOverlays(a.overlaysAnchor)
        popover = (start, ui.sk.vertexMark)
      else: a.overlaysOpen = false
    a.drawToolOptions()
    a.drawToolsBar()
    a.drawPolyCount()
    a.drawLoadLines()
    a.drawSliceBars()
    if popover[1] > popover[0]: ui.sk.raiseVertices(popover[0], popover[1])
    a.floatSpan = (mark, ui.sk.vertexMark)
    let views = a.viewsArea
    if views.w > 0:
      for (id, r, vertical) in a.viewDividers(views):
        let (dragging, p) = a.divider(id, r, vertical)
        if dragging:
          if id == "view.x": a.splitX = clamp((p - views.x) / views.w, 0.1, 0.9)
          else: a.splitY = clamp((p - views.y) / views.h, 0.1, 0.9)
  of pkProperties: a.drawProperties(body)
  of pkClasses: a.drawClassesPage(body)
  of pkMap: a.drawMapTab(body)
  of pkFiles: a.drawFilesTab(body)
  of pkEntityBrowser: a.drawEntityBrowser(body)
  of pkTextureBrowser: a.drawTextureBrowser(body)
  of pkTextureCollections: a.drawTextureCollections(body)
  of pkSoundBrowser: a.drawSoundBrowser(body)
  of pkConsole: a.drawConsole(body)
  of pkIssues: a.drawIssues(body)
  of pkScripts: a.drawScripts(body)
  ui.popClip()

proc layoutPanels*(a: App, area: Rect) =
  ## Before drawing: every panel's rect, and the map views' (empty when the
  ## Viewport isn't the front tab of its stack).
  a.dock.layoutDock(area)
  let l = a.dock.leafOf(pkViewport)
  a.viewsArea = rect(0, 0, 0, 0)
  if l != nil and l.activeTab == pkViewport:
    let top = DockTabH
    a.viewsArea = rect(l.r.x, l.r.y + top, l.r.w, max(0'f32, l.r.h - top))

proc drawPanels*(a: App, area: Rect) =
  ## The panels as layoutPanels placed them, and a tab being dragged to
  ## another place: released over a stack's tabs (or its middle) it joins
  ## them, over a side of a stack or of the whole layout it splits that.
  let ui = a.ui
  if a.dockDragging: ui.captured = true   # Nothing under the drag reacts.
  let sel = a.selection
  if sel != a.tabSelSeen:
    a.tabSelSeen = sel
    # Objects none of which has a class the Classes page can show: when Classes
    # shares a stack with Properties, Properties comes to the front (not while
    # Classes is locked, which keeps it on its class).
    if sel.len > 0 and not a.classLock and not sel.anyIt(it.tag in ["CHAR", "PART"]):
      let l = a.dock.leafOf(pkClasses)
      if l != nil and l.activeTab == pkClasses and pkProperties in l.tabs:
        l.active = l.tabs.find(pkProperties)
  a.classFollows()
  a.drawDockNode(a.dock)
  if a.ambientEdit == nil: a.drawFieldDrop()   # Over every panel: Properties and Classes both have such fields.
  a.drawScriptPopups()
  if a.dockPress.on:
    if ui.window.buttonPressed[KeyEscape]:
      a.dockPress.on = false
      a.dockDragging = false
    elif not ui.window.buttonDown[MouseLeft]:
      if a.dockDragging:
        let (t, z, idx) = a.dockTarget(area)
        if t != nil: a.dropPanel(a.dockPress.kind, t, z, idx)
      a.dockPress.on = false
      a.dockDragging = false
    elif not a.dockDragging and (ui.mouse - a.dockPress.at).length > 6:
      a.dockDragging = true
  if a.dockDragging:
    let (t, z, idx) = a.dockTarget(area)
    ui.sk.pushLayer(PopupsLayer)
    if t != nil:
      let r = t.r
      let share = if t.isLeaf: 0.5'f32 else: 0.3
      let hint = case z
        of dzTabs: (if ui.mouse.y < r.y + DockTabH: rect(0, 0, 0, 0)
                    else: rect(r.x, r.y + DockTabH, r.w, r.h - DockTabH))
        of dzLeft: rect(r.x, r.y, r.w * share, r.h)
        of dzRight: rect(r.x + r.w * (1 - share), r.y, r.w * share, r.h)
        of dzTop: rect(r.x, r.y, r.w, r.h * share)
        of dzBottom: rect(r.x, r.y + r.h * (1 - share), r.w, r.h * share)
        of dzNone: rect(0, 0, 0, 0)
      if hint.w > 0:
        ui.rect(hint, colAccentDim)
        ui.border(hint, colAccent, 2)
      if z == dzTabs:
        # Where the tab goes among the others.
        let rs = a.tabRects(t)
        let x = if idx < rs.len: rs[idx].x elif rs.len > 0: rs[^1].x + rs[^1].w else: r.x + 6
        ui.rect(rect(x - 1, r.y + 3, 3, DockTabH - 6), colAccent)
    let label = $a.dockPress.kind
    let lr = rect(ui.mouse.x + 12, ui.mouse.y + 8, ui.textSize(label).x + 20, 24)
    ui.rect(rect(lr.x + 2, lr.y + 2, lr.w, lr.h), colShadow)
    ui.rect(lr, colPopup)
    ui.border(lr, colAccent)
    ui.textIn(label, lr, colText, h = CenterAlign)
    ui.sk.popLayer()
  if not a.settingsOpen: ui.drawColorPicker()   # View > Settings draws it above itself

type KeyHint = tuple[key, label: string]

proc shortcutMods(sc: string): (set[char], string) =
  ## "Ctrl+Shift+K" -> ({'c', 's'}, "K").
  let parts = sc.split('+')
  if parts.len < 2: return ({}, sc)
  var m: set[char]
  for p in parts[0 .. ^2]:
    case p
    of "Ctrl": m.incl 'c'
    of "Shift": m.incl 's'
    of "Alt": m.incl 'a'
    else: discard
  (m, parts[^1])

proc modifierHints(a: App): seq[seq[KeyHint]] =
  ## What the held modifiers do right now: mouse gestures first (they depend
  ## on the tool, the view and the selection), then keys, one group per menu.
  let w = a.window
  var held: set[char]
  if w.ctrl: held.incl 'c'
  if w.shiftDown: held.incl 's'
  if w.alt: held.incl 'a'
  if held == {}: return
  if a.overScriptEditor:
    # The Scripts panel's editor: its own gestures, not the views'.
    if held == {'c'}:
      result.add @[("LMB", "Declaration: list its uses"), ("LMB", "Use: go to its declaration"),
                   ("LMB", "Object name: select it"), ("Wheel", "Text size")]
      result.add @[("D", "Select the next occurrence too"), ("T", "Swap the selections' texts")]
    elif held == {'s'}:
      result.add @[("F12", "List the uses of the name at the cursor")]
    elif held == {'c', 's'}:
      result.add @[("D", "Duplicate the cursors' lines"), ("Up/Down", "Move the cursors' lines up / down")]
    elif held == {'a'}:
      result.add @[("LMB", "Add a cursor"), ("Drag", "Add a selection")]
    elif held == {'c', 'a'}:
      result.add @[("Up/Down", "Add a cursor above / below")]
    return
  let vi = if a.hoverView >= 0: a.hoverView else: a.activeView
  let in3D = vi >= 0 and a.views[vi].cam.kind == vk3D
  let noTool = a.tool == toolSelect
  let handlesTool = a.tool in {toolVertex, toolEdge, toolFace}
  let pieces = a.selPieces.len > 0
  let oneFace = a.selFaces.len == 1 and not a.hasNodeSelection
  let faceMode = a.selFaces.len > 0 and not a.hasNodeSelection
  let drawing = a.drag.kind == dkDraw
  let moving = a.drag.kind in {dkMove, dkHandles, dkRotateCenter}
  var mouse: seq[KeyHint]
  if held == {'c'}:
    if handlesTool:
      mouse = @[("LMB", "Toggle handle"), ("Drag", "Lasso: toggle handles")]
    else:
      mouse = @[("LMB", "Add / remove from selection"), ("Drag", "Paint select (from a decal: decals only)")]
      if noTool and a.hasSelection: mouse.add ("Drag", "On the selection: duplicate and move")
      if noTool and a.selection.len > 0: mouse.add ("Drag", "On an arrow or square: duplicate and move along it")
      if noTool and a.selection.len > 0: mouse.add ("Drag", "Empty space: rectangle, toggle entities or sound faces")
      if noTool and a.selBoxFaces.len > 0: mouse.add ("LMB", "Volume face handle: toggle")
      mouse.add ("Dbl", "Add all in layer")
      if in3D: mouse.add ("Wheel", "Select next behind / in front")
  elif held == {'s'}:
    if drawing: mouse = @[("Drag", "Square " & ($a.shape).toLowerAscii)]
    elif moving: mouse = @[("Drag", "Lock to one axis")]
    elif a.drag.kind == dkScaleObj: mouse = @[("Drag", "Scale along all three axes")]
    else:
      mouse = @[("LMB", "Select face"), ("Dbl", "Select all faces of a piece")]
      if a.objScaleShown: mouse.add ("Drag", "Furniture gizmo handle: scale all three axes")
      if noTool and pieces: mouse.add ("Drag", "Selected brush's face: extrude")
      if noTool and a.selFaces.len > 0 and not a.hasNodeSelection: mouse.add ("Drag", "Paint select faces")
      if a.tool == toolBrush:
        # In a 2D view only when the polygon doesn't face it (polygonUnder).
        let s = a.assembleShape
        if in3D or (s.polygon and vi >= 0 and abs(s.normal.dot(a.views[vi].cam.kind.axes.toViewer)) <= 0.999):
          mouse.add ("Drag", "On the polygon: raise it into a brush")
      if in3D: mouse.add ("Wheel", "Zoom")
  elif held == {'a'}:
    if a.drag.kind == dkPlace and a.drag.placed != nil and a.drag.placed.isDecal:
      mouse = @[("Drag", "Decal: stay put, turn it toward the mouse")]
    elif drawing: mouse = @[("Drag", "Change height")]
    elif moving or (noTool and a.hasNodeSelection and in3D): mouse = @[("Drag", "Move vertically")]
    if oneFace:
      mouse.add ("LMB", "Copy the selected face's texture here")
      mouse.add ("Drag", "Paint it on every face you touch")
      mouse.add ("Dbl", "Copy it to the whole piece")
    if in3D: mouse.add ("RDrag", "Orbit")
    mouse.add ("MDrag", "Pan")
  elif held == {'c', 's'}:
    mouse = @[("LMB", "Add / remove face"), ("Dbl", "Add all faces of a piece"),
              ("Drag", "Paint select faces")]
    if noTool and a.selFaces.len > 0: mouse[^1] = ("Drag", "Nearest edge: into the face cuts it, out of it extends it")
    if noTool and pieces: mouse.add ("Drag", "Selected brush's face: split off a new brush")
  elif held == {'c', 'a'}:
    mouse = @[("Wheel", "Grid size")]
    if oneFace:
      mouse.add ("LMB", "Copy only the texture here")
      mouse.add ("Drag", "Paint only the texture on faces you touch")
    if noTool and a.hasSelection: mouse.add ("Drag", "Duplicate and move vertically")
  elif held == {'s', 'a'}:
    if drawing: mouse = @[("Drag", "Cube")]
    else:
      mouse = @[("Dbl", "Select coplanar faces")]
      if noTool and pieces: mouse.add ("Drag", "Selected brush's face: move it")
      if a.tool == toolVertex and a.selHandles.len == 1: mouse.add ("LMB", "Snap corner onto clicked one")
      if oneFace:
        mouse.add ("LMB", "Copy texture, wrapped around the edge")
        mouse.add ("Drag", "Paint texture, wrapping around edges")
  elif held == {'c', 's', 'a'}:
    mouse = @[("Dbl", "Add coplanar faces")]
    if noTool and pieces: mouse.add ("Drag", "Selected brush's face: stamp a new brush")
  if a.sliceHot >= 0:
    # Over a 2D view's slice slider, or dragging it: only its own gesture.
    mouse = if held == {'s'}: @[("Drag", "Slice slider: move a knob 4× finer")] else: @[]
  if mouse.len > 0: result.add mouse
  # Keys: everything the menus bind to these modifiers.
  for (_, items) in a.menus:
    var hints: seq[KeyHint]
    for it in items.leaves:
      if it.separator or it.shortcut.len == 0 or not it.enabled: continue
      let (m, key) = shortcutMods(it.shortcut)
      if m == held: hints.add (key, it.label)
    if hints.len > 0: result.add hints
  # Keys that aren't menu items.
  var extra: seq[KeyHint]
  if held == {'c'}:
    if faceMode: extra = @[("Arrows", "Move texture (fine)"), ("PgUp/PgDn", "Rotate texture 1°")]
    else: extra = @[("Arrows", "Duplicate and move"), ("PgUp/PgDn", "Duplicate and move up/down")]
    if a.tool == toolClip: extra.add ("Enter", "Keep front / both / back")
  elif held == {'s'}:
    if faceMode: extra.add @[("Arrows", "Move texture (coarse)"), ("PgUp/PgDn", "Rotate texture 90°"),
                             ("R", "Reset texture")]
  elif held == {'a'}:
    let ang = if a.tool == toolRotate: fmtNum(a.rotateAngle.float32) & "°" else: "90°"
    extra = @[("Left/Right", "Yaw " & ang), ("Up/Down", "Roll " & ang), ("PgUp/PgDn", "Pitch " & ang)]
  elif held == {'s', 'a'}:
    extra = @[("R", "World-align texture")]
  if extra.len > 0: result.add extra

proc keyHintBar(a: App, r: Rect, groups: seq[seq[KeyHint]]) =
  ## Blender-style row of [key] label pairs; groups split by a divider.
  ## Hints that don't fit scroll sideways with the mouse wheel, with an
  ## arrow at each end that has more hidden past it. (From Majestic.)
  let ui = a.ui
  let capH = r.h - 6
  proc mouseIcon(key: string): string =
    ## Mouse inputs (LMB, RMB, MMB, Wheel, Drag) draw as an icon, not a key cap.
    for (k, spec) in mouseIcons:
      if k == key: return spec[0]
  proc capW(key: string): float32 =
    let icon = mouseIcon(key)
    if icon.len > 0: ui.sk.getImageSize(icon).x
    else: max(capH, ui.textSize(key, FontSmall).x + 10)
  proc pairW(h: KeyHint): float32 = capW(h.key) + 5 + ui.textSize(h.label, FontSmall).x
  const PairGap = 14'f32
  const GroupGap = 25'f32
  const Pad = 10'f32
  const ArrowW = 18'f32
  const WheelStep = 60'f32
  var pos: seq[seq[float32]]
  var dividers: seq[float32]
  var x = 0'f32
  for gi, g in groups:
    if gi > 0:
      dividers.add x + GroupGap / 2
      x += GroupGap
    pos.add @[]
    for i, h in g:
      if i > 0: x += PairGap
      pos[^1].add x
      x += pairW(h)
  let view = rect(r.x + Pad, r.y, r.w - 2 * Pad, r.h)
  let maxScroll = if x > view.w: x - view.w + ArrowW else: 0'f32
  # Other modifiers show other hints, which start from the left again.
  let key = $groups
  if key != a.hintScrollKey:
    a.hintScrollKey = key
    a.hintScroll = 0
  if ui.hover(r) and ui.scroll() != 0:
    a.hintScroll += ui.wheelNotches * WheelStep
    ui.scrollConsumed = true
  a.hintScroll = clamp(a.hintScroll, 0, maxScroll)
  let (moreLeft, moreRight) = (a.hintScroll > 0, a.hintScroll < maxScroll)
  let left = view.x - a.hintScroll + (if moreLeft: ArrowW else: 0)
  ui.rect(r, colPanel)
  ui.rect(rect(r.x, r.y, r.w, 1), colBorder)
  var clip = view
  if moreLeft: clip.x += ArrowW; clip.w -= ArrowW
  if moreRight: clip.w -= ArrowW
  ui.pushClip(clip)
  for dx in dividers:
    ui.rect(rect(left + dx, r.y + 5, 1, r.h - 10), colBorder)
  for gi, g in groups:
    for i, h in g:
      let cap = rect(left + pos[gi][i], r.y + (r.h - capH) / 2, capW(h.key), capH)
      if cap.x > clip.x + clip.w or cap.x + pairW(h) < clip.x: continue
      let icon = mouseIcon(h.key)
      if icon.len > 0:
        ui.icon(icon, cap.xy + cap.wh / 2, colText)
      else:
        ui.rect(cap, colPanelRaised)
        ui.border(cap, colBorder)
        ui.textIn(h.key, cap, colText, FontSmall, h = CenterAlign)
      let lw = ui.textSize(h.label, FontSmall).x
      ui.textIn(h.label, rect(cap.x + cap.w + 5, r.y, lw + 2, r.h), colTextDim, FontSmall)
  ui.popClip()
  if moreLeft:
    ui.rect(rect(clip.x - 1, r.y + 5, 1, r.h - 10), colBorder)
    ui.icon("arrowleft16", vec2(r.x + (Pad + ArrowW) / 2, r.y + r.h / 2), colAccent)
  if moreRight:
    ui.rect(rect(clip.x + clip.w, r.y + 5, 1, r.h - 10), colBorder)
    ui.icon("arrow16", vec2(r.x + r.w - (Pad + ArrowW) / 2, r.y + r.h / 2), colAccent)

var polyKey: Hash
var polyAt = 0.0
var polyShown: tuple[sel, total: PolyCount]

proc polyCount(a: App): tuple[sel, total: PolyCount] =
  ## The poly count's numbers: the selection's and the level's as Build makes it
  ## (hidden pieces, hidden objects' geometry or the hidden Geometry layer left
  ## out). Worked out again when the geometry, the selection or what's hidden
  ## changes, at most 5 times a second while it keeps changing (a drag changes
  ## the geometry every frame).
  if a.geo == nil or GeometryLayer in a.layerHidden: return
  let g = a.geo
  var hidden, selCodes: HashSet[int32]
  for o in a.objects:
    let c = o.objectCode
    if c == -1: continue
    if not a.visible(o): hidden.incl c
    elif o.selected: selCodes.incl c
  var h: Hash = hash(cast[int](g)) !& hash(g.version) !& hash(g.pieces.len) !& hash(hidden) !&
                hash(selCodes) !& hash(a.selFaces) !& hash(a.selPieces)
  for i, p in g.pieces:
    if p.hidden: h = h !& hash(i)
  h = !$h
  let now = epochTime()
  if h != polyKey and now - polyAt >= 0.2:
    polyKey = h
    polyAt = now
    let app = a
    polyShown = g.polyCounts(
      proc(fi: int): bool =
        let f = g.faces[fi]
        not (f.piece >= 0 and f.piece < g.pieces.len and g.pieces[f.piece].hidden) and
          (f.objectId == -1 or f.objectId notin hidden),
      proc(fi: int): bool =
        let f = g.faces[fi]
        fi in app.selFaces or f.piece in app.selPieces or (f.objectId != -1 and f.objectId in selCodes))
  polyShown

proc drawStatus*(a: App) =
  let ui = a.ui
  let r = rect(0, ui.size.y - StatusHeight, ui.size.x, StatusHeight)
  # Holding a modifier shows what it does instead of the status.
  if a.window.focused and a.proj != nil and not a.menuSys.isOpen and not a.modalOpen and
     (ui.focusId.len == 0 or ui.focusId == "scripts.edit"):
    let hints = a.modifierHints()
    if hints.len > 0:
      a.keyHintBar(r, hints)
      return
  ui.rect(r, colPanel)
  ui.rect(rect(0, r.y, r.w, 1), colBorder)
  var left: string
  var col = colTextDim
  if a.busy:
    let j = a.job
    let pw = 160'f32
    a.progressBar(rect(r.x + 8, r.y + 8, pw, 8), j.progress)
    ui.textIn(ui.ellipsize(&"{j.title}: {j.stepLabel} {j.jobCount}", r.w * 0.45 - pw, FontSmall),
              rect(r.x + pw + 18, r.y, r.w * 0.45 - pw, r.h), colText, FontSmall)
  else:
    if a.proj == nil:
      left = "No level open"
      if a.log.len > 0 and epochTime() - a.log[^1].time < 6:
        left.add "    " & a.log[^1].text
        if a.log[^1].error: col = colError
        elif a.log[^1].warning: col = colWarning
    else:
      var parts: seq[string]
      if a.selPieces.len > 0: parts.add &"{a.selPieces.len} piece(s)"
      if a.selFaces.len > 0: parts.add &"{a.selFaces.len} face(s)"
      let n = a.selection.len
      if n > 0: parts.add &"{n} object(s)"
      left = $a.tool & " » " & (if parts.len > 0: parts.join(", ") & " selected" else: "nothing selected")
      if a.log.len > 0 and epochTime() - a.log[^1].time < 6:
        left.add "    " & a.log[^1].text
        if a.log[^1].error: col = colError
        elif a.log[^1].warning: col = colWarning
    ui.textIn(ui.ellipsize(left, r.w * 0.65, FontSmall), rect(r.x + 8, r.y, r.w * 0.65, r.h), col, FontSmall)
  var right = &"grid {a.grid:g}" & (if a.snap: " (snap)" else: "")
  if a.hoverView >= 0 and a.views[a.hoverView].cam.kind != vk3D:
    let v = a.views[a.hoverView]
    let b = v.viewBody
    let p = v.cam.pixelToPlane(ui.mouse.x - b.x, ui.mouse.y - b.y, b.w, b.h)
    right = &"{p.x:.1f}, {p.y:.1f}     " & right
  let rw = ui.textSize(right, FontSmall).x
  ui.text(right, vec2(r.x + r.w - rw - 10, r.y + 5), colTextDim, FontSmall)
  # What loads in the background, left of that: the first, and how many wait.
  if a.loads.len > 0:
    let l = a.loads[0]
    var s = (if a.busy and l.job != nil: l.title & " (paused)" else: l.loadState)
    if a.loads.len > 1: s.add &"  ·  {a.loads.len - 1} more to load"
    let pw = 100'f32
    let room = r.w * 0.5 - rw - pw - 40
    if room > 60:
      let shown = ui.ellipsize(s, room, FontSmall)
      let tx = r.x + r.w - rw - 30 - ui.textSize(shown, FontSmall).x
      a.progressBar(rect(tx - pw - 8, r.y + 8, pw, 8), l.loadProgress)
      ui.text(shown, vec2(tx, r.y + 5), colTextDim, FontSmall)
      var tip = ""
      for k in a.loads: tip.add (if tip.len > 0: "\n" else: "") & k.loadState
      ui.tip(rect(tx - pw - 8, r.y, r.x + r.w - rw - 30 - (tx - pw - 8), r.h),
             "Loading in the background while you work:\n" & tip)

# --- welcome screen and settings ---------------------------------------------------------------

proc aeMapBase(title: string, level: int): string =
  ## An AE map's project name: its name's words run together
  ## ("Omega Tournament": OmegaTournament), else Level<n>.
  for word in strutils.splitWhitespace(title):
    var w = ""
    for ch in word:
      if ch in {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}: w.add ch
    if w.len > 0: result.add w[0].toUpperAscii & w[1 .. ^1]
  if result.len == 0: result = "Level" & $level

proc drawWelcome*(a: App, area: Rect) =
  let ui = a.ui
  ui.rect(area, colBackground)
  let w = min(860'f32, area.w - 40)
  let x0 = area.x + (area.w - w) / 2
  var y = area.y + 40
  let logo = ui.sk.getImageSize("logo")
  ui.sk.drawImage("logo", vec2(x0, y).floor)
  ui.text("Oni level editor", vec2(x0 + logo.x + 16, y + logo.y - 26), colTextDim)
  y += logo.y + 24
  let colW = (w - 24) / 2
  let lx = x0
  let rx = x0 + colW + 24
  ui.text("Your projects", vec2(lx, y), colTextDim, FontSmall)
  ui.text("New project", vec2(rx, y), colTextDim, FontSmall)
  y += 22
  var py = y
  let projects = a.cfg.listProjects
  if projects.len == 0:
    ui.text("None yet. Start one on the right.", vec2(lx, py), colTextDisabled, FontSmall)
  var projRows: seq[Rect]
  let titles = a.cfg.levelTitles
  for p in projects:
    let r = rect(lx, py, colW, 30)
    let hov = ui.hover(r)
    ui.rect(r, if hov: colHover else: colPanelRaised)
    ui.textIn(p.lastPathPart, rect(r.x + 10, r.y, r.w - 20, r.h), colText)
    if hov:
      # The map's title; a copy of a game level also names that level.
      let info = projectInfo(p)
      ui.tip(r, if not info.scratch and info.level in titles: &"{info.title} (from {titles[info.level]})"
                else: info.title)
    if hov and ui.pressed() and not a.busy:
      ui.consumeClick()
      a.openProjectDir(p)
    projRows.add r
    py += 34
    if py > area.y + area.h - 60: break
  # One Tab stop: Up/Down pick a project, Space/Enter open it.
  if projRows.len > 0:
    let lr = rect(lx, y, colW, py - y - 4)
    let focused = ui.tabStop("welcome.projects", lr)
    discard ui.listNav("welcome.projects", lr, projRows, a.projectCursor, horizontal = false)
    if focused and a.projectCursor in 0 ..< projRows.len:
      ui.cursorRing(projRows[a.projectCursor])
      if ui.navActivate("welcome.projects") and not a.busy: a.openProjectDir(projects[a.projectCursor])
  let levels = a.cfg.gameLevels
  # Maps AE packages installed (levels of no original number), listed by name.
  let aeMaps = a.cfg.aeMaps
  proc uniqueName(base: string): string =
    result = base
    var k = 2
    while dirExists(a.cfg.projectsDir / result):
      result = base & "-" & $k
      inc k
  proc levelName(n: int): string =
    ## A copy of level n: "Level1", then "Level1-Copy2", "Level1-Copy3"...
    ## An AE map's goes by its name: "OmegaTournament".
    let base = if n in aeMaps: aeMapBase(titles.getOrDefault(n), n) else: "Level" & $n
    copyName(base, proc(name: string): bool = dirExists(a.cfg.projectsDir / name))
  if a.newName.len == 0 and not a.busy and ui.focusId != "welcome.name":
    a.newName = uniqueName("NewLevel")
  let preview = a.newKind == nkPreview
  var ly = y
  # A preview makes no project, so its name is greyed out (and can't be edited).
  ui.text("Project name", vec2(rx, ly), if preview: colTextDisabled else: colTextDim, FontSmall)
  let nameR = rect(rx, ly + 18, colW, 28)
  if preview:
    if ui.focusId == "welcome.name": ui.focusId = ""
    ui.rect(nameR, colPanel)
    ui.border(nameR, colBorder)
    ui.textIn(ui.ellipsize(a.newName, colW - 14), rect(nameR.x + 7, nameR.y, colW - 14, nameR.h),
              colTextDisabled)
  else:
    discard ui.textField("welcome.name", nameR, a.newName)
  let taken = not preview and a.newName.strip.len > 0 and dirExists(a.cfg.projectsDir / a.newName.strip)
  if taken and not a.busy:
    ui.text("A project with this name already exists", vec2(rx, ly + 50), colError, FontSmall)
  if a.busy:
    a.progressBar(rect(rx, ly + 56, 100, 6), a.job.progress)
    ui.text(ui.ellipsize(&"{a.job.title}: {a.job.stepLabel} {a.job.jobCount}", colW - 110, FontSmall),
            vec2(rx + 110, ly + 50), colText, FontSmall)
  ly += 80

  # The kinds of new project, picked with the radio buttons; the button under
  # them makes the picked one. Using an option's own controls (a dropdown, a
  # level) picks it too.
  let ix = rx + 24
  let iw = colW - 24
  proc madeName(kind: NewKind): string =
    ## The name Catwalk suggests for kind ("" = none).
    case kind
    of nkScratch: uniqueName("NewLevel")
    of nkCopy, nkPreview: (if a.newLevel > 0: levelName(a.newLevel) else: "")
  proc isMade(name: string): bool =
    ## A name Catwalk suggested (NewLevel, NewLevel-2, Level1, Level1-Copy2...):
    ## it follows the choice, where one the user typed stays.
    proc number(t: string): bool = t.len > 0 and t.allCharsInSet(Digits)
    let n = name.strip
    if n.len == 0: return true
    if n == "NewLevel": return true
    if n.startsWith("NewLevel-"): return number(n["NewLevel-".len .. ^1])
    for m in aeMaps:
      let base = aeMapBase(titles.getOrDefault(m), m)
      if n == base: return true
      if n.startsWith(base & "-Copy") and number(n[base.len + "-Copy".len .. ^1]): return true
    if not n.startsWith("Level"): return false
    let rest = n["Level".len .. ^1]
    let dash = rest.find("-Copy")
    if dash < 0: number(rest) else: number(rest[0 ..< dash]) and number(rest[dash + "-Copy".len .. ^1])
  proc pick(kind: NewKind) =
    if a.newKind == kind: return
    a.newKind = kind
    if isMade(a.newName):
      let next = madeName(kind)
      if next.len > 0: a.newName = next
  # A suggested name that has since been taken (its project was made) moves on.
  if not a.busy and ui.focusId != "welcome.name" and isMade(a.newName) and
     dirExists(a.cfg.projectsDir / a.newName.strip):
    let next = madeName(a.newKind)
    if next.len > 0: a.newName = next

  # From scratch: a floor and a player start, like a new map in TrenchBroom.
  if ui.radioButton("welcome.scratch", vec2(rx, ly), "From scratch", a.newKind == nkScratch): pick(nkScratch)
  ui.text("A floor and a player start. Textures come from the levels you pick, or later.",
          vec2(ix, ly + 24), colTextDim, FontSmall)
  ly += 48
  let tw = floor((iw - 6) * 0.55)
  let sw = iw - tw - 6
  ui.text("Textures from", vec2(ix, ly), colTextDim, FontSmall)
  ui.text("Sky", vec2(ix + tw + 6, ly), colTextDim, FontSmall)
  if a.newTexLevel > 0 and levels.len > 0 and a.newTexLevel notin levels: a.newTexLevel = 0
  # None: an untextured floor; textures come later from Texture Collections
  # (game levels, picture files, folders).
  var texItems = @["All game levels", "None (add them later)"]
  for n in levels: texItems.add "Level " & $n
  let texLabel = if a.newTexLevel > 0: "Level " & $a.newTexLevel elif a.newTexLevel < 0: texItems[1]
                 else: texItems[0]
  let ti = a.dropdown("welcome.tex", rect(ix, ly + 18, tw, 28), texLabel, texItems)
  if ti == 0: a.newTexLevel = 0
  elif ti == 1: a.newTexLevel = -1
  elif ti > 1: a.newTexLevel = levels[ti - 2]
  var skyItems = @["None"]
  for s in Skies: skyItems.add s
  let si = a.dropdown("welcome.sky", rect(ix + tw + 6, ly + 18, sw, 28),
                      if a.newSky.len > 0: a.newSky else: "None", skyItems)
  if si == 0: a.newSky = ""
  elif si > 0: a.newSky = Skies[si - 1]
  if ti >= 0 or si >= 0: pick(nkScratch)
  ly += 66

  # Copy of an Oni level, and a preview of one: both take a level from the grid.
  if ui.radioButton("welcome.copy", vec2(rx, ly), "Copy of an Oni level", a.newKind == nkCopy): pick(nkCopy)
  ui.text("Its geometry, objects and scripts, as a project to change.", vec2(ix, ly + 24), colTextDim, FontSmall)
  ly += 48
  if ui.radioButton("welcome.preview", vec2(rx, ly), "Preview an Oni level", preview): pick(nkPreview)
  ui.text("Look inside it without making a project. Nothing is kept.", vec2(ix, ly + 24), colTextDim, FontSmall)
  ly += 48
  if levels.len == 0:
    ui.text("No Oni levels found in " & a.cfg.gameData, vec2(ix, ly), colError, FontSmall)
  let onLevel = a.newKind in {nkCopy, nkPreview}
  let cols = 4
  let bw = (iw - (cols - 1).float32 * 6) / cols.float32
  var levelCells: seq[Rect]
  proc pickLevel(n: int) =
    if not onLevel: pick(nkPreview)
    if isMade(a.newName): a.newName = levelName(n)
    a.newLevel = n
  for i, n in levels:
    let r = rect(ix + (i mod cols).float32 * (bw + 6), ly + (i div cols).float32 * 34, bw, 30)
    let sel = onLevel and a.newLevel == n
    let hov = ui.hover(r)
    ui.rect(r, if sel: colAccentDim elif hov: colHover else: colPanelRaised)
    ui.textIn("Level " & $n, r, if onLevel or hov: colText else: colTextDim, h = CenterAlign)
    if n in titles: ui.tip(r, titles[n])
    if hov and ui.pressed():
      ui.consumeClick()
      a.levelCursor = i
      pickLevel(n)
    levelCells.add r
  var rowsH = ((levels.len + cols - 1) div cols).float32 * 34
  # The AE maps under the game's levels, two to a row: their names are longer.
  if aeMaps.len > 0:
    ui.text("Maps from AE packages", vec2(ix, ly + rowsH + 2), colTextDim, FontSmall)
    let my = ly + rowsH + 22
    let mw = (iw - 6) / 2
    for i, n in aeMaps:
      let r = rect(ix + (i mod 2).float32 * (mw + 6), my + (i div 2).float32 * 34, mw, 30)
      let sel = onLevel and a.newLevel == n
      let hov = ui.hover(r)
      ui.rect(r, if sel: colAccentDim elif hov: colHover else: colPanelRaised)
      let title = titles.getOrDefault(n, "Level " & $n)
      ui.textIn(ui.ellipsize(title, mw - 16), r, if onLevel or hov: colText else: colTextDim, h = CenterAlign)
      ui.tip(r, &"{title} (level {n})")
      if hov and ui.pressed():
        ui.consumeClick()
        a.levelCursor = levels.len + i
        pickLevel(n)
      levelCells.add r
    rowsH += 22 + ((aeMaps.len + 1) div 2).float32 * 34
  # One Tab stop: the arrow keys move through the levels, Space/Enter pick one.
  let picks = levels & aeMaps
  if picks.len > 0:
    let lr = rect(ix, ly, iw, rowsH - 4)
    let focused = ui.tabStop("welcome.levels", lr)
    discard ui.listNav("welcome.levels", lr, levelCells, a.levelCursor)
    if focused and a.levelCursor in 0 ..< picks.len:
      let c = levelCells[a.levelCursor]
      ui.cursorRing(c)
      if ui.navActivate("welcome.levels"): pickLevel(picks[a.levelCursor])
  ly += rowsH + 10

  # Create (Open for a preview): makes whichever option is picked.
  let br = rect(rx + colW - 120, ly, 120, 30)
  let label = if preview: "Open" else: "Create"
  let needLevel = a.newKind in {nkCopy, nkPreview} and a.newLevel == 0
  if levels.len > 0 and not a.busy and not taken and not needLevel and
     (preview or a.newName.strip.len > 0):
    if ui.textButton("welcome.create", br, label, primary = true):
      case a.newKind
      of nkScratch: a.newEmptyLevel(a.newName)
      of nkCopy: a.importLevel(a.newLevel, a.newName)
      of nkPreview: a.previewLevel(a.newLevel)
  else:
    ui.rect(br, colPanel)
    ui.border(br, colBorder)
    ui.textIn(label, br, colTextDisabled, h = CenterAlign)
    if needLevel and not a.busy:
      let hint = if preview: "Pick a level to preview." else: "Pick a level to copy."
      let hw = ui.textSize(hint, FontSmall).x
      ui.text(hint, vec2(br.x - hw - 12, br.y + 8), colTextDim, FontSmall)
  if a.crashReport.len > 0:
    # The Issues panel isn't up until a level is open.
    let cy = area.y + area.h - 104
    ui.text("Catwalk crashed in an earlier run.", vec2(rx, cy), colError)
    ui.text("Please send the report along when reporting the bug.", vec2(rx, cy + 20), colTextDim, FontSmall)
    if ui.textButton("welcome.crash", rect(rx, cy + 42, 140, 30), "Find the report"):
      showInFolder(a.crashReport)
  ui.text("Projects folder: " & a.cfg.projectsDir & "   (View > Settings to change)",
          vec2(lx, area.y + area.h - 30), colTextDisabled, FontSmall)

const
  SettingsPages = ["General", "View", "Mouse"]
  GridColorId = "settings.gridcolor"

proc drawSettings*(a: App) =
  ## View > Settings: paths, plus TrenchBroom's View and Mouse preferences.
  ## The views preview View changes while it is open; Save keeps them, Cancel
  ## (or Esc) puts everything back.
  if not a.settingsOpen:
    a.settingsPortMark = false
    return
  let ui = a.ui
  let e = addr a.settingsEdit
  let firstStop = ui.tabStops.len
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - 700) / 2), floor((ui.size.y - 640) / 2), 700, 640)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Settings", vec2(box.x + 16, box.y + 12), colText, FontTitle)
  # Pages down the left, like TrenchBroom's preference panes.
  let side = rect(box.x + 1, box.y + 50, 130, box.h - 50 - 62)
  # One Tab stop: Up/Down switch pages.
  let pagesFocused = ui.tabStop("settings.pages", side)
  var pageRows: seq[Rect]
  for i, name in SettingsPages:
    let r = rect(side.x + 8, side.y + i.float32 * 32, side.w - 16, 28)
    let sel = a.settingsPage == i
    let hov = ui.hover(r)
    ui.rect(r, if sel: colAccentDim elif hov: colHover else: colPopup)
    ui.textIn(name, rect(r.x + 10, r.y, r.w - 20, r.h), colText)
    if sel and pagesFocused: ui.cursorRing(r)
    if hov and ui.pressed():
      ui.consumeClick()
      a.settingsPage = i
    pageRows.add r
  discard ui.listNav("settings.pages", side, pageRows, a.settingsPage, horizontal = false)
  ui.rect(rect(side.x + side.w, side.y, 1, side.h), colBorder)
  let x = side.x + side.w + 20
  let w = box.x + box.w - 20 - x
  var y = box.y + 54
  const LabelW = 130'f32
  proc field(title: string, value: var string) =
    ui.text(title, vec2(x, y), colTextDim, FontSmall)
    discard ui.textField("settings." & title, rect(x, y + 18, w, 28), value)
    y += 56
  proc section(title: string) =
    if y > box.y + 60: y += 8
    ui.groupHeader(vec2(x, y), w, title)
    y += 28
  proc sliderRow(id, label: string, value: var float, lo, hi, step: float, shown: string): bool =
    ui.textIn(label, rect(x, y, LabelW, 24), colText)
    let sw = w - LabelW - 110
    result = ui.slider("settings." & id, rect(x + LabelW, y, sw, 24), value, lo, hi, step)
    ui.textIn(shown, rect(x + LabelW + sw + 14, y, 96, 24), colTextDim)
    y += 32
  proc check(id, label: string, value: var bool) =
    discard ui.checkbox("settings." & id, vec2(x + LabelW, y), label, value)
    y += 28
  proc note(s: string) =
    for line in ui.wrapText(s, w - LabelW, 3, FontSmall):
      ui.text(line, vec2(x + LabelW, y + 2), colTextDim, FontSmall)
      y += 18
    y += 6
  proc pct(v: float): string = $int(round(v * 100)) & "%"

  case a.settingsPage
  of 1:
    section("Map Views")
    discard sliderRow("brightness", "Brightness", e.brightness, 0, 2, 0.05, pct(e.brightness))
    if sliderRow("fov", "FOV", e.fov, 30, 120, 1, $int(e.fov) & "°"): a.setFov(e.fov)
    note("Vertical field of view of the 3D view. Shift+wheel zooms it; " &
         "Ctrl+Alt+Z goes back to this.")
    ui.textIn("Filter mode", rect(x, y, LabelW, 24), colText)
    if ui.radioButton("settings.linear", vec2(x + LabelW, y + 1), "Linear", e.linearFilter):
      e.linearFilter = true
    if ui.radioButton("settings.nearest", vec2(x + LabelW + 100, y + 1), "Nearest", not e.linearFilter):
      e.linearFilter = false
    y += 32
    section("Grid")
    discard sliderRow("grid", "Opacity", e.gridOpacity, 0, 1, 0.01, pct(e.gridOpacity))
    discard sliderRow("gridthick", "Thickness", e.gridThickness, MinGridThickness, MaxGridThickness, 0.5,
                      &"{e.gridThickness:.1f}")
    ui.textIn("Color", rect(x, y, LabelW, 26), colText)
    if ui.focusId != GridColorId and not pickerOpen(GridColorId):
      a.fieldText[GridColorId] = fmtRgb(e.gridColor)
    let app = a
    let target = ColorTarget(
      live: proc(c: RGB) =
        for i in 0 .. 2: app.settingsEdit.gridColor[i] = clamp(c[i], 0, 255),
      done: proc(changed: bool) = discard)
    let ev = ui.colorField(GridColorId, rect(x + LabelW, y, w - LabelW, 26), a.fieldText[GridColorId], target)
    if eeCommitted in ev:
      let (ok, c) = parseColor(a.fieldText[GridColorId])
      if ok: target.live(c)
      elif a.fieldText[GridColorId].strip.len > 0:
        a.say("Not a color: " & a.fieldText[GridColorId] & " (use R G B, #RRGGBB or hsv(H, S, V))", true)
    y += 34
    check("grid3d", "Also on the 3D faces", e.gridColor3D)
    ui.tip(rect(x + LabelW, y - 28, 170, 22), "Off: the 3D grid is black or white, whichever shows on " &
      "each texture (TrenchBroom's choice).")
    section("Wireframe")
    check("triangles", "Show triangles", e.showTriangles)
    ui.tip(rect(x + LabelW, y - 28, 140, 22), "On: wireframes draw every triangle the faces are split into. " &
      "Off: only the faces' own edges.")
  of 2:
    section("Mouse Look")
    discard sliderRow("look", "Sensitivity", e.lookSpeed, 0.01, 1, 0.01, pct(e.lookSpeed))
    check("lookx", "Invert X axis", e.lookInvertX)
    check("looky", "Invert Y axis", e.lookInvertY)
    section("Mouse Pan")
    discard sliderRow("pan", "Sensitivity", e.panSpeed, 0.01, 1, 0.01, pct(e.panSpeed))
    check("panx", "Invert X axis", e.panInvertX)
    check("pany", "Invert Y axis", e.panInvertY)
    section("Mouse Move")
    discard sliderRow("move", "Sensitivity", e.moveSpeed, 0.01, 1, 0.01, pct(e.moveSpeed))
    check("wheel", "Invert mouse wheel", e.invertWheel)
    check("cursor", "Move camera towards cursor", e.moveTowardCursor)
    section("Fly Mode")
    # Steps of 1.25×, the same as one wheel notch while flying, so the speeds
    # the wheel picks sit on the slider's steps.
    var f = round(ln(a.settingsFly / DefaultFlySpeed) / ln(FlyWheelStep)).float
    let factor = a.settingsFly / DefaultFlySpeed
    let shown = (if factor < 0.1: &"{factor:.3f}×" elif factor < 10: &"{factor:.2f}×" else: &"{factor:.1f}×")
    if sliderRow("fly", "Speed factor", f, floor(ln(MinFlySpeed / DefaultFlySpeed) / ln(FlyWheelStep)),
                 ceil(ln(MaxFlySpeed / DefaultFlySpeed) / ln(FlyWheelStep)), 1, shown):
      a.settingsFly = clamp(DefaultFlySpeed * pow(FlyWheelStep, f.float32), MinFlySpeed, MaxFlySpeed)
    note(&"{a.settingsFly.round.int} units/s; Shift flies 3× faster. Turn the mouse wheel " &
         "while holding the right mouse button in the 3D view to change it while flying.")
  else:
    section("Paths")
    field("Oni AE folder (has Tools/OniSplit.exe and GameDataFolder)", e.aeDir)
    field("Projects folder", e.projectsDir)
    when defined(windows): field("Game: Oni.exe or a script that starts it", e.game)
    else: field("Game: Oni.exe (Play starts it with Wine) or a script that starts it", e.game)
    section("Recent Projects")
    ui.textIn("Limit", rect(x, y, LabelW, 26), colText)
    var lim = e.recentLimit.float
    if ui.numberField("settings.recentlimit", rect(x + LabelW, y, 80, 26), lim, 1, 0, MaxRecentLimit):
      e.recentLimit = clamp(lim.round.int, 0, MaxRecentLimit)
    y += 34
    note("How many projects File > Open Recent lists.")
    section("MCP Server")
    check("mcp", "Start the MCP server when Catwalk starts", e.mcpEnabled)
    ui.textIn("Port", rect(x, y, LabelW, 26), colText)
    var port = e.mcpPort.float
    if ui.numberField("settings.mcpport", rect(x + LabelW, y, 80, 26), port, 1, 1024, 65535):
      e.mcpPort = clamp(port.round.int, 1024, 65535)
      a.settingsPortMark = false
    if a.settingsPortMark: ui.border(rect(x + LabelW - 3, y - 3, 86, 32), colError, 2)
    y += 34
    note("Lets Claude Code drive the open editor, from this computer only. Saved as " &
         "\"mcpEnabled\" in " & configPath() & ".")
    section("Level 0")
    check("preload", "Preload its sounds and particles", e.preloadLevel0)
    note("Off: read once a level has them or something needs them.")

  let by = box.y + box.h - 46
  if a.settingsPage > 0 and
     ui.textButton("settings.reset", rect(box.x + 16, by, 140, 30), "Reset to defaults"):
    # Resets the View and Mouse pages (TrenchBroom resets the pane shown).
    e[].resetViewPrefs()
    a.settingsFly = StartFlySpeed
    a.setFov(e.fov)
  let sr = rect(box.x + box.w - 200, by, 88, 30)
  let cr = rect(box.x + box.w - 104, by, 88, 30)
  if ui.textButton("settings.save", sr, "Save", primary = true):
    a.settingsEdit.recentProjects = a.cfg.recentProjects
    a.cfg = a.settingsEdit
    a.flySpeed = a.settingsFly
    a.cfg.save()
    a.saveLayout()
    a.settingsOpen = false
    a.settingsSaved = true
    a.say "Settings saved"
  elif ui.textButton("settings.cancel", cr, "Cancel") or
       (ui.focusId.len == 0 and not pickerOpen(GridColorId) and ui.window.buttonPressed[KeyEscape]):
    if a.settingsEdit.fov != a.cfg.fov: a.setFov(a.cfg.fov)
    a.settingsOpen = false
  ui.sk.popLayer()
  ui.drawColorPicker()
  ui.captured = true
  # Tab stays in the dialog.
  if a.settingsOpen: discard ui.tabNavigate(firstStop)

proc drawNamePrompt*(a: App) =
  ## The group name prompt: Enter or OK runs it with the name, Esc or Cancel
  ## doesn't. An empty name does nothing (TrenchBroom's queryGroupName).
  if a.namePrompt == nil:
    # The keyboard goes back a frame after closing: the prompt runs before the
    # panels, so the Enter or Esc that closed it would reach them too.
    if a.namePromptBack.len > 0:
      a.ui.focusId = a.namePromptBack
      a.namePromptBack = ""
    return
  let ui = a.ui
  let firstStop = ui.tabStops.len
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - 400) / 2), floor((ui.size.y - 150) / 2), 400, 150)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text(a.namePromptTitle, vec2(box.x + 16, box.y + 12), colText, FontTitle)
  let ev = ui.textField("nameprompt.text", rect(box.x + 16, box.y + 50, box.w - 32, 28), a.namePromptText)
  let enter = ui.window.buttonPressed[KeyEnter] or ui.window.buttonPressed[NumpadEnter]
  let by = box.y + box.h - 46
  var choice = ""
  if ui.textButton("nameprompt.ok", rect(box.x + box.w - 200, by, 88, 30), "OK", primary = true) or
     (enter and (eeCommitted in ev or ui.focusId != "nameprompt.text")): choice = "ok"
  if ui.textButton("nameprompt.cancel", rect(box.x + box.w - 104, by, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and choice.len == 0): choice = "cancel"
  ui.sk.popLayer()
  ui.captured = true
  if choice.len == 0: discard ui.tabNavigate(firstStop)
  else:
    let done = a.namePrompt
    let name = a.namePromptText.strip
    a.namePrompt = nil
    ui.focusId = ""
    if choice == "ok" and name.len > 0: done(name)

proc drawSkyConvert*(a: App) =
  ## Run > Add-Ons > Skybox Converter: the source picture's preview, then its
  ## file, its layout and whether the level uses the result. Esc or Cancel
  ## closes it. Either way the sky joins the project's list of skies.
  if not a.skyConvertOpen: return
  const
    (BoxW, Pad) = (640'f32, 16'f32)
    PreviewMaxH = 256'f32    # The preview's tallest.
    NoPreviewH = 96'f32
  let ui = a.ui
  let firstStop = ui.tabStops.len
  let innerW = BoxW - Pad * 2
  let file = a.skyConvertFile.strip
  if file.len > 0: a.loadSkyPreview(file, innerW, PreviewMaxH)
  let shown = a.skyPreviews.getOrDefault(file)
  let hasShown = file in a.skyPreviews
  if file != a.skyConvertShown:
    a.skyConvertShown = file
    a.skyConvertError = ""
    if hasShown: a.skyConvertKind = guessSkySource(shown.srcW, shown.srcH)
  let previewH = if hasShown: shown.h.float32 else: NoPreviewH
  let boxH = previewH + 306
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), max(0'f32, floor((ui.size.y - boxH) / 2)), BoxW, boxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Skybox Converter", vec2(box.x + Pad, box.y + 12), colText, FontTitle)
  let x = box.x + Pad
  var y = box.y + 46
  # Preview.
  let pr = rect(x, y, innerW, previewH)
  if hasShown:
    ui.rect(pr, colBackground)
    ui.sk.drawImage("skysrc:" & file, vec2(x + floor((innerW - shown.w.float32) / 2), y))
  else:
    ui.dashedBorder(pr, colBorder, 6, 4)
    let msg = if file.len == 0: "No source file"
              elif fileExists(file): "No preview for this file"
              else: "File not found"
    let tw = ui.textSize(msg).x
    ui.text(msg, vec2(x + (innerW - tw) / 2, y + previewH / 2 - 9), colTextDim)
  y += previewH + 14
  # Source file.
  ui.text("Source file", vec2(x, y), colTextDim, FontSmall)
  y += 18
  discard ui.textField("skyconvert.file", rect(x, y, innerW - 96, 28), a.skyConvertFile)
  if ui.textButton("skyconvert.browse", rect(x + innerW - 88, y, 88, 28), "Browse...") and a.dialog == nil:
    a.dialog = startDialog(dkOpenFile, "skysource", "Source picture of the skybox",
                           if file.len > 0: file.parentDir else: a.cfg.importDir("skysource"),
                           @DirectFormats & @OniSplitFormats, "Pictures")
  y += 40
  # Type: its list is drawn last, over what's below it, and those ignore the mouse there.
  ui.text("Type of skybox", vec2(x, y), colTextDim, FontSmall)
  y += 18
  let typeRow = rect(x, y, innerW, 28)
  if a.openDropdown == "skyconvert.type":
    ui.popupRect = rect(x, y + 28, innerW, float32(SkySourceNames.len * 24 + 12))
  y += 30
  ui.text(SkySourceHelp[a.skyConvertKind], vec2(x, y), colTextDim, FontSmall)
  y += 26
  # Use skybox.
  discard ui.checkbox("skyconvert.use", vec2(x, y), "Use skybox", a.skyConvertUse)
  let usedBy = if a.proj != nil: a.proj.title else: "the level"
  let useText = if a.skyConvertUse: "Sets it as the sky of " & usedBy
                else: "Only adds it to the skies under Sky in Properties"
  ui.text(useText, vec2(x + 130, y + 3), colTextDim, FontSmall)
  # Buttons.
  let by = box.y + box.h - 46
  if a.skyConvertError.len > 0:
    ui.text(ui.ellipsize(a.skyConvertError, innerW, FontSmall), vec2(x, by - 22), colError, FontSmall)
  var choice = ""
  if ui.textButton("skyconvert.ok", rect(box.x + box.w - 200, by, 88, 30), "Convert", primary = true) and
     file.len > 0 and not a.busy: choice = "ok"
  if ui.textButton("skyconvert.cancel", rect(box.x + box.w - 104, by, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and a.openDropdown.len == 0 and ui.focusId.len == 0 and
      choice.len == 0): choice = "cancel"
  var names: seq[string]
  for n in SkySourceNames: names.add n
  let picked = a.dropdown("skyconvert.type", typeRow, SkySourceNames[a.skyConvertKind], names)
  if picked >= 0:
    a.skyConvertKind = SkySource(picked)
    a.skyConvertError = ""
  ui.sk.popLayer()
  ui.captured = true
  if choice == "ok":
    let ext = file.splitFile.ext.toLowerAscii.strip(chars = {'.'})
    try:
      if not fileExists(file): raise newException(ValueError, "File not found")
      if ext notin @DirectFormats & @OniSplitFormats:
        raise newException(ValueError, "Not a picture Catwalk can read")
      # Pictures with no preview are only known once read: the job reports those.
      if hasShown: checkSkyShape(shown.srcW, shown.srcH, a.skyConvertKind)
      a.skyConvertOpen = false
      ui.focusId = ""
      a.convertSky(file, a.skyConvertKind, a.skyConvertUse)
    except CatchableError as e:
      a.skyConvertOpen = true
      a.skyConvertError = e.msg
  elif choice == "cancel":
    a.skyConvertOpen = false
    ui.focusId = ""
  if a.skyConvertOpen: discard ui.tabNavigate(firstStop)

const CreditHint = "\"Model\" (link) by Author is licensed under Creative Commons Attribution (link)."

const CreditNote = "Lists it in " & LicensesFile & " while the model is in the level"

proc creditNoteBelow(a: App, w: float32): bool =
  ## The Credits toggle's note goes under it when it doesn't fit beside it.
  a.ui.textSize(CreditNote, FontSmall).x > w - 96

proc creditRows(a: App, id: string, x: float32, y: var float32, w: float32, on: var bool, text: var string) =
  ## The Credits toggle and, while it's on, the credit's text area.
  let ui = a.ui
  discard ui.checkbox(id & ".on", vec2(x, y), "Credits", on)
  if a.creditNoteBelow(w):
    ui.text(CreditNote, vec2(x, y + 26), colTextDim, FontSmall)
    y += 48
  else:
    ui.text(CreditNote, vec2(x + 96, y + 3), colTextDim, FontSmall)
    y += 30
  if on:
    let h = ui.textAreaHeight(text, w, 3, 8)
    discard ui.textArea(id & ".text", rect(x, y, w, h), text, CreditHint)
    y += h + 8

proc creditsHeight(a: App, on: bool, text: string, w: float32): float32 =
  (if a.creditNoteBelow(w): 48 else: 30) + (if on: a.ui.textAreaHeight(text, w, 3, 8) + 8 else: 0)

proc fileListText*(files: seq[string]): string =
  ## Picked files as a file field shows them: one as it is, several each in
  ## quotes, as Windows' file dialog shows them.
  if files.len == 1: files[0] else: files.mapIt("\"" & it & "\"").join(" ")

proc parseFileList*(s: string): seq[string] =
  ## A file field's files (fileListText): the quoted paths, else the whole
  ## text as one path. Each one once.
  let t = s.strip
  if '"' in t:
    var k = 0
    while true:
      let a = t.find('"', k)
      if a < 0: break
      let b = t.find('"', a + 1)
      if b < 0:
        let f = t[a + 1 .. ^1].strip
        if f.len > 0 and f notin result: result.add f
        break
      let f = t[a + 1 ..< b].strip
      if f.len > 0 and f notin result: result.add f
      k = b + 1
  elif t.len > 0: result.add t

proc modelFilesProblem(files: seq[string], what: string): string =
  ## Why the model files can't be taken ("" = they can).
  if files.len == 0: return "Pick the " & what
  for f in files:
    if not fileExists(f): return "File not found: " & f.extractFilename
    if not f.isModelFile:
      return "Not a model Catwalk reads (" & ModelFormats.join(", ") & "): " & f.extractFilename

proc drawTbMapImport*(a: App) =
  ## File > Import > TrenchBroom map: the .map file, its scale,
  ## optionally a folder to look for its textures in first, and whether
  ## Inward Faces runs on it.
  if not a.tbMapOpen: return
  const (BoxW, Pad) = (640'f32, 16'f32)
  let BoxH = 388'f32 + (if a.tbMapInward: 52 else: 0)
  let ui = a.ui
  let firstStop = ui.tabStops.len
  let innerW = BoxW - Pad * 2
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), max(0'f32, floor((ui.size.y - BoxH) / 2)), BoxW, BoxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Import TrenchBroom Map", vec2(box.x + Pad, box.y + 12), colText, FontTitle)
  let x = box.x + Pad
  var y = box.y + 46
  ui.text("Map file", vec2(x, y), colTextDim, FontSmall)
  y += 18
  if eeChanged in ui.textField("tbmap.file", rect(x, y, innerW - 96, 28), a.tbMapFile): a.tbMapError = ""
  let file = a.tbMapFile.strip
  if ui.textButton("tbmap.browse", rect(x + innerW - 88, y, 88, 28), "Browse...") and a.dialog == nil:
    a.dialog = startDialog(dkOpenFile, "tbmapfile", "Import TrenchBroom map",
                           if file.len > 0: file.parentDir else: a.cfg.importDir("maps"),
                           @["map"], "TrenchBroom maps")
  y += 32
  ui.text("Its brushes, groups and linked groups, placed where the map has them", vec2(x, y), colTextDim, FontSmall)
  y += 30
  ui.text("Scale", vec2(x, y + 5), colTextDim, FontSmall)
  if ui.numberField("tbmap.scale", rect(x + 60, y, 90, 26), a.tbMapScale, 0.05,
                    MinTbScale, MaxTbScale, -1): a.tbMapError = ""
  ui.text("Oni units per TrenchBroom unit", vec2(x + 162, y + 5), colTextDim, FontSmall)
  y += 32
  ui.text("At 0.25 the 16-unit grid becomes 4 and a 56-unit Quake player 14 tall (Konoko is 17)",
          vec2(x, y), colTextDim, FontSmall)
  y += 30
  ui.text("Textures folder (optional)", vec2(x, y), colTextDim, FontSmall)
  y += 18
  if eeChanged in ui.textField("tbmap.textures", rect(x, y, innerW - 96, 28), a.tbMapTextures,
                               "the map's game in TrenchBroom, then next to the map"): a.tbMapError = ""
  if ui.textButton("tbmap.texbrowse", rect(x + innerW - 88, y, 88, 28), "Browse...") and a.dialog == nil:
    a.dialog = startDialog(dkOpenDir, "tbmaptextures", "Folder of the map's textures",
                           if a.tbMapTextures.strip.len > 0: a.tbMapTextures.strip
                           elif file.len > 0: file.parentDir else: a.cfg.importDir("maps"), @[])
  y += 32
  ui.text("Looked up by their names in the map: colors/grayscale_5 is <folder>/colors/grayscale_5.png",
          vec2(x, y), colTextDim, FontSmall)
  y += 30
  discard ui.checkbox("tbmap.inward", vec2(x, y), "Inward Faces", a.tbMapInward)
  ui.text("Faces with a brush right in front of them, hidden from everywhere", vec2(x + 150, y + 3),
          colTextDim, FontSmall)
  y += 30
  if a.tbMapInward:
    let ix = x + 24
    if ui.radioButton("tbmap.inward.invisible", vec2(ix, y), "Apply invisible flag", a.inwardAction == 0):
      a.inwardAction = 0
    if ui.radioButton("tbmap.inward.remove", vec2(ix + 190, y), "Remove face", a.inwardAction == 1):
      a.inwardAction = 1
    y += 26
    ui.text(if a.inwardAction == 0: "Not drawn, still collide: the brushes stay brushes"
            else: "Gone: their brushes stop being brushes (a brush missing a side is open)",
            vec2(ix, y), colTextDim, FontSmall)
  let by = box.y + box.h - 46
  if a.tbMapError.len > 0:
    ui.text(ui.ellipsize(a.tbMapError, innerW, FontSmall), vec2(x, by - 22), colError, FontSmall)
  var choice = ""
  if ui.textButton("tbmap.ok", rect(box.x + box.w - 200, by, 88, 30), "Import", primary = true) and
     not a.busy: choice = "ok"
  if ui.textButton("tbmap.cancel", rect(box.x + box.w - 104, by, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and ui.focusId.len == 0 and choice.len == 0): choice = "cancel"
  ui.sk.popLayer()
  ui.captured = true
  if choice == "ok":
    let tex = a.tbMapTextures.strip
    if file.len == 0: a.tbMapError = "Pick the map file"
    elif not fileExists(file): a.tbMapError = "File not found: " & file.extractFilename
    elif not file.isTbMap: a.tbMapError = "Not a .map file: " & file.extractFilename
    elif tex.len > 0 and not dirExists(tex): a.tbMapError = "Folder not found: " & tex
    elif not (a.tbMapScale >= MinTbScale and a.tbMapScale <= MaxTbScale):
      a.tbMapError = &"The scale goes from {MinTbScale} to {MaxTbScale}"
    else:
      a.tbMapOpen = false
      ui.focusId = ""
      a.cfg.noteImportDir("maps", file.parentDir)
      a.importTbMap(file, a.tbMapScale.float32, tex, if a.tbMapInward: clamp(a.inwardAction, 0, 1) else: -1)
  elif choice == "cancel":
    a.tbMapOpen = false
    ui.focusId = ""
  if a.tbMapOpen: discard ui.tabNavigate(firstStop)

proc outputPairs(srcs: seq[string], output, suffix: string): seq[(string, string)] =
  ## (source, OBJ written) for each model. Several go into the output folder
  ## as <name><suffix>.obj, two of the same name as <name><suffix>_2.obj and so on.
  if srcs.len == 1:
    var dst = output
    if dst.len > 0 and dst.splitFile.ext.len == 0: dst.add ".obj"
    return @[(srcs[0], dst)]
  var used: HashSet[string]
  for src in srcs:
    let stem = src.splitFile.name & suffix
    var name = stem & ".obj"
    var n = 2
    while name.toLowerAscii in used:
      name = stem & "_" & $n & ".obj"
      inc n
    used.incl name.toLowerAscii
    result.add (src, output / name)

proc countStamp(path: string): string =
  ## A file's size and modification time ("" when it can't be read).
  try: $getFileSize(path) & ":" & $getLastModificationTime(path).toUnixFloat
  except CatchableError: ""

proc pollTriangleCounts*(a: App, srcs: seq[string]) =
  ## Counts the triangles (and measures the size) of Import Models' files in
  ## a catwalk
  ## --count-triangles process (lowpoly.countTrianglesCli), one batch at a
  ## time, so a big model doesn't stop the editor. Counted again when a file
  ## changes. srcs empty: only collects a count that is running.
  let resultFile = if a.proj != nil: a.proj.buildDir / "import" / "count.json" else: ""
  if a.triangleCounting != nil:
    if a.triangleCounting.peekExitCode == -1: return
    a.triangleCounting.close()
    a.triangleCounting = nil
    let counts = readTriangleCounts(a.triangleCountResult, a.triangleCountFiles.mapIt(it[0]))
    for i, (f, st) in a.triangleCountFiles:
      a.triangleCounts[f] = TriangleCount(stamp: st, count: counts[i][0], size: counts[i][1], error: counts[i][2])
    a.triangleCountFiles.setLen 0
    try: removeFile(a.triangleCountResult)
    except CatchableError: discard
  if a.proj == nil: return
  var todo: seq[(string, string)]
  for f in srcs:
    if not fileExists(f) or not f.isModelFile: continue
    let st = countStamp(f)
    if f notin a.triangleCounts or a.triangleCounts[f].stamp != st: todo.add (f, st)
  if todo.len == 0: return
  try:
    createDir(resultFile.parentDir)
    if fileExists(resultFile): removeFile(resultFile)
    var args = @["--count-triangles", resultFile, a.proj.buildDir / "import" / "count"]
    for (f, _) in todo: args.add f
    a.triangleCounting = startProcess(getAppFilename(), args = args,
                                      options = when defined(windows): {poDaemon} else: {})
    a.triangleCountResult = resultFile
    a.triangleCountFiles = todo
  except CatchableError as e:
    for (f, st) in todo: a.triangleCounts[f] = TriangleCount(stamp: st, error: "couldn't count them: " & e.msg)

proc splitPairs(srcs: seq[string], output: string): seq[(string, string)] =
  ## (source, folder of its pieces) for each model. Several each get a
  ## "<name> pieces" folder in the output folder ("<name> pieces 2" for a
  ## second model of that name).
  if srcs.len == 1: return @[(srcs[0], output)]
  var used: HashSet[string]
  for src in srcs:
    let stem = src.splitFile.name & " pieces"
    var name = stem
    var n = 2
    while name.toLowerAscii in used:
      name = stem & " " & $n
      inc n
    used.incl name.toLowerAscii
    result.add (src, output / name)

proc resizeSide(by: ResizeBy, size: Vec3): float =
  ## The side of size (Oni units) that by sets; 0 for a percent.
  case by
  of rbHeight: size.y.float
  of rbWidth: size.x.float
  of rbDepth: size.z.float
  of rbPercent: 0

proc resizeValue(a: App): float =
  if ResizeBy(a.resizeBy) == rbPercent: a.resizePercent else: a.resizeSize

proc anyAddOn(a: App): bool = a.splitOn or a.lowPolyOn or a.resizeOn or a.modelInwardOn

proc inwardInFiles(a: App): bool =
  ## Inward Faces works on the files (Files only: removing them, an OBJ has no
  ## Invisible flag) rather than on the imported faces.
  a.modelInwardOn and a.modelImportAs == 2

proc writesFiles(a: App, importAs: int): bool =
  ## Whether the add-ons on write model files (Inward Faces alone, importing,
  ## works on the faces placed).
  a.splitOn or a.lowPolyOn or a.resizeOn or (a.modelInwardOn and importAs == 2)

proc modelOutSuffix(a: App): string =
  ## What the add-ons add to a model's name: _low, _resized, _noinward or several.
  (if a.lowPolyOn: "_low" else: "") & (if a.resizeOn: "_resized" else: "") &
    (if a.inwardInFiles: "_noinward" else: "")

proc modelOutKind*(a: App): int =
  ## What Import Models' output names: 0 an OBJ (one model), 1 a folder of
  ## OBJs (several models), 2 a folder of one model's pieces (the Splitter
  ## on), 3 a folder of "<name> pieces" folders (the Splitter on, several
  ## models).
  (if a.splitOn: 2 else: 0) + (if parseFileList(a.modelImportFile).len > 1: 1 else: 0)

proc modelDefaultOut(a: App, srcs: seq[string]): string =
  ## Next to the first model: its OBJ, or its pieces' folder. Several: the
  ## folder of the first.
  if srcs.len == 0: return ""
  let first = srcs[0]
  if srcs.len > 1: first.parentDir
  elif a.splitOn: first.parentDir / first.splitFile.name & " pieces"
  else: first.parentDir / first.splitFile.name & a.modelOutSuffix & ".obj"

proc modelListNote(a: App, f: string): (string, bool) =
  ## A model file's note in Import Models' list: its triangles and size
  ## (and what the High-to-Low Poly and Resizer add-ons make of them), and
  ## whether it's a problem.
  if not fileExists(f): return ("(not found)", true)
  if not f.isModelFile: return ("(not a model Catwalk reads)", true)
  if f notin a.triangleCounts or a.triangleCounts[f].stamp != countStamp(f):
    return ("(counting triangles...)", false)
  let c = a.triangleCounts[f]
  if c.error.len > 0: return ("(can't read it: " & c.error & ")", true)
  if c.count == 0: return ("(no faces)", true)
  var tris = $c.count & " triangles"
  if a.lowPolyOn:
    let kept = max(1, int(round(c.count.float * clamp(a.lowPolyKeep / 100, 0, 1))))
    tris = &"{min(kept, c.count)} of {c.count} triangles"
  var size = sizeText(c.size)
  let by = ResizeBy(clamp(a.resizeBy, 0, ResizeBy.high.int))
  # Split, each piece gets the height, width or depth: the model's own size says nothing of theirs.
  if a.resizeOn and (not a.splitOn or by == rbPercent):
    let k = resizeFactor(c.size, by, a.resizeValue)
    if k <= 0: return ("(" & tris & ", " & size & ": it has no " & $by & ")", true)
    size.add " → " & sizeText(c.size * k.float32)
  ("(" & tris & ", " & size & ")", false)

proc runModelAddOns(a: App, srcs: seq[string], output: string, importAs: int, credit: string) =
  ## Import Models' add-ons that are on, top to bottom: the Splitter
  ## (splitmodel.nim), High-to-Low Poly (lowpoly.nim) and the Resizer
  ## (resizemodel.nim), each a job on what the one before wrote
  ## (pendingModelSteps starts it once that one is done). The last writes into
  ## output, the ones before it into the project's import work folder. Then
  ## the results are imported (importAs 0: furniture, 1: level geometry) or
  ## only kept (2).
  let app = a
  let work = a.proj.buildDir / "import" / "addons"
  try: removeDir(work)
  except CatchableError: discard
  var stages: seq[int]          # After the Splitter: 1 High-to-Low Poly, 2 the Resizer.
  if a.lowPolyOn: stages.add 1
  if a.resizeOn: stages.add 2
  if a.modelInwardOn and importAs == 2: stages.add 3
  let keep = a.lowPolyKeep / 100
  let by = ResizeBy(clamp(a.resizeBy, 0, ResizeBy.high.int))
  let value = a.resizeValue
  let logPath = a.proj.logPath
  let jobWork = a.proj.buildDir / "import"

  let inward = if a.modelInwardOn and importAs < 2: clamp(a.inwardAction, 0, 1) else: -1

  proc finish(made: seq[string]) =
    if importAs < 2 and made.len > 0:
      app.pendingModelSteps.add proc() =
        app.importModels(made, credit = credit, asGeometry = importAs == 1, inward = inward)

  # items: (file the stage reads, where its result ends up at the end).
  proc runStage(k: int, items: seq[(string, string)]) =
    if k >= stages.len or items.len == 0:
      finish(items.mapIt(it[0]))
      return
    var pairs: seq[(string, string)]
    for j, (cur, final) in items:
      pairs.add (cur, if k == stages.high: final else: work / "step" & $k / $j / final.extractFilename)
    proc onward(i: int, file: string, next: var seq[(string, string)]) =
      next.add (file, items[i][1])
    if stages[k] == 3:
      app.startJob(inwardFilesJob(pairs, logPath, jobWork / "inward", proc(rs: seq[InwardFileResult]) =
        var next: seq[(string, string)]
        for i, r in rs:
          if r.error.len > 0:
            app.say("Inward Faces: " & r.error, true)
            continue
          var msg = &"Inward Faces: {r.file.extractFilename} has {r.polygons - r.removed} faces of {r.polygons}" &
                    (if r.removed == 0: " (none is inward)" else: "")
          for w in r.warnings: msg.add "; " & w
          app.say(msg, warning = r.warnings.len > 0)
          onward(i, r.file, next)
        app.pendingModelSteps.add proc() = runStage(k + 1, next)))
    elif stages[k] == 1:
      app.startJob(lowPolyJob(pairs, keep, logPath, jobWork / "lowpoly", proc(rs: seq[LowPolyResult]) =
        var next: seq[(string, string)]
        for i, r in rs:
          if r.error.len > 0:
            app.say("High-to-Low Poly: " & r.error, true)
            continue
          var msg = &"High-to-Low Poly: {r.file.extractFilename} has {r.after} triangles of {r.before}"
          if r.after.float > r.before.float * keep * 1.1 + 2:
            msg.add " (as few as it takes without tearing its UV seams or borders)"
          for w in r.warnings: msg.add "; " & w
          app.say(msg, warning = r.warnings.len > 0)
          onward(i, r.file, next)
        app.pendingModelSteps.add proc() = runStage(k + 1, next)))
    else:
      app.startJob(resizeJob(pairs, by, value, logPath, jobWork / "resize", proc(rs: seq[ResizeResult]) =
        var next: seq[(string, string)]
        for i, r in rs:
          if r.error.len > 0:
            app.say("Resizer: " & r.error, true)
            continue
          var msg = &"Resizer: {r.file.extractFilename} is {sizeText(r.after)} Oni units " &
                    &"(was {sizeText(r.before)})"
          for w in r.warnings: msg.add "; " & w
          app.say(msg, warning = r.warnings.len > 0)
          onward(i, r.file, next)
        app.pendingModelSteps.add proc() = runStage(k + 1, next)))

  if not a.splitOn:
    let finals = outputPairs(srcs, output, a.modelOutSuffix)
    runStage(0, finals.mapIt((it[0], it[1])))
    return
  let sBy = if a.splitLoose: sbLoose else: sbObjects
  let finalDirs = splitPairs(srcs, output)
  let dirs = if stages.len == 0: finalDirs else: splitPairs(srcs, work / "split")
  a.startJob(splitJob(dirs, sBy, if a.splitCenter: soCenter else: soBottom, logPath, jobWork / "split",
                      proc(rs: seq[SplitResult]) =
    var items: seq[(string, string)]
    for i, r in rs:
      if r.error.len > 0:
        app.say("Splitter: " & r.error, true)
        continue
      let name = r.source.extractFilename
      let dir = finalDirs[i][1]
      var msg = &"Splitter: {r.files.len} pieces of {name}" & (if stages.len == 0: " in " & dir else: "")
      if r.files.len == 1: msg = &"Splitter: {name} is one piece"
      if r.files.len == 1 and sBy == sbObjects: msg.add " (Loose parts splits it where its faces don't touch)"
      for w in r.warnings: msg.add "; " & w
      app.say(msg, warning = r.warnings.len > 0)
      for f in r.files: items.add (f, dir / f.extractFilename)
    app.pendingModelSteps.add proc() = runStage(0, items)))

proc drawModelImport*(a: App) =
  ## File > Import > Models, in two columns. Left: the model files (each with
  ## its triangles and size), whether they become furniture or level geometry
  ## (or, with an add-on on, are only saved) and, when Credits is on, their
  ## credit (credits.nim). Right: the add-ons run on them first, top to
  ## bottom (runModelAddOns), each a checkbox that shows its settings while
  ## it's on, and where they write their results. Import places the models
  ## where the view looks, side by side.
  if not a.modelImportOpen: return
  const (BoxW, Pad, Gap, Indent) = (960'f32, 16'f32, 24'f32, 24'f32)
  const (RowH, Rows) = (22'f32, 8)
  # The add-ons' settings while they're on.
  const (SplitH, LowPolyH, ResizeH, InwardH) = (148'f32, 96'f32, 134'f32, 62'f32)
  let ui = a.ui
  let firstStop = ui.tabStops.len
  let colW = floor((BoxW - Pad * 2 - Gap) / 2)
  var srcs = parseFileList(a.modelImportFile)
  let many = srcs.len > 1
  let addOns = a.anyAddOn
  # Files only is there while an add-on is on; without one it's furniture.
  let importAs = if addOns: clamp(a.modelImportAs, 0, 2) elif a.modelImportAs == 1: 1 else: 0
  let importing = importAs < 2
  let writes = a.writesFiles(importAs)
  let by = ResizeBy(clamp(a.resizeBy, 0, ResizeBy.high.int))
  let kind = a.modelOutKind
  # A typed output was for one kind of output (a file, a folder of files or of pieces).
  if a.modelImportOutTyped and a.modelImportOutKind != kind: a.modelImportOutTyped = false
  if not a.modelImportOutTyped: a.modelImportOut = a.modelDefaultOut(srcs)
  a.pollTriangleCounts(srcs)
  proc measured(f: string): bool =
    f in a.triangleCounts and a.triangleCounts[f].stamp == countStamp(f) and a.triangleCounts[f].error.len == 0
  proc changed() =
    a.modelImportError = ""
    a.modelImportAsk = false
  # The list of files under the field: at most Rows rows, then it scrolls.
  let listH = min(srcs.len, Rows).float32 * RowH
  let leftH = 18 + 34 + listH + 6 + 26 + 20 + 24 + 18 + (if importing: 18 else: 0) + 14 +
              (if importing: a.creditsHeight(a.modelImportCreditOn, a.modelImportCredit, colW) else: 0)
  let rightH = 24 + 4 * 30 + (if a.splitOn: SplitH else: 0) + (if a.lowPolyOn: LowPolyH else: 0) +
               (if a.resizeOn: ResizeH else: 0) + (if a.modelInwardOn: InwardH else: 0) +
               (if writes: 6 + 18 + 34 else: 0)
  let boxH = 46 + max(leftH, rightH) + 70
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), max(0'f32, floor((ui.size.y - boxH) / 2)), BoxW, boxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Import Models", vec2(box.x + Pad, box.y + 12), colText, FontTitle)

  # Left: the files, and how they're imported.
  let x = box.x + Pad
  var y = box.y + 46
  ui.text("Model files", vec2(x, y), colTextDim, FontSmall)
  y += 18
  if eeChanged in ui.textField("modelimport.file", rect(x, y, colW - 96, 28), a.modelImportFile): changed()
  if ui.textButton("modelimport.browse", rect(x + colW - 88, y, 88, 28), "Browse...") and a.dialog == nil:
    a.dialog = startDialog(dkOpenFiles, "modelfile", "Import models",
                           if srcs.len > 0: srcs[0].parentDir else: a.cfg.importDir("models"),
                           @ModelFormats, "Models (OBJ, glTF, Collada, FBX)")
  y += 34
  # Each file with its triangles and size, and a cross that takes it out.
  if srcs.len > 0:
    let area = rect(x, y, colW, listH)
    let contentH = srcs.len.float32 * RowH
    ui.scrollArea("modelimport.list", area, a.modelImportListScroll)
    if ui.hover(area) and not ui.scrollConsumed: a.modelImportListScroll += ui.wheelNotches * RowH * 2
    a.modelImportListScroll = clamp(a.modelImportListScroll, 0, max(0'f32, contentH - area.h))
    ui.pushClip(area)
    var remove = -1
    for i, f in srcs:
      let ry = area.y + i.float32 * RowH - a.modelImportListScroll
      if ry + RowH <= area.y or ry >= area.y + area.h: continue
      # Room on the right for the cross and the scrollbar.
      let row = rect(area.x, ry, area.w - 32, RowH)
      let (note, bad) = a.modelListNote(f)
      let name = ui.ellipsize(f.extractFilename, row.w * 0.4)
      let nameW = ui.textSize(name).x
      ui.textIn(name, rect(row.x, ry, nameW + 2, RowH), colText)
      let noteX = row.x + nameW + 8
      ui.textIn(ui.ellipsize(note, row.x + row.w - noteX, FontSmall), rect(noteX, ry, row.x + row.w - noteX, RowH),
                if bad: colError else: colTextDim, FontSmall)
      ui.tip(rect(row.x, ry, row.w, RowH), f & "\n" & note)
      if ui.iconButton("modelimport.remove." & $i, rect(area.x + area.w - 32, ry + 1, 20, 20), "close16",
                       "Take " & f.extractFilename & " out of the model files", focusable = false):
        remove = i
    ui.popClip()
    ui.scrollbar("modelimport.list", area, a.modelImportListScroll, contentH)
    if remove >= 0:
      srcs.delete remove
      a.modelImportFile = fileListText(srcs)
      changed()
  y += listH + 6
  ui.text("OBJ, glTF, Collada or binary FBX", vec2(x, y), colTextDim, FontSmall)
  y += 26
  ui.text("Import as", vec2(x, y), colTextDim, FontSmall)
  y += 20
  if ui.radioButton("modelimport.furniture", vec2(x, y), "Furniture", importAs == 0):
    a.modelImportAs = 0
    changed()
  if ui.radioButton("modelimport.geometry", vec2(x + 120, y), "Level geometry", importAs == 1):
    a.modelImportAs = 1
    changed()
  if addOns and ui.radioButton("modelimport.filesonly", vec2(x + 270, y), "Files only", importAs == 2):
    a.modelImportAs = 2
    changed()
  y += 24
  ui.text(case importAs
          of 0: "One object: moved, turned and scaled as a whole"
          of 1: "Level faces: edited one by one; the game skips drawing what they hide"
          else: "The add-ons' results are saved, not placed in the level",
          vec2(x, y), colTextDim, FontSmall)
  y += 18
  if importing:
    ui.text("Placed side by side where the view looks", vec2(x, y), colTextDim, FontSmall)
    y += 18
  y += 14
  if importing: a.creditRows("modelimport.credit", x, y, colW, a.modelImportCreditOn, a.modelImportCredit)

  # Right: the add-ons, each with its settings while it's on.
  let rx = x + colW + Gap
  let ix = rx + Indent
  let iw = colW - Indent
  y = box.y + 46
  ui.text("Add-ons, run top to bottom on the files first", vec2(rx, y), colTextDim, FontSmall)
  y += 24
  let subject = if a.splitOn: "Each piece" elif many: "Each model" else: "The model"
  if ui.checkbox("modelimport.split", vec2(rx, y), "Splitter", a.splitOn): changed()
  ui.text("Each object or loose part as its own model", vec2(rx + 150, y + 3), colTextDim, FontSmall)
  y += 30
  if a.splitOn:
    let top = y
    ui.text("Pieces", vec2(ix, y), colTextDim, FontSmall)
    y += 20
    if ui.radioButton("modelimport.split.objects", vec2(ix, y), "Objects", not a.splitLoose): a.splitLoose = false
    if ui.radioButton("modelimport.split.loose", vec2(ix + 150, y), "Loose parts", a.splitLoose): a.splitLoose = true
    y += 24
    ui.text(if a.splitLoose: "Faces that don't touch become pieces, within each object"
            else: "Each object in the file is a piece", vec2(ix, y), colTextDim, FontSmall)
    y += 26
    ui.text("Origin", vec2(ix, y), colTextDim, FontSmall)
    y += 20
    if ui.radioButton("modelimport.split.bottom", vec2(ix, y), "Lowest point", not a.splitCenter): a.splitCenter = false
    if ui.radioButton("modelimport.split.center", vec2(ix + 150, y), "Center", a.splitCenter): a.splitCenter = true
    y += 24
    ui.text(if a.splitCenter: "Each piece centered, its origin in its middle"
            else: "Each piece centered, its origin at the bottom: it stands where it's put",
            vec2(ix, y), colTextDim, FontSmall)
    y = top + SplitH
  if ui.checkbox("modelimport.lowpoly", vec2(rx, y), "High-to-Low Poly", a.lowPolyOn): changed()
  ui.text("Fewer faces, the textures kept in place", vec2(rx + 150, y + 3), colTextDim, FontSmall)
  y += 30
  if a.lowPolyOn:
    let top = y
    ui.text("Triangles kept", vec2(ix, y), colTextDim, FontSmall)
    y += 18
    discard ui.slider("modelimport.lowpoly.keep", rect(ix + 8, y, iw - 80, 22), a.lowPolyKeep, 1, 100, 1)
    ui.text($a.lowPolyKeep.round.int & " %", vec2(ix + iw - 56, y + 1), colText)
    y += 26
    ui.text("UV seams and open or material borders keep their shape", vec2(ix, y), colTextDim, FontSmall)
    y += 18
    ui.text("Round shapes lose whole sides and rings: they stay round", vec2(ix, y), colTextDim, FontSmall)
    y = top + LowPolyH
  if ui.checkbox("modelimport.resize", vec2(rx, y), "Resizer", a.resizeOn): changed()
  ui.text("By a percent, or to a height, width or depth", vec2(rx + 150, y + 3), colTextDim, FontSmall)
  y += 30
  if a.resizeOn:
    let top = y
    ui.text("Resize by", vec2(ix, y), colTextDim, FontSmall)
    y += 20
    const Labels = ["Percent", "Height", "Width", "Depth"]
    for k, label in Labels:
      if ui.radioButton("modelimport.resize.by." & $k, vec2(ix + k.float32 * 100, y), label, by.int == k):
        a.resizeBy = k
        changed()
        # A side starts at the first model's own, when it's measured.
        let side = resizeSide(ResizeBy(k), if srcs.len > 0 and measured(srcs[0]): a.triangleCounts[srcs[0]].size
                                           else: vec3(0))
        if side >= MinSize: a.resizeSize = round(side * 100) / 100
    y += 28
    let fr = rect(ix, y, 120, 26)
    if by == rbPercent:
      if ui.numberField("modelimport.resize.percent", fr, a.resizePercent, 10, 0.01, 10000, -1, live = true):
        a.modelImportAsk = false
      ui.text("%", vec2(fr.x + fr.w + 8, y + 4), colText)
    else:
      if ui.numberField("modelimport.resize.size", fr, a.resizeSize, 1, MinSize, MaxSize, -1, live = true):
        a.modelImportAsk = false
      ui.text("Oni units", vec2(fr.x + fr.w + 8, y + 4), colText)
    y += 34
    ui.text(case by
            of rbPercent: subject & " is scaled by this much on every side"
            of rbHeight: subject & " gets this height; its width and depth follow"
            of rbWidth: subject & " gets this width (X); its height and depth follow"
            of rbDepth: subject & " gets this depth (Z); its width and height follow",
            vec2(ix, y), colTextDim, FontSmall)
    y += 18
    ui.text("Konoko is 17.15 Oni units tall", vec2(ix, y), colTextDim, FontSmall)
    y = top + ResizeH
  if ui.checkbox("modelimport.inward", vec2(rx, y), "Inward Faces", a.modelInwardOn): changed()
  ui.text("Faces sunk inside the model's own closed parts", vec2(rx + 150, y + 3), colTextDim, FontSmall)
  y += 30
  if a.modelInwardOn:
    let top = y
    # An OBJ has no Invisible flag: Files only removes them.
    let action = if importAs == 2: 1 else: clamp(a.inwardAction, 0, 1)
    if ui.radioButton("modelimport.inward.invisible", vec2(ix, y), "Apply invisible flag", action == 0,
                      enabled = importAs < 2):
      a.inwardAction = 0
    if ui.radioButton("modelimport.inward.remove", vec2(ix + 190, y), "Remove face", action == 1,
                      enabled = importAs < 2):
      a.inwardAction = 1
    y += 26
    ui.text(if importAs == 2: "Files only removes them: an OBJ has no Invisible flag"
            elif action == 0: "Not drawn, still collide: done on the faces once they're placed"
            else: "Gone: done on the faces once they're placed",
            vec2(ix, y), colTextDim, FontSmall)
    y = top + InwardH
  # Where the add-ons write their results.
  if writes:
    y += 6
    let suffix = a.modelOutSuffix
    ui.text(case kind
            of 0: "Output file (OBJ, its textures copied next to it)"
            of 1: "Output folder (each model as <name>" & suffix & ".obj)"
            of 2: "Output folder (an OBJ per piece, their textures next to them)"
            else: "Output folder (a \"<name> pieces\" folder per model)",
            vec2(rx, y), colTextDim, FontSmall)
    y += 18
    if eeChanged in ui.textField("modelimport.out", rect(rx, y, colW - 96, 28), a.modelImportOut):
      a.modelImportOutTyped = a.modelImportOut.strip.len > 0
      a.modelImportOutKind = kind
      changed()
    if ui.textButton("modelimport.outbrowse", rect(rx + colW - 88, y, 88, 28), "Browse...") and a.dialog == nil:
      let typed = a.modelImportOut.strip
      if kind == 0:
        a.dialog = startDialog(dkSaveFile, "modelout", "Save the result as",
                               if typed.len > 0: typed else: a.cfg.importDir("models"), @["obj"], "Wavefront OBJ")
      else:
        let start = if typed.len > 0 and dirExists(typed): typed
                    elif srcs.len > 0: srcs[0].parentDir else: a.cfg.importDir("models")
        a.dialog = startDialog(dkOpenDir, "modeloutdir", if kind == 2: "Folder for the pieces"
                               else: "Folder for the results", start, @[], "")

  let verb = if importing: "Import" else: "Save"
  let by2 = box.y + box.h - 46
  if a.modelImportError.len > 0:
    ui.text(ui.ellipsize(a.modelImportError, BoxW - Pad * 2, FontSmall), vec2(x, by2 - 22),
            if a.modelImportAsk: colWarning else: colError, FontSmall)
  var choice = ""
  if ui.textButton("modelimport.ok", rect(box.x + box.w - 200, by2, 88, 30), verb, primary = true) and
     not a.busy and a.pendingModelSteps.len == 0: choice = "ok"
  if ui.textButton("modelimport.cancel", rect(box.x + box.w - 104, by2, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and ui.focusId.len == 0 and choice.len == 0): choice = "cancel"
  ui.sk.popLayer()
  ui.captured = true
  if choice == "ok":
    let credit = cleanCredit(a.modelImportCredit)
    let output = a.modelImportOut.strip
    let problem = modelFilesProblem(srcs, "model files")
    let wasAsk = a.modelImportAsk
    a.modelImportAsk = false
    # What the add-ons would write over: files (kinds 0 and 1), or folders
    # that hold files already (2 and 3, the Splitter's).
    var again = ""
    var outProblem = ""
    if writes and problem.len == 0:
      if output.len == 0: outProblem = if kind == 0: "Name the output file" else: "Name the output folder"
      elif kind == 0:
        let dst = outputPairs(srcs, output, a.modelOutSuffix)[0][1]
        if dst.splitFile.ext.toLowerAscii != ".obj": outProblem = "The output is written as an OBJ: name it .obj"
        elif samePath(dst, srcs[0]): outProblem = "The output would replace the model: pick another file"
        elif dirExists(dst): outProblem = dst.lastPathPart & " is a folder: name a file"
        elif fileExists(dst): again = dst.extractFilename & " exists: " & verb & " again to replace it"
      elif fileExists(output): outProblem = output.lastPathPart & " is a file: pick a folder"
      elif kind == 1:
        var existing: seq[string]
        for (_, dst) in outputPairs(srcs, output, a.modelOutSuffix):
          for s in srcs:
            if samePath(dst, s): outProblem = "The output would replace a model: pick another folder"
          if fileExists(dst): existing.add dst.extractFilename
        if existing.len == 1: again = existing[0] & " exists: " & verb & " again to replace it"
        elif existing.len > 1: again = $existing.len & " of the files exist: " & verb & " again to replace them"
      else:
        var full: seq[string]
        for (_, dir) in splitPairs(srcs, output):
          if fileExists(dir): outProblem = dir.lastPathPart & " is a file: pick another folder"
          elif dirExists(dir):
            for _ in walkDir(dir):
              full.add dir.lastPathPart
              break
        if full.len == 1: again = full[0] & " isn't empty: " & verb & " again to write into it"
        elif full.len > 1: again = $full.len & " of the folders aren't empty: " & verb & " again to write into them"
    if problem.len > 0: a.modelImportError = problem
    elif a.resizeOn and not (a.resizeValue > 0):
      a.modelImportError = if by == rbPercent: "Type the Resizer's percent" else: "Type the Resizer's " & $by
    elif outProblem.len > 0: a.modelImportError = outProblem
    elif importing and a.modelImportCreditOn and credit.len == 0:
      a.modelImportError = "Type or paste the credit, or turn Credits off"
    elif again.len > 0 and not (wasAsk and a.modelImportError == again):
      a.modelImportError = again
      a.modelImportAsk = true
    else:
      a.modelImportOpen = false
      a.modelImportError = ""
      ui.focusId = ""
      a.cfg.noteImportDir("models", srcs[0].parentDir)
      let credit = if importing and a.modelImportCreditOn: credit else: ""
      if addOns: a.runModelAddOns(srcs, output, importAs, credit)
      else: a.importModels(srcs, credit = credit, asGeometry = importAs == 1)
  elif choice == "cancel":
    a.modelImportOpen = false
    ui.focusId = ""
  if a.modelImportOpen: discard ui.tabNavigate(firstStop)

proc rescaleAnchorAt(a: App): tuple[ok: bool, at: Vec3, text: string] =
  ## Level Rescale's anchor, or why there is none.
  case a.rescaleAnchor
  of 1:
    let (ok, lo, hi) = a.levelBounds
    if not ok: return (false, vec3(0, 0, 0), "No geometry is visible to take a corner from")
    var c: Vec3
    for i in 0 .. 2: c[i] = if a.rescaleCorner[i]: hi[i] else: lo[i]
    (true, c, "Anchor: " & fmtVec3(c))
  of 2:
    let sel = a.selection
    if sel.len != 1: return (false, vec3(0, 0, 0), "Select one object to scale the level about it")
    let o = sel[0]
    (true, o.pos, &"Anchor: {typeName(o.tag)} {o.id} ({o.label}) at {fmtVec3(o.pos)}")
  else: (true, vec3(0, 0, 0), "Anchor: 0 0 0")

proc rescaleK(a: App): float =
  ## Level Rescale's factor, 0 when the numbers typed give none.
  if a.rescaleBy == 1:
    if a.rescaleFrom > 0 and a.rescaleTo > 0: a.rescaleTo / a.rescaleFrom else: 0
  else: a.rescaleFactor

proc drawRescaleLevel*(a: App) =
  ## Run > Add-Ons > Level Rescale (appstate.rescaleLevel): the whole level
  ## scaled about the world origin, a corner of the visible geometry's box or
  ## the one selected object, by a factor or from the TrenchBroom map scale it
  ## was imported at to another (so a map imported at 0.075 can go to 0.05
  ## without scaling 0.05 on top of 0.075).
  if not a.rescaleOpen: return
  if a.proj == nil or a.geo == nil:
    a.rescaleOpen = false
    return
  const (BoxW, Pad) = (600'f32, 16'f32)
  let ui = a.ui
  let firstStop = ui.tabStops.len
  let innerW = BoxW - Pad * 2
  let maps = a.geo.mapScales
  let mapRows = if a.rescaleBy == 1 and maps.len > 1: maps.len.float32 * 24 + 4 else: 0
  let boxH = 374 + mapRows + (if a.rescaleBy == 1: 18 else: 0) + (if a.rescaleAnchor == 1: 24 else: 0)
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), max(0'f32, floor((ui.size.y - boxH) / 2)), BoxW, boxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Level Rescale", vec2(box.x + Pad, box.y + 12), colText, FontTitle)
  let x = box.x + Pad
  var y = box.y + 46
  # How much.
  ui.text("Scale by", vec2(x, y), colTextDim, FontSmall)
  y += 20
  for k, label in ["Factor", "TrenchBroom map scale"]:
    if ui.radioButton("rescale.by." & $k, vec2(x + k.float32 * 130, y), label, a.rescaleBy == k):
      a.rescaleBy = k
      a.rescaleError = ""
  y += 30
  if a.rescaleBy == 0:
    discard ui.numberField("rescale.factor", rect(x, y, 120, 26), a.rescaleFactor, 0.1, MinRescale,
                           MaxRescale, -1, live = true)
    ui.text("times its size (0.5 halves it, 2 doubles it)", vec2(x + 128, y + 4), colText)
    y += 34
    ui.text("Every length in the level is multiplied by this", vec2(x, y), colTextDim, FontSmall)
    y += 18
  else:
    ui.text("From", vec2(x, y + 4), colText)
    if ui.numberField("rescale.from", rect(x + 40, y, 100, 26), a.rescaleFrom, 0.005, MinTbScale,
                      MaxTbScale, -1, live = true):
      a.rescaleFromMap = ""
    ui.text("To", vec2(x + 160, y + 4), colText)
    discard ui.numberField("rescale.to", rect(x + 196, y, 100, 26), a.rescaleTo, 0.005, MinTbScale,
                           MaxTbScale, -1, live = true)
    ui.text("Oni units per TrenchBroom unit", vec2(x + 306, y + 4), colTextDim, FontSmall)
    y += 34
    if maps.len == 0:
      ui.text("No TrenchBroom import is recorded in this level: type the scale it was imported at",
              vec2(x, y), colTextDim, FontSmall)
      y += 18
    elif maps.len == 1:
      let note = if a.rescaleFromMap == maps[0].file: &"{maps[0].file} is at {maps[0].scale:g} now"
                 else: &"{maps[0].file} is at {maps[0].scale:g} now (From was typed)"
      ui.text(ui.ellipsize(note, innerW, FontSmall), vec2(x, y), colTextDim, FontSmall)
      y += 18
    else:
      ui.text("Maps in the level, at the scale each is at now: From comes from the one picked",
              vec2(x, y), colTextDim, FontSmall)
      y += 20
      for i, m in maps:
        if ui.radioButton("rescale.map." & $i, vec2(x + 8, y), &"{m.file}   {m.scale:g}",
                          a.rescaleFromMap == m.file):
          a.rescaleFromMap = m.file
          a.rescaleMapPick()
        y += 24
      y -= 2
  let k = a.rescaleK
  if a.rescaleBy == 1:
    proc num(v: float): string =
      result = formatFloat(v, ffDecimal, 6)
      result.trimZeros()
    ui.text(if k > 0: &"The level becomes {num(k)} times its size ({num(k * 100)}%)" else: "",
            vec2(x, y), colTextDim, FontSmall)
    y += 18
  y += 12
  # About what.
  ui.text("Anchor (the point that stays where it is)", vec2(x, y), colTextDim, FontSmall)
  y += 20
  let one = a.selection.len == 1
  for i, label in ["World origin", "Corner of the level", "Selected object"]:
    if ui.radioButton("rescale.anchor." & $i, vec2(x + i.float32 * 170, y), label, a.rescaleAnchor == i,
                      enabled = i != 2 or one or a.rescaleAnchor == 2):
      a.rescaleAnchor = i
      a.rescaleError = ""
  y += 30
  if a.rescaleAnchor == 1:
    const Sides = [("X", "Min", "Max"), ("Y", "Bottom", "Top"), ("Z", "Min", "Max")]
    var cx = x + 8
    for i, (axis, low, high) in Sides:
      ui.text(axis, vec2(cx, y + 3), colText)
      cx += 16
      if ui.radioButton(&"rescale.corner.{i}.0", vec2(cx, y), low, not a.rescaleCorner[i]):
        a.rescaleCorner[i] = false
      cx += 30 + ui.textSize(low).x
      if ui.radioButton(&"rescale.corner.{i}.1", vec2(cx, y), high, a.rescaleCorner[i]):
        a.rescaleCorner[i] = true
      cx += 46 + ui.textSize(high).x
    y += 28
  else: y += 4
  let anchor = a.rescaleAnchorAt
  ui.text(ui.ellipsize(anchor.text, innerW, FontSmall), vec2(x, y),
          if anchor.ok: colTextDim else: colWarning, FontSmall)
  y += 30
  for line in ["Geometry and furniture are scaled, their textures with them. Characters, weapons, doors,",
               "consoles, turrets and the rest keep their size and move with the level. Trigger volumes,",
               "sounds' boxes, lights' reach and patrol paths follow. Hidden and locked parts are rescaled too."]:
    ui.text(line, vec2(x, y), colTextDim, FontSmall)
    y += 17
  let bty = box.y + box.h - 46
  if a.rescaleError.len > 0:
    ui.text(ui.ellipsize(a.rescaleError, innerW, FontSmall), vec2(x, bty - 22), colError, FontSmall)
  var choice = ""
  if ui.textButton("rescale.ok", rect(box.x + box.w - 200, bty, 88, 30), "Rescale", primary = true) and
     not a.busy: choice = "ok"
  if ui.textButton("rescale.cancel", rect(box.x + box.w - 104, bty, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and ui.focusId.len == 0 and choice.len == 0): choice = "cancel"
  ui.sk.popLayer()
  ui.captured = true
  if choice == "ok":
    if not (k >= MinRescale and k <= MaxRescale):
      a.rescaleError = if a.rescaleBy == 1: "Type both scales" else: &"The factor goes from {MinRescale:g} to {MaxRescale:g}"
    elif k == 1: a.rescaleError = "That's the size it is: nothing to rescale"
    elif not anchor.ok: a.rescaleError = anchor.text
    else:
      a.rescaleOpen = false
      a.rescaleError = ""
      ui.focusId = ""
      discard a.rescaleLevel(k, anchor.at)
      if a.rescaleBy == 1:
        a.rescaleMapPick()
        if a.rescaleFromMap.len == 0: a.rescaleFrom = a.rescaleTo
      else: a.rescaleFactor = 1
  elif choice == "cancel":
    a.rescaleOpen = false
    ui.focusId = ""
  if a.rescaleOpen: discard ui.tabNavigate(firstStop)

proc drawInwardFaces*(a: App) =
  ## Run > Add-Ons > Inward Faces (appstate.inwardFaces): faces that have a
  ## solid right in front of all of them (inwardfaces.nim), in the whole
  ## level or the selection, get the Invisible flag or are removed.
  if not a.inwardOpen: return
  if a.proj == nil or a.geo == nil:
    a.inwardOpen = false
    return
  const (BoxW, BoxH, Pad) = (600'f32, 386'f32, 16'f32)
  let ui = a.ui
  let firstStop = ui.tabStops.len
  let innerW = BoxW - Pad * 2
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), max(0'f32, floor((ui.size.y - BoxH) / 2)), BoxW, BoxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Inward Faces", vec2(box.x + Pad, box.y + 12), colText, FontTitle)
  let x = box.x + Pad
  var y = box.y + 46
  ui.text("Faces with a solid right in front of them, hidden from everywhere", vec2(x, y), colTextDim, FontSmall)
  y += 30
  ui.text("Target", vec2(x, y), colTextDim, FontSmall)
  y += 20
  let selFaces = a.selectedFaceSet
  for k, label in ["Level", "Selection"]:
    if ui.radioButton("inward.target." & $k, vec2(x + k.float32 * 190, y), label, a.inwardTarget == k):
      a.inwardTarget = k
      a.inwardError = ""
  y += 26
  let targetOk = a.inwardTarget == 0 or selFaces.len > 0
  ui.text(if a.inwardTarget == 0: "Every face of the level's geometry"
          elif selFaces.len == 0: "Nothing is selected: select brushes or faces"
          elif selFaces.len == 1: "The 1 selected face"
          else: &"The {selFaces.len} faces of the selection",
          vec2(x, y), if targetOk: colTextDim else: colWarning, FontSmall)
  y += 30
  ui.text("Action", vec2(x, y), colTextDim, FontSmall)
  y += 20
  for k, label in ["Apply invisible flag", "Remove face"]:
    if ui.radioButton("inward.action." & $k, vec2(x + k.float32 * 190, y), label, a.inwardAction == k):
      a.inwardAction = k
      a.inwardError = ""
  y += 26
  ui.text(if a.inwardAction == 0: "Not drawn, still collide: the brushes stay brushes"
          else: "Gone: their brushes stop being brushes (a brush missing a side is open)",
          vec2(x, y), colTextDim, FontSmall)
  y += 30
  for line in ["Solids are brushes, and other faces that close a space. Invisible, transparent and",
               "scripted faces hide nothing; objects' faces and hidden pieces are left alone.",
               "Linked groups' copies change alike: a face changes in every copy when it's inward",
               "in every copy, else in none."]:
    ui.text(line, vec2(x, y), colTextDim, FontSmall)
    y += 17
  let bty = box.y + box.h - 46
  if a.inwardError.len > 0:
    ui.text(ui.ellipsize(a.inwardError, innerW, FontSmall), vec2(x, bty - 22), colError, FontSmall)
  var choice = ""
  if ui.textButton("inward.ok", rect(box.x + box.w - 200, bty, 88, 30), "Apply", primary = true) and
     not a.busy: choice = "ok"
  if ui.textButton("inward.cancel", rect(box.x + box.w - 104, bty, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and ui.focusId.len == 0 and choice.len == 0): choice = "cancel"
  ui.sk.popLayer()
  ui.captured = true
  if choice == "ok":
    if not targetOk: a.inwardError = "Select brushes or faces first, or pick Level"
    else:
      a.inwardOpen = false
      a.inwardError = ""
      ui.focusId = ""
      let faces = if a.inwardTarget == 0: toSeq(0 ..< a.geo.faces.len) else: toSeq(selFaces.items)
      discard a.inwardFaces(faces, InwardAction(clamp(a.inwardAction, 0, 1)))
  elif choice == "cancel":
    a.inwardOpen = false
    ui.focusId = ""
  if a.inwardOpen: discard ui.tabNavigate(firstStop)

proc drawJoinPrompt*(a: App) =
  ## Edit > Join... (Ctrl+Shift+J, viewtools.joinSelection): the default join
  ## or a bridge loop, picked with the toggle (or the arrow keys); Enter joins,
  ## Esc cancels. The choice stays for the next Join.
  if not a.joinOpen: return
  if a.proj == nil or a.geo == nil:
    a.joinOpen = false
    return
  const (BoxW, BoxH, Pad) = (520'f32, 236'f32, 16'f32)
  let ui = a.ui
  let w = ui.window
  let firstStop = ui.tabStops.len
  let facesOnly = a.joinFacesOnly
  if facesOnly: a.joinMode = 1   # The default join takes pieces or objects.
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), max(0'f32, floor((ui.size.y - BoxH) / 2)), BoxW, BoxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Join", vec2(box.x + Pad, box.y + 12), colText, FontTitle)
  let x = box.x + Pad
  var y = box.y + 50
  let labels = ["Default join", "Bridge loop join"]
  let notes = [
    if facesOnly: "Takes two pieces or objects, not faces"
    else: "The two ends slide to meet halfway and share their corners",
    if facesOnly: "Each face and the one facing it go; new faces join their outlines"
    else: "New faces join the two facing ends; nothing moves"]
  for k in 0 .. 1:
    if ui.radioButton("join.mode." & $k, vec2(x, y), labels[k], a.joinMode == k,
                      enabled = k == 1 or not facesOnly):
      a.joinMode = k
    ui.text(notes[k], vec2(x + 24, y + 24), if k == 0 and facesOnly: colTextDisabled else: colTextDim, FontSmall)
    y += 54
  # The toggle by keys too: any arrow flips it.
  if not facesOnly and (w.buttonPressed[KeyUp] or w.buttonPressed[KeyDown] or
                        w.buttonPressed[KeyLeft] or w.buttonPressed[KeyRight]):
    a.joinMode = 1 - a.joinMode
  ui.text("Enter: join   Esc: cancel", vec2(x, box.y + box.h - 38), colTextDim, FontSmall)
  let bty = box.y + box.h - 46
  var choice = ""
  if ui.textButton("join.ok", rect(box.x + box.w - 200, bty, 88, 30), "Join", primary = true): choice = "ok"
  if ui.textButton("join.cancel", rect(box.x + box.w - 104, bty, 88, 30), "Cancel"): choice = "cancel"
  if choice.len == 0 and not ui.enterUsed and (w.buttonPressed[KeyEnter] or w.buttonPressed[NumpadEnter]):
    choice = "ok"
  if choice.len == 0 and w.buttonPressed[KeyEscape] and ui.focusId.len == 0: choice = "cancel"
  ui.sk.popLayer()
  ui.captured = true
  ui.navTaken.incl {KeyEnter, NumpadEnter, KeyEscape, KeyUp, KeyDown, KeyLeft, KeyRight}
  if choice.len > 0:
    a.joinOpen = false
    ui.navId = ""
    ui.focusId = ""
    if choice == "ok": a.applyJoin(a.joinMode)
  else: discard ui.tabNavigate(firstStop)

proc drawSkyImport*(a: App) =
  ## After Import custom sky...: a row per picture with the side it goes on.
  ## Picking a side another picture has swaps the two. What the edges say
  ## (skyfit.nim) only fills these in: sets differ, so the choice is the user's.
  ## Turn on Auto takes how the edges join for the sides picked here.
  if a.skyImportDir.len == 0: return
  const
    (BoxW, Pad, RowH, Thumb) = (620'f32, 16'f32, 64'f32, 56'f32)
    MaxRows = 7
    TurnNames = ["Auto", "0°", "90°", "180°", "270°"]
  let ui = a.ui
  let firstStop = ui.tabStops.len
  let shownRows = min(a.skyImportFiles.len, MaxRows)
  let listH = shownRows.float32 * RowH + 20   # scrolledRows' margins.
  let boxH = min(ui.size.y - 16, listH + 150)
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), floor((ui.size.y - boxH) / 2), BoxW, boxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Import custom sky", vec2(box.x + Pad, box.y + 12), colText, FontTitle)
  let by = box.y + box.h - 46
  let missing = a.skyImportMissing
  let fit = a.skyImportFit.turnsFor(a.skyImportSides)
  var byHand = false
  for t in a.skyImportTurns:
    if t >= 0: byHand = true
  # Buttons first: the side lists draw over them.
  let status = if missing.len > 0: "Needs a picture for: " & missing
               elif fit.ok: "The edges join up"
               elif a.skyImportFit != nil and byHand: "The edges don't join: using your turns"
               elif a.skyImportFit != nil: "The edges don't join up: check the sides, or set Turn"
               else: "Sides come from the names: the edges can't be checked"
  let bad = missing.len > 0 or (a.skyImportFit != nil and not fit.ok and not byHand)
  ui.text(ui.ellipsize(status, BoxW - 230 - Pad, FontSmall), vec2(box.x + Pad, by + 8),
          if bad: colWarning else: colTextDim, FontSmall)
  var choice = ""
  if ui.textButton("skyimport.ok", rect(box.x + box.w - 200, by, 88, 30), "Import", primary = true) and
     missing.len == 0 and not a.busy: choice = "ok"
  if ui.textButton("skyimport.cancel", rect(box.x + box.w - 104, by, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and a.openDropdown.len == 0): choice = "cancel"
  var sideNames: seq[string]
  for s in SkySides: sideNames.add s.capitalizeAscii
  sideNames.add "Not used"
  let area = rect(box.x, box.y + 46, BoxW, min(listH, by - box.y - 54))
  let app = a
  proc sideId(i: int): string = "skyimport.side" & $i
  proc turnId(i: int): string = "skyimport.turn" & $i
  proc drawChoice(id: string, i: int, y: float32) =
    let right = box.x + BoxW - Pad - 12
    if id == turnId(i):
      let tr = rect(right - 92, y + 18, 92, 28)
      if app.openDropdown == id:
        ui.popupRect = rect(tr.x, tr.y + 28, 160, TurnNames.len.float32 * 24 + 12)
      let picked = app.dropdown(id, tr, TurnNames[app.skyImportTurns[i] + 1], @TurnNames)
      if picked >= 0: app.skyImportTurns[i] = picked - 1
    else:
      let dr = rect(right - 212, y + 18, 112, 28)
      let side = app.skyImportSides[i]
      if app.openDropdown == id:
        ui.popupRect = rect(dr.x, dr.y + 28, 160, sideNames.len.float32 * 24 + 12)
      let picked = app.dropdown(id, dr, if side >= 0: sideNames[side] else: "Not used", sideNames)
      if picked >= 0:
        let now = if picked == SkySides.len: -1 else: picked
        # The side's old picture takes this one's side: no two on one face.
        if now >= 0:
          for k in 0 ..< app.skyImportSides.len:
            if k != i and app.skyImportSides[k] == now: app.skyImportSides[k] = side
        app.skyImportSides[i] = now
  var (openId, openRow, openY) = ("", 0, 0'f32)
  let wasOpen = a.openDropdown
  a.scrolledRows("skyimport.rows", area, a.skyImportScroll, proc(y0: float32): float32 =
    var y = y0
    for i, file in app.skyImportFiles:
      let row = rect(box.x + Pad, y, BoxW - Pad * 2 - 12, RowH)
      let key = file & "#thumb"
      app.loadSkyPreview(file, Thumb, Thumb, key)
      if key in app.skyPreviews:
        let p = app.skyPreviews[key]
        ui.sk.drawImage("skysrc:" & key, vec2(row.x, y + floor((RowH - p.h.float32) / 2)))
      else:
        ui.dashedBorder(rect(row.x, y + 4, Thumb, Thumb), colBorder, 4, 3)
      let nameW = row.w - Thumb - 12 - 216
      ui.textIn(ui.ellipsize(file.lastPathPart, nameW), rect(row.x + Thumb + 12, y, nameW, RowH), colText)
      # As of before this frame's click, which reaches each dropdown only once.
      for id in [sideId(i), turnId(i)]:
        if id != wasOpen: drawChoice(id, i, y)
        else: (openId, openRow, openY) = (id, i, y)
      y += RowH
    # Last, as its list goes over the rows below.
    if openId.len > 0: drawChoice(openId, openRow, openY)
    y)
  ui.sk.popLayer()
  ui.captured = true
  if choice == "ok":
    a.finishSkyImport()
    a.skyImportDir = ""
  elif choice == "cancel": a.skyImportDir = ""
  else: discard ui.tabNavigate(firstStop)

# --- import map from AE --------------------------------------------------------------------

proc aeMapTitle(a: App, level: int): string =
  a.aeMapTitles.getOrDefault(level, "Level " & $level)

proc aeMapFolder(a: App, level: int): string =
  ## A free project name for an AE map (aeMapBase), then -Copy2, -Copy3...
  let base = aeMapBase(a.aeMapTitles.getOrDefault(level), level)
  let dir = a.cfg.projectsDir
  copyName(base, proc(name: string): bool = dirExists(dir / name) or fileExists(dir / name))

proc openAeMapImport*(a: App) =
  ## File > Import map from AE: the AE maps installed in the game folder are
  ## looked up once, as the dialog opens.
  a.aeMapLevels = a.cfg.aeMaps
  a.aeMapTitles = a.cfg.levelTitles
  a.aeMapPick = if a.aeMapLevels.len > 0: 0 else: -1
  a.aeMapSuggested = if a.aeMapPick >= 0: a.aeMapFolder(a.aeMapLevels[0]) else: ""
  a.aeMapName = a.aeMapSuggested
  a.aeMapScroll = 0
  a.aeMapOpen = true
  a.ui.focusId = ""
  a.ui.navId = "aemap.list"

proc drawAeMapImport*(a: App) =
  ## The AE maps (levels AE packages installed: numbered files of no original
  ## level), one row each; Import copies the picked one into a new project, as
  ## the welcome screen's Copy of an Oni level does. Esc or Cancel closes it.
  if not a.aeMapOpen: return
  const
    (BoxW, Pad, Row) = (520'f32, 16'f32, 30'f32)
    MaxRows = 8
  let ui = a.ui
  let firstStop = ui.tabStops.len
  let levels = a.aeMapLevels
  let listH = if levels.len > 0: min(levels.len, MaxRows).float32 * Row + 8 else: 44'f32
  let boxH = listH + 196
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), max(0'f32, floor((ui.size.y - boxH) / 2)), BoxW, boxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  let x = box.x + Pad
  let innerW = BoxW - Pad * 2
  ui.text("Import map from AE", vec2(x, box.y + 12), colText, FontTitle)
  ui.text("Maps AE packages installed: geometry, objects and scripts, as a project to change.",
          vec2(x, box.y + 40), colTextDim, FontSmall)
  var y = box.y + 64
  let listR = rect(x, y, innerW, listH)
  ui.rect(listR, colBackground)
  ui.border(listR, colBorder)
  var activate = false
  if levels.len == 0:
    ui.text(ui.ellipsize("No AE maps found in " & a.cfg.gameData, innerW - 20, FontSmall),
            vec2(x + 10, y + 8), colTextDim, FontSmall)
    ui.text("Install one with the AE Installer, then open this again.", vec2(x + 10, y + 24),
            colTextDim, FontSmall)
  else:
    let focused = ui.tabStop("aemap.list", listR)
    let app = a
    var cells: seq[Rect]
    let inner = rect(listR.x + 1, listR.y + 1, listR.w - 2, listR.h - 2)
    ui.scrollArea("aemap.rows", inner, a.aeMapScroll)
    ui.pushClip(inner)
    ui.scrollIntoView(a.aeMapScroll)
    var ry = inner.y + 4 - a.aeMapScroll
    for i, n in levels:
      let r = rect(inner.x + 4, ry, inner.w - 8, Row)
      cells.add r
      let sel = i == app.aeMapPick
      let hov = ui.hover(r) and ui.mouse.inside(inner)
      if sel or hov: ui.rect(r, if sel: colAccentDim else: colHover)
      let tag = "level " & $n
      let tagW = ui.textSize(tag, FontSmall).x
      ui.textIn(ui.ellipsize(app.aeMapTitle(n), r.w - tagW - 30), rect(r.x + 8, r.y, r.w - tagW - 24, r.h), colText)
      ui.text(tag, vec2(r.x + r.w - tagW - 8, r.y + 8), colTextDim, FontSmall)
      if hov and ui.pressed():
        ui.consumeClick()
        app.aeMapPick = i
      ry += Row
    var cursor = max(a.aeMapPick, 0)
    if ui.listNav("aemap.list", inner, cells, cursor, horizontal = false): a.aeMapPick = cursor
    let contentH = levels.len.float32 * Row + 8
    if ui.hover(inner) and not ui.scrollConsumed: a.aeMapScroll += ui.wheelNotches * Row * 3
    a.aeMapScroll = clamp(a.aeMapScroll, 0, max(0, contentH - inner.h))
    ui.popClip()
    ui.scrollbar("aemap.rows", inner, a.aeMapScroll, contentH)
    if focused:
      if a.aeMapPick in 0 ..< cells.len: ui.cursorRing(cells[a.aeMapPick])
      if ui.navActivate("aemap.list"): activate = true
  # The suggested name follows the picked map; one the user typed stays.
  if a.aeMapPick in 0 ..< levels.len and a.aeMapName == a.aeMapSuggested and ui.focusId != "aemap.name":
    let next = a.aeMapFolder(levels[a.aeMapPick])
    if next != a.aeMapSuggested:
      a.aeMapSuggested = next
      a.aeMapName = next
  y += listH + 14
  ui.text("Project name", vec2(x, y), colTextDim, FontSmall)
  let ev = ui.textField("aemap.name", rect(x, y + 18, innerW, 28), a.aeMapName)
  let name = a.aeMapName.strip
  let taken = name.len > 0 and (dirExists(a.cfg.projectsDir / name) or fileExists(a.cfg.projectsDir / name))
  let badName = name.contains({'/', '\\'})
  if taken: ui.text("A project with this name already exists", vec2(x, y + 50), colError, FontSmall)
  elif badName: ui.text("A project name can't have / or \\ in it", vec2(x, y + 50), colError, FontSmall)
  let by = box.y + box.h - 46
  let ready = a.aeMapPick in 0 ..< levels.len and name.len > 0 and not taken and not badName and not a.busy
  let enter = ui.window.buttonPressed[KeyEnter] or ui.window.buttonPressed[NumpadEnter]
  var choice = ""
  let importR = rect(box.x + box.w - 200, by, 88, 30)
  if ready:
    if ui.textButton("aemap.ok", importR, "Import", primary = true) or activate or
       (enter and eeCommitted in ev): choice = "ok"
  else:
    ui.rect(importR, colPanel)
    ui.border(importR, colBorder)
    ui.textIn("Import", importR, colTextDisabled, h = CenterAlign)
  if ui.textButton("aemap.cancel", rect(box.x + box.w - 104, by, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and choice.len == 0):
    choice = "cancel"
  ui.sk.popLayer()
  ui.captured = true
  if choice.len == 0:
    discard ui.tabNavigate(firstStop)
    return
  a.aeMapOpen = false
  ui.focusId = ""
  ui.navId = ""
  if choice == "ok":
    let level = levels[a.aeMapPick]
    let app = a
    a.whenSaved(proc() =
      app.closeProject()
      app.importLevel(level, name))

# --- ambient sound editor ------------------------------------------------------------------

proc soundCatalog(a: App): Catalog =
  if a.catalog == nil: a.catalog = newCatalog()
  if a.proj != nil: a.catalog.refresh(a.cfg.gameData, a.proj.dir)
  a.catalog

proc freeAmbientName(a: App, source: string): string =
  ## A name for a copy of source that no sound has yet: source_2, source_3...
  var base = ""
  for ch in source.strip:
    if ch in {'a'..'z', 'A'..'Z', '0'..'9', '_'}: base.add ch
  if base.toLowerAscii.startsWith(RecordingPrefix): base = base[RecordingPrefix.len .. ^1]
  if base.len == 0: base = "ambient"
  let taken = a.soundCatalog.soundNamesTaken
  for n in 2 .. 999:
    let suffix = "_" & $n
    let name = base[0 ..< min(base.len, MaxAmbientName - suffix.len)] & suffix
    if nameProblem(name, taken).len == 0: return name
  base

proc openAmbientEditor(a: App, amb: CustomAmbient, original: string, pick: proc(v: string)) =
  a.ui.focusId = ""
  a.drop.id = ""
  var t = atDetail
  for k in AmbTrack:
    if amb.tracks[k].perms.len > 0:
      t = k
      break
  a.ambientEdit = AmbientEdit(amb: amb, original: original, track: t, pick: pick)

proc duplicateAmbient(a: App, source: string, pick: proc(v: string) = nil) =
  ## Opens the editor on a copy of source, under a free name.
  if a.proj == nil: return
  a.withSounds("sounds", proc() =
    if a.proj == nil: return
    try:
      var amb = cachedAmbient(source)
      amb.name = a.freeAmbientName(source)
      a.openAmbientEditor(amb, "", pick)
    except CatchableError as e: a.say(e.msg, true))

proc editAmbient(a: App, name: string) =
  if a.proj == nil: return
  for found in loadAmbients(a.proj.ambientsPath):
    if found.name.toLowerAscii == name.toLowerAscii:
      let amb = found
      a.withSounds("sounds", proc() = a.openAmbientEditor(amb, amb.name, nil))
      return
  a.say("This level has no ambient called " & name, true)

proc ambientUsers(a: App, name: string): int =
  ## Objects with a field set to the ambient (Sound objects, lights, neutrals...).
  let low = name.toLowerAscii
  for o in a.objects:
    for f in o.fields:
      if f.attr.len == 0 and f.value.strip.toLowerAscii == low:
        inc result
        break

const TrackHelp: array[AmbTrack, string] = [
  "Plays once when the sound starts, before the base tracks.",
  "Loops while the sound plays, one random sound after another (once, with Play once).",
  "A second loop on top of base track 1.",
  "One random sound every Gap seconds (from each one's start), up to Spread units around the sound.",
  "Plays once when the sound stops."]

proc drawAmbientEditor*(a: App) =
  ## File > Ambient sounds, Edit ambient, or Duplicate as new ambient on a
  ## sound list: an ambient of this level and its sound groups (ambients.nim). Save writes the
  ## project's ambients.json; Build defines them in the level.
  let e = a.ambientEdit
  if e == nil: return
  if a.proj == nil:
    a.ambientEdit = nil
    return
  const
    (BoxW, Pad) = (900'f32, 16'f32)
    FieldH = 26'f32
  let ui = a.ui
  let app = a
  let firstStop = ui.tabStops.len
  let editing = ui.focusId.len > 0   # Esc ends that edit, not the dialog.
  let innerW = BoxW - Pad * 2
  let boxH = min(ui.size.y - 16, 720'f32)
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - BoxW) / 2), max(0'f32, floor((ui.size.y - boxH) / 2)), BoxW, boxH)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  let isNew = e.original.len == 0
  ui.text(if isNew: "New ambient sound" else: "Ambient sound " & e.original,
          vec2(box.x + Pad, box.y + 12), colText, FontTitle)
  let x = box.x + Pad
  var y = box.y + 50
  var changed = false
  proc label(s: string, r: Rect, tip = "") =
    ui.textIn(ui.ellipsize(s, r.w, FontSmall), r, colTextDim, FontSmall)
    if tip.len > 0: ui.tip(r, tip)
  # Name.
  label("Name", rect(x, y, 110, FieldH))
  let nr = rect(x + 110, y, 280, FieldH)
  if isNew:
    if ui.textField("amb.name", nr, e.amb.name).len > 0: e.error = ""
  else:
    ui.rect(nr, colPanel)
    ui.border(nr, colBorder)
    ui.textIn(e.amb.name, rect(nr.x + 8, nr.y, nr.w - 16, nr.h), colTextDim)
    ui.tip(nr, "Objects use it by this name. Duplicate it to make a renamed copy.")
  if e.amb.source.len > 0:
    ui.textIn(ui.ellipsize("Copied from " & e.amb.source, innerW - 410, FontSmall),
              rect(x + 410, y, innerW - 410, FieldH), colTextDim, FontSmall)
  y += 38
  # Settings: three columns of a label and one or two numbers.
  let colW = (innerW - 2 * 20) / 3
  proc numPair(col, row: int, name, tip: string, v: var (float, float), step, lo, hi: float, dec = 2) =
    let cx = x + col.float32 * (colW + 20)
    let cy = y + row.float32 * 32
    let lw = colW * 0.48
    label(name, rect(cx, cy, lw, FieldH), tip)
    let fw = (colW - lw - 4) / 2
    var a0 = v[0]
    var a1 = v[1]
    if ui.numberField("amb." & name & ".0", rect(cx + lw, cy, fw, FieldH), a0, step, lo, hi, dec):
      v[0] = a0
      if v[1] < v[0]: v[1] = v[0]
      changed = true
    if ui.numberField("amb." & name & ".1", rect(cx + lw + fw + 4, cy, fw, FieldH), a1, step, lo, hi, dec):
      v[1] = a1
      if v[0] > v[1]: v[0] = v[1]
      changed = true
  proc num1(col, row: int, name, tip: string, v: var float, step, lo, hi: float, dec = 2) =
    let cx = x + col.float32 * (colW + 20)
    let cy = y + row.float32 * 32
    let lw = colW * 0.48
    label(name, rect(cx, cy, lw, FieldH), tip)
    if ui.numberField("amb." & name, rect(cx + lw, cy, colW - lw, FieldH), v, step, lo, hi, dec): changed = true
  numPair(0, 0, "Gap (s)", "Seconds from one detail sound's start to the next: a random time between these two.",
          e.amb.gap, 0.05, 0, 600)
  num1(0, 1, "Spread", "Detail sounds play at a random place up to this far (x and z) from the sound.",
       e.amb.sphere, 1, 0, 10000, 1)
  numPair(1, 0, "Distance", "Full volume up to the first, silent past the second (when no Sound object " &
          "gives its own radii, as with BSL's sound_ambient_start).", e.amb.dist, 1, 0, 100000, 1)
  var tres = e.amb.treshold.float
  num1(1, 1, "Max at once", "At most this many of it play at the same time; more Sound objects of it wait.",
       tres, 1, 1, 32, 0)
  e.amb.treshold = int(tres)
  num1(2, 0, "Min occlusion", "Walls between it and the listener turn it down to no less than this (0..1).",
       e.amb.minOcclusion, 0.05, 0, 1)
  let prioR = rect(x + 2 * (colW + 20) + colW * 0.48, y + 32, colW - colW * 0.48, FieldH)
  label("Priority", rect(x + 2 * (colW + 20), y + 32, colW * 0.48, FieldH),
        "When every channel is busy, a sound of higher priority takes one from a lower one.")
  if a.openDropdown == "amb.prio":
    ui.popupRect = rect(prioR.x, prioR.y + FieldH, prioR.w, Priorities.len.float32 * 24 + 12)
  y += 64
  if ui.checkbox("amb.once", vec2(x, y + 4), "Play once", e.amb.playOnce): changed = true
  ui.tip(rect(x, y, 120, FieldH), "The base tracks play one sound each, then it ends (a Sound object starts it again).")
  if ui.checkbox("amb.pan", vec2(x + 160, y + 4), "Can pan", e.amb.canPan): changed = true
  ui.tip(rect(x + 160, y, 120, FieldH), "A Sound sphere of it is heard from its side (the far ear turned down).")
  if ui.checkbox("amb.interrupt", vec2(x + 320, y + 4), "Cut tracks on stop", e.amb.interrupt): changed = true
  ui.tip(rect(x + 320, y, 180, FieldH), "Stopping it cuts its sounds off at once, instead of letting them end.")
  y += 40
  # Tracks.
  let tabW = (innerW - 4 * 6) / 5
  for t in AmbTrack:
    let n = e.amb.tracks[t].perms.len
    let tr = rect(x + t.ord.float32 * (tabW + 6), y, tabW, 28)
    if ui.textButton("amb.track." & $t.ord, tr, $t & (if n > 0: " (" & $n & ")" else: ""), primary = t == e.track):
      e.track = t
  y += 36
  let t = e.track
  ui.textIn(ui.ellipsize(TrackHelp[t], innerW, FontSmall), rect(x, y, innerW, 20), colTextDim, FontSmall)
  y += 26
  block:
    var g = addr e.amb.tracks[t]
    label("Group volume", rect(x, y, 100, FieldH), "Every sound of this track, times its own volume.")
    if ui.numberField("amb.gvol." & $t.ord, rect(x + 100, y, 80, FieldH), g[].vol, 0.05, 0, 1, 2): changed = true
    label("Group pitch", rect(x + 200, y, 90, FieldH), "Every sound of this track, times its own pitch " &
          "(speed and pitch together: 2 is an octave up).")
    if ui.numberField("amb.gpitch." & $t.ord, rect(x + 290, y, 80, FieldH), g[].pitch, 0.05, 0.25, 4, 2): changed = true
    if ui.checkbox("amb.norepeat." & $t.ord, vec2(x + 400, y + 4), "No repeats", g[].noRepeat): changed = true
    ui.tip(rect(x + 400, y, 140, FieldH), "Never the same sound twice in a row.")
  y += 36
  # Its sounds: a table.
  const (PlayW, NumW, DelW) = (26'f32, 74'f32, 26'f32)
  let nameW = innerW - 12 - PlayW - DelW - 5 * (NumW + 4) - 8
  var colX: array[5, float32]
  for i in 0 .. 4: colX[i] = x + PlayW + 4 + nameW + 4 + i.float32 * (NumW + 4)
  let heads = ["Weight", "Volume min", "Volume max", "Pitch min", "Pitch max"]
  let headTips = ["How often it's picked against the others: 20 is twice as often as 10.",
                  "Each play picks a volume between min and max.", "Each play picks a volume between min and max.",
                  "Each play picks a pitch between min and max (speed and pitch together).",
                  "Each play picks a pitch between min and max (speed and pitch together)."]
  label("Sound", rect(x + PlayW + 4, y, nameW, 20))
  for i in 0 .. 4: label(heads[i], rect(colX[i], y, NumW, 20), headTips[i])
  y += 22
  let by = box.y + box.h - 46
  let addY = by - 44
  let area = rect(box.x, y, BoxW, max(40'f32, addY - y - 6))
  var remove = -1
  a.scrolledRows("amb.rows", area, e.scroll, proc(y0: float32): float32 =
    var ry = y0
    let perms = addr e.amb.tracks[t].perms
    if perms[].len == 0:
      ui.textIn("No sounds: add recordings below.", rect(x, ry, innerW, FieldH), colTextDisabled, FontSmall)
      ry += 30
    for i in 0 ..< perms[].len:
      let p = addr perms[][i]
      let id = "amb.p." & $t.ord & "." & $i
      let rec = recordingValue(p.sound.soundBase, p.pitch[0])
      let on = soundPlaying(rec)
      if ui.iconButton(id & ".play", rect(x, ry, PlayW, FieldH), if on: "stop16" else: "play16",
                       if on: "Stop" else: "Listen to it (at Pitch min)", focusable = false):
        app.previewClassSound(rec, true)
      ui.textIn(ui.ellipsize(p.sound.soundBase, nameW), rect(x + PlayW + 8, ry, nameW - 4, FieldH), colText)
      var w = p.weight.float
      if ui.numberField(id & ".w", rect(colX[0], ry, NumW, FieldH), w, 1, 0, 1000, 0):
        p.weight = int(w)
        changed = true
      var v0 = p.vol[0]
      var v1 = p.vol[1]
      var p0 = p.pitch[0]
      var p1 = p.pitch[1]
      if ui.numberField(id & ".v0", rect(colX[1], ry, NumW, FieldH), v0, 0.05, 0, 1, 2):
        p.vol = (v0, max(v0, p.vol[1])); changed = true
      if ui.numberField(id & ".v1", rect(colX[2], ry, NumW, FieldH), v1, 0.05, 0, 1, 2):
        p.vol = (min(v1, p.vol[0]), v1); changed = true
      if ui.numberField(id & ".p0", rect(colX[3], ry, NumW, FieldH), p0, 0.05, 0.25, 4, 2):
        p.pitch = (p0, max(p0, p.pitch[1])); changed = true
      if ui.numberField(id & ".p1", rect(colX[4], ry, NumW, FieldH), p1, 0.05, 0.25, 4, 2):
        p.pitch = (min(p1, p.pitch[0]), p1); changed = true
      if ui.iconButton(id & ".del", rect(colX[4] + NumW + 8, ry, DelW, FieldH), "close16",
                       "Remove it from this track", focusable = false):
        remove = i
      ry += 30
    ry)
  if remove >= 0:
    e.amb.tracks[t].perms.delete remove
    changed = true
  # Add a recording.
  let addId = "amb.add"
  let addRect = rect(x, addY, innerW - 100, 28)
  let cat = a.soundCatalog
  proc addSound(v: string) =
    let name = v.strip.toLowerAscii
    var known = false
    for c in cat.recordingChoices:
      if c.value == name: known = true
    if not known:
      e.error = "There is no recording called " & v.strip
      return
    var p = NewPerm
    p.sound = name & ".aif"
    e.amb.tracks[e.track].perms.add p
    e.addText = ""
    e.error = ""
    e.scroll = 1e9   # To the new row.
  if ui.focusId == addId:
    if a.drop.id != addId: a.openDrop(addId, cat.recordingChoices, e.addText)
    a.drop.soundField = true
    a.drop.impulse = true
    a.dropShown(addRect, addRect.x, e.addText, addSound)
  let ev = ui.textField(addId, addRect, e.addText, "Add a recording to " & $t & ": type to search")
  if eeCommitted in ev and e.addText.strip.len > 0 and
     (ui.window.buttonPressed[KeyEnter] or ui.window.buttonPressed[NumpadEnter]):
    addSound(e.addText)
  if ui.textButton("amb.addbtn", rect(x + innerW - 92, addY, 92, 28), "Add") and e.addText.strip.len > 0:
    addSound(e.addText)
  # Buttons.
  if e.error.len > 0:
    ui.text(ui.ellipsize(e.error, innerW - 420, FontSmall), vec2(x, by + 8), colError, FontSmall)
  var choice = ""
  let listening = soundPlaying(DraftAmbient)
  if ui.textButton("amb.listen", rect(box.x + box.w - 392, by, 88, 30), if listening: "Stop" else: "Listen"):
    if listening: stopSound()
    elif not e.amb.playable: e.error = "Add a recording to one of the tracks first"
    else:
      setDraftAmbient(e.amb)
      app.withSounds("sound", proc() =
        try: playSound(DraftAmbient, 1, 1)
        except CatchableError as err: app.say(err.msg, true))
  if not isNew:
    let users = if e.confirmDelete: a.ambientUsers(e.amb.name) else: 0
    let delLabel = if e.confirmDelete: "Really delete" else: "Delete"
    if ui.textButton("amb.delete", rect(box.x + box.w - 296, by, 88, 30), delLabel):
      if e.confirmDelete: choice = "delete"
      else: e.confirmDelete = true
    if e.confirmDelete:
      e.error = if users == 1: "An object still uses " & e.amb.name & ": it would play nothing"
                elif users > 1: $users & " objects still use " & e.amb.name & ": they'd play nothing"
                else: "Click again to delete " & e.amb.name
  if ui.textButton("amb.save", rect(box.x + box.w - 200, by, 88, 30), "Save", primary = true): choice = "save"
  if ui.textButton("amb.cancel", rect(box.x + box.w - 104, by, 88, 30), "Cancel") or
     (ui.window.buttonPressed[KeyEscape] and a.openDropdown.len == 0 and not editing and
      choice.len == 0): choice = "cancel"
  # Last: its list goes over what's below.
  let picked = a.dropdown("amb.prio", prioR, e.amb.priority, @Priorities)
  if picked >= 0:
    e.amb.priority = Priorities[picked]
    changed = true
  ui.sk.popLayer()
  a.drawFieldDrop()   # The Add field's list, over the dialog.
  ui.captured = true
  if changed:
    e.confirmDelete = false
    if not e.error.startsWith("There is no"): e.error = ""
    if soundPlaying(DraftAmbient): setDraftAmbient(e.amb)   # Heard from the next play.
  case choice
  of "save":
    if isNew:
      let problem = nameProblem(e.amb.name.strip, cat.soundNamesTaken)
      if problem.len > 0:
        e.error = problem
        return
      e.amb.name = e.amb.name.strip
    if not e.amb.playable:
      e.error = "Add a recording to one of the tracks first"
      return
    var ambs = loadAmbients(a.proj.ambientsPath)
    var found = false
    for x in ambs.mitems:
      if x.name.toLowerAscii == e.original.toLowerAscii and not isNew:
        x = e.amb
        found = true
    if not found: ambs.add e.amb
    try: saveAmbients(a.proj.ambientsPath, ambs)
    except CatchableError as err:
      e.error = "Can't save: " & err.msg
      return
    setProjectAmbients(ambs)
    a.catalog.forgetProject()
    if soundPlaying(DraftAmbient): stopSound()
    a.ambientEdit = nil
    ui.focusId = ""
    if isNew and e.pick != nil: e.pick(e.amb.name)
    a.say (if isNew: "Added the ambient " else: "Saved the ambient ") & e.amb.name &
          " (Build puts it in the level; it needs Arklite in the game)"
  of "delete":
    var ambs = loadAmbients(a.proj.ambientsPath)
    ambs.keepItIf(it.name.toLowerAscii != e.original.toLowerAscii)
    try: saveAmbients(a.proj.ambientsPath, ambs)
    except CatchableError as err:
      e.error = "Can't save: " & err.msg
      return
    setProjectAmbients(ambs)
    a.catalog.forgetProject()
    if soundPlaying(DraftAmbient) or soundPlaying(e.original): stopSound()
    a.ambientEdit = nil
    ui.focusId = ""
    a.say "Deleted the ambient " & e.original
  of "cancel":
    if soundPlaying(DraftAmbient): stopSound()
    a.ambientEdit = nil
    ui.focusId = ""
  else: discard ui.tabNavigate(firstStop)

proc drawSavePrompt*(a: App) =
  ## Unsaved changes: Yes saves then continues, No continues without saving,
  ## Cancel (or Esc) stays put.
  if a.savePrompt == nil: return
  let ui = a.ui
  let firstStop = ui.tabStops.len
  ui.sk.pushLayer(PopupsLayer)
  ui.rect(rect(0, 0, ui.size.x, ui.size.y), colScrim)
  let box = rect(floor((ui.size.x - 440) / 2), floor((ui.size.y - 150) / 2), 440, 150)
  ui.rect(box, colPopup)
  ui.border(box, colBorder)
  ui.text("Unsaved changes", vec2(box.x + 16, box.y + 12), colText, FontTitle)
  let name = if a.proj != nil: a.proj.title else: "the project"
  ui.text("Save changes to " & name & " first?", vec2(box.x + 16, box.y + 54), colTextDim)
  let by = box.y + box.h - 46
  var choice = ""
  if ui.textButton("saveprompt.yes", rect(box.x + box.w - 296, by, 88, 30), "Yes", primary = true): choice = "yes"
  if ui.textButton("saveprompt.no", rect(box.x + box.w - 200, by, 88, 30), "No"): choice = "no"
  if ui.textButton("saveprompt.cancel", rect(box.x + box.w - 104, by, 88, 30), "Cancel") or
     ui.window.buttonPressed[KeyEscape]: choice = "cancel"
  ui.sk.popLayer()
  ui.captured = true
  if choice.len == 0: discard ui.tabNavigate(firstStop)  # Tab stays in the dialog.
  if choice.len > 0:
    let action = a.savePrompt
    a.savePrompt = nil
    if choice == "yes": a.saveProject()
    if choice != "cancel": action()

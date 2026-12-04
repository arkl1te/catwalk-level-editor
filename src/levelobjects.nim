## Level objects (the BINACJBO*.xml files OniSplit extracts). Each object keeps
## its original XML element, so fields the editor doesn't know about survive a
## save unchanged; position and rotation are mirrored into typed fields.

import std/[xmlparser, xmltree, strutils, os, tables, algorithm, strformat, strtabs]
import vmath

type
  ObjectFile* = ref object
    path*: string
    root*: XmlNode
    list*: XmlNode          ## The <Objects> element.
    dirty*: bool

  LevelObject* = ref object
    tag*: string            ## CHAR, FURN, FLAG, ...
    id*: int
    node*: XmlNode
    file*: ObjectFile
    pos*: Vec3
    rot*: Vec3              ## Degrees, as in the XML.
    scale*: Vec3            ## Furniture: ScaleField (1 1 1 when missing).
    hidden*: bool
    shown*: bool            ## Shown on its own although its Map layer is hidden (TrenchBroom's
                            ## VisibilityState::Shown); hiding the layer again drops it.
    locked*: bool           ## Locked on the Map panel: the views can't select it.
    coll*: int32            ## The Map panel collection it's in (App.colls id), 0 = none.
    selected*: bool

  ObjectField* = object
    path*: string           ## e.g. "OSD/Scripts/Spawn"
    value*: string
    attr*: string           ## Non-empty for an attribute value.
    label*: string          ## What to call it, when its path doesn't say.

const
  ParticleTag* = "Particle"  ## An open particle class (classes.nim).
  BOM = "\xEF\xBB\xBF"

  RespawnField* = "RespawnTime"
    ## Catwalk's own element on weapons and power-ups (not OniSplit's): seconds until a taken
    ## item comes back in a multiplayer map. Build strips it and lists it in level.ini
    ## [respawn] for Arklite; empty means Arklite's default.
  RespawnTags* = ["WEAP", "PWRU"]

  MessageField* = "ActivationMessage"
    ## Catwalk's own element on consoles: text the game shows (a console text page, like the
    ## original data consoles) when the player uses the console, one page line per line.
    ## Build strips it, packs the page as TxtC<consoleMessageName> and adds a Script event
    ## running consoleMessageName from a generated BSL file.

  ScaleField* = "Scale"
    ## Catwalk's own element on furniture: its size along its own X, Y and Z ("1 1 1" or
    ## missing: as made). Oni has no furniture scale (OBJiFurniture_UpdatePosition builds
    ## the matrix from position and rotation only), but furniture is nothing but the level
    ## geometry it owns, and that is scaled in place (setScale). Build strips the element.
  ScaleTags* = ["FURN"]
  MinScale* = 0.0001'f32   ## Models made in millimetres need 0.001.
  MaxScale* = 100'f32

  EditorFields = [RespawnField, MessageField, ScaleField]

  TypeNames* = {
    "CHAR": "Character", "CONS": "Console", "DOOR": "Door", "FLAG": "Flag",
    "DECAL": "Decal", "FURN": "Furniture", "LITE": "Point light", "NEUT": "Neutral", "PART": "Particle", "PATR": "Patrol path",
    "PWRU": "Power-up", "SNDG": "Sound", "SPOT": "Spot light", "SUNL": "Directional light", "TRGV": "Trigger volume", "TRIG": "Trigger",
    "TURR": "Turret", "WEAP": "Weapon"}.toTable

proc typeName*(tag: string): string = TypeNames.getOrDefault(tag, tag)

proc xpath*(n: XmlNode, path: string): XmlNode =
  ## Follows a "A/B/C" element path; nil when missing. "Tag[2]" picks the
  ## third of several same-named siblings.
  result = n
  for part in path.split('/'):
    if result == nil: return nil
    var tag = part
    var want = 0
    let b = part.find('[')
    if b > 0 and part.endsWith("]"):
      tag = part[0 ..< b]
      try: want = parseInt(part[b + 1 .. ^2])
      except ValueError: return nil
    var found: XmlNode = nil
    var seen = 0
    for c in result:
      if c.kind == xnElement and c.tag == tag:
        if seen == want:
          found = c
          break
        inc seen
    result = found

proc setAttr*(n: XmlNode, key, value: string) =
  var a = n.attrs
  if a == nil: a = newStringTable(modeCaseSensitive)
  a[key] = value
  n.attrs = a

proc str*(n: XmlNode): string =
  if n == nil: "" else: n.innerText

proc setText*(n: XmlNode, value: string) =
  if n == nil: return
  var i = n.len - 1
  while i >= 0:
    if n[i].kind in {xnText, xnCData}: n.delete(i)
    dec i
  if value.len > 0: n.insert(newText(value), 0)

proc parseVec3*(s: string): Vec3 =
  let f = s.splitWhitespace
  if f.len >= 3:
    try: result = vec3(parseFloat(f[0]), parseFloat(f[1]), parseFloat(f[2]))
    except ValueError: discard

proc fmtFloat*(f: float32): string =
  result = formatFloat(f.float64, ffDecimal, 4)
  result.trimZeros()
  if result == "-0": result = "0"

proc fmtVec3*(v: Vec3): string = &"{fmtFloat(v.x)} {fmtFloat(v.y)} {fmtFloat(v.z)}"

proc fmtScale(v: Vec3): string =
  ## ScaleField's value: six places, so a scale down to MinScale keeps its
  ## digits and matches the geometry it scaled after a reload.
  proc f(x: float32): string =
    result = formatFloat(x.float64, ffDecimal, 6)
    result.trimZeros()
  &"{f(v.x)} {f(v.y)} {f(v.z)}"

proc parseScale*(s: string): Vec3 =
  ## ScaleField's value; 1 for a missing or unusable component.
  let f = s.splitWhitespace
  for i in 0 .. 2:
    result[i] = 1
    if i < f.len:
      try:
        let v = parseFloat(f[i])
        if v > 0: result[i] = clamp(v.float32, MinScale, MaxScale)
      except ValueError: discard

proc syncFromNode*(o: LevelObject) =
  o.pos = parseVec3(o.node.xpath("Header/Position").str)
  o.rot = parseVec3(o.node.xpath("Header/Rotation").str)
  o.scale = parseScale(o.node.xpath(ScaleField).str)
  try: o.id = parseInt(o.node.attr("Id"))
  except ValueError: o.id = 0

proc removeChild(n: XmlNode, tag: string)

proc syncToNode*(o: LevelObject) =
  o.node.xpath("Header/Position").setText(fmtVec3(o.pos))
  o.node.xpath("Header/Rotation").setText(fmtVec3(o.rot))
  if o.tag in ScaleTags:
    # Missing at 1 1 1, so unscaled furniture stays as OniSplit wrote it.
    let e = o.node.xpath(ScaleField)
    if o.scale == vec3(1, 1, 1):
      if e != nil: o.node.removeChild(ScaleField)
    elif e != nil: e.setText(fmtScale(o.scale))
    else:
      let n = newElement(ScaleField)
      n.add newText(fmtScale(o.scale))
      o.node.add n
  o.file.dirty = true

# --- decals ---------------------------------------------------------------------------------
# A decal is a Particle object whose class has Appearance/DisplayType Decal (44
# of level 0's 921 classes, all named d_*). The game projects it onto the wall
# behind it (EPrNewDecal: a ray along the object's -Y, EPcDecal_FindWallDistance
# long), centered where the ray hits, upright along the object's +Z, reaching
# Scale * DecalScale.x to each side and YScale * DecalScale.y up and down
# (P3rCreateDecal). Catwalk keeps decals in their own layer.

const
  DecalLayer* = "DECAL"
    ## Not an object type: the layer of Particle objects whose class is a decal.
  DecalReach* = 10'f32
    ## How far behind a decal the game looks for its wall (EPcDecal_FindWallDistance).

type DecalInfo* = object
  decal*: bool
  scale*: Vec2        ## The class's Scale and YScale (1 where they aren't plain numbers).
  texture*: string    ## Its TexGeom.

var decalDirs*: tuple[own, cache: string]
  ## Where particle classes are read from: the open project's classes/
  ## (BINA3RAP<name>.xml) first, then level 0's in the particle cache (<name>.xml).
var decalInfos: Table[string, DecalInfo]

proc forgetDecalClasses*() =
  ## Reads the classes again on next use (a class file changed).
  decalInfos.clear()

proc tagText(s, tag: string, start = 0): string =
  let open = "<" & tag & ">"
  let a = s.find(open, start)
  if a < 0: return ""
  let b = s.find("</" & tag & ">", a)
  if b < 0: "" else: s[a + open.len ..< b].strip

proc decalInfo*(cls: string): DecalInfo =
  let key = cls.strip.toLowerAscii
  if key.len == 0: return
  if key in decalInfos: return decalInfos[key]
  var text = ""
  for f in [(if decalDirs.own.len > 0: decalDirs.own / "BINA3RAP" & key & ".xml" else: ""),
            (if decalDirs.cache.len > 0: decalDirs.cache / key & ".xml" else: "")]:
    if f.len > 0 and fileExists(f):
      try: text = readFile(f)
      except IOError: discard
      if text.len > 0: break
  if text.len == 0:
    # Level 0's classes aren't extracted yet: the game names every decal d_*.
    return DecalInfo(decal: key.startsWith("d_"), scale: vec2(1, 1))
  let app = max(0, text.find("<Appearance>"))
  result.decal = tagText(text, "DisplayType", app) == "Decal"
  result.texture = tagText(text, "TexGeom", app)
  proc attr(v, name: string): float32 =
    let i = v.find(name & "=\"")
    if i < 0: raise newException(ValueError, "no " & name)
    let a = i + name.len + 2
    parseFloat(v[a ..< v.find('"', a)]).float32
  proc num(tag: string): float32 =
    # A random range or bell curve: the largest the decal is drawn (the frame
    # holds it whatever the game rolls; 2 deviations for a bell curve).
    let v = tagText(text, tag, app)
    try:
      if v.startsWith("<Random"): attr(v, "Max")
      elif v.startsWith("<BellCurve"): attr(v, "Mean") + 2 * abs(attr(v, "StdDev"))
      else: parseFloat(v).float32
    except ValueError: 1'f32
  result.scale.x = num("Scale")
  result.scale.y = if tagText(text, "UseSeparateYScale", app) == "true": num("YScale") else: result.scale.x
  decalInfos[key] = result

proc isDecal*(o: LevelObject): bool =
  o.tag == "PART" and o.node != nil and decalInfo(o.node.xpath("OSD/Class").str).decal

proc layer*(o: LevelObject): string =
  ## The Map layer o is in: its type, or the decals' own.
  if o.isDecal: DecalLayer else: o.tag

proc decalScale*(o: LevelObject): Vec2 =
  ## Half the decal's width and height on its wall.
  var ds = vec2(1, 1)
  let s = strutils.splitWhitespace(o.node.xpath("OSD/DecalScale").str)
  if s.len == 2:
    try: ds = vec2(parseFloat(s[0]), parseFloat(s[1]))
    except ValueError: discard
  let c = decalInfo(o.node.xpath("OSD/Class").str).scale
  vec2(abs(c.x * ds.x), abs(c.y * ds.y))

proc label*(o: LevelObject): string =
  ## Short name shown in the outliner and viewports.
  for path in ["OSD/Name", "OSD/Class", "OSD/Tag"]:
    let t = o.node.xpath(path).str.strip
    if t.len > 0: return t
  case o.tag
  of "FLAG": "flag " & o.node.xpath("OSD/FlagId").str
  else: typeName(o.tag) & " " & $o.id

proc isSpawnPoint*(o: LevelObject): bool =
  ## A player placement (a character with the IsPlayer flag): where Konoko can start. With two
  ## or more, Arklite starts her at one picked at random (a multiplayer map).
  o.tag == "CHAR" and "IsPlayer" in o.node.xpath("OSD/Flags").str.splitWhitespace

proc readXmlFile*(path: string): XmlNode =
  ## An OniSplit XML file (it starts with a byte order mark).
  var data = readFile(path)
  if data.startsWith(BOM): data = data[BOM.len .. ^1]
  parseXml(data)

proc loadObjectFile*(path: string): (ObjectFile, seq[LevelObject]) =
  let root = readXmlFile(path)
  let f = ObjectFile(path: path, root: root, list: root.xpath("Objects"))
  var objs: seq[LevelObject]
  if f.list != nil:
    for n in f.list:
      if n.kind != xnElement: continue
      let o = LevelObject(tag: n.tag, node: n, file: f)
      o.syncFromNode()
      objs.add o
  (f, objs)

proc saveTo*(f: ObjectFile, path: string) =
  ## Writes the file to path in the same shape OniSplit reads; dirty is unchanged.
  createDir(path.parentDir)
  writeFile(path, xmlHeader & $f.root & "\n")

proc save*(f: ObjectFile) =
  f.saveTo(f.path)
  f.dirty = false

proc loadObjects*(dir: string): (seq[ObjectFile], seq[LevelObject]) =
  var paths: seq[string]
  for p in walkFiles(dir / "*.xml"): paths.add p
  paths.sort
  for p in paths:
    let (f, objs) = loadObjectFile(p)
    result[0].add f
    result[1].add objs

proc fields*(o: LevelObject): seq[ObjectField] =
  ## Every editable leaf under the object's OSD, depth-first. For a character
  ## class (tag ONCC, classes.nim) every leaf of the class but its links to
  ## the parts packed with it ("#3"). For a particle class (ParticleTag) every
  ## value: an action or a rate with no value isn't a field, and a variable is
  ## called by its name, which stays (the class's values refer to it).
  let isParticle = o.tag == ParticleTag
  let isClass = o.tag == "ONCC" or isParticle
  proc walk(n: XmlNode, prefix: string, acc: var seq[ObjectField], named = "") =
    var total, seen: CountTable[string]
    for c in n:
      if c.kind == xnElement: total.inc c.tag
    for c in n:
      if c.kind != xnElement: continue
      var name = c.tag
      if total[c.tag] > 1:
        name.add "[" & $seen[c.tag] & "]"
        seen.inc c.tag
      let path = if prefix.len > 0: prefix & "/" & name else: name
      let own = if isParticle: c.attr("Name") else: ""
      if c.attrsLen > 0:
        for k, v in c.attrs.pairs:
          if isParticle and k == "Name": continue
          acc.add ObjectField(path: path, value: v, attr: k, label: if named.len > 0: named & " " & k else: "")
      var hasChild = false
      for g in c:
        if g.kind == xnElement: hasChild = true
      if hasChild: walk(c, path, acc, own)
      elif isParticle:
        let v = c.innerText
        if v.strip.len > 0 or c.attrsLen == 0 and (path.split('/')[0] in ["Options", "Appearance", "Attractor", "Events"] or c.tag == "LinkTo"):
          acc.add ObjectField(path: path, value: v, label: own)
      elif c.attrsLen == 0:
        let v = c.innerText
        if not (isClass and v.startsWith("#")): acc.add ObjectField(path: path, value: v)
  if isClass:
    walk(o.node, "", result)
    return
  let osd = o.node.xpath("OSD")
  if osd != nil: walk(osd, "OSD", result)
  let flags = o.node.xpath("Header/Flags")
  if flags != nil: result.insert(ObjectField(path: "Header/Flags", value: flags.str), 0)
  if o.tag in RespawnTags:
    result.add ObjectField(path: RespawnField, value: o.node.xpath(RespawnField).str.strip)
  if o.tag == "CONS":
    result.add ObjectField(path: MessageField, value: o.node.xpath(MessageField).str.strip)

proc removeChild(n: XmlNode, tag: string) =
  for i in countdown(n.len - 1, 0):
    if n[i].kind == xnElement and n[i].tag == tag: n.delete(i)

proc setField*(o: LevelObject, f: ObjectField, value: string) =
  ## Sets a field by path. Repeated element names resolve to the first match.
  if f.path in EditorFields and f.attr.len == 0:
    # Missing until set; cleared, it goes away (Arklite's default, no message).
    o.node.removeChild(f.path)
    if value.strip.len > 0:
      let e = newElement(f.path)
      e.add newText(value.strip)
      o.node.add e
    o.file.dirty = true
    return
  let n = o.node.xpath(f.path)
  if n == nil: return
  if f.attr.len > 0:
    n.setAttr(f.attr, value)
  else:
    n.setText(value)
  o.file.dirty = true

proc setFlagElements*(o: LevelObject, group: string, known, names: openArray[string]) =
  ## Of the elements in known under group (a particle class's flags), only names are on.
  let n = o.node.xpath(group)
  if n == nil: return
  for t in known: n.removeChild(t)
  for t in names:
    let e = newElement(t)
    e.add newText("true")
    n.add e
  o.file.dirty = true

proc snapshot*(o: LevelObject): string = $o.node

proc stripEditorFields*(f: ObjectFile): bool =
  ## Removes Catwalk's own elements, which OniSplit doesn't read; true if there were any.
  if f.list == nil: return
  for n in f.list:
    if n.kind != xnElement: continue
    for tag in EditorFields:
      if n.xpath(tag) != nil:
        n.removeChild(tag)
        result = true

proc hasEditorFields*(xml: string): bool =
  ## Whether an object list's text has any of Catwalk's own elements.
  for tag in EditorFields:
    if ("<" & tag & ">") in xml: return true

proc consoleMessage*(o: LevelObject): string =
  ## The text a console shows when used (MessageField); "" for none.
  if o.tag == "CONS": o.node.xpath(MessageField).str.strip else: ""

proc consoleMessageName*(o: LevelObject): string =
  ## The BSL function and TxtC page (without the tag) of a console's message.
  "cw_message_" & $o.id

const
  AmbientLightTags* = ["LITE", "SPOT"]
    ## Lights whose OSD/Animation/Sound can be an ambient (SoundKind Ambient) instead of
    ## an impact: a loop at the light, which Build places as a Sound sphere. A flickering
    ## light's plays only while the flicker fails (Arklite gates the sphere by its id in
    ## vertexlight.bin). A directional light has no place, so its sound is always an impact.
  LightSoundKinds* = ["Impact", "Ambient"]

proc lightSoundAmbient*(tag: string, node: XmlNode): bool =
  ## Whether a light (its object element) plays its Sound as a looping ambient.
  tag in AmbientLightTags and
    node.xpath("OSD/Animation/SoundKind").str.strip.toLowerAscii == "ambient"

proc lightSoundAmbient*(o: LevelObject): bool = lightSoundAmbient(o.tag, o.node)

proc lightAmbientSound*(light: XmlNode, id: int): XmlNode =
  ## The Sound object (SNDG sphere) that plays a point or spot light's ambient, or nil
  ## when it has none (an impact, no sound, or the light is off). SoundMinRadius and
  ## SoundMaxRadius are world units, like the light's Radius; Oni's sphere counts thirds
  ## of a unit (heard to 3x MaxRadius), so they're divided by 3. SoundVolume goes in the
  ## Sound object's Pitch, which Oni reads as its volume.
  if not lightSoundAmbient(light.tag, light): return
  let an = light.xpath("OSD/Animation")
  let sound = an.xpath("Sound").str.strip
  if sound.len == 0 or light.xpath("OSD/Enabled").str.strip.toLowerAscii in ["0", "false", "no", "off"]:
    return
  proc num(tag: string, default: float): float =
    try: parseFloat(an.xpath(tag).str.strip) except ValueError: default
  let maxR = max(0.0, num("SoundMaxRadius", 120))
  let minR = clamp(num("SoundMinRadius", 30), 0, maxR)
  let volume = clamp(num("SoundVolume", 1), 0, 1)
  proc fmt(f: float): string =
    result = formatFloat(f, ffDecimal, 4)
    result.trimZeros()
  proc el(tag: string, kids: varargs[XmlNode]): XmlNode = newXmlTree(tag, kids)
  proc txt(tag, value: string): XmlNode = newXmlTree(tag, [newText(value)])
  result = el("SNDG",
    el("Header", el("Flags"), txt("Position", light.xpath("Header/Position").str.strip), txt("Rotation", "0 0 0")),
    el("OSD", txt("Class", sound),
       el("Sphere", txt("MinRadius", fmt(minR / 3)), txt("MaxRadius", fmt(maxR / 3))),
       txt("Volume", "1"), txt("Pitch", fmt(volume))))
  result.setAttr("Id", $id)

proc respawnEntry*(o: LevelObject): string =
  ## level.ini [respawn] value for an item with its own respawn time: "WEAP x y z seconds",
  ## or "" (Arklite's default).
  if o.tag notin RespawnTags: return
  let v = o.node.xpath(RespawnField).str.strip
  if v.len == 0: return
  var seconds: float
  try: seconds = parseFloat(v)
  except ValueError: return
  if seconds < 0: return
  o.tag & " " & o.node.xpath("Header/Position").str.splitWhitespace.join(" ") & " " &
    fmtFloat(seconds.float32)

proc restore*(o: LevelObject, xml: string) =
  ## Replaces the object's element with a previous snapshot.
  let fresh = parseXml(xml)
  let list = o.file.list
  for i in 0 ..< list.len:
    if list[i] == o.node:
      list.delete(i)
      list.insert(fresh, i)
      break
  o.node = fresh
  o.syncFromNode()
  o.file.dirty = true

proc findChild*(list, node: XmlNode): int =
  ## Index of node among list's children, or -1.
  for i in 0 ..< list.len:
    if list[i] == node: return i
  -1

proc nextId*(objs: seq[LevelObject]): int =
  for o in objs: result = max(result, o.id)
  inc result

proc duplicate*(o: LevelObject, newId: int): LevelObject =
  ## Copy appended to the same file, right after the original.
  let n = parseXml($o.node)
  n.setAttr("Id", $newId)
  let list = o.file.list
  var at = list.len
  for i in 0 ..< list.len:
    if list[i] == o.node:
      at = i + 1
      break
  list.insert(n, at)
  result = LevelObject(tag: o.tag, node: n, file: o.file, coll: o.coll)
  result.syncFromNode()
  o.file.dirty = true

proc detach*(o: LevelObject): int =
  ## Removes the element from its file; returns its index for undo.
  let list = o.file.list
  result = -1
  for i in 0 ..< list.len:
    if list[i] == o.node:
      list.delete(i)
      result = i
      break
  o.file.dirty = true

proc attach*(o: LevelObject, index: int) =
  let list = o.file.list
  list.insert(o.node, clamp(index, 0, list.len))
  o.file.dirty = true

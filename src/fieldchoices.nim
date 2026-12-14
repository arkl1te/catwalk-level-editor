## What each Entity tab field accepts, for the dropdown a focused field shows.
##
## Enum and flag names are OniSplit's (Oni.Metadata.ObjectMetadata, the names
## its BINACJBO XML reader parses); a flag field lists every combination of its
## flags. Class, texture and sound fields list the instances the level can link
## by name: level 0's (read from level0_Final.dat's name table) plus the
## project's own oni/ files. Script fields list the functions in the project's
## BSL; id fields the objects (or level 0's combat and melee profiles) that
## carry that id. Free-form fields say what they take and list the values
## other objects in the level use.

import std/[os, strutils, tables, sets, algorithm, xmlparser, xmltree, uri, bitops, times, sequtils]
import levelobjects, presets, fieldtypes, particleevents, ambients, textmatch

type
  Choice* = object
    value*: string
    note*: string           ## Shown dimmed on the right (numeric value, object name...).
    hint*: bool             ## A line of explanation, not a value.
    command*: bool          ## An action (Import sound...): picking it runs FieldDrop.command.

  Catalog* = ref object
    level0: Table[string, seq[string]]   ## Level 0 instance names by tag ("ONCC" -> [...]).
    level0Read: bool
    loops: seq[string]                   ## Level 0's ambients a Sound object plays (see isLoop).
    combat, melee: seq[(int, string)]    ## Level 0's combat / melee profiles: (id, name).
    projDir: string
    projNames: Table[string, seq[string]]
    ownAmbients: HashSet[string]         ## The project's ambients.json names, lower case.
    scripts: seq[string]
    scriptsStamp: string

  EnumDef = tuple[flags: bool, items: seq[(string, int)]]

const
  ObjectFlags: EnumDef = (true, @[("Locked", 1), ("PlacedInGame", 2), ("Temporary", 4), ("Gunk", 8)])
  CharacterFlags: EnumDef = (true, @[("IsPlayer", 1), ("RandomCostume", 2),
    ("NotInitiallyPresent", 4), ("NonCombatant", 8), ("CanSpawnMultiple", 16), ("Spawned", 32),
    ("Unkillable", 64), ("InfiniteAmmo", 128), ("Omniscient", 256), ("HasLSI", 512),
    ("Boss", 1024), ("UpgradeDifficulty", 2048), ("NoAutoDrop", 4096)])
  CharacterTeam: EnumDef = (false, @[("Konoko", 0), ("TCTF", 1), ("Syndicate", 2),
    ("Neutral", 3), ("SecurityGuard", 4), ("RogueKonoko", 5), ("Switzerland", 6),
    ("SyndicateAccessory", 7)])
  CharacterJobType: EnumDef = (false, @[("None", 0), ("Idle", 1), ("Guard", 2), ("Patrol", 3),
    ("TeamBatle", 4), ("Combat", 5), ("Melee", 6), ("Alarm", 7), ("Neutral", 8), ("Panic", 9)])
  CharacterAlertStatus: EnumDef = (false, @[("Lull", 0), ("Low", 1), ("Medium", 2),
    ("High", 3), ("Combat", 4)])
  CharacterPursuitMode: EnumDef = (false, @[("None", 0), ("Forget", 1), ("GoTo", 2),
    ("Wait", 3), ("Look", 4), ("Move", 5), ("Hunt", 6), ("Glanc", 7)])
  CharacterPursuitLostBehavior: EnumDef = (false, @[("ReturnToJob", 0), ("KeepLooking", 1),
    ("FindAlarm", 2)])
  ConsoleFlags: EnumDef = (true, @[("InitialActive", 8), ("Punch", 32), ("IsAlarm", 64)])
  DoorFlags: EnumDef = (true, @[("InitialLocked", 1), ("InDoorFrame", 4), ("Manual", 16),
    ("DoubleDoor", 128), ("Mirror", 256), ("OneWay", 512), ("Reverse", 1024), ("Jammed", 2048),
    ("InitialOpen", 4096)])
  NeutralFlags: EnumDef = (true, @[("NoResume", 1), ("NoResumeAfterGive", 2), ("Uninterruptible", 4)])
  NeutralItems: EnumDef = (true, @[("Shield", 1), ("Invisibility", 2), ("LSI", 4)])
  NeutralDialogLineFlags: EnumDef = (true, @[("IsPlayer", 1), ("GiveItems", 2), ("AnimOnce", 4),
    ("OtherAnimOnce", 8)])
  ParticleFlags: EnumDef = (true, @[("NotInitiallyCreated", 2)])
  PatrolPathFacing: EnumDef = (false, @[("Forward", 0), ("Backward", 1), ("Left", 1),
    ("Right", 2), ("Stopped", 3)])
  PatrolPathMovementMode: EnumDef = (false, @[("ByAlertLevel", 0), ("Stop", 1), ("Crouch", 2),
    ("Creep", 3), ("WalkNoAim", 4), ("Walk", 5), ("RunNoAim", 6), ("Run", 7)])
  TriggerVolumeFlags: EnumDef = (true, @[("OneTimeEnter", 1), ("OneTimeInside", 2),
    ("OneTimeExit", 4), ("EnterDisabled", 8), ("InsideDisabled", 16), ("ExitDisabled", 32),
    ("Disabled", 64), ("PlayerOnly", 128)])
  TriggerFlags: EnumDef = (true, @[("InitialActive", 8), ("ReverseAnim", 16), ("PingPong", 32)])
  TurretTargetTeams: EnumDef = (true, @[("Konoko", 1), ("TCTF", 2), ("Syndicate", 4),
    ("Neutral", 8), ("SecurityGuard", 16), ("RogueKonoko", 32), ("Switzerland", 64),
    ("SyndicateAccessory", 128)])
  TurretFlags: EnumDef = (true, @[("InitialActive", 2)])
  PowerUpClasses = ["Ammo", "EnergyCell", "Hypo", "Shield", "Invisibility", "LSI"]
  ParticleDisplayTypes = ["Sprite", "RotatedSprite", "Beam", "Arrow", "Flat", "OrientedContrail",
                          "Contrail", "Discus", "Vector", "Decal", "Geometry"]
  DetailLevels = ["Never", "Medium", "Low"]
  EmitterAxes = ["LocalPosX", "LocalNegX", "LocalPosY", "LocalNegY", "LocalPosZ", "LocalNegZ",
                 "WorldPosX", "WorldNegX", "WorldPosY", "WorldNegY", "WorldPosZ", "WorldNegZ",
                 "Velocity", "ReverseVelocity", "TowardsEmitter", "AwayFromEmitter"]
    ## An emitter's Orientation and OrientationUp (particlesim.axisChoice).

  ## Event elements (CONS/DOOR/TRIG OSD/Events/<type>) whose TargetId names an
  ## object: the type and its id field.
  EventTargets = {"ActivateTurret": "TURR", "DeactivateTurret": "TURR",
    "ActivateConsole": "CONS", "DeactivateConsole": "CONS",
    "ActivateAlarm": "CONS", "DeactivateAlaram": "CONS",
    "ActivateTrigger": "TRIG", "DeactivateTrigger": "TRIG",
    "LockDoor": "DOOR", "UnlockDoor": "DOOR"}.toTable

proc newCatalog*(): Catalog = Catalog()

proc objectFieldType*(o: LevelObject, path, attr: string): FieldType =
  ## fieldType for this object: a point or spot light's Sound is an ambient when its
  ## SoundKind says so.
  result = fieldType(o.tag, path, attr)
  if result.kind == fkSound and attr.len == 0 and path == "OSD/Animation/Sound" and o.lightSoundAmbient:
    result.impulse = false

# --- game data ---------------------------------------------------------------

proc u32(s: string, o: int): int =
  if o < 0 or o + 4 > s.len: return 0
  s[o].uint8.int or (s[o + 1].uint8.int shl 8) or (s[o + 2].uint8.int shl 16) or
    (s[o + 3].uint8.int shl 24)

proc cstr(s: string, o, maxLen: int): string =
  var i = o
  while i < s.len and i < o + maxLen and s[i] != '\0':
    result.add s[i]
    inc i

proc profiles(raw: string, cjbo: int, idFirst: bool): seq[(int, string)] =
  ## A BINACJBO blob in the .raw file: "CJBO", size, version, then records of
  ## size, tag, object id, flags, position, rotation and the OSD. A combat
  ## profile's OSD starts with its name then its id; a melee profile's with
  ## its id then its name.
  if cjbo + 12 > raw.len or raw[cjbo ..< cjbo + 4] != "CJBO": return
  let stop = min(raw.len, cjbo + 8 + u32(raw, cjbo + 4))
  var p = cjbo + 12
  while p + 4 <= stop:
    let size = u32(raw, p)
    if size <= 0: break
    let osd = p + 4 + 36
    if osd + 68 <= stop:
      if idFirst: result.add (u32(raw, osd).int32.int, cstr(raw, osd + 4, 64))
      else: result.add (u32(raw, osd + 64).int32.int, cstr(raw, osd, 64))
    p += 4 + size

proc isLoop(name, raw: string, at: int): bool =
  ## Whether an ambient (its OSAm blob in the .raw: tag, size, version,
  ## priority, flags) is one a Sound object plays: not music (atm_ and mus_,
  ## which sound_music_start plays) and not PlayOnce (flag 2: dialogue,
  ## cutscene effects and screams, which scripts play once).
  let n = name.toLowerAscii
  if n.startsWith("atm_") or n.startsWith("mus_"): return false
  if at + 20 > raw.len or raw[at ..< at + 4] != "mASO": return false
  (u32(raw, at + 16) and 2) == 0

proc readLevel0(c: Catalog, gameData: string) =
  ## Instance names from level0_Final.dat's descriptors (20 bytes each from
  ## 0x40: tag, data offset, name offset, size, flags; flag 1 = unnamed).
  c.level0Read = true
  let datPath = gameData / "level0_Final.dat"
  if not fileExists(datPath): return
  var d: string
  try: d = readFile(datPath)
  except IOError: return
  let count = u32(d, 0x14)
  let dataAt = u32(d, 0x20)
  let namesAt = u32(d, 0x28)
  var combatAt, meleeAt = -1
  var ambients: seq[(string, int)]       # OSBD .amb names and where their data is.
  for i in 0 ..< count:
    let o = 0x40 + 20 * i
    if o + 20 > d.len: break
    if (u32(d, o + 16) and 1) != 0: continue
    let name = cstr(d, namesAt + u32(d, o + 8), 512)
    if name.len < 4: continue
    c.level0.mgetOrPut(name[0 ..< 4], @[]).add name[4 .. ^1]
    # A BINA instance's data: its id (8 bytes), then size and offset in the .raw.
    if name == "BINACJBOCombat": combatAt = dataAt + u32(d, o + 4) - 8
    elif name == "BINACJBOMelee Profile": meleeAt = dataAt + u32(d, o + 4) - 8
    elif name.startsWith("OSBD") and name.endsWith(".amb"):
      ambients.add (name[4 ..< ^4], dataAt + u32(d, o + 4) - 8)
  if combatAt >= 0 or meleeAt >= 0 or ambients.len > 0:
    try:
      let raw = readFile(gameData / "level0_Final.raw")
      if combatAt >= 0: c.combat = profiles(raw, u32(d, combatAt + 12), false)
      if meleeAt >= 0: c.melee = profiles(raw, u32(d, meleeAt + 12), true)
      for (name, at) in ambients:
        if isLoop(name, raw, u32(d, at + 12)): c.loops.add name
    except IOError: discard
  c.loops.sort(cmpIgnoreCase)
  for _, v in c.level0.mpairs: v.sort(cmpIgnoreCase)

proc readProject(c: Catalog, projDir: string) =
  c.projDir = projDir
  c.projNames.clear()
  c.ownAmbients.clear()
  for f in walkFiles(projDir / "oni" / "*.oni"):
    let n = decodeUrl(f.extractFilename.changeFileExt(""))
    if n.len > 4: c.projNames.mgetOrPut(n[0 ..< 4], @[]).add n[4 .. ^1]
  # Its own ambients, which Build defines (ambients.nim).
  for n in ambientNames(projDir / "ambients.json"):
    c.projNames.mgetOrPut("OSBD", @[]).add n & ".amb"
    c.ownAmbients.incl n.toLowerAscii
  for _, v in c.projNames.mpairs: v.sort(cmpIgnoreCase)
  c.scriptsStamp = ""

proc forgetProject*(c: Catalog) =
  ## The project's oni/ changed (imported sounds): the next refresh reads it again.
  ## nil (no sound list made yet this session): nothing read, so nothing to forget.
  if c != nil: c.projDir = ""

proc refresh*(c: Catalog, gameData, projDir: string) =
  ## Reads what changed since the last call (cheap when nothing did).
  if not c.level0Read: c.readLevel0(gameData)
  if projDir != c.projDir: c.readProject(projDir)
  var files: seq[string]
  for f in walkDirRec(projDir / "IGMD"):
    if f.toLowerAscii.endsWith(".bsl") or f.toLowerAscii.endsWith(".bslx"): files.add f
  files.sort
  var stamp = ""
  for f in files:
    try: stamp.add f & $getLastModificationTime(f).toUnix & ";"
    except OSError: discard
  if stamp == c.scriptsStamp: return
  c.scriptsStamp = stamp
  var found: HashSet[string]
  c.scripts.setLen 0
  for f in files:
    var text: string
    try: text = readFile(f)
    except IOError: continue
    for name in scriptFuncs(text):
      if name notin found:
        found.incl name
        c.scripts.add name
  c.scripts.sort(cmpIgnoreCase)

proc names(c: Catalog, tag: string, prefix = "", suffix = ""): seq[string] =
  ## Instance names of tag in level 0 and the project; with prefix/suffix,
  ## only those names (with it removed).
  var seen: HashSet[string]
  for src in [c.level0.getOrDefault(tag), c.projNames.getOrDefault(tag)]:
    for n in src:
      if not (n.startsWith(prefix) and n.endsWith(suffix)): continue
      let v = n[prefix.len ..< n.len - suffix.len]
      if v.len > 0 and v.toLowerAscii notin seen:
        seen.incl v.toLowerAscii
        result.add v
  result.sort(cmpIgnoreCase)

proc recordingChoices*(c: Catalog): seq[Choice] =
  ## Every SNDD recording (without .aif) a sound group can play: level 0's and the project's.
  var own: HashSet[string]
  for n in c.projNames.getOrDefault("SNDD"): own.incl n.toLowerAscii
  for n in c.names("SNDD", suffix = ".aif"):
    result.add Choice(value: n.toLowerAscii,
                      note: if (n & ".aif").toLowerAscii in own: "imported recording" else: "recording")

type
  SoundGroup* = enum
    ## The Sound Browser's lists.
    sgLoop = "Sound object ambients"        ## What a Sound object's Class takes: looping ambients.
    sgMusic = "Music"                       ## Ambients sound_music_start plays (atm_, mus_).
    sgOnce = "Played once"                  ## PlayOnce ambients: dialogue, cutscene effects, screams.
    sgImpulse = "Impulses"                  ## One-off sounds (.imp): hits, footsteps, lights' flicker.
    sgRecording = "Recordings"              ## Single SNDD sounds, as rec_ values.

  SoundEntry* = object
    value*: string                          ## What a sound field takes.
    note*: string                           ## "this level's ambient", "imported recording"...
    group*: SoundGroup

proc soundEntries*(c: Catalog): seq[SoundEntry] =
  ## Every sound the level can name, in the Sound Browser's lists: the
  ## ambients a Sound object plays (level 0's, then the project's own), the
  ## other ambients, impulses, then each single recording.
  var seen: HashSet[string]
  var list: seq[SoundEntry]
  proc add(value, note: string, g: SoundGroup) =
    if seen.containsOrIncl(value.toLowerAscii): return
    list.add SoundEntry(value: value, note: note, group: g)
  for n in c.loops: add(n, "", sgLoop)
  for n in c.projNames.getOrDefault("OSBD"):
    if n.endsWith(".amb"):
      let v = n[0 ..< ^4]
      add(v, if v.toLowerAscii in c.ownAmbients: "this level's ambient" else: "", sgLoop)
  for n in c.names("OSBD", suffix = ".amb"):
    let low = n.toLowerAscii
    add(n, "", if low.startsWith("atm_") or low.startsWith("mus_"): sgMusic else: sgOnce)
  seen.clear()
  for n in c.names("OSBD", suffix = ".imp"): add(n, "", sgImpulse)
  var own: HashSet[string]
  for n in c.projNames.getOrDefault("SNDD"): own.incl n.toLowerAscii
  for n in c.names("SNDD", suffix = ".aif"):
    add(RecordingPrefix & n, if (n & ".aif").toLowerAscii in own: "imported recording" else: "", sgRecording)
  list

proc soundNamesTaken*(c: Catalog): HashSet[string] =
  ## Every OSBD name (without .amb, .grp or .imp), lower case: a new ambient needs another.
  for n in c.names("OSBD"):
    let low = n.toLowerAscii
    let dot = low.rfind('.')
    result.incl(if dot > 0: low[0 ..< dot] else: low)

proc instanceNames*(c: Catalog, tag: string, prefix = "", suffix = ""): seq[string] =
  ## names, for the Scripts panel's completion.
  c.names(tag, prefix, suffix)

# --- choices -----------------------------------------------------------------

proc enumChoices(e: EnumDef): seq[Choice] =
  if not e.flags:
    for (n, v) in e.items: result.add Choice(value: n, note: $v)
    return
  # Every combination, fewest flags first, each in declaration order.
  let n = e.items.len
  var masks = newSeq[int](1 shl n)
  for m in 0 ..< masks.len: masks[m] = m
  masks.sort(proc(x, y: int): int =
    result = cmp(popcount(x), popcount(y))
    if result == 0: result = cmp(reverseBits(y.uint32), reverseBits(x.uint32)))
  for m in masks:
    var parts: seq[string]
    var v = 0
    for i in 0 ..< n:
      if (m and (1 shl i)) != 0:
        parts.add e.items[i][0]
        v = v or e.items[i][1]
    result.add Choice(value: parts.join(" "), note: if m == 0: "none" else: $v)

proc nameChoices(items: seq[string], empty = ""): seq[Choice] =
  if empty.len > 0: result.add Choice(value: "", note: empty)
  for n in items: result.add Choice(value: n)

proc soundChoices(c: Catalog, items: seq[string], empty = ""): seq[Choice] =
  ## A sound field's ambients or impulses, then every single recording.
  result = nameChoices(items, empty)
  for ch in result.mitems:
    if ch.value.toLowerAscii in c.ownAmbients: ch.note = "this level's ambient"
  var own: HashSet[string]
  for n in c.projNames.getOrDefault("SNDD"): own.incl n.toLowerAscii
  for n in c.names("SNDD", suffix = ".aif"):
    let note = if (n & ".aif").toLowerAscii in own: "imported recording" else: "recording"
    result.add Choice(value: RecordingPrefix & n, note: note)

proc idChoices(objs: seq[LevelObject], tag, field: string, none = ""): seq[Choice] =
  if none.len > 0: result.add Choice(value: "0", note: none)
  var rows: seq[(int, string)]
  for o in objs:
    if o.tag != tag: continue
    # A flag's label is just its id; its notes say more.
    let label = if tag == "FLAG": o.node.xpath("OSD/Notes").str.strip else: o.label
    try: rows.add (parseInt(o.node.xpath(field).str.strip), label)
    except ValueError: discard
  rows.sort(proc(x, y: (int, string)): int = cmp(x[0], y[0]))
  for (id, label) in rows:
    if none.len > 0 and id == 0: continue
    result.add Choice(value: $id, note: label)

proc profileChoices(rows: seq[(int, string)]): seq[Choice] =
  result.add Choice(value: "-1", note: "none")
  var sorted = rows
  sorted.sort(proc(x, y: (int, string)): int = cmp(x[0], y[0]))
  for (id, name) in sorted: result.add Choice(value: $id, note: name)

proc hint(s: string): Choice = Choice(value: s, hint: true)

const FloatFields = ["Volume", "Pitch", "MinRadius", "MaxRadius", "Speed", "StartPosition",
                     "TimeOn", "TimeOff", "Trigger", "Talk", "Follow", "Enemy"]

proc freeHint(key, value: string): Choice =
  ## What a field without a fixed set of values takes, judged by its name and value.
  let last = key.split('/')[^1]
  if last.endsWith("Color"): return hint("Red Green Blue, 0 to 255 each")
  if last in FloatFields: return hint("Any number")
  let parts = value.splitWhitespace
  var numbers = parts.len > 0
  var ints = true
  for p in parts:
    try: discard parseInt(p)
    except ValueError:
      ints = false
      try: discard parseFloat(p)
      except ValueError: numbers = false
  if not numbers: hint("Any text")
  elif parts.len == 1: hint(if ints: "Any whole number" else: "Any number")
  elif parts.len == 2: hint("Two numbers")
  else: hint("Three numbers: X Y Z")

proc fieldKey(tag, path, attr: string): string =
  ## "CHAR OSD/Inventory/Ammo/Use", "PATR OSD/Points/MoveToFlag .FlagId", with
  ## repeat indices ([2]) and the Loop nesting of patrol points removed.
  var p = stripIndices(path)
  if tag == "PATR": p = p.replace("/Loop/", "/")
  result = tag & " " & p
  if attr.len > 0: result.add " ." & attr

const NumberSample* = "-00000000"   ## As wide as the numbers a field takes.

proc boxWords*(o: LevelObject, path, attr: string): seq[string] =
  ## What a text field's box has to fit when it takes one of a few words, or a
  ## number: those words (NumberSample for a number). Empty for names and free
  ## text, which can be as long as they like. Cheap: no catalog, every frame.
  let key = fieldKey(o.tag, path, attr)
  proc words(e: EnumDef): seq[string] = e.items.mapIt(it[0])
  case key
  of "CHAR OSD/Team": result = words(CharacterTeam)
  of "CHAR OSD/Job/Type": result = words(CharacterJobType)
  of "CHAR OSD/Alert/Initial", "CHAR OSD/Alert/Minimal", "CHAR OSD/Alert/JobStart",
     "CHAR OSD/Alert/Investigate":
    result = words(CharacterAlertStatus)
  of "CHAR OSD/Pursuit/StrongUnseen", "CHAR OSD/Pursuit/WeakUnseen",
     "CHAR OSD/Pursuit/StrongSeen", "CHAR OSD/Pursuit/WeakSeen":
    result = words(CharacterPursuitMode)
  of "CHAR OSD/Pursuit/Lost": result = words(CharacterPursuitLostBehavior)
  of "PWRU OSD/Class": result = @PowerUpClasses
  of "Particle Appearance/DisplayType": result = @ParticleDisplayTypes
  of "Particle Options/DisableDetailLevel": result = @DetailLevels
  of "Particle Emitters/Emitter/Orientation", "Particle Emitters/Emitter/OrientationUp": result = @EmitterAxes
  of "LITE OSD/Animation/Mode", "SPOT OSD/Animation/Mode", "SUNL OSD/Animation/Mode":
    result = @["Off", "Pulse", "Flicker"]
  of "LITE OSD/Animation/Interpolation", "SPOT OSD/Animation/Interpolation",
     "SUNL OSD/Animation/Interpolation":
    result = @["Smooth", "Linear", "Step"]
  of "LITE OSD/Animation/SoundKind", "SPOT OSD/Animation/SoundKind": result = @LightSoundKinds
  of "PATR OSD/Points/MovementMode .Mode": result = words(PatrolPathMovementMode)
  of "PATR OSD/Points/LockFacing .Facing": result = words(PatrolPathFacing)
  of "PATR OSD/Points/IgnorePlayer .Value": result = @["Yes", "No"]
  of "CHAR OSD/Job/PatrolPathId", "CHAR OSD/Behaviors/CombatId", "CHAR OSD/Behaviors/MeleeId",
     "CHAR OSD/Behaviors/NeutralId", "CHAR OSD/AmmoPercentage", "TRGV OSD/ParentId",
     "WEAP RespawnTime", "PWRU RespawnTime":
    result = @[NumberSample]
  else:
    let idField = ScriptIdFields.getOrDefault(o.tag)
    if (o.tag == ParticleTag and eventParam(path) in {pkEmitter, pkAction, pkBool, pkCoordFrame,
          pkFalloff, pkOrient, pkDirection, pkModifier, pkDamage}) or
       (o.tag == "PATR" and key.startsWith("PATR OSD/Points/") and attr == "FlagId") or
       (o.tag in ["CONS", "DOOR", "TRIG"] and key.contains(" OSD/Events/") and attr == "TargetId") or
       (idField.len > 0 and attr.len == 0 and key == o.tag & " " & idField):
      result = @[NumberSample]

proc choices*(c: Catalog, o: LevelObject, path, attr, value: string,
              objs: seq[LevelObject], presets: seq[Preset]): seq[Choice] =
  ## Values the game accepts for o's field (path, attr), most useful first.
  let key = fieldKey(o.tag, path, attr)
  let last = key.split('/')[^1]
  let scripts = nameChoices(c.scripts, "no script")
  let ambient = c.names("OSBD", suffix = ".amb")
  let textures = c.names("TXMP")
  var fixed = true   # false: free-form; a hint leads, then the level's values
  var withUsed = false  # fixed, but the level's other values follow (flags it sets as numbers)
  case key
  of "CHAR Header/Flags", "CONS Header/Flags", "DOOR Header/Flags", "FLAG Header/Flags",
     "FURN Header/Flags", "NEUT Header/Flags", "PART Header/Flags", "PATR Header/Flags",
     "PWRU Header/Flags", "SNDG Header/Flags", "TRGV Header/Flags", "TRIG Header/Flags",
     "TURR Header/Flags", "WEAP Header/Flags":
    result = enumChoices(ObjectFlags)
  of "CHAR OSD/Flags": result = enumChoices(CharacterFlags)
  of "CHAR OSD/Class": result = nameChoices(c.names("ONCC"))
  of "CHAR OSD/Weapon", "NEUT OSD/Rewards/WeaponClass":
    result = nameChoices(c.names("ONWC"), "no weapon")
  of "CHAR OSD/Team": result = enumChoices(CharacterTeam)
  of "CHAR OSD/Job/Type": result = enumChoices(CharacterJobType)
  of "CHAR OSD/Job/PatrolPathId": result = idChoices(objs, "PATR", "OSD/PatrolId")
  of "CHAR OSD/Behaviors/CombatId": result = profileChoices(c.combat)
  of "CHAR OSD/Behaviors/MeleeId": result = profileChoices(c.melee)
  of "CHAR OSD/Behaviors/NeutralId":
    result = @[Choice(value: "-1", note: "none")] & idChoices(objs, "NEUT", "OSD/NeutralId")
  of "CHAR OSD/Alert/Initial", "CHAR OSD/Alert/Minimal", "CHAR OSD/Alert/JobStart",
     "CHAR OSD/Alert/Investigate":
    result = enumChoices(CharacterAlertStatus)
  of "CHAR OSD/Pursuit/StrongUnseen", "CHAR OSD/Pursuit/WeakUnseen",
     "CHAR OSD/Pursuit/StrongSeen", "CHAR OSD/Pursuit/WeakSeen":
    result = enumChoices(CharacterPursuitMode)
  of "CHAR OSD/Pursuit/Lost": result = enumChoices(CharacterPursuitLostBehavior)
  of "CHAR OSD/AmmoPercentage":
    for v in countup(0, 100, 5): result.add Choice(value: $v, note: "%")
  of "CONS OSD/Class": result = nameChoices(c.names("CONS"))
  of "CONS OSD/Flags": result = enumChoices(ConsoleFlags)
  of "CONS OSD/InactiveTexture", "CONS OSD/ActiveTexture", "CONS OSD/TriggeredTexture",
     "DOOR OSD/Texture1", "DOOR OSD/Texture2":
    # Console screens and door textures first; any texture links.
    var first, rest: seq[string]
    let want = if o.tag == "CONS": "_con_" else: "_door"
    for t in textures:
      if t.toLowerAscii.startsWith(want): first.add t else: rest.add t
    result = nameChoices(first & rest, if o.tag == "DOOR": "class default" else: "none")
  of "DOOR OSD/Class": result = nameChoices(c.names("DOOR"))
  of "DOOR OSD/Flags": result = enumChoices(DoorFlags)
  of "TRIG OSD/Class": result = nameChoices(c.names("TRIG"))
  of "TRIG OSD/Flags": result = enumChoices(TriggerFlags)
  of "TURR OSD/Class": result = nameChoices(c.names("TURR"))
  of "TURR OSD/Flags": result = enumChoices(TurretFlags)
  of "TURR OSD/TargetedTeams", "TRGV OSD/Teams": result = enumChoices(TurretTargetTeams)
  of "WEAP OSD/Class": result = nameChoices(c.names("ONWC"))
  of "PWRU OSD/Class":
    result = nameChoices(@PowerUpClasses)
  of "PART OSD/Class": result = nameChoices(c.names("BINA", prefix = "3RAP"))
  of "PART OSD/Flags": result = enumChoices(ParticleFlags)
  of "Particle Appearance/DisplayType":
    result = nameChoices(@ParticleDisplayTypes)
  of "Particle Options/DisableDetailLevel": result = nameChoices(@DetailLevels)
  of "Particle Appearance/TexGeom":
    # Geometry particles name a model.
    let geometry = o.node.xpath("Appearance/DisplayType").str.strip == "Geometry"
    result = nameChoices(if geometry: c.names("M3GM") else: textures)
    fixed = false
  of "Particle Emitters/Emitter/Class", "Particle Attractor/Class":
    result = nameChoices(c.names("BINA", prefix = "3RAP"))
    fixed = false   # An attractor can name a tag.
  of "FURN OSD/Class":
    var cls: seq[string]
    for p in presets:
      if p.tag != "FURN" or p.xml.len == 0: continue
      try:
        let v = parseXml(p.xml).xpath("OSD/Class").str.strip
        if v.len > 0 and v notin cls: cls.add v
      except CatchableError: discard
    cls.sort(cmpIgnoreCase)
    result = nameChoices(cls)
    fixed = false
  of "SNDG OSD/Class":
    # Level 0's looping ambients, then the project's own.
    var seen = c.loops.mapIt(it.toLowerAscii).toHashSet
    var own: seq[string]
    for n in c.projNames.getOrDefault("OSBD"):
      if n.endsWith(".amb") and n[0 ..< ^4].toLowerAscii notin seen:
        seen.incl n[0 ..< ^4].toLowerAscii
        own.add n[0 ..< ^4]
    result = c.soundChoices(c.loops & own)
  of "NEUT OSD/Speech/Trigger", "NEUT OSD/Speech/Abort", "NEUT OSD/Speech/Enemy",
     "NEUT OSD/DialogLines/DialogLine/SpeechName":
    result = c.soundChoices(ambient, "silent")
  of "NEUT OSD/Flags": result = enumChoices(NeutralFlags)
  of "NEUT OSD/Rewards/Other": result = enumChoices(NeutralItems)
  of "NEUT OSD/DialogLines/DialogLine/Flags": result = enumChoices(NeutralDialogLineFlags)
  of "NEUT OSD/Script/AfterTalk": result = scripts
  of "TRGV OSD/Flags": result = enumChoices(TriggerVolumeFlags)
  of "TRGV OSD/ParentId": result = idChoices(objs, "TRGV", "OSD/TriggerVolumeId", "no parent")
  of "TRGV OSD/Scripts/Entry", "TRGV OSD/Scripts/Inside", "TRGV OSD/Scripts/Exit":
    result = scripts
  # Character classes (classes.nim): links are written with their tag.
  of "ONCC Variant": result = nameChoices(c.names("ONCV").mapIt("ONCV" & it))
  of "ONCC BodySet": result = nameChoices(c.names("TRBS").mapIt("TRBS" & it))
  of "ONCC BodyTextures": result = nameChoices(c.names("TRMA").mapIt("TRMA" & it))
  of "ONCC Animations": result = nameChoices(c.names("TRAC").mapIt("TRAC" & it))
  of "ONCC AimingScreens": result = nameChoices(c.names("TRSC").mapIt("TRSC" & it))
  of "ONCC ShadowConstants/Texture": result = nameChoices(c.names("TXMP").mapIt("TXMP" & it))
  of "WEAP RespawnTime", "PWRU RespawnTime":
    result = @[hint("Seconds until it's back after a player takes it (multiplayer maps)"),
               hint("Empty: Arklite's default (item_respawn, 30 s)"),
               Choice(value: "0", note: "never")]
    for v in [10, 20, 30, 45, 60, 90, 120]: result.add Choice(value: $v, note: "seconds")
  of "PATR OSD/ReturnToNearest": result = @[Choice(value: "0", note: "no"), Choice(value: "1", note: "yes")]
  # Catwalk's lights (objtemplates.LightTags).
  of "LITE OSD/Enabled", "SPOT OSD/Enabled", "SUNL OSD/Enabled", "LITE OSD/Shadows",
     "SPOT OSD/Shadows", "SUNL OSD/Shadows":
    result = @[Choice(value: "0", note: "off"), Choice(value: "1", note: "on")]
  of "LITE OSD/Animation/Mode", "SPOT OSD/Animation/Mode", "SUNL OSD/Animation/Mode":
    result = @[Choice(value: "Off", note: "steady"),
               Choice(value: "Pulse", note: "to Color and back once per Period"),
               Choice(value: "Flicker", note: "a random level every Period")]
  of "LITE OSD/Animation/Interpolation", "SPOT OSD/Animation/Interpolation",
     "SUNL OSD/Animation/Interpolation":
    result = @[Choice(value: "Smooth", note: "eases in and out"), Choice(value: "Linear", note: "steady rate"),
               Choice(value: "Step", note: "jumps at once")]
  of "LITE OSD/Animation/SoundKind", "SPOT OSD/Animation/SoundKind":
    result = @[Choice(value: LightSoundKinds[0], note: "a one-off sound at each flicker failure or pulse"),
               Choice(value: LightSoundKinds[1], note: "a loop at the light while a flicker fails, else while it's on")]
  of "SPOT OSD/Softness":
    result = @[hint("0: a hard edge; 1: fades from the middle of the cone")]
    for v in ["0", "0.15", "0.3", "0.5", "1"]: result.add Choice(value: v)
    fixed = false
  of "PATR OSD/Points/MovementMode .Mode": result = enumChoices(PatrolPathMovementMode)
  of "PATR OSD/Points/LockFacing .Facing": result = enumChoices(PatrolPathFacing)
  of "PATR OSD/Points/IgnorePlayer .Value": result = @[Choice(value: "Yes"), Choice(value: "No")]
  else:
    let ft = objectFieldType(o, path, attr)
    if ft.kind == fkSound:
      result = c.soundChoices(if ft.impulse: c.names("OSBD", suffix = ".imp") else: ambient, "no sound")
    elif ft.kind == fkColor:
      # A particle's color can be one of its variables.
      result = @[hint("One of the class's color variables, or Red Green Blue")]
      let vars = o.node.xpath("Variables")
      if vars != nil:
        for v in vars:
          if v.kind == xnElement and v.tag == "Color": result.add Choice(value: v.attr("Name"))
    elif o.tag == ParticleTag and eventParam(path) != pkFloat:
      let kind = eventParam(path)
      case kind
      of pkVar, pkPingPong:
        # The action's variable: a color action's Target is a Color.
        let want = if kind == pkPingPong: "PingPongState"
                   elif "/ColorInterpolate" in path: "Color"
                   else: "Float"
        let vars = o.node.xpath("Variables")
        if vars != nil:
          for v in vars:
            if v.kind == xnElement and (v.tag == want or ("/SetVariable" in path and v.tag == "Color")):
              result.add Choice(value: v.attr("Name"), note: v.innerText.strip)
      of pkEmitter:
        let ems = o.node.xpath("Emitters")
        if ems != nil:
          var i = 0
          for em in ems:
            if em.kind == xnElement:
              result.add Choice(value: $i, note: em.child("Class").innerText.strip)
              inc i
      of pkAction:
        for i, (ev, act) in o.node.classActions:
          result.add Choice(value: $i, note: ev & ": " & act.tag)
      of pkClass:
        result = nameChoices(c.names("BINA", prefix = "3RAP"))
        fixed = false
      of pkImpact:
        result = @[hint("The name of an impact type, such as Shrapnel")]
        fixed = false
      else:
        for (v, name) in paramChoices(kind): result.add Choice(value: v, note: name)
    elif key.startsWith("CHAR OSD/Scripts/"):
      result = scripts
    elif key.startsWith("CHAR OSD/Inventory/"):
      for v in 0 .. 10: result.add Choice(value: $v)
      fixed = false
    elif key.startsWith("PATR OSD/Points/") and attr == "FlagId":
      result = idChoices(objs, "FLAG", "OSD/FlagId")
    elif (o.tag in ["CONS", "DOOR", "TRIG"]) and key.contains(" OSD/Events/"):
      let ev = stripIndices(path).split('/')[^1]
      if attr == "Function": result = scripts
      elif attr == "TargetId" and ev in EventTargets:
        let t = EventTargets[ev]
        result = idChoices(objs, t, ScriptIdFields[t])
      elif last == "Events": result = @[hint("Events are child elements (edit the XML)")]
      else: fixed = false
    else:
      fixed = false
  if fixed and not withUsed:
    if result.len > 0 and result[0].note == "none" and (key.endsWith("Flags") or key.endsWith("Teams")):
      withUsed = true
    else: return
  # Free-form: what it takes, then what the level's other objects of the type use.
  var used: CountTable[string]
  for ob in objs:
    if ob.tag != o.tag: continue
    for f in ob.fields:
      if f.attr == attr and fieldKey(ob.tag, f.path, f.attr) == key and f.value.len > 0:
        used.inc f.value
  used.sort()
  var rows: seq[Choice]
  if not fixed:
    let idField = ScriptIdFields.getOrDefault(o.tag)
    if idField.len > 0 and key == o.tag & " " & idField:
      # The object's own id: unique among its type. List the taken ones.
      var top = 0
      var taken: seq[(int, string)]
      for ob in objs:
        if ob.tag != o.tag: continue
        try:
          let id = parseInt(ob.node.xpath(idField).str.strip)
          top = max(top, id)
          taken.add (id, if o.tag == "FLAG": ob.node.xpath("OSD/Notes").str.strip else: ob.label)
        except ValueError: discard
      taken.sort(proc(x, y: (int, string)): int = cmp(x[0], y[0]))
      rows.add hint("Any whole number not taken")
      rows.add Choice(value: $(top + 1), note: "next free")
      rows.add hint("Taken:")
      for (id, label) in taken: rows.add Choice(value: $id, note: label)
      return rows
    rows.add freeHint(key, value)
  rows.add result
  var listed: HashSet[string]
  for ch in result: listed.incl ch.value
  var head = false
  for v, n in used:
    if v in listed: continue
    if not head: rows.add hint("Used in this level:")
    head = true
    rows.add Choice(value: v, note: $n & "×")
  result = rows

## Level projects: an editable copy of a level, laid out as OniSplit wants it.
##
##   <projects>/<Folder>/
##     project.json        title, environment and sky name, level number, source level
##     oni/                every instance of the level (OniSplit -export)
##     objects/*.xml       BINACJBO* object lists
##     lights.xml          point and directional lights (Catwalk's own; baked into geometry.json's vertex colors)
##     classes/ONCC*.xml   character classes edited in Catwalk (classes.nim)
##     geometry.json       the environment geometry as Catwalk edits it
##     env/                *_bnv.dae (AI rooms), images/ and markers/ (textures as TGA)
##     sky/<name>/         skies imported into the project: top, left, right, front, back (.tga)
##     IGMD/<env>/*.bsl    the level's scripts
##     build/              scratch space for Build
##
## A project made from scratch (New empty level) has no oni/ folder: Build
## makes the whole level with OniSplit -create:level, with AI rooms generated
## from the floors and the sky taken from level 0. Its env/images hold the
## environment textures of the game levels picked when it was created.
##
## Build writes AE/GameDataFolder/CustomLevels/<Folder>/, which the Custom Game
## mod lists; Play starts Oni with ARKLITE_AUTOSTART=<Folder> (and
## ARKLITE_SAVEPOINT=<n> to start from a save point).

import std/[os, osproc, json, strutils, strtabs, algorithm, sets, times, tables, uri, strformat, xmltree, xmlparser, sequtils]
import vmath
import jobs, geometry, geomops, collada, objtemplates, levelobjects, pictures, skyconvert, skyfit, skygrade, tga
export skygrade
import fieldtypes, ambients, textmatch, credits, bsldefs, bslparse, bslx, texanim, texfilter
export RecordingPrefix, splitRecording
from mcp import DefaultMcpPort
when defined(windows): import std/winlean

type
  PreviewEvent* = enum  ## What a level's script sends a particle tag (particle <tag> <event>).
    peCreate, peStart, pePulse, peExplode, peBackground

  Config* = object
    aeDir*: string            ## Oni AE install (has Tools/OniSplit.exe and GameDataFolder)
    projectsDir*: string
    game*: string             ## Oni.exe (run with Wine off Windows) or a script that starts it;
                              ## Play runs it with ARKLITE_AUTOSTART set.
    mono*: string
    customLevelsDir*: string  ## Override for where Build writes; empty = AE's CustomLevels.
    recentProjects*: seq[string]  ## Project folders, most recently opened first.
    recentLimit*: int         ## How many of them File > Open Recent lists.
    # View and mouse preferences (TrenchBroom's View and Mouse panes).
    brightness*: float        ## Multiplies textures and vertex colors in the 3D view.
    gridOpacity*: float       ## 0..1: grid lines in the 2D and 3D views.
    fov*: float               ## Degrees (vertical); Reset camera zoom goes back to it.
    nearClip*: float          ## The 3D views' near clip plane, in world units.
    linearFilter*: bool       ## Textures sampled linearly (else nearest, pixelated).
    lookSpeed*: float         ## 0..1, 0.5 = normal: right-drag look and Alt+right orbit.
    lookInvertX*, lookInvertY*: bool
    panSpeed*: float          ## 0..1, 0.5 = normal: middle-drag pan.
    panInvertX*, panInvertY*: bool
    moveSpeed*: float         ## 0..1, 0.5 = normal: wheel moves the 3D camera.
    invertWheel*: bool        ## 3D wheel move, 2D zoom and the fly speed wheel.
    moveTowardCursor*: bool   ## 3D wheel moves toward the mouse instead of straight ahead.
    showTriangles*: bool      ## Wireframes show the faces' triangles, else only their outlines.
    gridColor*: array[3, int] ## Grid lines, 0..255 (their opacity is gridOpacity).
    gridColor3D*: bool        ## The 3D face grid uses gridColor (else black or white per texture).
    gridThickness*: float     ## Grid line width in pixels, in the 2D and 3D views.
    mcpEnabled*: bool         ## Start the MCP server (mcp.nim) with Catwalk.
    mcpPort*: int
    preloadLevel0*: bool      ## Read level 0's sounds and particles in the background once a level is
                              ## open; off: when something first needs them (about 50 s on Windows, where
                              ## Defender scans the thousands of files OniSplit writes for them).
    importDirs*: Table[string, string]  ## Each import's file dialog opens where it last took
                                        ## its files (importDir); keyed by the import.

  Fog* = object
    ## The fog a level starts with: BSL's gl_fog_red/green/blue (0..1),
    ## gl_fog_start and gl_fog_end. Start and end are projected depth (0 at the
    ## near plane, 1 at the far plane), as Oni's OpenGL fog compares them
    ## (Bungie's gl_utility.c: linear fog on the screen z times 65535).
    custom*: bool             ## Set in Catwalk (Build writes it); else what the scripts or Oni give.
    color*: array[3, float32]
    start*, finish*: float32

  Project* = ref object
    dir*: string
    folder*: string           ## Folder name; also the CustomLevels folder and autostart key.
    title*: string            ## Name shown in Oni's Custom Game list.
    envName*: string          ## ONLV/AKEV name, e.g. EnvWarehouse; also the IGMD folder.
    sky*: string              ## ONSK name.
    levelNumber*: int
    source*: string           ## e.g. level1_Final
    geometryEdited*: bool     ## Build must rebuild the environment.
    startSavePoint*: int      ## Play starts here (0 = the level's beginning).
    startSpawn*: int          ## Play's debug spawn point: a player placement's object id (0 = the usual pick).
    scratch*: bool            ## Made from scratch, not imported from a game level.
    music*: string            ## Track started when the level loads ("" = none).
    musicVolume*: float       ## 0..1
    autoBake*: bool           ## Lights rebake the vertex lighting on every change.
    skyGrade*: SkyGrade       ## Brightness, blend mode and tint of the sky.
    ambient*: array[3, int]   ## Baked lighting: color every lit corner gets before the lights' light.
    softShadows*: float       ## Baked lighting: how far around a corner it takes its light from, 0 = hard.
    bounces*: int             ## Baked lighting: how many times light bounces off the faces, 0 = none.
    bounceStrength*: float    ## Baked lighting: times the bounced light (1 = as the faces' colors give back).
    bounceTint*: bool         ## Baked lighting: bounced light takes the textures' colors (else their brightness).
    autoBounce*: bool         ## Automatic baking bakes the bounced light too (else only Bake light does).
    fitLight*: bool           ## Baked lighting: corner colors fitted to the light across their faces (lighting.nim);
                              ## on in new projects, off in ones saved before it existed.
    customTextures*: seq[string]      ## Textures in env/images imported by the user.
    adoptedTextures*: seq[string]     ## Textures in env/images copied from a collection when applied
                                      ## (adoptTexture): they go again once no face uses them.
    textureCollections*: seq[string]  ## Enabled collections, in the Texture Browser's order.
    fog*: Fog                         ## Set in Level properties (fog.custom), else the scripts' own.
    textureSources*: seq[string]      ## Picture files and folders added as texture collections
                                      ## ("path:<path>"), enabled or not.
    textureOrigins*: Table[string, string]  ## Imported textures: the picture each was made from
                                            ## (Refresh and live editing read it again).
    credits*: OrderedTable[string, Credit]  ## Imported models' credits by furniture class
                                            ## (credits.nim: Third-party licenses.txt lists those in the level).
    texFilters*: Table[string, TexFilter]   ## Scan lines over textures (texfilter.nim), by texture
                                            ## name: Build writes those on into texfilters.bin.
    preview*: bool            ## A throwaway copy of a game level, opened to look at (not saved
                              ## in project.json): Save asks for a project folder; Build and Play
                              ## write into the copy and build to CustomLevels/<previewFolder>.

const
  ## Level numbers of the original game. Others in GameDataFolder come from mods.
  OriginalLevels* = [1, 2, 3, 4, 6, 8, 9, 10, 11, 12, 13, 14, 18, 19]
  ## Skies in level 0, which every level can use by name.
  Skies* = ["afternoon", "sunset", "night", "crapsky"]
  ## Music (OSBD ambient sounds) in level 0 that every level can start by name.
  ## Only tracks whose sounds are all in the game data: the AE level 0 lacks every
  ## sound of mus_fite, mus_cool13, mus_om02, mus_xgrv1, mus_xgrv2 and several atm_.
  MusicTracks* = ["mus_amasian", "mus_ambgrv1", "mus_ambgrv1b", "mus_ambgrv2", "mus_asian",
    "mus_asianb", "mus_chase", "mus_choral1", "mus_cool19", "mus_cool4", "mus_fiteb",
    "mus_fitec", "mus_heart", "mus_low1", "mus_lz", "mus_main01", "mus_main02", "mus_main03",
    "mus_om01", "mus_om03", "mus_ot", "mus_pursuit", "mus_sad1", "mus_space01", "mus_sv",
    "mus_trt", "mus_wls", "mus_xtr1", "mus_xtr2", "mus_xtr5",
    "atm_cl05", "atm_cl09", "atm_cl10", "atm_cl11", "atm_cl12", "atm_cl16", "atm_cl22",
    "atm_ft68", "atm_ft81", "atm_gr06", "atm_gr09", "atm_low1", "atm_low_perc1",
    "atm_low_perc2"]
  DefaultMusicVolume* = 0.75
  ## Oni's fog after every level unload (0x40ca50, Bungie's gl_reset_fog_parameters):
  ## gray 0.25, from depth 0.975 to 1.
  DefaultFog* = Fog(color: [0.25'f32, 0.25, 0.25], start: 0.975, finish: 1)
  FogNearPlane* = 2'f32       ## Oni's camera near plane (ONcMotoko_NearPlane).
  DefaultFarPlane* = 10000'f32  ## Its far plane until gs_farclipplane_set changes it.
  DefaultAmbient* = [56, 56, 64]
  MaxBounces* = 8
  DefaultBounceStrength* = 1.0
  MaxBounceStrength* = 4.0
  ## Faces of an ONSK skybox, in its SkyboxTextures order. The engine has no
  ## bottom face (Oni_Sky.c, M3cSkyBack is the last).
  SkyFaces* = ["top", "left", "right", "front", "back"]
  SkyBottom* = "bottom"   ## An optional sixth face: only Arklite draws it.
  ## File number of levels made from scratch. Custom Game mounts a level under
  ## any number; this one is no original level's.
  ScratchLevelNumber* = 50

proc configPath*(): string = getConfigDir() / "catwalk" / "config.json"

const
  MaxRecentLimit* = 99
  MinGridThickness* = 0.5
  MaxGridThickness* = 5.0
  MinNearClip* = 0.1
  MaxNearClip* = 100.0

proc resetViewPrefs*(c: var Config) =
  ## The View and Mouse preferences' defaults (paths are left alone).
  c.brightness = 1
  c.gridOpacity = 0.5         # TrenchBroom's render/Grid/Alpha.
  c.fov = 70
  c.nearClip = 2              # Oni's own near plane (ONcMotoko_NearPlane).
  c.linearFilter = true
  c.lookSpeed = 0.5
  c.panSpeed = 0.5
  c.moveSpeed = 0.5
  (c.lookInvertX, c.lookInvertY, c.panInvertX, c.panInvertY) = (false, false, false, false)
  (c.invertWheel, c.moveTowardCursor) = (false, false)
  c.showTriangles = true
  c.gridColor = [255, 255, 255]
  c.gridColor3D = false
  c.gridThickness = 1

proc defaultConfig*(): Config =
  ## The AE folder and the game stay empty: the Setup window (setupwin.nim)
  ## asks for them on the first run.
  result = Config(projectsDir: getHomeDir() / "Documents/Oni Levels",
    mono: "mono", recentLimit: 12, mcpPort: DefaultMcpPort)
  result.resetViewPrefs()

proc loadConfig*(): Config =
  result = defaultConfig()
  # Settings saved before the rename are still picked up.
  for path in [configPath(), getConfigDir() / "oni-level-editor" / "config.json"]:
    if not fileExists(path): continue
    try:
      let j = parseFile(path)
      if j.hasKey("aeDir"): result.aeDir = j["aeDir"].getStr
      if j.hasKey("projectsDir"): result.projectsDir = j["projectsDir"].getStr
      # "launchScript" is the name configs had before the game could be Oni.exe itself.
      result.game = j{"game"}.getStr(j{"launchScript"}.getStr)
      if j.hasKey("mono"): result.mono = j["mono"].getStr
      if j.hasKey("customLevelsDir"): result.customLevelsDir = j["customLevelsDir"].getStr
      for d in j{"recentProjects"}.getElems: result.recentProjects.add d.getStr
      result.recentLimit = clamp(j{"recentLimit"}.getInt(result.recentLimit), 0, MaxRecentLimit)
      result.brightness = clamp(j{"brightness"}.getFloat(result.brightness), 0, 2)
      result.gridOpacity = clamp(j{"gridOpacity"}.getFloat(result.gridOpacity), 0, 1)
      result.fov = clamp(j{"fov"}.getFloat(result.fov), 30, 120)
      result.nearClip = clamp(j{"nearClip"}.getFloat(result.nearClip), MinNearClip, MaxNearClip)
      result.linearFilter = j{"linearFilter"}.getBool(result.linearFilter)
      result.lookSpeed = clamp(j{"lookSpeed"}.getFloat(result.lookSpeed), 0.01, 1)
      result.lookInvertX = j{"lookInvertX"}.getBool
      result.lookInvertY = j{"lookInvertY"}.getBool
      result.panSpeed = clamp(j{"panSpeed"}.getFloat(result.panSpeed), 0.01, 1)
      result.panInvertX = j{"panInvertX"}.getBool
      result.panInvertY = j{"panInvertY"}.getBool
      result.moveSpeed = clamp(j{"moveSpeed"}.getFloat(result.moveSpeed), 0.01, 1)
      result.invertWheel = j{"invertWheel"}.getBool
      result.moveTowardCursor = j{"moveTowardCursor"}.getBool
      result.showTriangles = j{"showTriangles"}.getBool(result.showTriangles)
      let gc = j{"gridColor"}
      if gc != nil and gc.kind == JArray and gc.len == 3:
        for i in 0 .. 2: result.gridColor[i] = clamp(gc[i].getInt, 0, 255)
      result.gridColor3D = j{"gridColor3D"}.getBool
      result.gridThickness = clamp(j{"gridThickness"}.getFloat(result.gridThickness),
                                   MinGridThickness, MaxGridThickness)
      result.mcpEnabled = j{"mcpEnabled"}.getBool
      result.mcpPort = clamp(j{"mcpPort"}.getInt(result.mcpPort), 1024, 65535)
      result.preloadLevel0 = j{"preloadLevel0"}.getBool
      let dirs = j{"importDirs"}
      if dirs != nil and dirs.kind == JObject:
        for k, v in dirs: result.importDirs[k] = v.getStr
      break
    except CatchableError: discard
  if getEnv("ONI_AE_DIR").len > 0: result.aeDir = getEnv("ONI_AE_DIR")

proc save*(c: Config) =
  createDir(configPath().parentDir)
  writeFile(configPath(), pretty(%*{"aeDir": c.aeDir, "projectsDir": c.projectsDir,
    "game": c.game, "mono": c.mono, "customLevelsDir": c.customLevelsDir,
    "recentProjects": c.recentProjects, "recentLimit": c.recentLimit,
    "brightness": c.brightness, "gridOpacity": c.gridOpacity, "fov": c.fov, "nearClip": c.nearClip,
    "linearFilter": c.linearFilter, "lookSpeed": c.lookSpeed, "lookInvertX": c.lookInvertX,
    "lookInvertY": c.lookInvertY, "panSpeed": c.panSpeed, "panInvertX": c.panInvertX,
    "panInvertY": c.panInvertY, "moveSpeed": c.moveSpeed, "invertWheel": c.invertWheel,
    "moveTowardCursor": c.moveTowardCursor, "showTriangles": c.showTriangles,
    "gridColor": c.gridColor, "gridColor3D": c.gridColor3D, "gridThickness": c.gridThickness,
    "mcpEnabled": c.mcpEnabled, "mcpPort": c.mcpPort, "preloadLevel0": c.preloadLevel0,
    "importDirs": c.importDirs}))

proc importDir*(c: Config, kind: string): string =
  ## Where an import's file dialog opens: the folder it last took files from, else home.
  let d = c.importDirs.getOrDefault(kind)
  if d.len > 0 and dirExists(d): d else: getHomeDir()

proc noteImportDir*(c: var Config, kind, dir: string) =
  ## Remembers (and saves) the folder an import took its files from.
  if dir.len == 0 or c.importDirs.getOrDefault(kind) == dir: return
  c.importDirs[kind] = dir
  try: c.save()
  except CatchableError: discard

proc noteOpened*(c: var Config, dir: string) =
  ## Moves dir to the front of the recent projects and saves the config.
  let d = dir.normalizedPath
  var keep = @[d]
  for r in c.recentProjects:
    if r != d and keep.len < max(50, c.recentLimit): keep.add r
  c.recentProjects = keep
  try: c.save()
  except CatchableError: discard

proc gameData*(c: Config): string = c.aeDir / "GameDataFolder"
proc oniSplit*(c: Config): string = c.aeDir / "Tools/OniSplit.exe"
proc customLevels*(c: Config): string =
  if c.customLevelsDir.len > 0: c.customLevelsDir else: c.gameData / "CustomLevels"

# --- Finding Oni ------------------------------------------------------------------------------

proc isAeDir*(dir: string): bool =
  ## An Oni AE install: OniSplit and the game data that Build works with.
  dir.len > 0 and fileExists(dir / "Tools/OniSplit.exe") and dirExists(dir / "GameDataFolder")

proc hasArklite*(aeDir: string): bool = fileExists(aeDir / "Arklite.dll")

proc gameExe*(aeDir: string): string =
  ## The Oni.exe that runs aeDir's game: AE's own, else the one in the Oni folder.
  for d in [aeDir, aeDir.parentDir]:
    if d.len > 0 and fileExists(d / "Oni.exe"): return d / "Oni.exe"

proc isExe*(path: string): bool = path.toLowerAscii.endsWith(".exe")

proc aeCandidates(): seq[string] =
  ## Where Oni's AE folder usually is: under the Program Files of a Wine prefix
  ## (plain Wine, Lutris and Heroic's ~/Games, Bottles, PlayOnLinux, Steam's
  ## Proton prefixes) or a copied folder; on Windows, in Program Files.
  const OniDirs = ["Program Files (x86)/Oni", "Program Files/Oni", "Games/Oni", "GOG Games/Oni", "Oni"]
  when defined(windows):
    for drive in 'C' .. 'Z':
      let root = $drive & ":\\"
      if not dirExists(root): continue
      for d in OniDirs: result.add root / d / "AE"
  else:
    let home = getHomeDir()
    var prefixes = @[home / ".wine"]
    for parent in [home / "Games", home / "Games/Heroic/Prefixes", home / "Games/Heroic/Prefixes/default",
                   home / ".local/share/wineprefixes", home / ".local/share/lutris/prefixes",
                   home / ".local/share/bottles/bottles",
                   home / ".var/app/com.usebottles.bottles/data/bottles/bottles",
                   home / ".PlayOnLinux/wineprefix"]:
      for kind, d in walkDir(parent):
        if kind in {pcDir, pcLinkToDir}: prefixes.add d
    for steam in [home / ".steam/steam/steamapps/compatdata", home / ".local/share/Steam/steamapps/compatdata"]:
      for kind, d in walkDir(steam):
        if kind in {pcDir, pcLinkToDir}: prefixes.add d / "pfx"
    for p in prefixes:
      if dirExists(p / "drive_c"):
        for d in OniDirs: result.add p / "drive_c" / d / "AE"
    for d in [home / "Games/Oni", home / "Oni", home / ".local/share/Oni", "/opt/Oni"]:
      result.add d / "AE"

proc detectOni*(): tuple[aeDir, game: string, found: seq[string]] =
  ## The AE install to use, the first with Arklite on it, else the first found;
  ## its Oni.exe (rather than any launch script) as the game; and every AE
  ## install seen.
  for d in aeCandidates():
    if d.isAeDir and d.normalizedPath notin result.found: result.found.add d.normalizedPath
  for d in result.found:
    if d.hasArklite:
      result.aeDir = d
      break
  if result.aeDir.len == 0 and result.found.len > 0: result.aeDir = result.found[0]
  if result.aeDir.len > 0: result.game = gameExe(result.aeDir)

proc winePrefixOf*(path: string): string =
  ## The Wine prefix path lies in (the folder holding its drive_c), else "".
  var d = path.parentDir
  while d.len > 1:
    if d.lastPathPart == "drive_c": return d.parentDir
    let up = d.parentDir
    if up == d: break
    d = up

proc gameLevels*(c: Config): seq[int] =
  ## Original game levels present in the game folder.
  for n in OriginalLevels:
    if fileExists(c.gameData / "level" & $n & "_Final.dat"): result.add n

proc catwalkCache*(): string =
  ## Where extracted game data is cached: ~/.cache/catwalk, on Windows
  ## %LOCALAPPDATA%\catwalk\cache (next to the logs).
  # Not getCacheDir("catwalk"): on Windows that is already catwalk\cache.
  when defined(windows): getCacheDir() / "catwalk" / "cache"
  else:
    let xdg = getEnv("XDG_CACHE_HOME")
    (if xdg.len > 0: xdg else: getHomeDir() / ".cache") / "catwalk"

proc libraryDir*(): string =
  ## The entity library (library.nim builds it).
  when defined(windows): getCacheDir() / "catwalk" / "library"  # %LOCALAPPDATA%
  else:
    let xdg = getEnv("XDG_DATA_HOME")
    (if xdg.len > 0: xdg else: getHomeDir() / ".local/share") / "catwalk" / "library"

proc moveOldDataDir*() =
  ## Catwalk 0.2.0 and older kept its Windows data a folder deeper, in
  ## %LOCALAPPDATA%\catwalk\cache, with the caches in cache\cache. Moves it up
  ## once. What can't be moved (an older Catwalk still running has it open)
  ## stays where it is, and the caches are made again.
  when defined(windows):
    proc rename(src, dst: string) =
      # Whole or not at all: moveDir would copy and delete when a file in
      # src is open, leaving half of it in each place.
      if dirExists(dst) or fileExists(dst): return
      discard moveFileExW(newWideCString(src), newWideCString(dst), 0)
    let root = getCacheDir() / "catwalk"
    let old = root / "cache"
    for name in ["library", "logs", "library.log", "library.lock"]:
      if dirExists(old / name) or fileExists(old / name): rename(old / name, root / name)
    let inner = old / "cache"
    if not dirExists(inner): return
    for kind, path in walkDir(inner):
      let dst = old / path.extractFilename
      if dirExists(dst) or fileExists(dst):   # Made again since: this one is stale.
        try:
          if kind in {pcDir, pcLinkToDir}: removeDir(path) else: removeFile(path)
        except OSError: discard
      else:
        rename(path, dst)
    var empty = true
    for _ in walkDir(inner):
      empty = false
      break
    if empty:
      try: removeDir(inner)
      except OSError: discard

proc libraryDoorsDir*(): string = libraryDir() / "doors"

# Character classes (ONCC): every character of a class starts with its values
# (health, AI, sounds...). All of them are in level 0, extracted once to
# classCacheDir; a project keeps the ones it edits in classes/. The game finds
# a class by name in the instance files in load order (TMrInstance_GetDataPtr,
# 0x4232e0) and level 0 loads before the level, so a copy under the same name
# in the level would never be used: Build packs each edited class as
# <name>EditedSuffix and points the level's characters at that.
const EditedSuffix* = "_cw"

proc classCacheDir*(): string =
  catwalkCache() / "classes"

proc originalClassPath*(name: string): string = classCacheDir() / "ONCC" & name & ".xml"

# Particle classes work the same way (P3rGetParticleClass finds the first of a
# name too). The cache keeps level 0's under their lowercase names; so does a
# project's classes/, as BINA3RAP<name>.xml.
const ParticleFilePrefix = "BINA3RAP"

proc particleCacheDir*(): string =
  catwalkCache() / "particles"

# Previews: each game level is extracted once into the cache (level<n>/, kept
# while its .dat stays the same) and opened as a fresh copy (open-<pid>/), so
# nothing done during a preview reaches the cached level or the projects folder.
proc previewCacheDir*(): string =
  catwalkCache() / "preview"

proc processAlive*(pid: int): bool =
  ## Whether a process pid runs.
  when defined(windows):   # No /proc to look in.
    const QueryLimitedInformation = 0x1000'i32
    const StillActive = 259'i32
    let h = openProcess(QueryLimitedInformation, 0, pid.DWORD)
    if h == 0: return false
    var code: int32
    result = getExitCodeProcess(h, code) != 0 and code == StillActive
    discard closeHandle(h)
  else:
    dirExists("/proc/" & $pid)

proc previewWorkDir*(): string = previewCacheDir() / "open-" & $getCurrentProcessId()

proc originalParticlePath*(name: string): string = particleCacheDir() / "classes" / name.toLowerAscii & ".xml"

# --- project files -----------------------------------------------------------

proc oniDir*(p: Project): string = p.dir / "oni"
proc objectsDir*(p: Project): string = p.dir / "objects"
proc envDir*(p: Project): string = p.dir / "env"
proc imagesDir*(p: Project): string = p.envDir / "images"
proc photoPath*(p: Project): string =
  ## Take Photo's picture of the map; Build puts it next to the level for Arklite's
  ## Join page (level.ini [level] preview).
  p.dir / "preview.png"

# --- the game's textures ------------------------------------------------------
# env/images holds them only so the editor can show them: a built level never
# contains one. Build leaves them out, so the level names them (a placeholder
# the engine resolves by name), and level.ini's [textures] lists the game levels
# Arklite then lends them from, from the player's own game.

type
  DatInstance = object
    tag, name: string
    desc, nameAt: int      ## Descriptor number; where the name is in the file.
    flags: uint32

const
  DatUnique = 1'u32        ## No name.
  DatPlaceholder = 2'u32   ## A name and no data.

proc le32(d: string, at: int): uint32 =
  uint32(d[at].byte) or uint32(d[at + 1].byte) shl 8 or uint32(d[at + 2].byte) shl 16 or
    uint32(d[at + 3].byte) shl 24

proc datInstances(d: string): seq[DatInstance] =
  let count = d.le32(0x14).int
  let names = d.le32(0x28).int
  for i in 0 ..< count:
    let at = 0x40 + i * 20
    var x = DatInstance(desc: i, flags: d.le32(at + 16))
    if (x.flags and DatUnique) == 0:
      x.nameAt = names + d.le32(at + 8).int
      let stop = d.find('\0', x.nameAt)
      x.tag = d[x.nameAt .. x.nameAt + 3]
      x.name = d[x.nameAt + 4 .. stop - 1]
      result.add x

var levelTitleCache: tuple[stamp: string, titles: Table[int, string]]

proc levelTitles*(c: Config): Table[int, string] =
  ## The game levels' names (level number -> name), from level 0's ONLD
  ## instances: what Oni's Load Game list shows (u16 level at +0, name at +4).
  ## Reads only the instance table and those entries; cached while level 0 stays the same.
  let path = c.gameData / "level0_Final.dat"
  if not fileExists(path): return
  let stamp = $getFileSize(path) & " " & $getLastModificationTime(path).toUnix
  if levelTitleCache.stamp == stamp: return levelTitleCache.titles
  try:
    var f = open(path)
    defer: f.close()
    var head = newString(0x40)
    if f.readBuffer(head[0].addr, head.len) != head.len: return
    let count = head.le32(0x14).int
    let dataTable = head.le32(0x20).int
    var desc = newString(count * 20)
    if count == 0 or f.readBuffer(desc[0].addr, desc.len) != desc.len: return
    var entry = newString(96)
    for i in 0 ..< count:
      let at = i * 20
      # Tags are stored backwards in the descriptors.
      if desc[at .. at + 3] != "DLNO" or (desc.le32(at + 16) and DatPlaceholder) != 0: continue
      f.setFilePos(dataTable + desc.le32(at + 4).int)
      if f.readBuffer(entry[0].addr, entry.len) != entry.len: continue
      let level = entry[0].byte.int or entry[1].byte.int shl 8
      var stop = entry.find('\0', 4)
      if stop < 0: stop = entry.len
      let name = entry[4 ..< stop].strip
      if level > 0 and name.len > 0: result[level] = name
  except CatchableError:
    return
  levelTitleCache = (stamp, result)

proc hasLevel(dat: string): bool =
  ## The file holds a level (an ONLV with data), read from its instance table only.
  try:
    var f = open(dat)
    defer: f.close()
    var head = newString(0x40)
    if f.readBuffer(head[0].addr, head.len) != head.len: return false
    let count = head.le32(0x14).int
    if count <= 0 or count > 0x100000: return false
    var desc = newString(count * 20)
    if f.readBuffer(desc[0].addr, desc.len) != desc.len: return false
    for i in 0 ..< count:
      let at = i * 20
      # Tags are stored backwards in the descriptors.
      if desc[at .. at + 3] == "VLNO" and (desc.le32(at + 16) and DatPlaceholder) == 0: return true
  except CatchableError: discard
  false

var aeMapCache: tuple[stamp: string, maps: seq[int]]

proc aeMaps*(c: Config): seq[int] =
  ## AE maps: levels an AE package installed in the game folder, numbered
  ## files (level<N>_Final.dat) of no original level, as Arklite's Custom Game
  ## lists them. Only those with the level itself: an add-on whose level isn't
  ## installed leaves a file of its own pieces (Omega Tournament's extra music
  ## left a level 31 of one texture). Cached while those files stay the same
  ## (the welcome screen asks every frame).
  var files: seq[(int, string)]
  var stamp = c.gameData & ";"
  for f in walkFiles(c.gameData / "level*_Final.dat"):
    let n = f.extractFilename["level".len .. ^1].split('_')[0]
    if n.len == 0 or n.len > 3 or not n.allCharsInSet(Digits): continue
    let level = n.parseInt
    if level < 1 or level > 126 or level in OriginalLevels: continue
    try: stamp.add f.extractFilename & " " & $getFileSize(f) & " " & $getLastModificationTime(f).toUnix & ";"
    except CatchableError: continue
    files.add (level, f)
  if aeMapCache.stamp == stamp: return aeMapCache.maps
  for (level, f) in files:
    if level notin result and f.hasLevel: result.add level
  result.sort
  aeMapCache = (stamp, result)

var levelEnvCache: tuple[stamp: string, envs: Table[string, int]]

proc levelEnvs*(c: Config): Table[string, int] =
  ## The game levels' environment names (lowercase; also their IGMD folders)
  ## -> level number: the name of the ONLV instance in each levelN_Final.dat.
  ## Reads only the instance tables and name tables; cached while the files stay the same.
  var files: seq[(int, string)]
  var stamp = ""
  for f in walkFiles(c.gameData / "level*_Final.dat"):
    let n = f.extractFilename
    try:
      let level = parseInt(n["level".len ..< n.len - "_Final.dat".len])
      if level == 0: continue
      files.add (level, f)
      stamp.add n & " " & $getFileSize(f) & " " & $getLastModificationTime(f).toUnix & ";"
    except CatchableError: discard
  if levelEnvCache.stamp == stamp: return levelEnvCache.envs
  for (level, path) in files:
    try:
      var f = open(path)
      defer: f.close()
      var head = newString(0x40)
      if f.readBuffer(head[0].addr, head.len) != head.len: continue
      let count = head.le32(0x14).int
      let namesAt = head.le32(0x28).int
      let namesLen = head.le32(0x2c).int
      var desc = newString(count * 20)
      if count == 0 or f.readBuffer(desc[0].addr, desc.len) != desc.len: continue
      var names = newString(namesLen)
      f.setFilePos(namesAt)
      if namesLen == 0 or f.readBuffer(names[0].addr, names.len) != names.len: continue
      for i in 0 ..< count:
        let at = i * 20
        # Tags are stored backwards in the descriptors.
        if desc[at .. at + 3] != "VLNO" or (desc.le32(at + 16) and DatUnique) != 0: continue
        let n = desc.le32(at + 8).int
        let stop = names.find('\0', n)
        if n < 0 or stop < 0: continue
        let env = names[n + "ONLV".len ..< stop]
        if env.len > 0: result[env.toLowerAscii] = level
    except CatchableError:
      continue
  levelEnvCache = (stamp, result)

var projectInfoCache: Table[string, tuple[stamp: string, title: string, level: int, scratch: bool]]

proc projectInfo*(dir: string): tuple[title: string, level: int, scratch: bool] =
  ## A project's title, game level and whether it was made from scratch, read
  ## from its project.json (cached until that changes).
  let path = dir / "project.json"
  try:
    let stamp = $getLastModificationTime(path).toUnix & " " & $getFileSize(path)
    if dir in projectInfoCache and projectInfoCache[dir].stamp == stamp:
      let c = projectInfoCache[dir]
      return (c.title, c.level, c.scratch)
    let j = parseFile(path)
    result = (j{"title"}.getStr(dir.lastPathPart), j{"levelNumber"}.getInt, j{"scratch"}.getBool)
    if result.title.len == 0: result.title = dir.lastPathPart
    projectInfoCache[dir] = (stamp, result.title, result.level, result.scratch)
  except CatchableError:
    result = (dir.lastPathPart, 0, false)

proc gameTextures(gameData: string, first: int, enabled: seq[string]): Table[string, (string, int)] =
  ## Every texture the game can lend the level, by upper-case name: (its name, its level).
  ## Level 0 and then the project's own level win, as in the game; then the game levels whose
  ## Texture Collections are enabled, in the Texture Browser's order (a texture the browser
  ## shows under one collection is taken from that level: 2026-12-05, Versus's
  ## AIR_STAIRWALL_LOB1, picked from level 4, was left to level 31, a mod's, found first on
  ## disk); then the levels every Oni has (OriginalLevels). A level no one enabled that not
  ## every Oni has (a mod's, on some PCs only) never lends one: those textures are packed with
  ## the level.
  var levels = @[0, first]
  for id in enabled:
    if id.startsWith("game:") and id["game:".len .. ^1].allCharsInSet(Digits) and id.len > "game:".len:
      let n = parseInt(id["game:".len .. ^1])
      if n notin levels: levels.add n
  for n in OriginalLevels:
    if n notin levels: levels.add n
  for level in levels:
    let path = gameData / &"level{level}_Final.dat"
    if not fileExists(path): continue
    for x in datInstances(readFile(path)):
      if x.tag in ["TXMP", "TXAN"] and (x.flags and DatPlaceholder) == 0 and
         x.name.toUpperAscii notin result:
        result[x.name.toUpperAscii] = (x.name, level)

proc dropGameTextures(work: string, game: Table[string, (string, int)]) =
  for pattern in ["TXMP*.oni", "TXAN*.oni"]:
    for f in walkFiles(work / pattern):
      if f.splitFile.name[4 .. ^1].decodeUrl(false).toUpperAscii in game: removeFile(f)

proc textureLevels(dat: string, game: Table[string, (string, int)]): seq[int] =
  ## The game levels the built level's placeholders need. Names are found with
  ## strcmp in the game, so one packed in another case (doors') gets the game's,
  ## and the name table, which the game searches, is sorted again.
  var d = readFile(dat)
  var fixed = false
  var missing: seq[string]
  for x in datInstances(d):
    if x.tag != "TXMP" or (x.flags and DatPlaceholder) == 0: continue
    let key = x.name.toUpperAscii
    if key notin game:
      missing.add x.name
      continue
    let (name, level) = game[key]
    if name != x.name:
      for i, ch in name: d[x.nameAt + 4 + i] = ch
      fixed = true
    if level != 0 and level notin result: result.add level
  if missing.len > 0:
    raise newException(ValueError, "textures the game doesn't have: " & missing.join(", "))
  if fixed:
    let all = datInstances(d)
    let table = 0x40 + d.le32(0x14).int * 20
    var order = all
    order.sort(proc(a, b: DatInstance): int =
      cmp(a.tag & a.name, b.tag & b.name))
    if order.len != d.le32(0x18).int:
      raise newException(ValueError, "unexpected name table in " & dat)
    for i, x in order:
      for b in 0 .. 3: d[table + i * 8 + b] = char((x.desc shr (b * 8)) and 0xff)
    writeFile(dat, d)
proc markersDir*(p: Project): string = p.envDir / "markers"
proc buildDir*(p: Project): string = p.dir / "build"
proc logPath*(p: Project): string = p.dir / "build" / "last-job.log"
proc bnvDae*(p: Project): string = p.envDir / p.envName & "_bnv.dae"
proc geometryPath*(p: Project): string = p.dir / "geometry.json"
proc lightsPath*(p: Project): string = p.dir / "lights.xml"

const
  HiddenFile* = "hidden.json"
  GeometryLayer* = "GEOM"       ## The Map panel's Geometry layer (its other layers are object tags).

type HiddenState* = object
  ## What's hidden besides pieces (geometry.json keeps those): objects by "TAG:id",
  ## and the Map panel's hidden layers. Build leaves all of it out.
  objects*: HashSet[string]
  layers*: HashSet[string]
  locked*: HashSet[string]    ## Objects locked on the Map panel ("TAG:id"); Build ignores it.
  shown*: HashSet[string]     ## Objects shown on their own in a hidden layer ("TAG:id"): built.

proc hiddenKey*(tag: string, id: int): string = tag & ":" & $id

proc leftOut*(h: HiddenState, tag: string, id: int): bool =
  ## Whether Build leaves this object out: it is hidden, or its layer is and it
  ## isn't shown on its own.
  let key = hiddenKey(tag, id)
  key in h.objects or (tag in h.layers and key notin h.shown)

proc leftOut*(h: HiddenState, o: LevelObject): bool =
  ## leftOut for an object of the level: decals go by the Decals layer.
  let key = hiddenKey(o.tag, o.id)
  key in h.objects or (o.layer in h.layers and key notin h.shown)

proc loadHidden*(dir: string): HiddenState =
  ## <project>/hidden.json; nothing hidden when there's none. Raises when it
  ## can't be read, so Build never builds what was meant to stay out.
  let path = dir / HiddenFile
  if not fileExists(path): return
  try:
    let j = parseFile(path)
    for e in j{"objects"}.getElems:
      let k = e.getElems
      if k.len == 2: result.objects.incl hiddenKey(k[0].getStr, k[1].getInt)
    for e in j{"layers"}.getElems: result.layers.incl e.getStr
    for e in j{"locked"}.getElems:
      let k = e.getElems
      if k.len == 2: result.locked.incl hiddenKey(k[0].getStr, k[1].getInt)
    for e in j{"shown"}.getElems:
      let k = e.getElems
      if k.len == 2: result.shown.incl hiddenKey(k[0].getStr, k[1].getInt)
  except CatchableError as e:
    raise newException(IOError, "could not read " & path & ": " & e.msg)

proc loadHidden*(p: Project): HiddenState = loadHidden(p.dir)

proc saveHidden*(dir: string, objects: seq[(string, int)], layers: seq[string],
                 locked: seq[(string, int)] = @[], shown: seq[(string, int)] = @[]): bool =
  ## Writes hidden.json, or removes it when nothing is hidden or locked. True
  ## when that changed the file.
  let path = dir / HiddenFile
  if objects.len == 0 and layers.len == 0 and locked.len == 0 and shown.len == 0:
    if not fileExists(path): return false
    removeFile(path)
    return true
  var objs = newJArray()
  for (tag, id) in objects: objs.add %*[tag, id]
  var j = %*{"version": 1, "objects": objs, "layers": layers}
  if locked.len > 0:
    var lk = newJArray()
    for (tag, id) in locked: lk.add %*[tag, id]
    j["locked"] = lk
  if shown.len > 0:
    var sh = newJArray()
    for (tag, id) in shown: sh.add %*[tag, id]
    j["shown"] = sh
  let text = pretty(j)
  if fileExists(path) and readFile(path) == text: return false
  writeFile(path, text)
  true

proc hasGeometry*(p: Project): bool = fileExists(p.geometryPath)
proc baseTexturesPath*(p: Project): string = p.dir / "base-textures.txt"
proc classesDir*(p: Project): string = p.dir / "classes"
proc classPath*(p: Project, name: string): string = p.classesDir / "ONCC" & name & ".xml"
proc particlePath*(p: Project, name: string): string =
  p.classesDir / ParticleFilePrefix & name.toLowerAscii & ".xml"
proc skyDir*(): string =
  catwalkCache() / "sky"

proc skyFace*(sky, face: string): string = skyDir() / sky / face & ".tga"

proc customSkyDir*(p: Project, sky: string): string = p.dir / "sky" / sky
proc isCustomSky*(p: Project, sky: string): bool =
  sky.len > 0 and fileExists(p.customSkyDir(sky) / SkyFaces[0] & ".tga")

proc levelSkyDir*(p: Project, sky: string): string =
  ## The level's own sky, when it isn't one of level 0's (an AE map's), as
  ## import found it: its faces and onsk.xml, for the views and graded copies.
  p.dir / "levelsky" / sky

proc isLevelSky*(p: Project, sky: string): bool =
  sky.len > 0 and not p.isCustomSky(sky) and fileExists(p.levelSkyDir(sky) / SkyFaces[0] & ".tga")

proc levelSkies*(p: Project): seq[string] =
  for d in walkDirs(p.dir / "levelsky" / "*"):
    if p.isLevelSky(d.lastPathPart): result.add d.lastPathPart
  result.sort

proc builtSky*(p: Project): string =
  ## The sky the built level links. A sky of level 0 with its own brightness
  ## or tint gets a copy of its own, or it would change for every level.
  if p.sky.len > 0 and not p.isCustomSky(p.sky) and not p.skyGrade.isPlain: "cw_" & p.sky & "_graded"
  else: p.sky

proc customSkies*(p: Project): seq[string] =
  ## Skies imported into this project.
  for d in walkDirs(p.dir / "sky" / "*"):
    if p.isCustomSky(d.lastPathPart): result.add d.lastPathPart
  result.sort

proc save*(p: Project) =
  writeFile(p.dir / "project.json", pretty(%*{"title": p.title, "envName": p.envName,
    "sky": p.sky, "levelNumber": p.levelNumber, "source": p.source,
    "geometryEdited": p.geometryEdited, "startSavePoint": p.startSavePoint,
    "startSpawn": p.startSpawn,
    "scratch": p.scratch, "music": p.music, "musicVolume": p.musicVolume,
    "skyBrightness": p.skyGrade.brightness, "skyBlend": $p.skyGrade.blend, "skyTint": p.skyGrade.tint,
    "autoBake": p.autoBake, "ambient": p.ambient, "softShadows": p.softShadows,
    "bounces": p.bounces, "bounceStrength": p.bounceStrength, "bounceTint": p.bounceTint, "autoBounce": p.autoBounce,
    "fitLight": p.fitLight,
    "customTextures": p.customTextures,
    "adoptedTextures": p.adoptedTextures, "textureCollections": p.textureCollections, "textureSources": p.textureSources,
    "textureOrigins": p.textureOrigins,
    "textureFilters": (block:
      var j = newJObject()
      for n, f in p.texFilters: j[n] = f.toJson
      j),
    "credits": (block:
      var j = newJObject()
      for cls, c in p.credits: j[cls] = %*{"text": c.text, "file": c.file}
      j),
    "fog": (if p.fog.custom: %*{"color": p.fog.color.mapIt(round(it.float, 4)), "start": round(p.fog.start.float, 4),
                                "end": round(p.fog.finish.float, 4)} else: newJNull())}))

proc globOni*(dir, prefix: string): seq[string] =
  for p in walkFiles(dir / prefix & "*.oni"): result.add p
  result.sort

proc findSky(p: Project): string =
  let onsk = globOni(p.oniDir, "ONSK")
  if onsk.len > 0: onsk[0].splitFile.name["ONSK".len .. ^1] else: ""

proc openProject*(dir: string): Project =
  let j = parseFile(dir / "project.json")
  result = Project(dir: dir, folder: dir.lastPathPart, title: j{"title"}.getStr(dir.lastPathPart),
    envName: j{"envName"}.getStr, sky: j{"sky"}.getStr, levelNumber: j{"levelNumber"}.getInt(1),
    source: j{"source"}.getStr, geometryEdited: j{"geometryEdited"}.getBool,
    startSavePoint: j{"startSavePoint"}.getInt, startSpawn: j{"startSpawn"}.getInt, scratch: j{"scratch"}.getBool,
    music: j{"music"}.getStr, musicVolume: j{"musicVolume"}.getFloat(DefaultMusicVolume),
    autoBake: j{"autoBake"}.getBool, ambient: DefaultAmbient, skyGrade: PlainSky,
    softShadows: j{"softShadows"}.getFloat, bounces: clamp(j{"bounces"}.getInt, 0, MaxBounces),
    bounceStrength: clamp(j{"bounceStrength"}.getFloat(DefaultBounceStrength), 0, MaxBounceStrength),
    bounceTint: j{"bounceTint"}.getBool(true), autoBounce: j{"autoBounce"}.getBool(true),
    fitLight: j{"fitLight"}.getBool(false))   # levels from before Fit light to faces keep their bake
  let amb = j{"ambient"}.getElems
  if amb.len == 3:
    for i in 0 .. 2: result.ambient[i] = clamp(amb[i].getInt, 0, 255)
  # No sky in a project saved before levels could choose None: it wasn't read yet.
  if j.hasKey("skyBrightness"): result.skyGrade.brightness = j["skyBrightness"].getFloat.float32
  if j.hasKey("skyTint") and j["skyTint"].len == 3:
    for k in 0 .. 2: result.skyGrade.tint[k] = j["skyTint"][k].getInt
  for b in SkyBlend:
    if $b == j{"skyBlend"}.getStr: result.skyGrade.blend = b
  if result.sky.len == 0 and not result.scratch and not j.hasKey("textureCollections"):
    result.sky = result.findSky
  for t in j{"customTextures"}.getElems: result.customTextures.add t.getStr
  for t in j{"adoptedTextures"}.getElems: result.adoptedTextures.add t.getStr
  for t in j{"textureCollections"}.getElems: result.textureCollections.add t.getStr
  for t in j{"textureSources"}.getElems: result.textureSources.add t.getStr
  let origins = j{"textureOrigins"}
  if origins != nil and origins.kind == JObject:
    for k, v in origins: result.textureOrigins[k] = v.getStr
  let tf = j{"textureFilters"}
  if tf != nil and tf.kind == JObject:
    for k, v in tf: result.texFilters[k] = texFilterFrom(v)
  let cr = j{"credits"}
  if cr != nil and cr.kind == JObject:
    for k, v in cr:
      let text = cleanCredit(v{"text"}.getStr)
      if text.len > 0: result.credits[k] = Credit(text: text, file: v{"file"}.getStr)
  let fog = j{"fog"}
  if fog != nil and fog.kind == JObject:
    result.fog = DefaultFog
    result.fog.custom = true
    let c = fog{"color"}
    if c != nil and c.kind == JArray and c.len == 3:
      for k in 0 .. 2: result.fog.color[k] = clamp(c[k].getFloat(0.25), 0, 1).float32
    result.fog.start = clamp(fog{"start"}.getFloat(DefaultFog.start), 0, 1).float32
    result.fog.finish = clamp(fog{"end"}.getFloat(DefaultFog.finish), 0, 1).float32
  if not j.hasKey("textureCollections"): result.textureCollections = @["level", "custom"]

proc isProject*(dir: string): bool = fileExists(dir / "project.json")

proc listProjects*(c: Config): seq[string] =
  if dirExists(c.projectsDir):
    for kind, path in walkDir(c.projectsDir):
      if kind in {pcDir, pcLinkToDir} and path.isProject: result.add path
  # Most recently opened first; projects never opened here by when they were last saved.
  proc key(path: string): (int, float) =
    let i = c.recentProjects.find(path.normalizedPath)
    if i >= 0: return (i, 0.0)
    try: (int.high, -getLastModificationTime(path / "project.json").toUnixFloat)
    except OSError: (int.high, 0.0)
  result.sort(proc(x, y: string): int = cmp((key(x), x), (key(y), y)))

proc savePoints*(p: Project): seq[int] =
  ## Save points the level's scripts handle ("if (save_point eq N)" and the like).
  var found: HashSet[int]
  for f in walkDirRec(p.dir / "IGMD"):
    if not (f.endsWith(".bsl") or f.endsWith(".bslx")): continue
    for digits in savePointNumbers(readFile(f)):
      try:
        let n = parseInt(digits)
        if n > 0 and n < 10: found.incl n
      except ValueError: discard
  for n in found: result.add n
  result.sort

const TrainingSavePoint* = -1  ## startSavePoint for level 1's Combat Training.

proc hasTraining*(p: Project): bool =
  ## Level 1's save point 0 is Combat Training; the Warehouse itself starts at save point 1.
  p.levelNumber == 1 and not p.scratch

proc gameSavePoint*(p: Project): int =
  ## The save point Oni starts at for startSavePoint (0 = the level's beginning).
  if not p.hasTraining: p.startSavePoint
  elif p.startSavePoint == TrainingSavePoint: 0
  else: max(p.startSavePoint, 1)

proc startLabel*(p: Project, sp: int): string =
  if sp == 0: "Start: beginning"
  elif sp == TrainingSavePoint: "Start: Combat Training"
  else: &"Start: save point {sp}"

proc oniSplitCmd*(c: Config): seq[string] =
  ## How OniSplit.exe is started: with Mono on Linux; on Windows it is a .NET
  ## program of its own.
  when defined(windows): @[c.oniSplit]
  else: @[c.mono, c.oniSplit]

proc splitArgs*(c: Config, args: varargs[string]): seq[string] =
  result = c.oniSplitCmd
  for a in args: result.add a

proc mergeInto*(src, dst: string) =
  ## Moves src's files into dst (keeping those dst has), then removes src.
  if not dirExists(src): return
  for f in walkDirRec(src, relative = true):
    let d = dst / f
    if not fileExists(d):
      createDir(d.parentDir)
      moveFile(src / f, d)
  removeDir(src)

proc typeDir*(dir, tag: string): string =
  ## Where exportTypes leaves the instances of a type it keeps apart.
  dir / "export-" & tag

proc exportTypes*(c: Config, label, dat, dir: string, types: openArray[string],
                  apart: openArray[string] = []): seq[Step] =
  ## The instances of these types in dat, exported side by side: much faster
  ## than the whole .dat. The first type (the largest) goes straight to dir;
  ## the others to folders of their own (typeDir), as an export can bring a
  ## few instances of another type and two OniSplits writing one file fail.
  ## Those are moved into dir after, unless kept apart: OniSplit finds the
  ## instances a file links to next to it, but each move takes a while.
  let types = @types
  let apart = @apart
  @[parallel(label, proc(): seq[FileCommand] =
      for i, t in types:
        let to = if i == 0: dir else: typeDir(dir, t)
        result.add (c.splitArgs("-export:" & t, to, dat), newSeq[string]())),
    action(label & ": collecting", proc() =
      for t in types[1 .. ^1]:
        if t notin apart: mergeInto(typeDir(dir, t), dir))]

proc copyTree(src, dst: string) =
  if dirExists(dst): removeDir(dst)
  copyDir(src, dst)

proc copyCreated(src, dst: string) =
  ## Copies what OniSplit -create wrote for an ONLV into dst, replacing files
  ## (hardlinks to the project's copies). Not only the ONLV: -extract:xml turns
  ## the M3GMs embedded in a built ONLV (door panels) into .dae files, and
  ## -create imports those as separate named M3GMs the ONLV links to. Leaving
  ## them out left the OBOA's geometry link empty: the game crashed at 0x439b06
  ## (FUN_00439910, reading the geometry) when the door started to open.
  for f in walkFiles(src / "*.oni"):
    let d = dst / f.extractFilename
    if fileExists(d): removeFile(d)
    copyFile(f, d)

# --- jobs --------------------------------------------------------------------

proc geometrySteps*(c: Config, p: Project): seq[Step] =
  ## Dumps the level's AKEV to XML and converts it to geometry.json.
  let xmlDir = p.buildDir / "akev"
  @[
    commandFiles("Reading geometry", proc(): FileCommand =
      if dirExists(xmlDir): removeDir(xmlDir)
      (c.splitArgs("-extract:xml", xmlDir), globOni(p.oniDir, "AKEV"))),
    action("Converting geometry", proc() =
      var xmls: seq[string]
      for f in walkFiles(xmlDir / "AKEV*.xml"): xmls.add f
      if xmls.len == 0: raise newException(IOError, "OniSplit wrote no AKEV XML")
      let g = importAkevXml(xmls[0])
      g.separateObjectPoints()
      g.save(p.geometryPath)
      writeFile(p.baseTexturesPath, g.textureNames.join("\n") & "\n")
      removeDir(xmlDir))]

proc geometryJob*(c: Config, p: Project, onDone: proc()): Job =
  ## For projects made before Catwalk edited geometry.
  newJob("Preparing geometry", p.logPath, geometrySteps(c, p) & @[action("Done", onDone)])

proc levelSkySteps(c: Config, p: Project): seq[Step] =
  ## The level's own sky, when it isn't one of level 0's (an AE map's), into
  ## levelSkyDir: what the views draw and a graded copy starts from. Its faces
  ## come out as level 0's do (sky.nim skyCacheJob). Level 0's skies: nothing.
  let work = p.buildDir / "levelsky"
  var faces: seq[(string, string)]   # TXMP instance name, face
  proc ownSky(): string =
    if p.sky.len > 0 and p.sky notin Skies and fileExists(p.oniDir / "ONSK" & p.sky & ".oni"): p.sky
    else: ""
  @[
    command("Reading the level's sky", proc(): seq[string] =
      if dirExists(work): removeDir(work)
      let sky = ownSky()
      if sky.len == 0: return
      createDir(work / "xml")
      createDir(work / "tga")
      c.splitArgs("-extract:xml", work / "xml", p.oniDir / "ONSK" & sky & ".oni")),
    commandFiles("Extracting the level's sky", proc(): FileCommand =
      let sky = ownSky()
      let xml = work / "xml" / "ONSK" & sky & ".xml"
      if sky.len == 0 or not fileExists(xml): return
      result.head = c.splitArgs("-extract:tga", work / "tga")
      let x = readFile(xml)
      let a = x.find("<SkyboxTextures>")
      let b = x.find("</SkyboxTextures>")
      if a < 0 or b < a: return
      var i = a
      for k in 0 .. SkyFaces.len:   # The five faces, then the bottom.
        let s = x.find("<Link>", i)
        if s < 0 or s > b: break
        let e = x.find("</Link>", s)
        if e < 0: break
        let link = x[s + "<Link>".len ..< e].strip
        if link.len > 0 and fileExists(p.oniDir / link & ".oni"):
          faces.add (link, if k < SkyFaces.len: SkyFaces[k] else: SkyBottom)
          result.files.add p.oniDir / link & ".oni"
        i = e),
    action("Keeping the level's sky", proc() =
      let sky = ownSky()
      if sky.len > 0 and faces.len > 0:
        let dst = p.levelSkyDir(sky)
        createDir(dst)
        for (link, face) in faces:
          let f = work / "tga" / link & ".tga"
          if fileExists(f): moveFile(f, dst / face & ".tga")
        copyFile(work / "xml" / "ONSK" & sky & ".xml", dst / "onsk.xml")
      if dirExists(work): removeDir(work))]

proc importSteps(c: Config, levelNumber: int, dir, folder, title: string,
                 onDone: proc(p: Project)): seq[Step] =
  ## Copies game level <levelNumber> into the new project folder dir.
  let
    dat = c.gameData / "level" & $levelNumber & "_Final.dat"
    p = Project(dir: dir, folder: folder, title: title, levelNumber: levelNumber,
                source: "level" & $levelNumber & "_Final", ambient: DefaultAmbient, skyGrade: PlainSky,
                bounceStrength: DefaultBounceStrength, bounceTint: true, autoBounce: true, fitLight: true,
                textureCollections: @["game:" & $levelNumber, "custom"])
  if dirExists(dir): raise newException(IOError, "A project named " & folder & " already exists")
  if not fileExists(dat): raise newException(IOError, "Not found: " & dat)
  createDir(dir)
  var steps = @[
    command("Exporting instances", proc(): seq[string] =
      c.splitArgs("-export", p.oniDir, dat)),
    action("Reading level name", proc() =
      let onlv = globOni(p.oniDir, "ONLV")
      if onlv.len == 0: raise newException(IOError, "no ONLV instance in " & dat)
      p.envName = onlv[0].splitFile.name["ONLV".len .. ^1]
      p.sky = p.findSky
      p.save())]
  steps.add levelSkySteps(c, p)
  steps.add @[
    commandFiles("Extracting objects", proc(): FileCommand =
      (c.splitArgs("-extract:xml", p.objectsDir), globOni(p.oniDir, "BINACJBO"))),
    commandFiles("Extracting textures and rooms", proc(): FileCommand =
      (c.splitArgs("-extract:dae", p.envDir), globOni(p.oniDir, "AKEV")))]
  steps.add geometrySteps(c, p)
  steps.add @[
    action("Copying scripts", proc() =
      let src = c.gameData / "IGMD" / p.envName
      if dirExists(src): copyTree(src, p.dir / "IGMD" / p.envName)),
    action("Done", proc() = onDone(p))]
  steps

proc importJob*(c: Config, levelNumber: int, folder, title: string,
                onDone: proc(p: Project)): Job =
  ## Copies game level <levelNumber> into <projects>/<folder>.
  let dir = c.projectsDir / folder
  let steps = importSteps(c, levelNumber, dir, folder, title, onDone)
  newJob("Importing level" & $levelNumber & "_Final", dir / "build" / "last-job.log", steps)

proc datStamp(dat: string): string =
  $getFileSize(dat) & " " & $getLastModificationTime(dat).toUnix

proc previewFolder*(levelNumber: int): string =
  ## The CustomLevels folder a preview of game level <levelNumber> builds to (and the
  ## autostart key): its own, so Play never writes over a project's build, and Arklite
  ## keeps its saves apart (AE/saves/<folder>.sav).
  "Level" & $levelNumber & "-Preview"

proc previewJob*(c: Config, levelNumber: int, onDone: proc(p: Project)): Job =
  ## Opens game level <levelNumber> to look at, without a project: extracts it
  ## into the cache the first time (or after the .dat changed), then opens a
  ## fresh copy of that.
  let
    cache = previewCacheDir()
    pristine = cache / "level" & $levelNumber
    dat = c.gameData / "level" & $levelNumber & "_Final.dat"
    work = previewWorkDir()
  if not fileExists(dat): raise newException(IOError, "Not found: " & dat)
  # Copies left by Catwalks that have quit.
  if dirExists(cache):
    for kind, d in walkDir(cache):
      let name = d.lastPathPart
      if kind == pcDir and name.startsWith("open-") and d != work:
        try:
          if not processAlive(parseInt(name["open-".len .. ^1])): removeDir(d)
        except ValueError, OSError: discard
  let open = action("Opening a copy", proc() =
    if dirExists(work): removeDir(work)
    copyDir(pristine, work)
    removeFile(work / ".stamp")
    let p = openProject(work)
    p.preview = true
    p.title = "Level " & $levelNumber
    p.folder = previewFolder(levelNumber)
    onDone(p))
  let stamp = datStamp(dat)
  var steps: seq[Step]
  if not (isProject(pristine) and fileExists(pristine / ".stamp") and
          readFile(pristine / ".stamp") == stamp):
    if dirExists(pristine): removeDir(pristine)
    steps = importSteps(c, levelNumber, pristine, "level" & $levelNumber, "Level " & $levelNumber,
                        proc(p: Project) = writeFile(pristine / ".stamp", stamp))
  steps.add open
  newJob("Previewing level " & $levelNumber, cache / "level" & $levelNumber & ".log", steps)

const PlayerStart = """<?xml version="1.0" encoding="utf-8"?>
<Oni>
  <Objects>
    <CHAR Id="1">
      <Header><Flags></Flags><Position>0 0 0</Position><Rotation>0 0 0</Rotation></Header>
      <OSD><Flags>IsPlayer</Flags><Class>konoko_generic</Class><Name>player</Name><Weapon></Weapon>
        <Scripts><Spawn></Spawn><Die></Die><Combat></Combat><Alarm></Alarm><Hurt></Hurt><Defeated></Defeated><OutOfAmmo></OutOfAmmo><NoPath></NoPath></Scripts>
        <AdditionalHealth>0</AdditionalHealth><Job><Type>None</Type><PatrolPathId>0</PatrolPathId></Job>
        <Behaviors><CombatId>0</CombatId><MeleeId>0</MeleeId><NeutralId>0</NeutralId></Behaviors>
        <Inventory><Ammo><Use>0</Use><Drop>0</Drop></Ammo><EnergyCell><Use>0</Use><Drop>0</Drop></EnergyCell><Hypo><Use>0</Use><Drop>0</Drop></Hypo><Shield><Use>0</Use><Drop>0</Drop></Shield><Invisibility><Use>0</Use><Drop>0</Drop></Invisibility></Inventory>
        <Team>Konoko</Team><AmmoPercentage>100</AmmoPercentage>
        <Alert><Initial>Lull</Initial><Minimal>Lull</Minimal><JobStart>Low</JobStart><Investigate>Medium</Investigate></Alert>
        <AlarmGroups>0</AlarmGroups><Pursuit><StrongUnseen>Look</StrongUnseen><WeakUnseen>Forget</WeakUnseen><StrongSeen>Look</StrongSeen><WeakSeen>Look</WeakSeen><Lost>ReturnToJob</Lost></Pursuit></OSD>
    </CHAR>
  </Objects>
</Oni>
"""

proc envNameFor*(folder: string): string =
  ## ONLV/AKEV and script folder name for a new level: the folder's letters and digits.
  for ch in folder:
    if ch in {'a'..'z', 'A'..'Z', '0'..'9', '_'}: result.add ch
  if result.len == 0 or result[0] in {'0'..'9'}: result = "Level" & result

proc levelTextureSteps(c: Config, n: int): seq[Step]
proc levelTexturesDir*(n: int): string
proc levelTexturesReady*(n: int): bool

proc newLevelJob*(c: Config, folder, title: string, textureLevels: seq[int], sky: string,
                  onDone: proc(p: Project)): Job =
  ## A new, empty level: a floor and a player start, with the given game
  ## levels' Texture Collections enabled (their textures stay there, extracted
  ## into the cache when they aren't yet; none: the floor has no texture until
  ## one is given from Texture Collections).
  let
    dir = c.projectsDir / folder
    p = Project(dir: dir, folder: folder, title: title, envName: envNameFor(folder), sky: sky,
                levelNumber: ScratchLevelNumber, source: "level" & $ScratchLevelNumber & "_Final",
                scratch: true, ambient: DefaultAmbient, skyGrade: PlainSky,
                bounceStrength: DefaultBounceStrength, bounceTint: true, autoBounce: true, fitLight: true,
                textureCollections: textureLevels.mapIt("game:" & $it) & @["custom"])
  if dirExists(dir): raise newException(IOError, "A project named " & folder & " already exists")
  for n in textureLevels:
    if not fileExists(c.gameData / "level" & $n & "_Final.dat"):
      raise newException(IOError, "Not found: " & c.gameData / "level" & $n & "_Final.dat")
  createDir(dir)
  var steps: seq[Step]
  for n in textureLevels:
    if not levelTexturesReady(n): steps.add levelTextureSteps(c, n)
  steps.add @[
    action("Creating level", proc() =
      var names: seq[string]
      for n in textureLevels:
        for f in walkFiles(levelTexturesDir(n) / "*.tga"): names.add f.splitFile.name
      names = names.deduplicate
      names.sort
      var floor = if names.len > 0: names[0] else: "NONE"
      if "WH_GREYFLOOR" in names: floor = "WH_GREYFLOOR"   # level 1's plain grey floor
      else:
        for n in names:
          if "FLOOR" in n.toUpperAscii:
            floor = n
            break
      let g = Geometry()
      discard g.addBox(vec3(-256, -16, -256), vec3(256, 0, 256), defaultAttr(floor),
                       proc(t: string): float32 = 64)
      g.save(p.geometryPath)
      # The marker textures (ghosts, triggers...): a game level's extraction brought them before.
      writeMarkerTextures(p.markersDir)
      createDir(p.objectsDir)
      writeFile(p.objectsDir / "BINACJBOCharacter.xml", PlayerStart)
      let igmd = p.dir / "IGMD" / p.envName
      createDir(igmd)
      writeFile(igmd / p.envName & "_main.bsl",
        "# " & p.title & ": level scripts. Oni runs main() when the level starts.\n\n" &
        "func void main(void)\n{\n\tgs_farclipplane_set 5000\n}\n")
      p.save()),
    action("Done", proc() = onDone(p))]
  newJob("Creating " & folder, dir / "build" / "last-job.log", steps)

# --- textures from outside -----------------------------------------------------

proc levelTexturesDir*(n: int): string =
  ## Game level n's environment textures, extracted for the Texture Browser.
  catwalkCache() / "textures" / "level" & $n

proc levelTexturesReady*(n: int): bool = fileExists(levelTexturesDir(n) / ".done")

const AnimMarker* = ".anim"   ## In a texture folder: its animated textures' frames were looked for.

proc ensureLevelAnims*(c: Config, n: int) =
  ## A level's texture cache from before animated textures: their frames, once.
  let dir = levelTexturesDir(n)
  if not levelTexturesReady(n) or fileExists(dir / AnimMarker): return
  try:
    discard extractLevelAnims(c.gameData, n, dir)
    writeFile(dir / AnimMarker, "")
  except CatchableError: discard

proc ensureProjectAnims*(c: Config, p: Project, collectionDirs: seq[string]) =
  ## A project's textures from before animated textures, once: a game level's
  ## project reads its own level's frames; any other texture takes a collection's
  ## frames when its TGA is the same picture.
  let marker = p.imagesDir / AnimMarker
  if not dirExists(p.imagesDir) or fileExists(marker): return
  try:
    if not p.scratch and p.levelNumber > 0:
      discard extractLevelAnims(c.gameData, p.levelNumber, p.imagesDir)
    for f in walkFiles(p.imagesDir / "*.tga"):
      if readTexAnim(f).frames > 1: continue
      for d in collectionDirs:
        let src = d / f.extractFilename
        if fileExists(animDir(src) / "anim.json") and fileExists(src) and readFile(src) == readFile(f):
          copyTexAnim(src, f)
          break
    writeFile(marker, "")
  except CatchableError: discard

proc levelTextureSteps(c: Config, n: int): seq[Step] =
  # A proc per level: closures made in a loop would share its variable.
  let dat = c.gameData / "level" & $n & "_Final.dat"
  let dir = levelTexturesDir(n)
  let src = dir / "work"
  @[action("Preparing level " & $n, proc() =
      if dirExists(dir): removeDir(dir)
      createDir(src)),
    command("Reading level " & $n, proc(): seq[string] = c.splitArgs("-export", src / "oni", dat)),
    commandFiles("Extracting textures of level " & $n, proc(): FileCommand =
      (c.splitArgs("-extract:dae", src / "env"), globOni(src / "oni", "AKEV"))),
    action("Collecting textures of level " & $n, proc() =
      for f in walkFiles(src / "env" / "images" / "*.tga"):
        if not f.extractFilename.startsWith("bnv_grid"): moveFile(f, dir / f.extractFilename)
      removeDir(src)
      discard extractLevelAnims(c.gameData, n, dir)
      writeFile(dir / AnimMarker, "")
      writeFile(dir / ".done", ""))]

proc levelTexturesJob*(c: Config, levels: seq[int], logPath: string): Job =
  ## Extracts the environment textures of the given game levels into the cache.
  var steps: seq[Step]
  for n in levels: steps.add levelTextureSteps(c, n)
  newJob("Extracting level textures", logPath, steps)

proc uiTexturesDir*(): string =
  ## Level 0's menu pictures, extracted for the Texture Browser.
  catwalkCache() / "textures" / "ui"

proc uiTexturesReady*(): bool = fileExists(uiTexturesDir() / ".done")

proc extractUiTextures*(c: Config): int =
  ## Writes the tiles of level 0's menu pictures (every TXMB: main menu, splash
  ## screen, Load Game and Options backgrounds, 640x480 each in 6 tiles) to
  ## uiTexturesDir; returns how many. Read straight from level0_Final: TXMB
  ## +0x1c tile count, +0x20 links (descriptor << 8 or 1); TXMP +0x88 flags,
  ## +0x8c width, +0x8e height, +0x90 format, +0x9c offset in the .raw.
  ## Like the game levels' textures, these are only previews: a built level
  ## names them, and the game finds them in the player's own level 0.
  let dat = readFile(c.gameData / "level0_Final.dat")
  let dataAt = dat.le32(0x20).int
  let count = dat.le32(0x14).int
  proc start(desc: int): int = dataAt + dat.le32(0x40 + desc * 20 + 4).int - 8
  let dir = uiTexturesDir()
  if dirExists(dir): removeDir(dir)
  createDir(dir)
  var raw = open(c.gameData / "level0_Final.raw")
  defer: raw.close()
  var byDesc: Table[int, DatInstance]
  for x in datInstances(dat): byDesc[x.desc] = x
  for x in datInstances(dat):
    if x.tag != "TXMB" or (x.flags and DatPlaceholder) != 0: continue
    let at = start(x.desc)
    for i in 0 ..< dat.le32(at + 0x1c).int:
      let desc = int(dat.le32(at + 0x20 + i * 4) shr 8)
      if desc notin 0 ..< count or desc notin byDesc: continue
      let t = byDesc[desc]
      if t.tag != "TXMP" or (t.flags and DatPlaceholder) != 0: continue
      let s = start(desc)
      let (w, h) = (int(dat.le32(s + 0x8c) and 0xffff), int(dat.le32(s + 0x8c) shr 16))
      let format = dat.le32(s + 0x90).int
      let size = txmpDataSize(w, h, format)
      if size <= 0 or w <= 0 or h <= 0: continue
      var pixels = newString(size)
      raw.setFilePos(dat.le32(s + 0x9c).int64)
      if raw.readBuffer(pixels[0].addr, size) != size: continue
      writeTga(dir / t.name & ".tga", decodeTxmp(pixels, w, h, format))
      inc result
  writeFile(dir / ".done", "")

proc fitPicture*(src, dst: string, square = false) =
  ## src as a picture Oni can show, at dst (see pictures.nim).
  let img = readPicture(src)
  var (w, h) = fittedSize(img.width, img.height)
  if square: (w, h) = (max(w, h), max(w, h))
  writeTga(dst, img.resized(w, h))

proc pictureSteps(c: Config, label, src, work: string, use: proc(file: string)): seq[Step] =
  ## Reads a picture and calls use with a file readPicture takes: OniSplit
  ## turns the formats Catwalk doesn't read into a TGA first.
  if src.splitFile.ext.toLowerAscii[1 .. ^1] notin OniSplitFormats:
    return @[action(label, proc() = use(src))]
  let (txmp, tga) = (work / "txmp", work / "tga")
  @[action("Preparing " & label, proc() =
      if dirExists(work): removeDir(work)
      createDir(txmp)),
    command("Reading " & label, proc(): seq[string] =
      c.splitArgs("-create:txmp", txmp, "-large", src)),
    commandFiles("Converting " & label, proc(): FileCommand =
      (c.oniSplitCmd & @["-extract:tga", tga], globOni(txmp, "TXMP"))),
    action(label, proc() =
      for f in walkFiles(tga / "*.tga"):
        use(f)
        break
      removeDir(work))]

proc importTexturesJob*(c: Config, p: Project, files: seq[string],
                        onDone: proc(names: seq[string])): Job =
  ## Copies pictures into env/images as textures, named CW_<NAME> so that no
  ## game texture takes their place: the game finds instances by name and
  ## level 0 is searched first. An existing texture is never overwritten.
  var names = new seq[string]
  var origins = new Table[string, string]
  proc steps(i: int, file: string): seq[Step] =
    pictureSteps(c, file.extractFilename, file, p.buildDir / "import" / $i, proc(f: string) =
      let base = "CW_" & safeName(file)
      var name = base
      var n = 2
      while fileExists(p.imagesDir / name & ".tga"):
        name = base & "_" & $n
        inc n
      createDir(p.imagesDir)   # A level made with no textures has no env/images yet.
      fitPicture(f, p.imagesDir / name & ".tga")
      names[].add name
      origins[][name] = file.absolutePath)
  var all: seq[Step]
  for i, file in files: all.add steps(i, file)
  all.add action("Done", proc() =
    p.customTextures.add names[]
    for k, v in origins[]: p.textureOrigins[k] = v
    p.save()
    onDone(names[]))
  newJob("Importing textures", p.logPath, all)

# --- decals from pictures ---------------------------------------------------------
# A picture becomes a decal class of the project: its texture TXMPCW_DC_<NAME>
# in oni/ (packed with the level as is), and the class d_CW_<NAME> in classes/
# (new, so Build packs it as an edited class, d_CW_<NAME>_cw). The class is the
# game's decal class layout (every stock decal is d_WH_DCTRBND but for its name
# and texture). decals/ keeps the fitted picture, a preview and <TEX>.json.

const
  DecalTexturePrefix* = "CW_DC_"
  DecalClassPrefix* = "d_CW_"
  MaxDecalTextureName = 31   ## P3tAppearance.instance is 32 bytes.
  DecalWidth* = 10'f32
    ## An imported decal's width (or height, if taller) in world units, to begin with.
  DecalClassXml = """<?xml version="1.0" encoding="utf-8"?>
<Oni>
    <Particle Name="$1">
        <Options>
            <Lifetime>0</Lifetime>
            <DisableDetailLevel>Never</DisableDetailLevel>
            <Decorative>true</Decorative>
            <CollideWithWalls>false</CollideWithWalls>
            <CollideWithChars>false</CollideWithChars>
            <InitiallyHidden>false</InitiallyHidden>
            <DrawAsSky>false</DrawAsSky>
            <DontAttractThroughWalls>false</DontAttractThroughWalls>
            <ExpireOnCutscene>false</ExpireOnCutscene>
            <DieOnCutscene>false</DieOnCutscene>
            <LockPositionToLink>false</LockPositionToLink>
            <CollisionRadius>0</CollisionRadius>
            <AIDodgeRadius>0</AIDodgeRadius>
            <AIAlertRadius>0</AIAlertRadius>
            <FlyBySoundName />
        </Options>
        <Properties>
            <HasVelocity>false</HasVelocity>
            <HasOrientation>false</HasOrientation>
            <HasPositionOffset>false</HasPositionOffset>
            <HasAttachmentMatrix>false</HasAttachmentMatrix>
            <HasUnknown>false</HasUnknown>
            <HasDecalState>true</HasDecalState>
            <HasTextureStartTick>false</HasTextureStartTick>
            <HasTextureTick>false</HasTextureTick>
            <HasDamageOwner>false</HasDamageOwner>
            <HasContrailData>false</HasContrailData>
            <HasLensFlareState>false</HasLensFlareState>
            <HasAttractor>false</HasAttractor>
            <HasCollisionCache>false</HasCollisionCache>
        </Properties>
        <Appearance>
            <DisplayType>Decal</DisplayType>
            <TexGeom>$2</TexGeom>
            <Invisible>false</Invisible>
            <IsContrailEmitter>false</IsContrailEmitter>
            <ScaleToVelocity>false</ScaleToVelocity>
            <Scale>1</Scale>
            <UseSeparateYScale>false</UseSeparateYScale>
            <YScale>1</YScale>
            <Rotation>0</Rotation>
            <Alpha>1</Alpha>
            <XOffset>0</XOffset>
            <XShorten>0</XShorten>
            <UseSpecialTint>false</UseSpecialTint>
            <Tint>255 255 255</Tint>
            <FadeOutOnEdge>false</FadeOutOnEdge>
            <OneSidedEdgeFade>false</OneSidedEdgeFade>
            <EdgeFadeMin>0</EdgeFadeMin>
            <EdgeFadeMax>0.5</EdgeFadeMax>
            <MaxContrailDistance>0</MaxContrailDistance>
            <LensFlare>false</LensFlare>
            <LensFlareDistance>0</LensFlareDistance>
            <LensFlareFadeInFrames>0</LensFlareFadeInFrames>
            <LensFlareFadeOutFrames>0</LensFlareFadeOutFrames>
            <DecalFullBrightness>false</DecalFullBrightness>
            <MaxDecals>100</MaxDecals>
            <DecalFadeFrames>60</DecalFadeFrames>
            <DecalWrapAngle>60</DecalWrapAngle>
        </Appearance>
        <Attractor>
            <Target>None</Target>
            <Selector>Distance</Selector>
            <Class />
            <MaxDistance>150</MaxDistance>
            <MaxAngle>30</MaxAngle>
            <AngleSelectMin>3</AngleSelectMin>
            <AngleSelectMax>20</AngleSelectMax>
            <AngleSelectWeight>3</AngleSelectWeight>
        </Attractor>
        <Variables />
        <Emitters />
        <Events />
    </Particle>
</Oni>
"""

type ImportedDecal* = object
  cls*, texture*: string
  source*: string       ## The picture it was made from.
  half*: Vec2           ## DecalScale new objects get: half its width and height.

proc decalsDir*(p: Project): string = p.dir / "decals"

proc importedDecals*(p: Project): seq[ImportedDecal] =
  ## The project's decals made from pictures, by name.
  if not dirExists(p.decalsDir): return
  for f in walkFiles(p.decalsDir / "*.json"):
    try:
      let j = parseFile(f)
      let d = ImportedDecal(cls: j["class"].getStr, texture: j["texture"].getStr, source: j{"source"}.getStr,
                            half: vec2(j["half"][0].getFloat.float32, j["half"][1].getFloat.float32))
      if fileExists(p.particlePath(d.cls)): result.add d
    except CatchableError: discard
  result.sort(proc(x, y: ImportedDecal): int = cmpIgnoreCase(x.cls, y.cls))

proc importDecalsJob*(c: Config, p: Project, files: seq[string],
                      onDone: proc(classes: seq[string])): Job =
  ## Pictures become decal classes (see DecalClassXml). A name already taken,
  ## by a texture or a class, gets _2, _3...
  var made = new seq[string]
  proc steps(i: int, file: string): seq[Step] =
    let work = p.buildDir / "decal-import" / $i
    var tga = new string
    var format = new string
    result = pictureSteps(c, file.extractFilename, file, work / "read", proc(f: string) =
      let img = readPicture(f)
      let base = safeName(file)[0 ..< min(safeName(file).len, MaxDecalTextureName - DecalTexturePrefix.len)]
      var name = base
      var n = 2
      proc taken(nm: string): bool =
        let tex = DecalTexturePrefix & nm
        fileExists(p.oniDir / "TXMP" & tex & ".oni") or fileExists(p.imagesDir / tex & ".tga") or
          fileExists(p.particlePath(DecalClassPrefix & nm)) or fileExists(originalParticlePath(DecalClassPrefix & nm))
      while taken(name):
        let suffix = "_" & $n
        name = base[0 ..< min(base.len, MaxDecalTextureName - DecalTexturePrefix.len - suffix.len)] & suffix
        inc n
      let tex = DecalTexturePrefix & name
      let cls = DecalClassPrefix & name
      createDir(p.decalsDir)
      createDir(work)
      # The game's sides are powers of 2; the decal keeps the picture's shape.
      let (w, h) = fittedSize(img.width, img.height)
      let fitted = img.resized(w, h)
      tga[] = work / tex & ".tga"
      writeTga(tga[], fitted)
      copyFile(tga[], p.decalsDir / tex & ".tga")
      writePreviewPng(p.decalsDir / tex & ".png", img, 144)
      # As the game's decals: 16 bits, with 4 of alpha if any pixel shows through.
      format[] = if fitted.seeThrough: "bgra4444" else: "bgr555"
      let long = max(img.width, img.height).float32
      let half = vec2(DecalWidth / 2 * img.width.float32 / long, DecalWidth / 2 * img.height.float32 / long)
      createDir(p.classesDir)
      writeFile(p.particlePath(cls), DecalClassXml % [cls, tex])
      writeFile(p.decalsDir / tex & ".json", pretty(%*{"class": cls, "texture": tex,
        "source": file.absolutePath, "half": [half.x, half.y]}))
      made[].add cls)
    result.add command("Packing " & file.extractFilename, proc(): seq[string] =
      createDir(p.oniDir)
      c.splitArgs("-create:txmp", p.oniDir, "-format:" & format[], "-large", tga[]))
    result.add action("Cleaning up", proc() = removeDir(work))
  var all: seq[Step]
  for i, file in files: all.add steps(i, file)
  all.add action("Done", proc() = onDone(made[]))
  newJob("Importing decals", p.logPath, all)

proc needsOniSplit*(picture: string): bool =
  ## A picture only OniSplit reads (DDS, TIFF): it's converted by a job.
  picture.splitFile.ext.toLowerAscii.strip(chars = {'.'}) in OniSplitFormats

proc refreshTextureJob*(c: Config, src: string, dsts: seq[string], work, logPath: string): Job =
  ## A texture's picture read again into its TGA copies (pictures OniSplit reads).
  var all = pictureSteps(c, src.extractFilename, src, work, proc(f: string) =
    for d in dsts: fitPicture(f, d))
  newJob("Refreshing " & src.extractFilename, logPath, all)

# --- texture collections from picture files and folders ----------------------

const SourcePrefix* = "path:"
  ## A texture collection's id when it's a picture file or a folder of them.

proc isPictureFile*(path: string): bool =
  let ext = path.splitFile.ext.toLowerAscii
  ext.len > 1 and (ext[1 .. ^1] in DirectFormats or ext[1 .. ^1] in OniSplitFormats)

proc sourcePictures*(src: string): seq[string] =
  ## The pictures a file or folder collection holds: the file, or the
  ## folder's own pictures (not its subfolders'), by name.
  if fileExists(src): return (if src.isPictureFile: @[src] else: @[])
  if not dirExists(src): return
  for kind, f in walkDir(src):
    if kind in {pcFile, pcLinkToFile} and f.isPictureFile: result.add f
  result.sort(proc(x, y: string): int = cmpIgnoreCase(x.extractFilename, y.extractFilename))

proc sourceTexturesDir*(src: string): string =
  ## Where a file or folder collection's pictures are kept as textures.
  var h: uint32 = 2166136261'u32   # FNV-1a of the path: one folder per source.
  for ch in src:
    h = (h xor ch.uint32) * 16777619'u32
  catwalkCache() / "textures" / "sources" / src.lastPathPart.safeName & "-" & toHex(h.int64, 8).toLowerAscii

proc sourceTexturesReady*(src: string): bool = fileExists(sourceTexturesDir(src) / ".done")

proc collectionDir*(p: Project, id: string): string =
  ## Where an enabled Texture Collection's textures are ("" for none of the cache's).
  if id == "game:ui": return uiTexturesDir()
  if id.startsWith("game:"):
    try: return levelTexturesDir(parseInt(id["game:".len .. ^1]))
    except ValueError: return ""
  if id.startsWith(SourcePrefix): return sourceTexturesDir(id[SourcePrefix.len .. ^1])

proc textureImage*(p: Project, name: string): string =
  ## A texture's picture: the level's own (env/images: imported, or copied in
  ## before textures stayed in their collections), else the first collection
  ## that has it, the enabled ones first; else the level's path, missing.
  result = p.imagesDir / name & ".tga"
  if fileExists(result): return
  var dirs: seq[string]
  for id in p.textureCollections:
    let d = p.collectionDir(id)
    if d.len > 0: dirs.add d
  for d in walkDirs(catwalkCache() / "textures" / "level*"): dirs.add d
  dirs.add uiTexturesDir()
  for src in p.textureSources: dirs.add sourceTexturesDir(src)
  for d in dirs:
    if fileExists(d / ".done") and fileExists(d / name & ".tga"): return d / name & ".tga"

proc sourceTextureNames*(files: seq[string]): seq[string] =
  ## The texture names of a source's pictures, in order: CW_<NAME> as imports
  ## get (so that no game texture takes their place), _2, _3... for repeats.
  var taken: HashSet[string]
  for f in files:
    let base = "CW_" & safeName(f)
    var name = base
    var n = 2
    while name in taken:
      name = base & "_" & $n
      inc n
    taken.incl name
    result.add name

proc sourceTexturesJob*(c: Config, sources: seq[string], logPath: string): Job =
  ## Turns the pictures of file and folder collections into textures (sides
  ## of powers of 2, at most MaxTextureSide), each source in its own cache
  ## folder. Pictures that can't be read are listed in its skipped.txt.
  var all: seq[Step]
  proc sourceSteps(src: string): seq[Step] =
    let dir = sourceTexturesDir(src)
    let work = dir / "work"
    let files = sourcePictures(src)
    let names = sourceTextureNames(files)
    var skipped = new seq[string]
    result.add action("Preparing " & src.lastPathPart, proc() =
      if not fileExists(src) and not dirExists(src): raise newException(IOError, "Not found: " & src)
      if dirExists(dir): removeDir(dir)
      createDir(dir)
      writeFile(dir / "source.txt", src & "\n"))
    proc pictureStep(i: int): seq[Step] =
      let (file, name) = (files[i], names[i])
      pictureSteps(c, file.extractFilename, file, work / $i, proc(f: string) =
        try: fitPicture(f, dir / name & ".tga")
        except CatchableError as e: skipped[].add file.extractFilename & ": " & e.msg)
    for i in 0 ..< files.len: result.add pictureStep(i)
    result.add action("Finishing " & src.lastPathPart, proc() =
      if dirExists(work): removeDir(work)
      if skipped[].len > 0: writeFile(dir / "skipped.txt", skipped[].join("\n") & "\n")
      writeFile(dir / ".done", ""))
  for src in sources: all.add sourceSteps(src)
  newJob("Reading texture pictures", logPath, all)

proc skyFolderPictures*(dir: string): seq[string] =
  ## A folder's pictures, by name.
  for k, f in walkDir(dir):
    if k in {pcFile, pcLinkToFile} and
       f.splitFile.ext.toLowerAscii.strip(chars = {'.'}) in @DirectFormats & @OniSplitFormats: result.add f
  result.sort

proc importSkyJob*(c: Config, p: Project, dir: string, faces: seq[tuple[file: string, side, turns: int]],
                   onDone: proc(sky: string)): Job =
  ## Pictures with their sides become a sky of this project (sky/<name>/): square,
  ## each at most MaxTextureSide. Its name also names the ONSK and its textures.
  var name = "cw_" & safeName(dir.lastPathPart).toLowerAscii
  let base = name
  var n = 2
  while dirExists(p.customSkyDir(name)) or p.isLevelSky(name):
    name = base & "_" & $n
    inc n
  let sky = name
  proc faceSteps(file, face: string, turns, i: int): seq[Step] =
    pictureSteps(c, "sky " & face, file, p.buildDir / "import" / "sky" & $i, proc(f: string) =
      let img = readPicture(f)
      var (w, h) = fittedSize(img.width, img.height)
      w = max(w, h)
      writeTga(p.customSkyDir(sky) / face & ".tga", img.resized(w, w).turned(turns)))
  var steps: seq[Step]
  # Top last: it's the face that makes the folder count as a sky.
  for i in countdown(faces.high, 0):
    let f = faces[i]
    steps.add faceSteps(f.file, SkySides[f.side], f.turns, i)
  steps.add action("Done", proc() = onDone(sky))
  newJob("Importing sky", p.logPath, steps)

proc convertSkyJob*(c: Config, p: Project, file: string, kind: SkySource,
                    onDone: proc(sky: string)): Job =
  ## One picture of the given layout becomes a sky of this project.
  var name = "cw_" & safeName(file).toLowerAscii
  let base = name
  var n = 2
  while dirExists(p.customSkyDir(name)) or p.isLevelSky(name):
    name = base & "_" & $n
    inc n
  let sky = name
  var conv: SkyConverter
  var steps = pictureSteps(c, "sky picture", file, p.buildDir / "import" / "skypicture", proc(f: string) =
    conv = newSkyConverter(readPicture(f), kind))
  proc faceStep(face: string): Step =
    action("Making the " & face & " of the sky", proc() =
      writeTga(p.customSkyDir(sky) / face & ".tga", conv.face(face)))
  # Top last: it's the face that makes the folder count as a sky.
  steps.add faceStep(SkyBottom)
  for i in countdown(SkyFaces.high, 0): steps.add faceStep(SkyFaces[i])
  steps.add action("Done", proc() = onDone(sky))
  newJob("Converting sky", p.logPath, steps)

# --- doors -------------------------------------------------------------------
# Oni never draws a DOOR object (its draw method, 0x4ca680, is empty): the door
# you see is a physics object in the ONLV's OBOA, plus quads, both made by
# OniSplit only for doors in the level XML it builds from (ImportDoor). So a
# level's doors go to -create:level too, besides into BINACJBODoor.

proc instanceKey*(file: string): string =
  ## An exported instance's name in lower case, from its file name (OniSplit
  ## URL-encodes characters a file name can't hold).
  decodeUrl(file.splitFile.name).toLowerAscii

proc oniLinks*(file, tag: string): seq[string] =
  ## Names of the <tag> instances an exported .oni file links to: each
  ## "<tag><name>" string in it, without the tag.
  if not fileExists(file): return
  let data = readFile(file)
  var i = data.find(tag)
  while i >= 0:
    var name = ""
    var j = i + tag.len
    while j < data.len and data[j] in {' ' .. '~'}:
      name.add data[j]
      inc j
    if name.len > 0 and name notin result: result.add name
    i = data.find(tag, j)

proc animFlagNames(a: TexAnim): string =
  ## OniSplit's names for the texture flags that say how it plays (TXMP +0x88
  ## bits 6, 7, 8, 14).
  var names: seq[string]
  if a.pingPong: names.add "AnimBackToBack"
  if a.randomFrame: names.add "AnimRandom"
  if a.randomStart: names.add "AnimUseLocalTime"
  if a.dontAnimate: names.add "AnimIgnoreGlobalTime"
  names.join("  ")

proc animatedTextureSteps(c: Config, p: Project, outDir, work: string): seq[Step] =
  ## The textures OniSplit made from a TGA with frames beside it (texanim.nim)
  ## hold only that first frame: each is made again from OniSplit's own XML of
  ## it (format, flags) with the frames, their speed and how they play. Only
  ## textures the game doesn't have (level 0 in anim.json): Build leaves the
  ## game's out, and the game's own copy, animated, is used.
  let xml = work / "xml"
  let made = work / "made"
  let todo = new seq[(string, string)]   # (TXMP OniSplit wrote, the texture's TGA)
  @[action("Finding animated textures", proc() =
      todo[].setLen 0
      for d in [xml, made]:
        if dirExists(d): removeDir(d)
      for f in walkFiles(outDir / "TXMP*.oni"):
        let tga = p.textureImage(decodeUrl(f.splitFile.name)[4 .. ^1])
        # One from a game level stays out of the package (dropGameTextures): the
        # game lends its own, frames and all (Arklite's [textures] levels).
        let a = readTexAnim(tga)
        if a.frames > 1 and a.level == 0: todo[].add (f, tga)),
    commandFiles("Reading animated textures", proc(): FileCommand =
      (c.splitArgs("-extract:xml", xml), todo[].mapIt(it[0]))),
    action("Adding animation frames", proc() =
      for (f, tga) in todo[]:
        let x = xml / f.splitFile.name & ".xml"
        if not fileExists(x): raise newException(IOError, "OniSplit wrote no XML for " & f.extractFilename)
        let a = readTexAnim(tga)
        var s = readFile(x)
        let flags = animFlagNames(a)
        if flags.len > 0:
          let i = s.find("</Flags>")
          if i < 0: raise newException(ValueError, "no Flags in " & x)
          s.insert("  " & flags, i)
        var images = ""
        for k in 1 ..< a.frames:
          let name = f.splitFile.name & "_frame" & $k & ".tga"
          copyFile(framePath(tga, k), xml / name)
          images &= "\n        <Image>" & name & "</Image>"
        let last = s.rfind("</Image>")
        let first = s.find("<Image>")
        if last < 0 or first < 0: raise newException(ValueError, "no Image in " & x)
        s.insert(images, last + "</Image>".len)
        s.insert("<Speed>" & $a.ticks & "</Speed>\n        ", first)
        writeFile(x, s)),
    commandFiles("Writing animated textures", proc(): FileCommand =
      (c.splitArgs("-create", made), todo[].mapIt(xml / it[0].splitFile.name & ".xml"))),
    action("Packing animated textures", proc() =
      if todo[].len == 0: return
      for (f, _) in todo[]:
        let src = made / f.extractFilename
        if not fileExists(src): raise newException(IOError, "OniSplit made no " & f.extractFilename)
        copyFile(src, f)
      let log = open(p.logPath, fmAppend)
      log.writeLine $todo[].len & " animated textures: " & todo[].mapIt(it[1].splitFile.name).join(", ")
      log.close())]

proc findTxmp(dirs: openArray[string], name: string): string =
  ## The exported file of TXMP instance `name` (case ignored); "" if none.
  let k = name.toLowerAscii
  for d in dirs:
    for f in walkFiles(d / "TXMP*.oni"):
      if instanceKey(f) == k: return f

proc copyInstanceUpper(src, dir: string) =
  ## Copies an exported instance into dir, its name in upper case: OniSplit
  ## looks door textures up in upper case and matches names exactly (the game
  ## ignores case). The name is stored once, NUL-terminated, in the header.
  var data = readFile(src)
  let own = decodeUrl(src.splitFile.name)
  let at = data.find(own & "\0")
  if at >= 0:
    for i, ch in own: data[at + i] = ch.toUpperAscii
  writeFile(dir / src.splitFile.name.toUpperAscii & ".oni", data)

proc builtObjects(p: Project, h: HiddenState): seq[LevelObject] =
  ## The objects Build puts in the level: the hidden ones left out.
  if not dirExists(p.objectsDir): return
  for o in loadObjects(p.objectsDir)[1]:
    if not h.leftOut(o): result.add o

proc leftOutCodes(p: Project, h: HiddenState): HashSet[int32] =
  ## The ObjectIds of the hidden objects that own level geometry (appstate.objectCode).
  if not dirExists(p.objectsDir): return
  for o in loadObjects(p.objectsDir)[1]:
    let t = GunkTypes.getOrDefault(o.tag, 0)
    if t != 0 and h.leftOut(o): result.incl int32((t shl 24) or (o.id and 0xffffff))

proc hidesGeometry(p: Project, h: HiddenState): bool =
  ## Whether something hidden takes faces out of the level's geometry, so a game
  ## level's environment has to be rebuilt even with its geometry unedited.
  GeometryLayer in h.layers or p.leftOutCodes(h).len > 0

proc builtGeometry(p: Project, h: HiddenState, log = false): BuiltGeometry =
  ## geometry.json as Build makes the level from it: without hidden pieces, the
  ## geometry of hidden objects, or any of it with the Geometry layer hidden.
  ## log: say in the build log what was left out.
  result =
    if p.hasGeometry: loadGeometry(p.geometryPath).withoutHidden(p.leftOutCodes(h), GeometryLayer in h.layers)
    else: BuiltGeometry(geo: Geometry())
  if not log: return
  var parts: seq[string]
  if GeometryLayer in h.layers: parts.add "all geometry (the Geometry layer)"
  elif result.hiddenPieces > 0: parts.add $result.hiddenPieces & " piece(s)"
  var objs = 0
  if dirExists(p.objectsDir):
    for o in loadObjects(p.objectsDir)[1]:
      if h.leftOut(o): inc objs
  if fileExists(p.lightsPath):
    for o in loadObjectFile(p.lightsPath)[1]:
      if h.leftOut(o): inc objs
  if objs > 0: parts.add $objs & " object(s)"
  let layers = toSeq(h.layers).filterIt(it != GeometryLayer).sorted
  if layers.len > 0: parts.add "layer(s) " & layers.join(", ")
  if parts.len > 0:
    let f = open(p.logPath, fmAppend)
    f.writeLine "left out because they're hidden: " & parts.join("; ")
    f.close()

type DoorBuild = ref object
  ids: Table[int32, int32]   ## OniSplit's door ObjectId -> Catwalk's.
  wanted: seq[string]        ## Door textures neither the project nor the library has.

proc doorSource(p: Project, dir: string, d: DoorBuild): string =
  ## Writes the project's doors as an object XML for -create:level, and puts
  ## what OniSplit makes them from in dir/shared (its search folder). Returns
  ## the XML's path; "" when the level has no doors.
  if not dirExists(p.objectsDir): return
  let objs = p.builtObjects(p.loadHidden)
  var doors: seq[LevelObject]
  for o in objs:
    if o.tag == "DOOR": doors.add o
  if doors.len == 0: return
  let lib = libraryDoorsDir()
  if not dirExists(lib):
    raise newException(IOError, "doors need the entity library's door files: rebuild the entity library (Entity tab)")
  let shared = dir / "shared"
  createDir(shared)
  # A link where it can be had; Windows only allows one in Developer Mode or
  # as administrator, else a copy (about 1.5 MB of door files).
  try: createSymlink(lib, shared / "library")
  except OSError: copyDir(lib, shared / "library")
  var x = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<Oni>\n<Objects>\n"
  var textures: seq[string]
  for o in doors:
    let cls = o.node.xpath("OSD/Class").str.strip
    if not fileExists(lib / "DOOR" & cls & ".oni"):
      raise newException(ValueError, &"door {o.id}: no door class \"{cls}\" in level 0")
    # OniSplit numbers the objects it reads from 1; their quads link to type << 24 | number.
    let t = GunkTypes["DOOR"] shl 24
    d.ids[int32(t or (d.ids.len + 1))] = int32(t or (o.id and 0xffffff))
    # OniSplit throws on a side without a texture (ImportGunk finds no texture
    # options for the class's own), so its copy names one for every side: an
    # empty Texture1 is the class's (first) texture, as in the previews, and a
    # double door's empty Texture2 is Texture1, as the game's levels set them.
    let n = parseXml($o.node)
    let t1 = n.xpath("OSD/Texture1")
    let t2 = n.xpath("OSD/Texture2")
    if t1 == nil or t2 == nil:
      raise newException(ValueError, &"door {o.id}: no Texture1/Texture2 fields")
    if t1.str.strip.len == 0:
      let links = oniLinks(lib / "DOOR" & cls & ".oni", "TXMP")
      if links.len == 0: raise newException(ValueError, &"door {o.id}: class \"{cls}\" has no texture")
      t1.setText(links[0])
    var sides = @[t1.str.strip]
    if "DoubleDoor" in n.xpath("OSD/Flags").str.splitWhitespace:
      if t2.str.strip.len == 0: t2.setText(t1.str.strip)
      sides.add t2.str.strip
    for s in sides:
      let tex = ("TXMP" & s).toUpperAscii
      if tex notin textures: textures.add tex
    x.add $n & "\n"
  x.add "</Objects>\n</Oni>\n"
  for tex in textures:
    let src = findTxmp([p.oniDir, lib], tex)
    if src.len > 0: copyInstanceUpper(src, shared) else: d.wanted.add tex
  result = dir / "doors.xml"
  writeFile(result, x)

proc clampedGameTextures(gameData: string, first: int, names: HashSet[string]): Table[string, ClampAxes] =
  ## Which of the named textures (upper case) don't repeat in the game: the
  ## TXMP flags (+0x88 from the instance's start) of the game's own copy,
  ## which a built level gets, found where gameTextures finds it (level 0,
  ## then the project's level, then the others). Level 0's menu tiles
  ## (UI backgrounds) have both DisableUWrap 0x4 and DisableVWrap 0x8.
  var left = names
  var levels = @[0, first]
  for f in walkFiles(gameData / "level*_Final.dat"):
    let n = f.extractFilename[5 .. ^1].split('_')[0]
    if n.allCharsInSet(Digits) and n.parseInt notin levels: levels.add n.parseInt
  for level in levels:
    if left.len == 0: break
    let path = gameData / &"level{level}_Final.dat"
    if not fileExists(path): continue
    let d = readFile(path)
    let dataAt = d.le32(0x20).int
    for x in datInstances(d):
      if x.tag != "TXMP" or (x.flags and DatPlaceholder) != 0: continue
      let key = x.name.toUpperAscii
      if key notin left: continue
      left.excl key
      let flags = d.le32(dataAt + d.le32(0x40 + x.desc * 20 + 4).int - 8 + 0x88)
      if (flags and 0xc) != 0: result[key] = ((flags and 4) != 0, (flags and 8) != 0)

proc fitClampedTextures(c: Config, p: Project, model: Geometry, faceIds: seq[int]) =
  ## The game's non-repeating textures get UVs in 0..1 (fitClampedUvs); faces
  ## that can't be are listed under Issues, by faceIds (the editor's face numbers).
  var names: HashSet[string]
  for f in model.faces:
    if f.verts.len >= 3 and not f.texture.startsWith("_marker"): names.incl f.texture.toUpperAscii
  let clamped = clampedGameTextures(c.gameData, p.levelNumber, names)
  if clamped.len == 0: return
  let wrong = model.fitClampedUvs(clamped)
  if wrong.len == 0: return
  let f = open(p.logPath, fmAppend)
  for fi in wrong:
    f.writeLine &"warning: face {faceIds[fi]}: {model.faces[fi].texture} doesn't repeat in the game, and this face's " &
                "texture reaches past one picture (or across its edge): the game stretches the picture's edge " &
                "pixels there. Fit the texture to the face"
  f.close()

proc logFaceProblems(p: Project, model: Geometry, faceIds: seq[int]) =
  ## One "<severity>: face N, corner K: ..." line per problem face; the Issues
  ## list turns them into links that put the corner under the vertex tool.
  ## faceIds: each model face's number in the editor (Build's model leaves hidden
  ## faces out, so its own numbers differ).
  let probs = model.faceProblems
  if probs.len == 0: return
  let f = open(p.logPath, fmAppend)
  for fp in probs:
    var fp = fp
    fp.face = faceIds[fp.face]
    f.writeLine &"{fp.severity}: {fp.faceRef}: {fp.text}"
  f.close()

proc vertexLightPath(p: Project): string = p.buildDir / "vertexlight.bin"

proc lightSoundFirstId(p: Project): int =
  ## The id of the first Sound object Build adds for a light's ambient: after
  ## every object's.
  if dirExists(p.objectsDir):
    for o in loadObjects(p.objectsDir)[1]: result = max(result, o.id)
  inc result

iterator lightsWithAmbients(p: Project, firstId: int): (XmlNode, XmlNode) =
  ## Every light in lights.xml, with the Sound object (SNDG sphere) that plays
  ## its ambient (nil when it has none), numbered from firstId in this order.
  ## lightAmbients and lightEvents both count through this, so the ids agree.
  if fileExists(p.lightsPath):
    let objs = parseXml(readFile(p.lightsPath)).child("Objects")
    let hidden = p.loadHidden
    if objs != nil:
      var id = firstId
      for o in objs:
        if o.kind != xnElement or o.tag notin LightTags: continue
        let lightId = try: parseInt(o.attr("Id")) except ValueError: 0
        if hidden.leftOut(o.tag, lightId): continue   # hidden: not in the level
        let s = lightAmbientSound(o, id)
        if s != nil: inc id
        yield (o, s)

proc lightEvents(p: Project): seq[LightEvent] =
  ## The animated lights with a sound, from lights.xml. Period, offset and the
  ## rest as appstate.lightAnim reads them, so they match the corners' records.
  ## A point or spot light's ambient (Build's Sound object) comes too, by its id:
  ## Arklite plays it at the light's pitch range, and a flickering light's only
  ## while the flicker fails.
  for (o, amb) in p.lightsWithAmbients(p.lightSoundFirstId):
    if lightSoundAmbient(o.tag, o) and amb == nil: continue   # no sound, or the light is off
    let osd = o.child("OSD")
    let an = if osd != nil: osd.child("Animation") else: nil
    if an == nil: continue
    proc text(n: XmlNode, tag: string): string =
      let e = n.child(tag)
      if e != nil: e.innerText.strip else: ""
    proc num(tag: string, default: float32): float32 =
      try: parseFloat(an.text(tag)).float32 except ValueError: default
    let sound = an.text("Sound")
    let mode = case an.text("Mode").toLowerAscii
               of "pulse": amPulse
               of "flicker": amFlicker
               else: amNone
    # An ambient also comes without an animation: it carries the light's pitch range.
    if sound.len == 0 or (mode == amNone and amb == nil) or
       osd.text("Enabled") in ["0", "false", "no", "off"]: continue
    var e = LightEvent(mode: mode, sound: sound, positional: o.tag != DirLightTag,
                       period: max(0.01'f32, num("Period", 2)), offset: num("Offset", 0),
                       seed: clamp(num("Seed", 0), 0, MaxAnimSeed.float32).uint32,
                       stability: clamp(num("Stability", 0), 0, 1), fault: max(0'f32, num("FaultLength", 1)),
                       pitch: clamp(num("SoundPitch", 1), 0.1, 4), volume: clamp(num("SoundVolume", 1), 0, 1))
    e.pitchMax = clamp(num("SoundPitchMax", e.pitch), e.pitch, 4)
    if amb != nil: e.soundObject = parseInt(amb.attr("Id"))
    try: e.light = parseInt(o.attr("Id")) except ValueError: discard
    let c = strutils.splitWhitespace(o.child("Header").text("Position"))
    if c.len == 3:
      try: e.pos = vec3(parseFloat(c[0]), parseFloat(c[1]), parseFloat(c[2]))
      except ValueError: discard
    result.add e

proc lightAmbients(p: Project): seq[XmlNode] =
  ## Sound objects (SNDG spheres) for the point and spot lights whose sound is an
  ## ambient, from lights.xml, numbered after every object.
  for (_, s) in p.lightsWithAmbients(p.lightSoundFirstId):
    if s != nil: result.add s

proc particlePositions(p: Project): Table[int, Vec3] =
  ## Where each Particle object is.
  if not dirExists(p.objectsDir): return
  for o in loadObjects(p.objectsDir)[1]:
    if o.tag == "PART": result[o.id] = o.pos

proc projectSpins(p: Project, full: Geometry, built: BuiltGeometry, h: HiddenState): seq[SpinGroup] =
  ## The spinning groups, with the faces of built.geo (Build's geometry). Each
  ## turns around the center of all of it, hidden parts too, as the editor shows
  ## it: hiding a fan's blade doesn't move its axle.
  result = spinGroups(full, p.dir / "groups.json", p.particlePositions)
  for s in result.mitems:
    s.faces = s.faces.filterIt(built.newIndex[it] >= 0).mapIt(built.newIndex[it])
    s.particles = s.particles.filterIt(not h.leftOut("PART", it))

proc builtSpins(p: Project, h: HiddenState): seq[SpinGroup] =
  ## projectSpins from geometry.json.
  if not p.hasGeometry: return
  let full = loadGeometry(p.geometryPath)
  p.projectSpins(full, full.withoutHidden(p.leftOutCodes(h), GeometryLayer in h.layers), h)

proc writeAnims(p: Project, model, built: Geometry) =
  ## vertexlight.bin, when the level has animated corners or light sounds. built
  ## (the quads as OniSplit made them) only matters with animated corners.
  let events = p.lightEvents
  if not model.hasAnims and events.len == 0: return
  let n = writeVertexAnims(model, built, p.vertexLightPath, events)
  let gated = events.countIt(it.soundObject > 0)
  let f = open(p.logPath, fmAppend)
  f.writeLine $n & " animated light corners, " & $(events.len - gated) & " light sounds, " & $gated &
              " light ambients (vertexlight.bin, played by Arklite)"
  f.close()

proc logCollision(p: Project, r: tuple[cleared, unmatched: int]) =
  let f = open(p.logPath, fmAppend)
  f.writeLine $r.cleared & " quads given back the character collision OniSplit took away" &
              (if r.unmatched > 0: " (" & $r.unmatched & " without a matching face left as built)" else: "")
  f.close()

proc scratchSteps(c: Config, p: Project, work, geo: string): seq[Step] =
  ## The whole level from geometry.json: OniSplit -create:level writes the
  ## environment, the ONLV and (empty) object lists, and the textures used.
  let
    akevName = "AKEV" & p.envName & ".oni"
    onlvName = "ONLV" & p.envName & ".oni"
    level0 = geo / "level0"
    imageOf = proc(name: string): string = p.textureImage(name)
  var levelXml = ""
  var model: Geometry
  var linkedObjects = false
  let doors = DoorBuild()
  result = @[
    action("Writing geometry", proc() =
      if dirExists(geo): removeDir(geo)
      let hidden = p.loadHidden
      let built = p.builtGeometry(hidden, log = true)
      model = built.geo
      logFaceProblems(p, model, built.oldIndex)
      fitClampedTextures(c, p, model, built.oldIndex)
      let full = if p.hasGeometry: loadGeometry(p.geometryPath) else: Geometry()
      let spins = p.projectSpins(full, built, hidden).filterIt(it.faces.len > 0)
      let spinXml = writeSpinSource(model, spins, geo / "src", imageOf, p.markersDir)
      if spins.len > 0:
        model = model.withoutSpinning(spins)
        let f = open(p.logPath, fmAppend)
        f.writeLine $spins.len & " spinning groups"
        f.close()
      for f in model.faces:
        if f.objectId != -1: linkedObjects = true
      let rooms = geo / "src" / "rooms.dae"
      let n = writeRoomsDae(model, rooms)
      let f = open(p.logPath, fmAppend)
      f.writeLine $n & " AI rooms from the floors"
      f.close()
      doors.ids.clear()
      doors.wanted.setLen 0
      let doorXml = doorSource(p, geo / "src", doors)
      if doorXml.len > 0: linkedObjects = true
      levelXml = writeLevelSource(model, geo / "src", p.envName, p.builtSky, imageOf,
                                  p.markersDir, @[rooms],
                                  (if doorXml.len > 0: @[doorXml] else: @[]) &
                                  (if spinXml.len > 0: @[spinXml] else: @[]))),
    # Door textures the library lacks: level 0's (any texture can be picked).
    command("Reading level 0's textures", proc(): seq[string] =
      if doors.wanted.len == 0: return @[]
      c.splitArgs("-export:TXMP", level0, c.gameData / "level0_Final.dat")),
    action("Collecting door textures", proc() =
      if doors.wanted.len == 0: return
      var missing: seq[string]
      for tex in doors.wanted:
        let src = findTxmp([level0], tex)
        if src.len > 0: copyInstanceUpper(src, geo / "src" / "shared") else: missing.add tex[4 .. ^1]
      removeDir(level0)
      if missing.len > 0:
        raise newException(ValueError, "door textures not in the game data: " & missing.join(", "))),
    command("Building level", proc(): seq[string] =
      c.splitArgs("-create:level", geo / "out", levelXml))] &
    animatedTextureSteps(c, p, geo / "out", geo / "anim") & @[
    # Geometry owned by objects (furniture, consoles, triggers): OniSplit doesn't
    # link it, so the quads' ObjectId and the ONLV's object quad lists are put
    # in afterwards, as for rebuilt game levels.
    # Read back always: OniSplit's own collision changes are undone here too.
    command("Reading level back", proc(): seq[string] =
      c.splitArgs("-extract:xml", geo / "xml", geo / "out" / akevName, geo / "out" / onlvName)),
    action("Linking object geometry", proc() =
      let akevXml = geo / "xml" / "AKEV" & p.envName & ".xml"
      if not linkedObjects:
        let built = importAkevXml(akevXml)
        built.snapToModel(model)
        logCollision(p, restoreCollision(model, built, akevXml, geo / "out" / akevName))
        writeAnims(p, model, built)
        return
      let onlvXml = geo / "xml" / "ONLV" & p.envName & ".xml"
      let r = restoreObjectIds(model, akevXml, geo / "out" / akevName, doors.ids)
      logCollision(p, restoreCollision(model, r.built, akevXml, geo / "out" / akevName))
      writeAnims(p, model, r.built)
      if doors.ids.len > 0:
        # OniSplit's quad lists for its door numbers become Catwalk's door ids.
        var s = readFile(onlvXml)
        for a, b in doors.ids: s = s.replace(&"<ObjectId>{a}</ObjectId>", &"<ObjectId>#{b}</ObjectId>")
        writeFile(onlvXml, s.replace("<ObjectId>#", "<ObjectId>"))
        # A quad whose texture resolves nowhere crashes the game while loading.
        var packed: HashSet[string]
        for t in walkFiles(geo / "out" / "TXMP*.oni"): packed.incl instanceKey(t)
        var missing: seq[string]
        for i, id in r.ids:
          let tex = r.built.faces[i].texture
          if (id shr 24) == GunkTypes["DOOR"] and ("txmp" & tex.toLowerAscii) notin packed and
             tex notin missing: missing.add tex
        if missing.len > 0:
          raise newException(ValueError, "door textures OniSplit didn't find: " & missing.join(", "))
      let links = remapLevelLinks(r.built, r.built, r.ids, onlvXml)
      let f = open(p.logPath, fmAppend)
      f.writeLine $r.linked & " of " & $r.faces & " quads linked to objects, " & $links.added &
                  " object quad lists, " & $doors.ids.len & " doors"
      f.close()),
    command("Writing level links", proc(): seq[string] =
      if not linkedObjects: return @[]
      c.splitArgs("-create", geo / "onlv", geo / "xml" / "ONLV" & p.envName & ".xml")),
    action("Linking level", proc() =
      if not linkedObjects: return
      copyCreated(geo / "onlv", geo / "out")),
    commandFiles("Writing marker textures", proc(): FileCommand =
      var tgas: seq[string]
      for f in walkFiles(p.markersDir / "_marker_*.tga"): tgas.add f
      if tgas.len == 0:
        # A level made with no game level's textures: drawn as OniSplit draws them.
        writeMarkerTextures(p.markersDir)
        for f in walkFiles(p.markersDir / "_marker_*.tga"): tgas.add f
      if tgas.len == 0: raise newException(IOError, "no marker textures in " & p.markersDir)
      (c.splitArgs("-create:txmp", geo / "markers"), tgas)),
    action("Collecting level", proc() =
      if not fileExists(geo / "out" / akevName) or not fileExists(geo / "out" / onlvName):
        raise newException(IOError, "OniSplit wrote no level (see the log)")
      # Object lists compiled from objects/ win over the empty ones.
      for f in walkFiles(geo / "out" / "*.oni"):
        let dst = work / f.extractFilename
        if not fileExists(dst): copyFile(f, dst)
      for f in walkFiles(geo / "markers" / "TXMP*.oni"):
        let dst = work / f.extractFilename
        if not fileExists(dst): copyFile(f, dst)
      # A quad whose texture resolves nowhere crashes the game while loading.
      var known: HashSet[string]
      for t in walkFiles(work / "TXMP*.oni"): known.incl t.extractFilename[4 .. ^5].toLowerAscii
      var missing: seq[string]
      var untextured = 0
      if p.hasGeometry:
        for fc in p.builtGeometry(p.loadHidden).geo.faces:
          if markerMaterial(fc).len > 0: continue
          if fc.texture == "NONE": inc untextured
          elif fc.texture.toLowerAscii notin known and fc.texture notin missing: missing.add fc.texture
      if untextured > 0:
        raise newException(ValueError, &"{untextured} face(s) have no texture: give them one from the " &
          "Texture Browser (enable a collection in Texture Collections first)")
      if missing.len > 0:
        raise newException(ValueError, "textures used but not in env/images: " & missing.join(", ")))]
  if p.sky.len == 0:
    # -create:level always links a sky; a level without one has an empty link.
    result.add @[
      command("Reading level", proc(): seq[string] =
        c.splitArgs("-extract:xml", geo / "onlv-xml", work / onlvName)),
      action("Removing sky", proc() =
        let x = geo / "onlv-xml" / "ONLV" & p.envName & ".xml"
        writeFile(x, readFile(x).replaceElement("SkyBox", "<SkyBox></SkyBox>"))),
      command("Writing level", proc(): seq[string] =
        c.splitArgs("-create", geo / "onlv", geo / "onlv-xml" / "ONLV" & p.envName & ".xml")),
      action("Linking level", proc() = copyCreated(geo / "onlv", work))]

proc placedParticleEvents*(p: Project): Table[string, set[PreviewEvent]] =
  ## A game level's scripts' `particle <tag> <event>` lines (`do` or not), by
  ## tag: Realtime preview's Preview dormant emitters sends them, since no player
  ## walks into the rooms that send them. Only game levels and previews.
  if not p.preview and (p.scratch or p.levelNumber notin OriginalLevels): return
  for path in walkFiles(p.dir / "IGMD" / p.envName / "*.bsl"):
    var script: string
    try: script = readFile(path)
    except IOError: continue
    for line in script.splitLines:
      let toks = lexBsl(@[line])
      for i, t in toks:
        if t.kind != tkIdent or t.text != "particle": continue
        var words: seq[string]
        for j in i + 1 ..< toks.len:
          let tok = toks[j]
          if tok.kind in {tkIdent, tkString, tkNumber}: words.add tok.text.strip(chars = {'"'})
          elif tok.kind != tkPunct or tok.text notin ["(", ","]: break
        if not (words.len == 2 or (words.len == 3 and words[1] == "do")): continue
        let event = case words[^1]
          of "create": peCreate
          of "start": peStart
          of "pulse": pePulse
          of "explode": peExplode
          of "bgfx_start": peBackground
          else: continue
        result.mgetOrPut(words[0], {}).incl event

proc mainBody(s: string): (int, int) =
  ## Where main()'s body is in a script: just after its { up to its } (the
  ## text's end when it's never closed); (-1, -1) when it has no main().
  let (first, open) = findMainFunc(s)
  if first < 0: return (-1, -1)   # No match is (-1, 0).
  var depth = 1
  var i = open + 1
  while i < s.len:
    case s[i]
    of '#':   # A comment, to the line's end.
      while i < s.len and s[i] != '\n': inc i
    of '"':
      inc i
      while i < s.len and s[i] notin {'"', '\n'}: inc i
    of '{': inc depth
    of '}':
      dec depth
      if depth == 0: return (open + 1, i)
    else: discard
    inc i
  (open + 1, s.len)

proc fogText(v: float32): string =
  result = formatFloat(v.float, ffDecimal, 4)
  result.trimZeros()

proc scriptFog*(p: Project): tuple[fog: Fog, far: float32, file: string, found: bool] =
  ## The fog the level's main() sets by assigning gl_fog_red/green/blue/start/end
  ## (as Bungie's levels do), on top of Oni's defaults, and its far plane
  ## (gs_farclipplane_set); file names the script, found whether it sets fog.
  result = (DefaultFog, DefaultFarPlane, "", false)
  var files: seq[string]
  for f in walkFiles(p.dir / "IGMD" / p.envName / "*.bsl"): files.add f
  for f in walkFiles(p.dir / "IGMD" / p.envName / "*.bslx"): files.add f
  files.sort
  for f in files:
    var s: string
    try: s = readFile(f)
    except IOError: continue
    let (a, b) = mainBody(s)
    if a < 0: continue
    result.file = f.extractFilename
    for l in s[a ..< b].splitLines:
      var m: array[2, string]
      try:
        if matchFogAssign(l, m):
          let v = clamp(parseFloat(m[1]), 0, 1).float32
          result.found = true
          case m[0]
          of "gl_fog_red": result.fog.color[0] = v
          of "gl_fog_green": result.fog.color[1] = v
          of "gl_fog_blue": result.fog.color[2] = v
          of "gl_fog_start": result.fog.start = v
          else: result.fog.finish = v
        elif matchFarPlane(l, m):
          let v = parseFloat(m[0]).float32
          if v > FogNearPlane: result.far = v
      except ValueError: discard
    return   # Function names are global: there's one main().

proc fogDistance*(depth, far: float32): float32 =
  ## The distance from the camera (world units) at which Oni's projected depth
  ## reaches depth: its projection is OpenGL's, z = (f+n)/(f-n) - 2fn/((f-n)d).
  let (n, f) = (FogNearPlane, max(far, FogNearPlane + 1))
  let den = (f + n) - depth * (f - n)
  if den <= 2 * f * n / f: return f   # At or past the far plane.
  2 * f * n / den

proc startOnLoad(p: Project, igmd: string) =
  ## Makes the built level's main() start the particles tagged AutoStartTag,
  ## the project's music and the fog set in Level properties.
  var line = ""
  if p.fog.custom:
    # Before main()'s own fog lines, which are commented out below so they can't undo it.
    line.add "\n\t# Added by Catwalk: the level's fog (Properties, Level).\n" &
             &"\tgl_fog_red={fogText(p.fog.color[0])}\n\tgl_fog_green={fogText(p.fog.color[1])}\n" &
             &"\tgl_fog_blue={fogText(p.fog.color[2])}\n\tgl_fog_start={fogText(p.fog.start)}\n" &
             &"\tgl_fog_end={fogText(p.fog.finish)}\n"
  let autoStart = p.builtObjects(p.loadHidden).anyIt(
    it.tag == "PART" and it.node.xpath("OSD/Tag").str.strip == AutoStartTag)
  if autoStart:
    line.add "\n\t# Added by Catwalk: particles placed to run from the start.\n\tparticle " &
             AutoStartTag & " do start\n"
  # A level's physics objects don't exist until a script creates them.
  if p.hasGeometry:
    let spins = p.builtSpins(p.loadHidden).filterIt(it.faces.len > 0)
    if spins.len > 0:
      line.add "\n\t# Added by Catwalk: the spinning groups.\n"
      for s in spins: line.add &"\tobj_create {s.scriptId}\n"
  if p.music.len > 0:
    line.add "\n\t# Added by Catwalk: the level's music.\n\tsound_music_start " & p.music &
             " " & formatFloat(clamp(p.musicVolume, 0.0, 1.0), ffDecimal, 2) & "\n"
  if line.len == 0: return
  if dirExists(igmd):
    var files: seq[string]
    for f in walkFiles(igmd / "*.bsl"): files.add f
    files.sort
    for f in files:
      let s = readFile(f)
      let (a, b) = mainBody(s)
      if a >= 0:
        var body = s[a ..< b]
        if p.fog.custom:
          body = commentFogLines(body, "# Catwalk: Properties, Level sets the fog instead: ")
        writeFile(f, s[0 ..< a] & line & body & s[b .. ^1])
        return
  createDir(igmd)
  writeFile(igmd / "catwalk_main.bsl", "func void main(void)\n{" & line & "}\n")

proc buildBslx(c: Config, p: Project, igmd: string) =
  ## Turns the level's .bslx into the plain .bsl the game reads (the .bslx copies go), or
  ## stops the Build on their errors; warnings go to the build log.
  if not dirExists(igmd): return
  var files: seq[string]
  for f in walkFiles(igmd / "*"): files.add f
  files.sort
  var srcs: seq[BslxSource]
  var plain: seq[(string, seq[string])]
  var idx: ProjectIndex
  proc index(path: string, decls: seq[Decl]) =
    for d in decls:
      if d.isFunc:
        if d.name notin idx.funcs: idx.funcs[d.name] = DeclRef(file: path, decl: d)
      elif d.name notin idx.globals: idx.globals[d.name] = DeclRef(file: path, decl: d)
  for f in files:
    let lower = f.toLowerAscii
    if not (lower.endsWith(".bsl") or lower.endsWith(".bslx")): continue
    let lines = readFile(f).replace("\r\n", "\n").split('\n')
    if lower.endsWith(".bslx"):
      srcs.add BslxSource(path: f, lines: lines)
      index(f, scanBslxDecls(lines))
    else:
      plain.add (f, lines)
      index(f, scanDecls(lines, lexBsl(lines)))
  if srcs.len == 0: return
  let defs = loadBslDefs(oniExePath(c.aeDir))
  let res = compileBslx(srcs, plain, defs, idx)
  var errors, warnings: seq[string]
  for u in res.units:
    for d in u.an.diags:
      let at = u.path.extractFilename & ":" & $(d.line + 1) & ": " & d.msg
      if d.error: errors.add at else: warnings.add at
  let log = open(p.logPath, fmAppend)
  if defs.error.len > 0: log.writeLine "bslx: " & defs.error & " (the game's commands unchecked)"
  for w in warnings: log.writeLine "bslx warning: " & w
  if errors.len > 0:
    for e in errors: log.writeLine "bslx error: " & e
    log.close()
    raise newException(IOError, $errors.len & " error(s) in the .bslx scripts: " &
                       errors[0 ..< min(errors.len, 5)].join("; "))
  for u in res.units:
    for (name, text) in u.files:
      if fileExists(igmd / name) and not srcs.anyIt(it.path.changeFileExt("").extractFilename & ".bsl" == name):
        log.close()
        raise newException(IOError, name & " is both a .bsl of the level and what " &
                           u.path.extractFilename & " becomes: rename one")
      writeFile(igmd / name, text.replace("\n", "\r\n"))
    removeFile(u.path)
  log.writeLine $srcs.len & " .bslx file(s) built into plain .bsl"
  log.close()

proc explainObjectError(output: string): string =
  ## OniSplit reports a bad object field as a .NET stack trace naming only the
  ## field and the XML line; this names the object, the field and what's wrong.
  var m: array[2, string]
  let at = findFieldError(output, m)
  if at < 0: return
  let field = m[0]
  var line = parseInt(m[1])
  var file = ""
  for l in output[0 ..< at].splitLines:
    if l.startsWith("Importing "): file = l["Importing ".len .. ^1].strip
  if not fileExists(file): return
  let lines = readFile(file).splitLines
  if line < 1 or line > lines.len: return
  # OniSplit's line is where its reader stopped, often the one after the field.
  for k in countdown(line, max(1, line - 2)):
    let t = lines[k - 1].strip
    if t.startsWith("<" & field & ">") or t.startsWith("<" & field & " "):
      line = k
      break
  # The object holding the line, and its name if it has one.
  var obj = ""
  for i in countdown(line - 1, 0):
    var o: array[2, string]
    if matchObjectHead(lines[i], o):
      obj = typeName(o[0]) & " " & o[1]
      for k in i + 1 ..< line:
        var n: array[1, string]
        if matchNameElement(lines[k], n):
          obj.add " \"" & n[0] & "\""
          break
      break
  var v: array[1, string]
  let problem =
    if isEmptyElement(lines[line - 1]): "is empty"
    elif matchElementText(lines[line - 1], v): "is \"" & v[0] & "\""
    else: "is invalid"
  let want =
    if hasVisit(output, ["Byte", "SByte"], intSizes = true): "a whole number"
    elif hasVisit(output, ["Float", "Double"]): "a number"
    else: "a valid value"
  let where = if obj.len > 0: obj & ": " else: ""
  &"{where}{field} {problem}; it must be {want} ({file.extractFilename}, line {line})"

proc editedClasses*(p: Project): seq[string] =
  ## Classes in the project's classes/ whose values differ from level 0's.
  for f in walkFiles(p.classesDir / "ONCC*.xml"):
    let name = f.splitFile.name["ONCC".len .. ^1]
    let orig = originalClassPath(name)
    try:
      if fileExists(orig) and $readXmlFile(f) == $readXmlFile(orig): continue
    except CatchableError: discard
    result.add name
  result.sort

proc consolePageXml(text: string): string =
  ## A one-page TxtC (what text_console shows) holding a console's message,
  ## styled like the original text-only pages. Each line of the text is a line
  ## on the page (an IGSt each; the game starts every one on a new line), an
  ## empty line a blank one, as the original pages write it (" "). A literal
  ## "\n" (how messages were written before the field took Enter) is a newline too.
  var strings: seq[string]
  for line in text.replace("\r\n", "\n").replace('\r', '\n').replace("\\n", "\n").split('\n'):
    # An IGSt holds 383 bytes of text: a longer line goes on in the next one.
    var rest = line.strip(leading = false)
    while rest.len > 383:
      var cut = rest.rfind(' ', 0, 383)
      if cut <= 0: cut = 383
      strings.add rest[0 ..< cut]
      rest = rest[cut .. ^1].strip(trailing = false)
    strings.add(if rest.len > 0: rest else: " ")
  const
    PageFont = "<Font><Family>TSFFTahoma</Family><Style>Bold</Style><Color>116 208 255</Color>" &
               "<Size>10</Size><Flags>Family Style Color Size</Flags></Font>"
    TextFont = "<Font><Family></Family><Style>Normal</Style><Color>0 0 0 0</Color><Size>0</Size>" &
               "<Flags></Flags></Font>"
  var links, items: string
  for i, s in strings:
    links.add &"<Link>#{i + 4}</Link>"
    items.add &"<IGSt id=\"{i + 4}\">{TextFont}<Text>{xmltree.escape(s)}</Text></IGSt>\n"
  xmlHeader & "<Oni>\n<TxtC id=\"0\"><Pages>#1</Pages></TxtC>\n" &
    "<IGPA id=\"1\"><Pages><Link>#2</Link></Pages></IGPA>\n" &
    &"<IGPG id=\"2\">{PageFont}<Image></Image><Text1>#3</Text1><Text2></Text2></IGPG>\n" &
    &"<IGSA id=\"3\"><Strings>{links}</Strings></IGSA>\n" & items & "</Oni>\n"

proc writeConsoleScripts(p: Project, igmd: string) =
  ## The BSL functions the Script events Build adds to consoles with a message
  ## run: each shows the console's page.
  if not dirExists(p.objectsDir): return
  var s = ""
  for o in p.builtObjects(p.loadHidden):
    if o.consoleMessage.len == 0: continue
    let name = o.consoleMessageName
    s.add &"func void {name}(string ai_name)\n{{\n\ttext_console {name}\n}}\n\n"
  if s.len == 0: return
  createDir(igmd)
  writeFile(igmd / "catwalk_consoles.bsl",
            "# Added by Catwalk: the messages of consoles (ActivationMessage).\n\n" & s)

proc editedParticles*(p: Project): seq[string] =
  ## Particle classes in the project's classes/ that differ from level 0's, lowercase.
  for f in walkFiles(p.classesDir / ParticleFilePrefix & "*.xml"):
    let name = f.splitFile.name[ParticleFilePrefix.len .. ^1].toLowerAscii
    let orig = originalParticlePath(name)
    try:
      if fileExists(orig) and $readXmlFile(f) == $readXmlFile(orig): continue
    except CatchableError: discard
    result.add name
  result.sort

proc readParticle(p: Project, name: string): XmlNode =
  ## The class file as the project has it (<Oni><Particle>); nil when there's none.
  let own = p.particlePath(name)
  let orig = originalParticlePath(name)
  if fileExists(own): readXmlFile(own)
  elif fileExists(orig): readXmlFile(orig)
  else: nil

proc particleLinks(n: XmlNode, visit: proc(link: XmlNode)) =
  ## The elements of a class naming another class: what an emitter emits, what
  ## a collision effect creates, what an attractor goes for.
  for c in n:
    if c.kind != xnElement: continue
    if (c.tag == "Class" and n.tag in ["Emitter", "Attractor"]) or (c.tag == "Effect" and n.tag == "CollisionEffect"):
      visit(c)
    else:
      particleLinks(c, visit)

proc particleSources(p: Project, dir: string, placed: seq[string]): (seq[string], Table[string, string]) =
  ## Edited particle classes for Build: each packed as <Name>EditedSuffix, and
  ## with them the classes on the way to them. placed (lowercase) is what the
  ## level's Particle objects run. A class only runs an edited one through a
  ## name, so every class that emits an edited class gets a renamed copy as
  ## well, emitting the new name. Returns the files and the new name of each
  ## class (lowercase old name -> new name).
  let edited = p.editedParticles.toHashSet
  if edited.len == 0: return
  # What the level's objects reach, and who emits what.
  var roots: Table[string, XmlNode]
  var emits: Table[string, seq[string]]
  var todo = placed
  while todo.len > 0:
    let name = todo.pop.toLowerAscii
    if name in roots: continue
    let root = p.readParticle(name)
    if root == nil: continue
    roots[name] = root
    var links: seq[string]
    particleLinks(root, proc(link: XmlNode) =
      let to = link.innerText.strip.toLowerAscii
      if to.len > 0:
        links.add to
        todo.add to)
    emits[name] = links
  # An edited class, and whatever emits one.
  var packed: HashSet[string]
  for name in roots.keys:
    if name in edited: packed.incl name
  var grew = packed.len > 0
  while grew:
    grew = false
    for name, tos in emits:
      if name notin packed and tos.anyIt(it in packed):
        packed.incl name
        grew = true
  if packed.len == 0: return
  var names: Table[string, string]
  for name in packed:
    let n = roots[name].child("Particle")
    if n == nil: raise newException(ValueError, "no Particle in the file of class " & name)
    # Class names are 63 characters at most.
    if (n.attr("Name") & EditedSuffix).len > 63:
      raise newException(ValueError, "particle class name too long to pack as edited: " & name)
    names[name] = n.attr("Name") & EditedSuffix
  createDir(dir)
  var files: seq[string]
  for name in packed:
    let root = roots[name]
    root.child("Particle").setAttr("Name", names[name])
    particleLinks(root, proc(link: XmlNode) =
      let to = link.innerText.strip.toLowerAscii
      if to in names: link.setText(names[to]))
    let dst = dir / ParticleFilePrefix & names[name] & ".xml"
    writeFile(dst, xmlHeader & $root & "\n")
    files.add dst
  (files, names)

proc soundDir*(): string =
  ## Sound preview's cache (music.nim): a WAV of every recording.
  catwalkCache() / "sounds"

proc ambientsPath*(p: Project): string =
  ## The project's own ambient sounds (ambients.nim).
  p.dir / "ambients.json"

proc soundsDir*(p: Project): string =
  ## Imported sounds' WAVs (their SNDDs are in oni/): for previews and Build.
  p.dir / "sounds"

var openSoundsDir*: string
  ## The open project's soundsDir: its recordings preview like level 0's.

proc recordingWav*(name: string): string =
  ## The WAV of a recording (zap07 for SNDDzap07.aif): the open project's own,
  ## else level 0's in the cache.
  if openSoundsDir.len > 0:
    let own = openSoundsDir / name.toLowerAscii & ".aif.wav"
    if fileExists(own): return own
  soundDir() / name.toLowerAscii & ".aif.wav"

const
  SoundFormats* = ["wav", "mp3", "ogg", "oga", "opus", "flac", "aif", "aiff", "aifc", "m4a",
                   "aac", "wma", "mka", "webm", "mp4"]
  ImportedSoundPrefix* = "cw_"
  MaxImportedName = 15
    ## Of the file's name in cw_<name>: rec_cw_<name>_<n>__p<percent> fits Oni's 31 characters.

proc fixAdpcmByteRate(wav: string) =
  ## ffmpeg writes MS ADPCM's bytes per second as if each block were full;
  ## level 0's sounds have rate * block / samples per block (11155 mono).
  var w = readFile(wav)
  var i = 12
  while i + 8 <= w.len:
    let n = w[i + 4].ord or (w[i + 5].ord shl 8) or (w[i + 6].ord shl 16) or (w[i + 7].ord shl 24)
    if w[i ..< i + 4] == "fmt " and n >= 22 and i + 8 + 22 <= w.len:
      let f = i + 8
      proc u16(k: int): int = w[k].ord or (w[k + 1].ord shl 8)
      let rate = u16(f + 4) or (u16(f + 6) shl 16)
      let (align, spb) = (u16(f + 12), u16(f + 18))
      if u16(f) != 2 or spb == 0: return
      let bps = rate * align div spb
      for k in 0 .. 3: w[f + 8 + k] = char((bps shr (8 * k)) and 0xff)
      writeFile(wav, w)
      return
    i += 8 + n + (n and 1)
  raise newException(IOError, "ffmpeg wrote no sound: " & wav)

proc importSoundsJob*(c: Config, p: Project, files: seq[string],
                      onDone: proc(names: seq[string])): Job =
  ## Audio files become recordings of this project, cw_<name>.aif: an SNDD in
  ## oni/, packed with the level, and its WAV in sounds/. Sound fields play one
  ## as rec_cw_<name>. Oni runs every sound at 22050 Hz (see music.decodeWav),
  ## so they're resampled to that, as MS ADPCM in level 0's block sizes (512
  ## bytes a channel), mono or stereo. The cw_ prefix keeps level 0's from
  ## taking their place (level 0 wins same-name lookups).
  var names = new seq[string]
  proc steps(i: int, file: string): seq[Step] =
    # A proc per file: closures made in a loop would share its variables.
    let work = p.buildDir / "import" / "sound" & $i
    let label = file.extractFilename
    var name, wav: string
    var channels = 1
    @[action("Reading " & label, proc() =
        if findExe("ffmpeg").len == 0 or findExe("ffprobe").len == 0:
          raise newException(IOError, "importing sounds needs ffmpeg and ffprobe")
        # poDaemon: no console window flashing up on Windows.
        const opts = when defined(windows): {poStdErrToStdOut, poUsePath, poEvalCommand, poDaemon}
                     else: {poStdErrToStdOut, poUsePath, poEvalCommand}
        let (output, code) = execCmdEx(quoteShellCommand(["ffprobe", "-v", "error",
          "-select_streams", "a:0", "-show_entries", "stream=channels", "-of", "csv=p=0", file]), opts)
        var n = 0
        try: n = parseInt(output.strip.splitLines()[0].strip)
        except ValueError, IndexDefect: discard
        if code != 0 or n <= 0: raise newException(IOError, "no sound in " & file)
        channels = if n >= 2: 2 else: 1
        var base = safeName(file).toLowerAscii
        if base.len > MaxImportedName: base.setLen MaxImportedName
        base = ImportedSoundPrefix & base
        name = base
        var k = 2
        while fileExists(p.oniDir / "SNDD" & name & ".aif.oni") or name in names[]:
          name = base & "_" & $k
          inc k
        if dirExists(work): removeDir(work)
        createDir(work)
        createDir(p.oniDir)
        wav = work / name & ".aif.wav"),
      command("Converting " & label, proc(): seq[string] =
        @["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", file,
          "-map", "0:a:0", "-map_metadata", "-1", "-fflags", "+bitexact",
          "-ac", $channels, "-ar", "22050", "-c:a", "adpcm_ms", "-block_size", $(512 * channels), wav]),
      action("Checking " & label, proc() = fixAdpcmByteRate(wav)),
      # OniSplit names the SNDD after the file, less its .wav: SNDDcw_<name>.aif.
      command("Packing " & label, proc(): seq[string] = c.splitArgs("-create", p.oniDir, wav)),
      action("Adding " & label, proc() =
        if not fileExists(p.oniDir / "SNDD" & name & ".aif.oni"):
          raise newException(IOError, "OniSplit made no sound of " & file)
        createDir(p.soundsDir)
        moveFile(wav, p.soundsDir / name & ".aif.wav")
        removeDir(work)
        names[].add name)]
  var all: seq[Step]
  for i, file in files: all.add steps(i, file)
  all.add action("Done", proc() = onDone(names[]))
  newJob("Importing sounds", p.logPath, all)

proc usedRecordings*(p: Project): HashSet[string] =
  ## The rec_<name> sounds in the project's classes, objects, lights and scripts.
  var files: seq[string]
  for sub in [p.classesDir, p.objectsDir, p.dir / "IGMD"]:
    for f in walkDirRec(sub):
      if f.endsWith(".xml") or f.endsWith(".bsl") or f.endsWith(".bslx"): files.add f
  if fileExists(p.lightsPath): files.add p.lightsPath
  for f in files:
    for m in readFile(f).findWordsWithPrefix(RecordingPrefix, {'A'..'Z', 'a'..'z', '0'..'9', '_', '.', '-'}):
      result.incl m

proc dropUnusedSounds(p: Project, work: string) =
  ## Imported sounds (SNDDcw_*) that nothing in the level plays stay out of it.
  var used = loadAmbients(p.ambientsPath).usedSounds
  for id in p.usedRecordings: used.incl splitRecording(id)[0].toLowerAscii
  for f in walkFiles(work / "SNDD" & ImportedSoundPrefix & "*.aif.oni"):
    if f.extractFilename["SNDD".len .. ^(".aif.oni".len + 1)].toLowerAscii notin used: removeFile(f)

proc recordingSources(p: Project, dir: string): seq[string] =
  ## A rec_<name> sound in the project's classes, objects, lights or scripts is one
  ## recording. Oni only plays definitions, so the level gets its own: a sound
  ## group of that recording alone, and an impulse and a looping ambient of the
  ## group. The recording itself stays in level 0. Oni adds a level's OSBDs to
  ## level 0's (OSiGroup_Load); an impulse needs Arklite to find its group.
  let names = p.usedRecordings
  if names.len == 0: return
  createDir(dir)
  for id in names.toSeq.sorted:
    let (name, pitch) = splitRecording(id)
    if id.len > 31:   # Oni's sound names hold 31 characters.
      raise newException(ValueError, "the sound name " & id & " is too long for Oni: use this recording at pitch 1")
    let own = p.soundsDir / name.toLowerAscii & ".aif.wav"   # imported (importSoundsJob)
    let wav = if fileExists(own): own else: recordingWav(name)
    if not fileExists(wav):
      raise newException(ValueError, "the sound " & id & " isn't a recording in " & soundDir() &
                         " (playing any sound's preview extracts them)")
    let head = readFile(wav)
    if head.len < 24:
      raise newException(ValueError, "unreadable recording: " & wav)
    let channels = head[22].ord or (head[23].ord shl 8)
    let pieces = [("grp", &"""<Oni>
  <SoundGroup>
    <Volume>1</Volume>
    <Pitch>1</Pitch>
    <Flags></Flags>
    <NumberOfChannels>{channels}</NumberOfChannels>
    <Permutations>
      <Permutation>
        <Weight>10</Weight>
        <Volume><Min>1</Min><Max>1</Max></Volume>
        <Pitch><Min>{pitch}</Min><Max>{pitch}</Max></Pitch>
        <Sound>{name}.aif</Sound>
      </Permutation>
    </Permutations>
  </SoundGroup>
</Oni>
"""), ("imp", &"""<Oni>
  <ImpulseSound>
    <Group>{id}</Group>
    <Priority>Normal</Priority>
    <Volume>
      <Distance><Min>25</Min><Max>260</Max></Distance>
      <Angle><Min>360</Min><Max>360</Max><MinAttenuation>0</MinAttenuation></Angle>
    </Volume>
    <AlternateImpulse><Treshold>0</Treshold><Impulse></Impulse></AlternateImpulse>
    <ImpactVelocity>0</ImpactVelocity>
    <MinOcclusion>0</MinOcclusion>
  </ImpulseSound>
</Oni>
"""), ("amb", &"""<Oni>
  <AmbientSound>
    <Priority>Normal</Priority>
    <Flags></Flags>
    <DetailTrackProperties>
      <SphereRadius>10</SphereRadius>
      <ElapsedTime><Min>0</Min><Max>0</Max></ElapsedTime>
    </DetailTrackProperties>
    <Volume><Distance><Min>10</Min><Max>50</Max></Distance></Volume>
    <DetailTrack></DetailTrack>
    <BaseTrack1>{id}</BaseTrack1>
    <BaseTrack2></BaseTrack2>
    <InSound></InSound>
    <OutSound></OutSound>
    <Treshold>3</Treshold>
    <MinOcclusion>0</MinOcclusion>
  </AmbientSound>
</Oni>
""")]
    for (kind, body) in pieces:
      let dst = dir / "OSBD" & id & "." & kind & ".xml"
      writeFile(dst, xmlHeader & body)
      result.add dst
  let log = open(p.logPath, fmAppend)
  log.writeLine "recordings defined: " & names.toSeq.sorted.join(", ")
  log.close()

proc wavChannels(wav: string): int =
  ## A recording's channel count (1 or 2); raises ValueError when unreadable.
  var head = ""
  try:
    let f = open(wav)
    head = newString(24)
    head.setLen f.readBuffer(head[0].addr, 24)
    f.close()
  except IOError: discard
  if head.len < 24: raise newException(ValueError, "unreadable recording: " & wav)
  head[22].ord or (head[23].ord shl 8)

proc ambientSources(p: Project, dir: string): seq[string] =
  ## The project's own ambients (ambients.json): an OSBD .amb each and a .grp per
  ## track with sounds. A group's channel count is its recordings'.
  let ambs = loadAmbients(p.ambientsPath)
  if ambs.len == 0: return
  createDir(dir)
  for a in ambs:
    for t in AmbTrack:
      let g = a.tracks[t]
      if g.perms.len == 0: continue
      var channels = 0
      for perm in g.perms:
        let name = perm.sound.soundBase
        let own = p.soundsDir / name & ".aif.wav"
        let wav = if fileExists(own): own else: recordingWav(name)
        if not fileExists(wav):
          raise newException(ValueError, "the ambient " & a.name & " plays " & name &
                             ", which isn't a recording in " & soundDir() & " (playing any sound's preview extracts them)")
        let ch = wavChannels(wav)
        if channels == 0: channels = ch
        elif ch != channels:
          raise newException(ValueError, "the ambient " & a.name & "'s " & $t &
                             " mixes mono and stereo recordings (" & name & "): Oni plays a group in one of them")
      let dst = dir / "OSBD" & a.groupName(t) & ".grp.xml"
      writeFile(dst, xmlHeader & groupXml(g, channels))
      result.add dst
    let dst = dir / "OSBD" & a.name & ".amb.xml"
    writeFile(dst, xmlHeader & ambientXml(a))
    result.add dst
  let log = open(p.logPath, fmAppend)
  log.writeLine "level ambients defined: " & ambs.mapIt(it.name).join(", ")
  log.close()

proc classSources(p: Project, dir: string): seq[string] =
  ## What Build compiles as objects: the object lists, plus each edited class
  ## renamed to <name>EditedSuffix (see classCacheDir), with the characters of
  ## that class pointed at the new name in a copy of the character list, and
  ## likewise the edited particle classes (particleSources) and Particle objects.
  if dirExists(dir): removeDir(dir)
  let edited = p.editedClasses
  if edited.len > 0: createDir(dir)
  var placed: seq[string]
  let hidden = p.loadHidden
  let partList = p.objectsDir / "BINACJBOParticle.xml"
  if fileExists(partList):
    for o in loadObjectFile(partList)[1]:
      if not hidden.leftOut(o): placed.add o.node.xpath("OSD/Class").str.strip
  let (particleFiles, particleNames) = p.particleSources(dir, placed)
  result.add particleFiles
  # Ambient light sounds join the Sound list, numbered after every object.
  let lightSounds = p.lightAmbients
  var lightSoundsAdded = false
  var renamed: seq[string]
  for name in edited:
    # Class names are 63 characters at most with the tag (CHAR Class is 64 bytes).
    if ("ONCC" & name & EditedSuffix).len > 63:
      raise newException(ValueError, "class name too long to pack as edited: " & name)
    let dst = dir / "ONCC" & name & EditedSuffix & ".xml"
    copyFile(p.classPath(name), dst)
    result.add dst
  for f in walkFiles(p.objectsDir / "*.xml"):
    let renameChars = edited.len > 0 and f.extractFilename == "BINACJBOCharacter.xml"
    let renameParts = particleNames.len > 0 and f == partList
    # Lists with Catwalk's own fields (RespawnTime, ActivationMessage, Scale) go through a
    # copy without them.
    let addSounds = lightSounds.len > 0 and f.extractFilename == "BINACJBOSound.xml"
    # Hidden objects (or a hidden layer's) stay out of the level: a copy without them.
    let (file, all) = loadObjectFile(f)
    let objs = all.filterIt(not hidden.leftOut(it))
    let dropHidden = objs.len < all.len
    if not renameChars and not renameParts and not addSounds and not dropHidden and
       not hasEditorFields(readFile(f)):
      result.add f
      continue
    if dropHidden and file.list != nil:
      for o in all:
        if hidden.leftOut(o):
          for k in 0 ..< file.list.len:
            if file.list[k] == o.node:
              file.list.delete(k)
              break
    if addSounds and file.list != nil:
      for n in lightSounds: file.list.add n
      lightSoundsAdded = true
    if renameChars:
      for o in objs:
        let cls = o.node.xpath("OSD/Class")
        if cls != nil and cls.str.strip in edited:
          renamed.add o.label
          cls.setText(cls.str.strip & EditedSuffix)
    if renameParts:
      for o in objs:
        let cls = o.node.xpath("OSD/Class")
        if cls != nil and cls.str.strip.toLowerAscii in particleNames:
          cls.setText(particleNames[cls.str.strip.toLowerAscii])
    # A console's message: its page, and a Script event that shows it.
    for o in objs:
      if o.consoleMessage.len == 0: continue
      let name = o.consoleMessageName
      createDir(dir)
      let page = dir / "TxtC" & name & ".xml"
      writeFile(page, consolePageXml(o.consoleMessage))
      result.add page
      var events = o.node.xpath("OSD/Events")
      if events == nil:
        events = newElement("Events")
        o.node.xpath("OSD").add events
      let ev = newElement("Script")
      ev.setAttr("Function", name)
      events.add ev
    discard file.stripEditorFields()
    createDir(dir)
    let dst = dir / f.extractFilename
    file.saveTo(dst)
    result.add dst
  if lightSounds.len > 0:
    if not lightSoundsAdded:
      createDir(dir)
      let dst = dir / "BINACJBOSound.xml"
      let list = newElement("Objects")
      for n in lightSounds: list.add n
      writeFile(dst, xmlHeader & $newXmlTree("Oni", [list]) & "\n")
      result.add dst
    let log = open(p.logPath, fmAppend)
    log.writeLine $lightSounds.len & " light ambient sounds (as Sound objects): " &
                  lightSounds.mapIt(it.xpath("OSD/Class").str).join(", ")
    log.close()
  if particleNames.len > 0:
    let log = open(p.logPath, fmAppend)
    log.writeLine "edited particle classes packed: " & toSeq(particleNames.values).sorted.join(", ")
    log.close()
  if edited.len > 0:
    let log = open(p.logPath, fmAppend)
    log.writeLine "edited classes: " & edited.join(", ") & "; characters using them: " &
                  (if renamed.len > 0: renamed.join(", ") else: "none")
    log.close()
  result.add p.recordingSources(dir)
  result.add p.ambientSources(dir)

# --- skies -------------------------------------------------------------------

proc customSkyXml(sky: string, bottom: bool): string =
  ## An ONSK with the sky's faces and nothing else in it.
  var faces = ""
  for f in SkyFaces: faces.add &"<Link>TXMP{sky}_{f}</Link>"
  faces.add(if bottom: &"<Link>TXMP{sky}_{SkyBottom}</Link>" else: "<Link></Link>")
  proc links(n: int): string =
    for _ in 0 ..< n: result.add "<Link></Link>"
  proc zeros(n: int): string =
    for _ in 0 ..< n: result.add "<Float>0</Float>"
  xmlHeader & &"""<Oni>
  <ONSK id="0">
    <SkyboxTextures>{faces}</SkyboxTextures>
    <Planets>{links(8)}</Planets>
    <SunFlare></SunFlare>
    <Stars>{links(5)}</Stars>
    <PlanetCount>0</PlanetCount>
    <NoSunFlare>-1</NoSunFlare>
    <PlanetWidths>{zeros(8)}</PlanetWidths>
    <PlanetHeights>{zeros(8)}</PlanetHeights>
    <PlanetElevations>{zeros(8)}</PlanetElevations>
    <PlanetAzimuths>{zeros(8)}</PlanetAzimuths>
    <SunFlareSize>1</SunFlareSize>
    <SunFlareIntensity>1</SunFlareIntensity>
    <StarCount>0</StarCount>
    <RandomSeed>0</RandomSeed>
    <StarTextureCount>0</StarTextureCount>
  </ONSK>
</Oni>
"""

proc skySteps(c: Config, p: Project, work, geo: string): seq[Step] =
  ## A sky imported into the project goes into the level as its own ONSK and
  ## TXMPs; a game level whose sky was changed gets its ONLV relinked. Made
  ## from scratch, the level links its sky by name already. The sky's images
  ## stay as they are: its grade goes on the copies made here.
  let
    src = geo / "sky"
    onlvName = "ONLV" & p.envName & ".oni"
    xmlPath = geo / "sky-xml" / "ONLV" & p.envName & ".xml"
    stock = p.sky
    sky = p.builtSky
    grade = p.skyGrade
    custom = p.isCustomSky(stock)
    own = p.isLevelSky(stock)   # the level's own (an AE map's), as import kept it
  if custom or sky != stock:
    var faces = @SkyFaces
    let hasBottom = (custom and fileExists(p.customSkyDir(stock) / SkyBottom & ".tga")) or
                    (own and fileExists(p.levelSkyDir(stock) / SkyBottom & ".tga"))
    if hasBottom: faces.add SkyBottom
    proc image(face: string): string =
      if custom: p.customSkyDir(stock) / face & ".tga"
      elif own: p.levelSkyDir(stock) / face & ".tga"
      else: skyFace(stock, face)
    proc skyXml(): string =
      if custom: return customSkyXml(sky, hasBottom)
      # The original ONSK, for its stars and planets, with these faces.
      let file = if own: p.levelSkyDir(stock) / "onsk.xml" else: skyDir() / stock / "onsk.xml"
      if not fileExists(file):
        if stock notin Skies:
          raise newException(ValueError, "the project has no copy of the level's sky " & stock &
                             ", so its brightness and tint can't change: import the level again")
        raise newException(ValueError, "level 0's skies aren't extracted yet: try again in a moment")
      var links = ""
      for f in SkyFaces: links.add &"<Link>TXMP{sky}_{f}</Link>"
      links.add (if hasBottom: &"<Link>TXMP{sky}_{SkyBottom}</Link>" else: "<Link></Link>")
      readFile(file).replaceSpan("SkyboxTextures", "<SkyboxTextures>" & links & "</SkyboxTextures>")
    result.add @[
      action("Preparing the sky", proc() =
        if dirExists(src): removeDir(src)
        createDir(src)
        for f in faces:
          let dst = src / sky & "_" & f & ".tga"
          if grade.isPlain: copyFile(image(f), dst)
          else: writeTga(dst, readTga(readFile(image(f))).graded(grade))),
      command("Writing sky textures", proc(): seq[string] =
        result = c.splitArgs("-create:txmp", work, "-nomipmaps", "-nouwrap", "-novwrap", "-large")
        for f in faces: result.add src / sky & "_" & f & ".tga"),
      action("Writing the sky", proc() = writeFile(src / "ONSK" & sky & ".xml", skyXml())),
      command("Compiling the sky", proc(): seq[string] =
        c.splitArgs("-create", work, src / "ONSK" & sky & ".xml"))]
  if p.scratch or sky == p.findSky: return
  result.add @[
    command("Reading the level", proc(): seq[string] =
      c.splitArgs("-extract:xml", geo / "sky-xml", work / onlvName)),
    action("Linking the sky", proc() =
      let link = if sky.len > 0: "ONSK" & sky else: ""
      writeFile(xmlPath, readFile(xmlPath).replaceElement("SkyBox", "<SkyBox>" & link & "</SkyBox>"))),
    command("Writing the level", proc(): seq[string] =
      c.splitArgs("-create", geo / "sky-onlv", xmlPath)),
    action("Linking level", proc() = copyCreated(geo / "sky-onlv", work))]

proc buildJob*(c: Config, p: Project, then: seq[Step] = @[]): Job =
  ## Rebuilds the level into CustomLevels/<Folder>/. The environment is rebuilt
  ## from geometry.json only when the geometry was edited.
  let
    work = p.buildDir / "oni"
    objs = p.buildDir / "objects"
    geo = p.buildDir / "geometry"
    outDir = c.customLevels / p.folder
    dat = outDir / p.source & ".dat"
    akevName = "AKEV" & p.envName & ".oni"
    onlvName = "ONLV" & p.envName & ".oni"
  var sources: seq[string]   # Object lists and edited classes to compile.
  var steps = @[
    action("Preparing", proc() =
      if fileExists(p.vertexLightPath): removeFile(p.vertexLightPath)
      for d in [work, objs]:
        if dirExists(d): removeDir(d)
        createDir(d)
      for f in walkFiles(p.oniDir / "*.oni"):
        try: createHardlink(f, work / f.extractFilename)
        except OSError: copyFile(f, work / f.extractFilename)),
    action("Applying class edits", proc() =
      sources = classSources(p, p.buildDir / "classes")
      p.dropUnusedSounds(work)),
    commandFiles("Compiling objects", proc(): FileCommand =
      (c.splitArgs("-create", objs), sources), explainObjectError),
    action("Collecting objects", proc() =
      for f in walkFiles(objs / "*.oni"):
        let dst = work / f.extractFilename
        if fileExists(dst): removeFile(dst)   # a hardlink to the project's copy
        moveFile(f, dst))]

  if p.scratch:
    steps.add scratchSteps(c, p, work, geo)
  elif p.hasGeometry and (p.geometryEdited or p.hidesGeometry(p.loadHidden)):
    var model: Geometry
    var levelXml = ""
    let imageOf = proc(name: string): string = p.textureImage(name)
    var linked: tuple[linked, faces: int, ids: seq[int32], built: Geometry]
    steps.add @[
      action("Writing geometry", proc() =
        if dirExists(geo): removeDir(geo)
        let built = p.builtGeometry(p.loadHidden, log = true)
        model = built.geo
        logFaceProblems(p, model, built.oldIndex)
        fitClampedTextures(c, p, model, built.oldIndex)
        var rooms = if fileExists(p.bnvDae): @[p.bnvDae] else: @[]
        if rooms.len > 0 and model.origMoved:
          # Level Rescale scaled the level: its AI rooms go in scaled the same way.
          let scaled = geo / "rooms" / p.bnvDae.extractFilename
          rescaledDae(p.bnvDae, scaled, model.origScaleNow, model.origOffset)
          let f = open(p.logPath, fmAppend)
          f.writeLine &"AI rooms scaled by {model.origScaleNow:g} (Level Rescale): {scaled}"
          f.close()
          rooms = @[scaled]
        levelXml = writeLevelSource(model, geo / "src", p.envName, p.builtSky, imageOf,
                                    p.markersDir, rooms)),
      command("Building environment", proc(): seq[string] =
        c.splitArgs("-create:level", geo / "out", levelXml))] &
      animatedTextureSteps(c, p, geo / "out", geo / "anim") & @[
      command("Reading environment back", proc(): seq[string] =
        c.splitArgs("-extract:xml", geo / "xml", geo / "out" / akevName)),
      # OniSplit links ghosts and door frames to TXMP_marker_* but doesn't write
      # those textures; the engine dereferences every quad's texture on load.
      commandFiles("Writing marker textures", proc(): FileCommand =
        var tgas: seq[string]
        for f in walkFiles(p.markersDir / "_marker_*.tga"): tgas.add f
        if tgas.len == 0:
          writeMarkerTextures(p.markersDir)   # As OniSplit draws them (pictures.nim).
          for f in walkFiles(p.markersDir / "_marker_*.tga"): tgas.add f
        if tgas.len == 0: raise newException(IOError, "no marker textures in " & p.markersDir)
        (c.splitArgs("-create:txmp", geo / "markers"), tgas)),
      action("Linking object geometry", proc() =
        let akevOni = geo / "out" / akevName
        linked = restoreObjectIds(model, geo / "xml" / "AKEV" & p.envName & ".xml", akevOni)
        logCollision(p, restoreCollision(model, linked.built, geo / "xml" / "AKEV" & p.envName & ".xml",
                                         akevOni))
        writeAnims(p, model, linked.built)
        let dst = work / akevName
        if fileExists(dst): removeFile(dst)
        copyFile(akevOni, dst)
        # The original AGDB has one debug entry per original quad; packed next to
        # the rebuilt AKEV it would win over the AKEV's own (empty) one and no
        # longer match the quad count.
        let agdb = work / "AGDB" & p.envName & ".oni"
        if fileExists(agdb): removeFile(agdb)
        # Textures: only ones the level didn't have (added in Catwalk). Textures
        # the original referenced but didn't contain come from level 0 at runtime.
        var base: HashSet[string]
        if fileExists(p.baseTexturesPath):
          for l in readFile(p.baseTexturesPath).splitLines:
            if l.len > 0: base.incl l
        for f in walkFiles(geo / "out" / "TXMP*.oni"):
          let name = f.extractFilename
          if not fileExists(work / name) and name[4 .. ^5] notin base:
            copyFile(f, work / name)
        for f in walkFiles(geo / "markers" / "TXMP*.oni"):
          let dst = work / f.extractFilename
          if fileExists(dst): removeFile(dst)
          copyFile(f, dst)),
      # The level's ONLV refers to AKEV quads by index (object quad lists, door
      # frames); remap those from the original AKEV to the rebuilt one.
      command("Reading level links", proc(): seq[string] =
        c.splitArgs("-extract:xml", geo / "orig", p.oniDir / akevName, p.oniDir / onlvName)),
      action("Remapping level links", proc() =
        let orig = importAkevXml(geo / "orig" / "AKEV" & p.envName & ".xml")
        if model.origMoved:
          # Level Rescale moved the door frames: match them where they are now.
          let (s, t) = (model.origScaleNow, model.origOffset)
          for q in orig.points.mitems:
            q = vec3((q.x * s + t.x).float32, (q.y * s + t.y).float32, (q.z * s + t.z).float32)
        let r = remapLevelLinks(orig, linked.built, linked.ids,
                                geo / "orig" / "ONLV" & p.envName & ".xml")
        let f = open(p.logPath, fmAppend)
        f.writeLine $r.objects & " object quad lists (" & $r.added & " new), " & $r.doors &
                    " doors (" & $r.lostDoors & " without a matching frame)"
        f.close()
        # A quad whose texture resolves nowhere crashes the game while loading.
        # Resolvable: packed with the level, or used by the original level (whose
        # missing ones come from level 0). Names match case-insensitively.
        var known: HashSet[string]
        for t in walkFiles(work / "TXMP*.oni"): known.incl t.extractFilename[4 .. ^5].toLowerAscii
        for fc in orig.faces: known.incl fc.texture.toLowerAscii
        var missing: seq[string]
        for fc in linked.built.faces:
          if fc.texture.toLowerAscii notin known and fc.texture notin missing: missing.add fc.texture
        linked.built = nil
        if missing.len > 0:
          raise newException(ValueError, "textures used but not available in game: " & missing.join(", "))),
      command("Writing level links", proc(): seq[string] =
        c.splitArgs("-create", geo / "onlv", geo / "orig" / "ONLV" & p.envName & ".xml")),
      action("Linking level", proc() = copyCreated(geo / "onlv", work))]

  steps.add skySteps(c, p, work, geo)
  var game: Table[string, (string, int)]
  steps.add @[
    action("Preparing output", proc() =
      if not dirExists(c.customLevels):
        raise newException(IOError, "CustomLevels folder missing (is the Custom Game mod installed?): " & c.customLevels)
      createDir(outDir)
      for f in walkFiles(outDir / "level*_Final.*"): removeFile(f)),
    action("Leaving out the game's textures", proc() =
      game = gameTextures(c.gameData, p.levelNumber, p.textureCollections)
      dropGameTextures(work, game)),
    command("Packing level", proc(): seq[string] =
      c.splitArgs("-import:pc", work, dat)),
    action("Writing level info", proc() =
      var ini = "[level]\nname=" & p.title & (if p.preview: " (preview)" else: "") &
                "\nsource=" & $p.levelNumber & "\n"
      # Take Photo's picture, for Arklite's Join page (map_preview.c).
      if fileExists(p.photoPath):
        copyFile(p.photoPath, outDir / "preview.png")
        ini.add "preview=preview.png\n"
      let levels = textureLevels(dat, game)
      if levels.len > 0: ini.add "\n[textures]\nlevels=" & levels.join(",") & "\n"
      # Items with their own respawn time, for Arklite (matched by type and position).
      var respawn: seq[string]
      if dirExists(p.objectsDir):
        for o in p.builtObjects(p.loadHidden):
          let e = o.respawnEntry
          if e.len > 0: respawn.add e
      if respawn.len > 0:
        ini.add "\n[respawn]\ncount=" & $respawn.len & "\n"
        for i, e in respawn: ini.add "item" & $i & "=" & e & "\n"
      writeFile(outDir / "level.ini", ini)
      # Animated vertex lights, for Arklite (written while building the environment).
      if fileExists(p.vertexLightPath): copyFile(p.vertexLightPath, outDir / "vertexlight.bin")
      elif fileExists(outDir / "vertexlight.bin"): removeFile(outDir / "vertexlight.bin")
      # Credits of the imported models in it (credits.nim), shipped with the level.
      if fileExists(p.dir / LicensesFile): copyFile(p.dir / LicensesFile, outDir / LicensesFile)
      elif fileExists(outDir / LicensesFile): removeFile(outDir / LicensesFile)
      # Particles in spinning groups, also for Arklite.
      let spinning = writeSpinParticles(
        p.builtSpins(p.loadHidden),
        outDir / "spinparticles.bin")
      if spinning > 0:
        let f = open(p.logPath, fmAppend)
        f.writeLine $spinning & " spinning particles (spinparticles.bin, turned by Arklite)"
        f.close()
      # Scan lines over textures (texfilter.nim), drawn by Arklite.
      let filtered = writeTexFilters(p.texFilters, outDir / "texfilters.bin")
      if filtered.len > 0:
        let f = open(p.logPath, fmAppend)
        f.writeLine $filtered.len & " filtered textures (texfilters.bin, drawn by Arklite): " & filtered.join(", ")
        f.close()
      let igmd = p.dir / "IGMD"
      if dirExists(outDir / "IGMD"): removeDir(outDir / "IGMD")
      if dirExists(igmd): copyTree(igmd, outDir / "IGMD")
      buildBslx(c, p, outDir / "IGMD" / p.envName)
      startOnLoad(p, outDir / "IGMD" / p.envName)
      writeConsoleScripts(p, outDir / "IGMD" / p.envName))]
  steps.add then
  newJob("Building " & p.folder, p.logPath, steps)

proc launchStep*(c: Config, p: Project, spawn = 0): Step =
  ## Starts the game straight into the project's level; at the player placement with object id
  ## spawn when not 0 (Arklite, ARKLITE_SPAWN). Arklite's debug keys are on (ARKLITE_DEBUG_KEYS):
  ## PageDown/PageUp the next/previous player placement, V fly, Shift+V noclip.
  let savePoint = p.gameSavePoint
  action("Starting Oni", proc() =
    if c.game.len == 0:
      raise newException(IOError, "no game set: pick Oni.exe in View > Settings > General")
    if not fileExists(c.game):
      raise newException(IOError, "game not found: " & c.game)
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    env["ARKLITE_AUTOSTART"] = p.folder
    env["ARKLITE_SAVEPOINT"] = $savePoint
    if spawn > 0: env["ARKLITE_SPAWN"] = $spawn
    else: env.del "ARKLITE_SPAWN"
    env["ARKLITE_DEBUG_KEYS"] = "1"
    # The game's output (Wine's crash address and backtrace) goes to build/game.log.
    createDir(p.buildDir)
    let log = p.buildDir / "game.log"
    # Oni.exe starts windowed, as the installer's launch script starts it.
    const Args = ["-noswitch", "-debugfiles"]
    var pr: Process
    if c.game.isExe:
      when defined(windows):
        pr = startProcess(c.game, workingDir = c.game.parentDir, env = env, args = Args)
      else:
        let wine = findExe("wine")
        if wine.len == 0: raise newException(IOError, "Oni.exe needs Wine, which isn't installed")
        let prefix = winePrefixOf(c.game)
        if prefix.len > 0: env["WINEPREFIX"] = prefix
        pr = startProcess("/bin/sh", workingDir = c.game.parentDir, env = env, options = {poDaemon},
                          args = @["-c", "exec \"$0\" \"$1\" \"$3\" \"$4\" >\"$2\" 2>&1", wine,
                                   c.game.extractFilename, log] & @Args)
    else:
      when defined(windows):  # a .bat or .cmd
        pr = startCmd(@[c.game], "> " & cmdQuote(log) & " 2>&1", workingDir = c.aeDir, env = env)
      else:
        pr = startProcess("/bin/sh", workingDir = c.aeDir, env = env, options = {poDaemon},
                          args = ["-c", "exec \"$0\" >\"$1\" 2>&1", c.game, log])
    pr.close())

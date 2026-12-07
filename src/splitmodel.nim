## File > Import > Models' Splitter add-on: each piece of a model file as its
## own Wavefront OBJ (+ MTL) in one folder, which the next add-on or the import
## then takes (unless Import as is Files only).
##
## Pieces are the file's objects (OBJ o, or g when it has no o; glTF nodes;
## Collada nodes; FBX Models), or its loose parts: faces joined by shared
## corners, within each object. Each piece is centered on its middle along X
## and Z; its origin is at its lowest point (bottom center, where it stands)
## or at its middle. The file's turns and scales stay in the points.
##
## Writing never replaces a file the splitter didn't write: a piece whose OBJ
## or MTL name is taken by another file gets name_2 (and so on), and a texture
## is copied under a free name unless the same picture is there already. Names
## are also kept apart as furniture classes (className: 31 characters), so the
## pieces don't share one when imported.

import std/[os, strutils, tables, sets, strformat, json]
import vmath
import modelimport, lowpoly, jobs

type
  SplitBy* = enum
    sbObjects = "objects"        ## The file's objects.
    sbLoose = "loose"            ## Loose parts of each object.
  SplitOrigin* = enum
    soBottom = "bottom"          ## The lowest point, centered (where it stands).
    soCenter = "center"          ## The middle of its bounds.
  SplitResult* = object
    source*: string              ## The model split.
    dir*: string                 ## The folder written.
    error*: string               ## Why it couldn't be split ("" = it was).
    files*: seq[string]          ## The OBJ of each piece.
    objects*: int                ## Objects in the file (with faces).
    warnings*: seq[string]

const
  Marker = "by Catwalk's Model Splitter"   ## In the first line of every OBJ it writes.
  ClassLen = 31                             ## className's limit.

proc pieceGroups(m: Model, by: SplitBy, unnamed: string): seq[(string, seq[int])] =
  ## (name, its polygons) for each piece with faces, in the file's order. An
  ## object with no name takes unnamed (the file's).
  var n = max(1, m.pieces.len)
  for p in m.polys: n = max(n, p.piece + 1)
  var objs = newSeq[seq[int]](n)
  for i, p in m.polys: objs[max(0, p.piece)].add i
  for k, polys in objs:
    if polys.len == 0: continue
    var name = if k < m.pieces.len: m.pieces[k].strip else: ""
    if name.len == 0: name = unnamed
    if by == sbObjects:
      result.add (name, polys)
      continue
    # Union-find over the polygons: two share a part when they share a corner's point.
    var parent = newSeq[int](polys.len)
    for i in 0 ..< parent.len: parent[i] = i
    proc root(i: int): int =
      var r = i
      while parent[r] != r: r = parent[r]
      var j = i
      while parent[j] != r:
        let next = parent[j]
        parent[j] = r
        j = next
      r
    var firstAt: Table[array[3, float32], int]
    for li, pi in polys:
      for q in m.polys[pi].pos:
        let key = [q.x, q.y, q.z]
        let other = firstAt.getOrDefault(key, -1)
        if other < 0: firstAt[key] = li
        else:
          let (a, b) = (root(li), root(other))
          if a != b: parent[max(a, b)] = min(a, b)
    var partOf: Table[int, int]
    var parts: seq[seq[int]]
    for li, pi in polys:
      let r = root(li)
      if r notin partOf:
        partOf[r] = parts.len
        parts.add @[]
      parts[partOf[r]].add pi
    if parts.len == 1: result.add (name, parts[0])
    else:
      for j, part in parts: result.add (name & " " & $(j + 1), part)

proc safeName(s, fallback: string): string =
  ## s as a file name on Linux and Windows.
  for ch in s:
    if ch in {'/', '\\', ':', '*', '?', '"', '<', '>', '|'} or ch.ord < 32 or ch.ord == 127: result.add '_'
    else: result.add ch
  result = result.strip(chars = {' ', '.'})
  if result.len == 0: result = fallback
  # Windows' device names, also before an extension (con.obj).
  let stem = result.split('.')[0].strip.toUpperAscii
  if stem in ["CON", "PRN", "AUX", "NUL"] or
     (stem.len == 4 and stem[0 .. 2] in ["COM", "LPT"] and stem[3] in {'1'..'9'}):
    result = "_" & result

proc cutBytes(s: string, n: int): string =
  ## s's first n bytes or fewer, not ending inside a UTF-8 character.
  if s.len <= n: return s
  var k = max(0, n)
  while k > 0 and (s[k].ord and 0xC0) == 0x80: dec k
  s[0 ..< k]

proc firstLine(path: string): string =
  try:
    let f = open(path)
    defer: f.close()
    result = f.readLine
  except CatchableError: result = ""

proc ours(dir, base: string): bool =
  ## base.obj and base.mtl in dir are free, or an earlier split's.
  let (obj, mtl) = (dir / base & ".obj", dir / base & ".mtl")
  if not fileExists(obj) and not dirExists(obj) and not fileExists(mtl) and not dirExists(mtl): return true
  fileExists(obj) and Marker in firstLine(obj) and
    (not fileExists(mtl) and not dirExists(mtl) or firstLine(mtl) == "# Materials of " & base & ".obj")

proc samePath*(a, b: string): bool =
  ## One file (Windows: in any case, as its file names are).
  let (x, y) = (absolutePath(a).normalizedPath, absolutePath(b).normalizedPath)
  when defined(windows): x.toLowerAscii == y.toLowerAscii
  else: x == y

proc split*(m: Model, src, dir: string, by: SplitBy, origin: SplitOrigin): SplitResult =
  ## Writes m's pieces into dir (made when missing).
  createDir(dir)
  result.dir = dir
  var objs: HashSet[int]
  for p in m.polys: objs.incl p.piece
  result.objects = objs.len
  let srcName = src.splitFile.name
  var usedFiles, usedClasses: HashSet[string]
  var textureOf: Table[string, string]     ## Source picture -> its name in dir.
  var usedTextures: HashSet[string]
  var warned: HashSet[string]
  proc warn(r: var SplitResult, w: string) =
    if w notin warned:
      warned.incl w
      r.warnings.add w
  proc textureName(image, wanted: string): string =
    if image in textureOf: return textureOf[image]
    let ext = image.splitFile.ext
    var stem = wanted.replace('\\', '/').extractFilename.splitFile.name
    if stem.len == 0: stem = image.splitFile.name
    # Blanks as _: MTL readers split map_Kd lines at them.
    var flat = ""
    for ch in stem: flat.add(if ch in Whitespace: '_' else: ch)
    stem = safeName(flat, "texture")
    var n = 1
    while true:
      let name = (if n == 1: stem else: stem & "_" & $n) & ext
      let dst = dir / name
      if name.toLowerAscii notin usedTextures and not dirExists(dst) and
         (not fileExists(dst) or samePath(dst, image) or readFile(dst) == readFile(image)):
        usedTextures.incl name.toLowerAscii
        textureOf[image] = name
        return name
      inc n
  for (name, polys) in m.pieceGroups(by, srcName):
    let wanted = safeName(name, "piece")
    # A free name: as a file here (any case), as a class, and not the source itself.
    var base = wanted
    var n = 1
    while true:
      let cls = className(base & ".obj").toLowerAscii
      if base.toLowerAscii notin usedFiles and cls notin usedClasses and
         not samePath(dir / base & ".obj", src) and not samePath(dir / base & ".mtl", src) and ours(dir, base):
        usedFiles.incl base.toLowerAscii
        usedClasses.incl cls
        break
      inc n
      let suffix = "_" & $n
      base = (if wanted.len + suffix.len > ClassLen: cutBytes(wanted, max(1, ClassLen - suffix.len)) else: wanted) & suffix
    # The piece, with only its own materials, moved to its origin.
    var lo = vec3(Inf.float32)
    var hi = vec3(-Inf.float32)
    for i in polys:
      for q in m.polys[i].pos:
        lo = min(lo, q)
        hi = max(hi, q)
    let mid = (lo + hi) / 2
    let shift = vec3(mid.x, (if origin == soBottom: lo.y else: mid.y), mid.z)
    var piece = Model(unit: m.unit, pieces: @[name])
    var matOf: Table[int, int]
    for i in polys:
      var p = m.polys[i]
      p.piece = 0
      if p.mat >= 0 and p.mat < m.materials.len:
        if p.mat notin matOf:
          matOf[p.mat] = piece.materials.len
          var mm = m.materials[p.mat]
          if mm.image.len > 0 and fileExists(mm.image):
            mm.imageName = textureName(mm.image, if mm.imageName.startsWith("?"): "" else: mm.imageName)
          piece.materials.add mm
        p.mat = matOf[p.mat]
      else: p.mat = -1
      for q in p.pos.mitems: q -= shift
      piece.polys.add p
    var label = ""
    for ch in name:
      label.add(if ch.ord < 32: ' ' else: ch)
    let path = dir / base & ".obj"
    for w in writeObj(piece, path, src, src.extractFilename & ": " & label & ", " & Marker):
      result.warn w
    result.files.add path

proc splitCli*(args: seq[string]): int =
  ## catwalk --split BY ORIGIN RESULT WORK SRC DIR [SRC DIR ...]: the splitter's
  ## work, in its own process so the editor doesn't stop while it runs
  ## (splitJob). RESULT gets {"results": [{"files", "objects", "warnings"} or
  ## {"error"} per model]}, or {"error"}; it fails only when every model does.
  if args.len < 6 or (args.len - 4) mod 2 != 0:
    stderr.writeLine "usage: catwalk --split objects|loose bottom|center RESULT.json WORK SRC DIR [SRC DIR ...]"
    return 2
  let (resultFile, work) = (args[2], args[3])
  try:
    let by = parseEnum[SplitBy](args[0])
    let origin = parseEnum[SplitOrigin](args[1])
    var results = newJArray()
    var failed = 0
    var firstError = ""
    var k = 4
    while k + 1 < args.len:
      let (src, dir) = (args[k], args[k + 1])
      k += 2
      try:
        if dirExists(work): removeDir(work)
        createDir(work)
        var model: Model
        try: model = readModel(src, work)
        except CatchableError as e: raise newException(ValueError, src.extractFilename & ": " & e.msg)
        if model.polys.len == 0: raise newException(ValueError, src.extractFilename & " has no faces")
        let r = split(model, src, dir, by, origin)
        removeDir(work)
        results.add %*{"files": r.files, "objects": r.objects, "warnings": r.warnings}
        try: stdout.writeLine &"{src} -> {dir}: {r.files.len} pieces"
        except IOError: discard
      except CatchableError as e:
        results.add %*{"error": e.msg}
        inc failed
        if firstError.len == 0: firstError = e.msg
        try: stderr.writeLine e.msg
        except IOError: discard
    if failed == results.len: writeFile(resultFile, $(%*{"error": firstError, "results": results}))
    else: writeFile(resultFile, $(%*{"results": results}))
    if failed == results.len: 1 else: 0
  except CatchableError as e:
    try: writeFile(resultFile, $(%*{"error": e.msg}))
    except CatchableError: discard
    try: stderr.writeLine e.msg
    except IOError: discard
    1

proc splitJob*(files: seq[(string, string)], by: SplitBy, origin: SplitOrigin, logPath, work: string,
               onDone: proc(rs: seq[SplitResult])): Job =
  ## Reads each (source, folder) pair's source and writes its pieces into the
  ## folder, in one catwalk --split process (splitCli). A model that fails
  ## comes back with its error.
  let resultFile = work & ".json"
  let title = if files.len == 1: files[0][0].extractFilename else: $files.len & " models"
  var args: seq[string]
  for (src, dir) in files: args.add [src, dir]
  newJob("Splitting " & title, logPath, @[
    command("Writing the pieces of " & title, proc(): seq[string] =
      if fileExists(resultFile): removeFile(resultFile)
      @[getAppFilename(), "--split", $by, $origin, resultFile, work] & args,
      explain = proc(output: string): string =
        try: parseFile(resultFile){"error"}.getStr
        except CatchableError: ""),
    action("Done", proc() =
      let j = parseFile(resultFile)
      removeFile(resultFile)
      let rs = j{"results"}.getElems
      if rs.len == 0 and j.hasKey("error"): raise newException(ValueError, j["error"].getStr)
      var done: seq[SplitResult]
      for i, x in rs:
        if i >= files.len: break
        var r = SplitResult(source: files[i][0], dir: files[i][1], objects: x{"objects"}.getInt,
                            error: x{"error"}.getStr)
        for f in x{"files"}.getElems: r.files.add f.getStr
        for w in x{"warnings"}.getElems: r.warnings.add w.getStr
        done.add r
      onDone(done))])

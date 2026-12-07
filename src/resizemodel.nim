## File > Import > Models' Resizer add-on: a model file at another size, written
## as a Wavefront OBJ (+ MTL, its textures copied next to it), which the import
## then takes (unless Import as is Files only).
##
## Sizes are in Oni units, as the import measures them (the file's meters
## times OniUnitsPerMeter; Konoko is 17.15 units tall). A model is resized by
## a percent, or to a height, width (X) or depth (Z): the other sides follow,
## so it keeps its proportions. It's scaled about the file's origin; UVs,
## normals and colors stay as they are.

import std/[os, strutils, strformat, json]
import vmath
import modelimport, lowpoly, jobs

type
  ResizeBy* = enum
    rbPercent = "percent"        ## Value: percent of its size.
    rbHeight = "height"          ## Value: its height (Y) in Oni units.
    rbWidth = "width"            ## Value: its width (X) in Oni units.
    rbDepth = "depth"            ## Value: its depth (Z) in Oni units.
  ResizeResult* = object
    source*: string              ## The model resized.
    file*: string                ## The OBJ written.
    error*: string               ## Why it couldn't be resized ("" = it was).
    before*, after*: Vec3        ## Its size in Oni units.
    warnings*: seq[string]

const
  Marker = "by Catwalk's Model Resizer"   ## In the first line of every OBJ it writes.
  MinSize* = 0.01                          ## Oni units: the smallest size it takes...
  MaxSize* = 100000.0                      ## ...and the largest.

proc resizeFactor*(size: Vec3, by: ResizeBy, value: float): float =
  ## What a model of size (Oni units) is multiplied by; 0 when it can't be
  ## (the side set is flat).
  if by == rbPercent: return value / 100
  let side = case by
    of rbWidth: size.x
    of rbDepth: size.z
    else: size.y
  if side > 1e-6: value / side.float else: 0

proc sizeText*(v: Vec3): string =
  ## "W × H × D" in Oni units, two places at most.
  proc n(x: float32): string =
    result = formatFloat(x.float, ffDecimal, 2)
    result.trimZeros()
  n(v.x) & " × " & n(v.y) & " × " & n(v.z)

proc resized*(m: Model, f: float): Model =
  ## m with every point f times as far from the origin.
  result = m
  let s = f.float32
  for p in result.polys.mitems:
    for q in p.pos.mitems: q = q * s

proc resizeCli*(args: seq[string]): int =
  ## catwalk --resize BY VALUE RESULT WORK SRC DST [SRC DST ...]: the
  ## resizer's work, in its own process so the editor doesn't stop while it
  ## runs (resizeJob). RESULT gets {"results": [{"before", "after", "warnings"}
  ## or {"error"} per model]}, or {"error"}; it fails only when every model does.
  if args.len < 6 or (args.len - 4) mod 2 != 0:
    stderr.writeLine "usage: catwalk --resize percent|height|width|depth VALUE RESULT.json WORK SRC DST [SRC DST ...]"
    return 2
  let (resultFile, work) = (args[2], args[3])
  try:
    let by = parseEnum[ResizeBy](args[0])
    let value = parseFloat(args[1])
    if not (value > 0): raise newException(ValueError, "the size must be more than 0")
    var results = newJArray()
    var failed = 0
    var firstError = ""
    var k = 4
    while k + 1 < args.len:
      let (src, dst) = (args[k], args[k + 1])
      k += 2
      try:
        if dirExists(work): removeDir(work)
        createDir(work)
        var model: Model
        try: model = readModel(src, work)
        except CatchableError as e: raise newException(ValueError, src.extractFilename & ": " & e.msg)
        if model.polys.len == 0: raise newException(ValueError, src.extractFilename & " has no faces")
        let before = model.modelSize
        let f = resizeFactor(before, by, value)
        if not (f > 0) or f == Inf:
          raise newException(ValueError, src.extractFilename & " is flat: it has no " & $by & " to set")
        let big = model.resized(f)
        let after = big.modelSize
        let header = &"{src.extractFilename} resized to {sizeText(after)} Oni units, {Marker}"
        let warnings = writeObj(big, dst, src, header)
        removeDir(work)
        results.add %*{"before": [before.x, before.y, before.z], "after": [after.x, after.y, after.z],
                       "warnings": warnings}
        try: stdout.writeLine &"{src} -> {dst}: {sizeText(before)} -> {sizeText(after)}"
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

proc vec3Of(j: JsonNode): Vec3 =
  let e = j.getElems
  if e.len == 3: vec3(e[0].getFloat.float32, e[1].getFloat.float32, e[2].getFloat.float32) else: vec3(0)

proc resizeJob*(files: seq[(string, string)], by: ResizeBy, value: float, logPath, work: string,
                onDone: proc(rs: seq[ResizeResult])): Job =
  ## Reads each (source, output) pair's source, resizes it and writes the
  ## output (.obj), in one catwalk --resize process (resizeCli). A model that
  ## fails comes back with its error.
  let resultFile = work & ".json"
  let title = if files.len == 1: files[0][0].extractFilename else: $files.len & " models"
  var args: seq[string]
  for (src, dst) in files: args.add [src, dst]
  newJob("Resizing " & title, logPath, @[
    command("Resizing " & title, proc(): seq[string] =
      if fileExists(resultFile): removeFile(resultFile)
      @[getAppFilename(), "--resize", $by, $value, resultFile, work] & args,
      explain = proc(output: string): string =
        try: parseFile(resultFile){"error"}.getStr
        except CatchableError: ""),
    action("Done", proc() =
      let j = parseFile(resultFile)
      removeFile(resultFile)
      let rs = j{"results"}.getElems
      if rs.len == 0 and j.hasKey("error"): raise newException(ValueError, j["error"].getStr)
      var done: seq[ResizeResult]
      for i, x in rs:
        if i >= files.len: break
        var r = ResizeResult(source: files[i][0], file: files[i][1], error: x{"error"}.getStr)
        if r.error.len == 0:
          r.before = vec3Of(x{"before"})
          r.after = vec3Of(x{"after"})
        for w in x{"warnings"}.getElems: r.warnings.add w.getStr
        done.add r
      onDone(done))])

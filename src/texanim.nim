## Animated textures. Oni keeps a texture's animation in the texture itself:
## TXMP +0x94 links a TXAN (+0x14 ticks per frame, +0x1c frame count, +0x20 the
## frames' TXMP links; the first is the texture itself), and the TXMP's flags
## (+0x88) say how it plays. The game picks the frame wherever it draws the
## texture (M3rDraw_State_Commit -> M3iResolveTexture), on walls and decals alike.
##
## Catwalk keeps the frames beside the texture's TGA (frame 0):
##   <dir>/anim/<NAME>/anim.json   ticks, frames, flags, the game level it's from
##   <dir>/anim/<NAME>/<k>.tga     frame k, k >= 1
## Lists of a folder's textures (*.tga) don't see them.

import std/[os, json, strutils, sets, tables, hashes]
import pictures, tga

const
  TexPingPong = 1'u32 shl 6      ## M3cTextureFlags_Anim_PingPong: back and forth.
  TexRandomFrame = 1'u32 shl 7   ## Anim_RandomFrame: a random frame each step.
  TexRandomStart = 1'u32 shl 8   ## Anim_RandomStart: each copy starts elsewhere (particles only).
  TexDontAnimate = 1'u32 shl 14  ## Anim_DontAnimate: stays on frame 0.

type TexAnim* = object
  ticks*: int        ## 60ths of a second a frame.
  frames*: int       ## Frame count, frame 0 included; 0: not animated.
  pingPong*, randomFrame*, randomStart*, dontAnimate*: bool
  level*: int        ## The game level it was read from.

proc animDir*(texPath: string): string =
  ## Where texPath's frames are kept.
  texPath.parentDir / "anim" / texPath.splitFile.name

proc framePath*(texPath: string, i: int): string =
  if i == 0: texPath else: animDir(texPath) / $i & ".tga"

proc readTexAnim*(texPath: string): TexAnim =
  ## The animation kept beside texPath; frames 0 when it has none.
  let f = animDir(texPath) / "anim.json"
  if not fileExists(f): return
  try:
    let j = parseFile(f)
    result = TexAnim(ticks: max(1, j{"ticks"}.getInt(1)), frames: j{"frames"}.getInt(0),
                     pingPong: j{"pingPong"}.getBool, randomFrame: j{"randomFrame"}.getBool,
                     randomStart: j{"randomStart"}.getBool, dontAnimate: j{"dontAnimate"}.getBool,
                     level: j{"level"}.getInt(0))
    for i in 1 ..< result.frames:
      if not fileExists(framePath(texPath, i)): return TexAnim()
  except CatchableError: result = TexAnim()

proc fps*(a: TexAnim): float = 60 / max(1, a.ticks)

proc describe*(a: TexAnim): string =
  ## "15 frames at 15 fps, ping-pong", for tips.
  result = $a.frames & " frames at " & formatFloat(a.fps, ffDecimal, 1).replace(".0", "") & " fps"
  if a.dontAnimate: result &= ", held on frame 1 (DontAnimate)"
  if a.pingPong: result &= ", back and forth"
  if a.randomFrame: result &= ", random frames"

proc frameAt*(a: TexAnim, ticks: int): int =
  ## The frame the game shows at ticks (60ths of a second), as M3iResolveTexture
  ## picks it. RandomStart adds a particle's own offset; walls have none.
  if a.frames <= 1 or a.dontAnimate: return 0
  let step = max(0, ticks) div max(1, a.ticks)
  if a.randomFrame:
    return int((hash(step) and 0x7fffffff) mod a.frames)
  if a.pingPong and a.frames > 2:
    let n = 2 * (a.frames - 1)
    let f = step mod n
    return (if f >= a.frames: n - f else: f)
  step mod a.frames

proc copyTexAnim*(srcTex, dstTex: string) =
  ## Copies srcTex's frames (if any) to go with dstTex.
  let src = animDir(srcTex)
  if not fileExists(src / "anim.json"): return
  let dst = animDir(dstTex)
  if dirExists(dst): removeDir(dst)
  createDir(dst.parentDir)
  copyDir(src, dst)

proc removeTexAnim*(texPath: string) =
  let d = animDir(texPath)
  if dirExists(d): removeDir(d)
  # The anim folder goes once it holds nothing.
  let parent = d.parentDir
  if dirExists(parent):
    var empty = true
    for _ in walkDir(parent):
      empty = false
      break
    if empty: removeDir(parent)

# --- from the game's level files ------------------------------------------------------

proc le32(d: string, at: int): uint32 =
  uint32(d[at].byte) or uint32(d[at + 1].byte) shl 8 or uint32(d[at + 2].byte) shl 16 or
    uint32(d[at + 3].byte) shl 24

proc le16(d: string, at: int): int = d[at].byte.int or d[at + 1].byte.int shl 8

type LevelAnim* = object
  name*: string
  anim*: TexAnim
  width*, height*: int

proc levelAnims(dat: string, level: int, raw: File, dir: string, only: Table[string, string],
                write: bool): seq[LevelAnim] =
  ## The named TXMPs in a level file (.dat) that link a TXAN; with write, their
  ## frames 1.. go beside dir/<file>.tga (read from the .raw, +0x9c). only:
  ## lowercase texture name -> its TGA's name in dir (the game ignores case).
  let count = dat.le32(0x14).int
  let dataAt = dat.le32(0x20).int
  let namesAt = dat.le32(0x28).int
  proc tagOf(i: int): string =
    let at = 0x40 + i * 20
    dat[at + 3] & dat[at + 2] & dat[at + 1] & dat[at]
  proc flagsOf(i: int): uint32 = dat.le32(0x40 + i * 20 + 16)
  proc start(i: int): int = dataAt + dat.le32(0x40 + i * 20 + 4).int - 8
  for i in 0 ..< count:
    let fl = flagsOf(i)
    if (fl and 3) != 0 or tagOf(i) != "TXMP": continue   # Unnamed or a placeholder.
    let nameAt = namesAt + dat.le32(0x40 + i * 20 + 8).int
    let name = dat[nameAt + 4 ..< dat.find('\0', nameAt)]
    if only.len > 0 and name.toLowerAscii notin only: continue
    let s = start(i)
    let link = dat.le32(s + 0x94)
    if link == 0: continue
    let ai = int(link shr 8)
    if ai notin 0 ..< count or tagOf(ai) != "TXAN" or (flagsOf(ai) and 2) != 0: continue
    let t = start(ai)
    let n = dat.le32(t + 0x1c).int
    if n < 2 or n > 4096: continue
    let tflags = dat.le32(s + 0x88)
    var la = LevelAnim(name: name, width: dat.le16(s + 0x8c), height: dat.le16(s + 0x8e))
    la.anim = TexAnim(ticks: max(1, dat.le16(t + 0x14)), frames: n, level: level,
                      pingPong: (tflags and TexPingPong) != 0, randomFrame: (tflags and TexRandomFrame) != 0,
                      randomStart: (tflags and TexRandomStart) != 0,
                      dontAnimate: (tflags and TexDontAnimate) != 0)
    if write:
      let tex = dir / only.getOrDefault(name.toLowerAscii, name) & ".tga"
      let ad = animDir(tex)
      var ok = true
      createDir(ad)
      for k in 1 ..< n:
        let fi = int(dat.le32(t + 0x20 + k * 4) shr 8)
        if fi notin 0 ..< count or tagOf(fi) != "TXMP":
          ok = false
          break
        let fs = start(fi)
        let (w, h) = (dat.le16(fs + 0x8c), dat.le16(fs + 0x8e))
        let format = dat.le32(fs + 0x90).int
        let size = txmpDataSize(w, h, format)
        if size <= 0 or w <= 0 or h <= 0:
          ok = false
          break
        var pixels = newString(size)
        raw.setFilePos(dat.le32(fs + 0x9c).int64)
        if raw.readBuffer(pixels[0].addr, size) != size:
          ok = false
          break
        writeTga(ad / $k & ".tga", decodeTxmp(pixels, w, h, format))
      if not ok:
        removeDir(ad)
        continue
      writeFile(ad / "anim.json", $(%*{"ticks": la.anim.ticks, "frames": n, "pingPong": la.anim.pingPong,
        "randomFrame": la.anim.randomFrame, "randomStart": la.anim.randomStart,
        "dontAnimate": la.anim.dontAnimate, "level": level}))
    result.add la

proc extractLevelAnims*(gameData: string, level: int, dir: string,
                        only: openArray[string] = []): seq[LevelAnim] =
  ## Writes the frames of game level `level`'s animated textures beside their
  ## TGAs in dir (only those named in `only`, when given, and only where
  ## dir/<name>.tga exists). Returns what it wrote.
  let datPath = gameData / "level" & $level & "_Final.dat"
  let rawPath = gameData / "level" & $level & "_Final.raw"
  if not fileExists(datPath) or not fileExists(rawPath): return
  let dat = readFile(datPath)
  var wanted: HashSet[string]
  for n in only: wanted.incl n.toLowerAscii
  var names: Table[string, string]
  for f in walkFiles(dir / "*.tga"):
    let b = f.splitFile.name
    if wanted.len == 0 or b.toLowerAscii in wanted: names[b.toLowerAscii] = b
  if names.len == 0: return
  var raw = open(rawPath)
  defer: raw.close()
  levelAnims(dat, level, raw, dir, names, write = true)

proc listLevelAnims*(gameData: string, level: int): seq[LevelAnim] =
  ## Every animated texture in a game level's file, without writing anything.
  let datPath = gameData / "level" & $level & "_Final.dat"
  if not fileExists(datPath): return
  let dat = readFile(datPath)
  levelAnims(dat, level, nil, "", initTable[string, string](), write = false)

# --- in the views -----------------------------------------------------------------

proc loadFrames*(texPath: string): (TexAnim, seq[TgaImage]) =
  ## texPath's animation and its frames 1.. (frame 0 is the TGA itself).
  let a = readTexAnim(texPath)
  if a.frames < 2: return
  var imgs: seq[TgaImage]
  for i in 1 ..< a.frames:
    try: imgs.add readTga(readFile(framePath(texPath, i)))
    except CatchableError: return
  (a, imgs)

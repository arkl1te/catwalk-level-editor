## Texture filters: moving scan lines drawn over a texture, wherever it's used
## (faces, decals, models), in the views and in the game. Oni can't run a shader
## on a surface, so Arklite (texture_filter.c) draws the texture again every
## frame on the graphics card, its own pixels with the lines over them, into the
## texture Oni draws with. The views do the same (render.nim updateFilters).
##
## Two effects, each optional:
##   Scan lines  evenly spaced lines that drift down or up the texture
##   Sweep line  one line that crosses the texture, then waits Interval seconds
## Sizes are in texture heights (the views show them in the texture's pixels),
## speeds in texture heights per second, so a texture of another size in the
## game (Oni's texture quality) gets the same picture.
##
## Build writes texfilters.bin into the level folder (writeTexFilters). The math
## is in three places that must stay the same: FilterGlsl and filterUniforms here,
## and their copies in Arklite's texture_filter.c.

import std/[json, tables, streams, os, math, strutils, algorithm]

type
  FilterBlend* = enum
    fbNormal, fbAdd, fbMultiply, fbScreen, fbOverlay, fbDifference

  FilterEffect* = object
    on*: bool
    down*: bool                ## Moves down the picture (its top row first), else up.
    spacing*: float            ## Scan lines: from one line to the next.
    thickness*: float          ## The line's solid core.
    feather*: float            ## Its soft edge, on each side of the core.
    speed*: float              ## Texture heights a second (0: scan lines stand still).
    interval*: float           ## Sweep line: seconds between one pass and the next.
    color*: array[3, int]      ## 0..255
    opacity*: float            ## 0..1
    blend*: FilterBlend

  TexFilter* = object
    lines*, sweep*: FilterEffect

  FilterUniforms* = object
    ## What the filter shader takes for one frame (FilterGlsl).
    lines*: array[4, float32]   ## Offset, spacing, half thickness, feather.
    lcolor*: array[4, float32]  ## Color, opacity (0: no scan lines).
    lblend*: float32
    sweep*: array[4, float32]   ## Center, 0, half thickness, feather.
    scolor*: array[4, float32]
    sblend*: float32

const
  FilterBlendNames*: array[FilterBlend, string] = [
    "Normal", "Add", "Multiply", "Screen", "Overlay", "Difference"]
  TexFilterMagic* = 0x46545743'u32   ## "CWTF"
  TexFilterVersion* = 1'u32
  FilterNameMax* = 31                ## A TXMP name in the file: char[32].
  DefaultFilterHeight* = 256         ## Pixels of a texture whose size isn't known.

  ## The shared part of the filter shader (any GLSL version). y is the texture's
  ## v from its first row (the picture's top), 0..1; c its color.
  FilterGlsl* = """
uniform vec4 u_lines;
uniform vec4 u_lcolor;
uniform float u_lblend;
uniform vec4 u_sweep;
uniform vec4 u_scolor;
uniform float u_sblend;
float cwf_cover(float d, float h, float f) {
	if (f <= 0.0) return d <= h ? 1.0 : 0.0;
	return 1.0 - smoothstep(h, h + f, d);
}
vec3 cwf_blend(vec3 b, vec3 c, float m) {
	if (m < 0.5) return c;
	if (m < 1.5) return min(b + c, vec3(1.0));
	if (m < 2.5) return b * c;
	if (m < 3.5) return vec3(1.0) - (vec3(1.0) - b) * (vec3(1.0) - c);
	if (m < 4.5) return mix(2.0 * b * c, vec3(1.0) - 2.0 * (vec3(1.0) - b) * (vec3(1.0) - c), step(vec3(0.5), b));
	return abs(b - c);
}
vec3 cwf_filter(vec3 c, float y) {
	if (u_lcolor.a > 0.0) {
		float d = abs(mod(y - u_lines.x + 0.5 * u_lines.y, u_lines.y) - 0.5 * u_lines.y);
		c = mix(c, cwf_blend(c, u_lcolor.rgb, u_lblend), cwf_cover(d, u_lines.z, u_lines.w) * u_lcolor.a);
	}
	if (u_scolor.a > 0.0)
		c = mix(c, cwf_blend(c, u_scolor.rgb, u_sblend), cwf_cover(abs(y - u_sweep.x), u_sweep.z, u_sweep.w) * u_scolor.a);
	return c;
}
"""

proc defaultLines*(height: int): FilterEffect =
  ## Thin dark lines 4 pixels apart, drifting down 6 pixels a second.
  let h = max(1, height).float
  FilterEffect(on: true, down: true, spacing: 4 / h, thickness: 1 / h, feather: 1 / h, speed: 6 / h,
               color: [0, 0, 0], opacity: 0.35, blend: fbNormal)

proc defaultSweep*(height: int): FilterEffect =
  ## A soft bright band crossing in about 5 seconds (256 pixels), every 4 seconds.
  let h = max(1, height).float
  FilterEffect(on: true, down: true, thickness: 4 / h, feather: 12 / h, speed: 48 / h, interval: 4,
               color: [255, 255, 255], opacity: 0.35, blend: fbAdd)

proc active*(e: FilterEffect): bool = e.on and e.opacity > 0
proc active*(f: TexFilter): bool = f.lines.active or f.sweep.active

proc describe*(f: TexFilter): string =
  ## "scan lines, sweep line", for tips.
  var parts: seq[string]
  if f.lines.on: parts.add "scan lines"
  if f.sweep.on: parts.add "sweep line"
  parts.join(", ")

# --- project.json ---------------------------------------------------------------------

proc toJson(e: FilterEffect, sweep: bool): JsonNode =
  result = %*{"on": e.on, "down": e.down, "thickness": e.thickness, "feather": e.feather, "speed": e.speed,
              "color": e.color, "opacity": e.opacity, "blend": FilterBlendNames[e.blend]}
  if sweep: result["interval"] = %e.interval
  else: result["spacing"] = %e.spacing

proc toJson*(f: TexFilter): JsonNode =
  %*{"lines": f.lines.toJson(false), "sweep": f.sweep.toJson(true)}

proc effectFrom(j: JsonNode, d: FilterEffect): FilterEffect =
  result = d
  result.on = false
  if j == nil or j.kind != JObject: return
  result.on = j{"on"}.getBool
  result.down = j{"down"}.getBool(d.down)
  result.spacing = max(0.0, j{"spacing"}.getFloat(d.spacing))
  result.thickness = max(0.0, j{"thickness"}.getFloat(d.thickness))
  result.feather = max(0.0, j{"feather"}.getFloat(d.feather))
  result.speed = max(0.0, j{"speed"}.getFloat(d.speed))
  result.interval = max(0.0, j{"interval"}.getFloat(d.interval))
  result.opacity = clamp(j{"opacity"}.getFloat(d.opacity), 0, 1)
  let c = j{"color"}
  if c != nil and c.kind == JArray and c.len == 3:
    for k in 0 .. 2: result.color[k] = clamp(c[k].getInt, 0, 255)
  let b = j{"blend"}.getStr
  for m in FilterBlend:
    if FilterBlendNames[m] == b: result.blend = m

proc texFilterFrom*(j: JsonNode): TexFilter =
  TexFilter(lines: effectFrom(j{"lines"}, defaultLines(DefaultFilterHeight)),
            sweep: effectFrom(j{"sweep"}, defaultSweep(DefaultFilterHeight)))

# --- the shader's inputs ------------------------------------------------------------------

proc fmodPos(a, b: float): float =
  result = a mod b
  if result < 0: result += b

proc filterUniforms*(f: TexFilter, seconds: float): FilterUniforms =
  ## The uniforms at a moment (seconds on any clock that runs while the level does).
  ## Texture_filter.c's uniforms() is the same.
  let l = f.lines
  if l.active:
    let spacing = max(l.spacing, 1e-4)
    let travel = (if l.down: 1.0 else: -1.0) * l.speed * seconds
    result.lines = [float32(fmodPos(travel, spacing)), spacing.float32, float32(l.thickness / 2),
                    l.feather.float32]
    result.lcolor = [l.color[0].float32 / 255, l.color[1].float32 / 255, l.color[2].float32 / 255,
                     l.opacity.float32]
    result.lblend = l.blend.ord.float32
  let s = f.sweep
  result.sweep = [-1e4'f32, 0, 1, 0]
  if s.active and s.speed > 1e-6:
    let reach = s.thickness / 2 + s.feather
    let dur = (1 + 2 * reach) / s.speed
    let u = fmodPos(seconds, dur + max(s.interval, 0))
    if u < dur:
      let center = if s.down: -reach + s.speed * u else: 1 + reach - s.speed * u
      result.sweep = [center.float32, 0, float32(s.thickness / 2), s.feather.float32]
      result.scolor = [s.color[0].float32 / 255, s.color[1].float32 / 255, s.color[2].float32 / 255,
                       s.opacity.float32]
      result.sblend = s.blend.ord.float32

# --- the level file ---------------------------------------------------------------------

proc writeTexFilters*(filters: Table[string, TexFilter], path: string): seq[string] =
  ## texfilters.bin for Arklite (texture_filter.c): one record per texture with a
  ## filter on, by its name (as the TXMP is named, without the tag). No file
  ## without any. Returns the names written (sorted); names longer than
  ## FilterNameMax are left out (an Oni texture name can't be that long).
  if fileExists(path): removeFile(path)
  var names: seq[string]
  for n, f in filters:
    if f.active and n.len in 1 .. FilterNameMax: names.add n
  names.sort(proc(a, b: string): int = cmp(a.toLowerAscii, b.toLowerAscii))
  if names.len == 0: return
  var o = newStringStream()
  o.write TexFilterMagic
  o.write TexFilterVersion
  o.write names.len.uint32
  proc effect(o: Stream, e: FilterEffect, sweep: bool) =
    let on = e.active
    let sign = if e.down: 1.0 else: -1.0
    if sweep:
      o.write e.thickness.float32
      o.write e.feather.float32
      o.write float32(sign * e.speed)
      o.write e.interval.float32
    else:
      o.write e.spacing.float32
      o.write e.thickness.float32
      o.write e.feather.float32
      o.write float32(sign * e.speed)
    for k in 0 .. 2: o.write float32(e.color[k].float / 255)
    o.write (if on: e.opacity.float32 else: 0'f32)
    o.write e.blend.ord.uint32
  for n in names:
    var name: array[32, char]
    for i, ch in n: name[i] = ch
    o.write name
    let f = filters[n]
    o.effect(f.lines, false)
    o.effect(f.sweep, true)
  createDir(path.parentDir)
  writeFile(path, o.data)
  names

## Compare a local rebake with a full one after moving a light in a project.
## Usage: light_move_test <project directory> <point or spot light id>
import std/[os, strutils]
import vmath
import ../src/[appstate, geometry, lighting, levelobjects, project]

let dir = paramStr(1)
let lightId = parseInt(paramStr(2))
let p = openProject(dir)
let g = loadGeometry(p.geometryPath)
let (_, objects) = loadObjectFile(p.lightsPath)
let ambient = vec3(p.ambient[0].float32, p.ambient[1].float32, p.ambient[2].float32) / 255
var sources: seq[Light]
var chosen = -1
for o in objects:
  if o.lightOn:
    if o.id == lightId: chosen = sources.len
    sources.add o.light
doAssert chosen >= 0 and sources[chosen].kind != lkDirectional
discard g.bakeLighting(sources, ambient, p.softShadows.float32)
let before = sources[chosen]
sources[chosen].pos.x += 3.625
let changed = g.bakeLighting(sources, ambient, p.softShadows.float32,
                             affected = @[before, sources[chosen]])
let corrections = g.bakeLighting(sources, ambient, p.softShadows.float32)
doAssert corrections == 0
echo changed, " corner changes, ", corrections, " full-bake corrections"

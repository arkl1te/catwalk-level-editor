# Catwalk: technical notes

What the [README](README.md) leaves out: building, what Catwalk can't do yet, logs and the
MCP server. How to use the editor is in the [guide](Guide.draft.md).

## Building

Requirements: Nim 2.2+, git, mesa/libGL, libX11, libXrandr, `mono` (to run OniSplit from
the AE install), `wine` (Play starts Oni.exe with it, unless the game is set to a launch
script) and, to import sounds, `ffmpeg`. Building the logo again also needs Inkscape and
the Dirga font; the built one is in `assets/logo-paths.svg`. Pictures the PNG reader
can't decode (16-bit PNG, for one) are read through `ffmpeg` too, when it's there.

```sh
make                       # fetches the pinned Nim packages into vendor/, patches them, builds ./catwalk
./catwalk [project folder]
```

- `make debug` builds with debug checks, `make run` builds and starts it.
- `make install` puts the binary in `~/.local/bin` and adds an app-menu entry with the
  icon (`assets/catwalk.svg`). `make uninstall` removes them. `PREFIX` changes where.

Catwalk is built like Majestic Media Player: Nim with Silky, Windy and OpenGL.
`ui.nim`, `theme.nim`, `icons.nim`, `dialogs*.nim`, `xwin*.nim` and `win32api.nim` come from Majestic.

### Windows

From Git Bash, with Nim 2.2+, git and Visual Studio (or its Build Tools) with the C++
workload; Nim finds the compiler by itself:

| Command | What it does |
|---|---|
| `tools/windows.sh build` | Build `catwalk.exe` in the source tree (MSVC) |
| `tools/windows.sh run [project]` | Build and run it |
| `tools/windows.sh debug` | Unoptimized build with a console |
| `tools/windows.sh install` / `uninstall` | Install to `%LOCALAPPDATA%\Programs\Catwalk` with a Start menu shortcut |
| `tools/windows.sh stage DIR` | Copy what ships (exe, README, `licenses\`) into DIR |

`.github/workflows/windows.yml` runs `build` and `stage` on every push with a pinned Nim
(2.2.14) and keeps the result as the run's artifact; a `v*` tag also makes a GitHub release
with the zip, its notes taken from the annotated tag's message. Before releasing, it starts
the staged `catwalk.exe --version` with `PATH` cut to Windows' own folders: it prints
`Catwalk <version>` and quits, so a library missing from the zip fails the run instead of
the player's start (a failed load opens a message box that waits for a click, hence its
timeouts). The exe's icon is `assets/windows/catwalk.ico`,
made from `assets/catwalk.svg` by `nim r tools/make_ico.nim`.

What differs from Linux:

- OniSplit.exe runs by itself (.NET Framework, which AE needs anyway), not with Mono;
  Play starts Oni.exe directly, and a `.bat` launch script through `cmd`.
- Job steps run through `cmd /d /s /c` with their output appended to the build log
  (`jobs.nim`), every argument quoted so `&`, `^` and the like in paths stay literal,
  and split into several commands when the list of files would pass cmd's 8,191
  characters. Commands that run side by side (the entity library's graph step) log to
  files of their own, appended to the log when they end; those that give way to an
  urgent one start below normal priority (`SetPriorityClass` on cmd, which OniSplit
  inherits; `nice` on Linux).
- Sound previews play through winmm's waveOut (`waveout.nim`) instead of pw-cat.
- Menus, the Setup window and file dialogs use Majestic's Win32 backends
  (`xwin_win32.nim`, `dialogs_win32.nim`): popups drawn with the main GL context,
  Windows' own file dialogs on a thread, the dark title bar.
- Settings are in `%APPDATA%\catwalk`; logs, caches and the entity library in
  `%LOCALAPPDATA%\catwalk`.

Fixes taken over from Majestic's Windows port, which apply here too: atomic flags are
`Atomic[int]`, never `Atomic[bool]` (MSVC's `exchange` writes 8 bytes and zeroed the
globals after the flag); the fonts are embedded as byte arrays (MSVC refuses a string
literal past 64 KB); `patches/windy.patch` lets Alt+F4 through to Windows; programs are
started with `poDaemon`, so no console window flashes up; `.gitattributes` keeps the
scripts, `deps.lock` and the patches LF, which bash and `git apply` need.

Nothing may load a library at run time that Windows doesn't have, since the zip ships the
exe alone. `std/re` is out for that reason: it loads PCRE (`pcre64.dll` on Windows), which
stopped 0.2.0 from starting there. Text patterns are matched by hand in `textmatch.nim`;
`tools/textmatch_test.nim` checks each against the regex it replaced (it needs PCRE, so it
runs on Linux), optionally on a list of real files:
`nim c -r -d:release tools/textmatch_test.nim paths.txt`.

The Windows build is checked from Linux with `nim check --os:windows` (pass `--skipProjCfg`
and every `vendor/*` path by hand: `config.nims` breaks under `--os:windows`) and by
reading the C that `--compileOnly` generates (its `nimLoadLibrary` calls must name only
Windows' DLLs); the workflow's start check is the one run on Windows.

## Hidden things

Whatever is hidden in Catwalk is left out of the game. Hidden pieces are marked in geometry.json (`"h": true` on the piece);
hidden objects (`[tag, id]`, lights too) and the Map panel's hidden layers (`GEOM`, an
object tag, or `DECAL` for decals, see Decals) are in `hidden.json`, written on every save
and removed when nothing is hidden.
Hiding or showing is an unsaved change, so Build (which saves first) always sees it.

- Build (project.nim): `builtGeometry` drops the faces of hidden pieces, of hidden
  objects (by objectCode) and, with `GEOM` hidden, all of them (`withoutHidden`, which
  keeps pieces and points so group and piece numbers still match). `classSources` compiles
  each object list without its hidden objects; doors, light ambients, light sounds,
  respawn times, console messages and autostart particles skip them too. A game level's
  environment is rebuilt when something hidden owns geometry, even with its geometry
  unedited. The build log says what was left out.
- Face numbers in the build log are the editor's (`BuiltGeometry.oldIndex`), so its
  Issues still link to the right face; the editor's own checks skip what's left out.
- Spinning groups turn around the center of all their faces and particles, hidden ones
  too (as the editor shows them), then lose the hidden ones.
- Bake light: hidden lights don't light; hidden pieces cast no shadow, bounce and emit
  nothing and keep their colors (lighting.nim `inHiddenPiece`).

## 2D view slices

A Top, Front or Side view's slice (the slider down its right edge, panels.nim
`drawSliceBars`) has two cuts, depths along the axis the view looks along (camera.nim
`depth`: Top Y, Front Z, Side -X), one pair per view kind: `App.slice2D` (the near cut, the
top knob; Inf = none) and `App.sliceFar2D` (the far cut, the bottom knob; -Inf = none).
What lies between them shows. A slice only changes what that view shows and takes clicks
on: Build, the light bake and the 3D views never see it. It isn't saved; opening a level
clears it. Something exactly on a cut still shows (`SliceGap`, 0.01).

- **Drawing:** the level's and the flat shaders (render.nim `levelVs`, `flatVs`) write
  `gl_ClipDistance` against two world-space planes (`uClip`), turned on only while a
  sliced 2D view draws (`drawView`'s `slice`), after its grid and before its compass.
  Worked out in the world, a cut is exact at any depth (a near plane 100,000 units from the
  2D camera would be off by float32 steps of ~0.01). Models pass their world matrix for it
  (`uModelDraw`, `uModelMat`).
- **Caps:** the 2D views draw outlines, so a face or box going through both cuts, its
  edges all outside, would vanish. Each cut also draws where it crosses what's drawn as flat
  outlines: the level's shown, Invisible and marker faces (the faces `setGeometry` uploaded,
  `geometryCaps`, cached until the geometry or the cuts change), and the boxes and outlines
  `buildOverlays` draws (`wireBox`, `faceOutline`, `polyOutline` record them in `capPolys`
  while `capRecord` is on). Models draw as triangle wireframes in 2D, which get the clip's
  edges from GL.
- **Clicks:** `appstate.pickRay` is the view ray moved to start on the near cut, so what's
  in front lies behind the ray; `pickFar` is how far along it the far cut is, and hits past
  it are skipped (`candidates`, `faceUnder`, `pickAt`, extrude and cut edges). A box or face
  across a cut is hit on its visible part. Drags keep `viewRay`: `planeHit` refuses planes
  behind the ray's start.
- **What's hidden** in the UI layer: a handle when all it moves (its corner, edge or face)
  lies outside the slice (`handleSliced`); an object (name, sound badge, rectangle
  selection) when its pick box does (`objSliced`); the selection's handles, size and rotate
  ring when the whole selection does (`selectionSliced`), and a volume's face handles when
  its whole volume does. Corner snapping (Spin extrude's anchor, Array's end) skips hidden
  corners. Points a tool places (clip points, the brush tool's, Spin extrude's anchor,
  Array's end) never hide.
- **New things:** a brush drawn in a 2D view, an object placed there, a paste or a right
  click's point take their depth from the latest selection; when the slice would hide all
  of it, `intoSlice` moves it until it ends on the near cut (or starts on the far cut), in
  whole grid steps while snapping. Focus camera on selection moves a cut that hides the
  whole selection to its side of it (none left at the level's end).
- **The slider** runs over the level's depth (`levelBox`: faces and objects' pick boxes,
  worked out again when either changes), the viewer's side at the top. A knob follows the
  mouse (the drag keeps the knob's own position, `sliceDrag.y`, which Shift moves a quarter
  as far as the mouse), on the grid while snapping, and stops at the other knob. Right click
  on a knob puts it back at its end, elsewhere opens the Reset menu (`sliceTree`). It sits
  under the tool options row, its hint and the poly count where they reach the view's right
  edge, and above the particle panel; the Overlays popover shows over it.
- **MCP:** `set_camera` takes `slice` and `slice_far` (world coordinates on the view's axis;
  null removes either), and the views in `status` / `set_camera` report them and
  `slice_axis`.

## Limits

- CSG works on convex brushes only (brushes you draw, or pieces shaped like one).
  The shipped level meshes are edited with the vertex, edge, face and clip tools. A piece
  whose faces were cut, joined or separated stops being a brush.
- AI rooms (BNV) are rebuilt from the level's original room data, so large geometry
  changes may need room edits that Catwalk can't do yet. Empty levels get one room per
  floor face. Nothing links the rooms yet, so AI may not path from one floor to another.
- Empty levels have no save point to start from.
- File > Import map from AE, and the welcome screen's Maps from AE packages under Copy of
  an Oni level, list the numbered levels in GameDataFolder that no original level has and
  that hold a level (an ONLV), named from level 0's ONLD, as Arklite's Custom Game does.
  The list is cached while those files keep their names, sizes and times. A built copy takes the map's textures from its level file at play
  time (level.ini `[textures]`), so players need that AE map installed too. A sky of the
  map's own (not one of level 0's) is kept in `<project>/levelsky/<sky>/` for the views
  and for graded copies.
- Some game textures don't repeat in the game (TXMP flags DisableUWrap/VWrap: the UI
  backgrounds collection's menu tiles, for one). Build moves each such face's UVs by whole
  repeats into 0..1, which looks the same; a face that still reaches past one picture shows
  stretched edge pixels in the game but repeats in Catwalk's views, and is listed under Issues.
- Spinning groups have no collision in the game, and only work in levels made in Catwalk.
- Objects without a model are drawn as boxes, and only their Y rotation is drawn.
- Not from TrenchBroom (yet): the shear and sweep tools, and shapes other than cuboid,
  cylinder, cone and stairs. The cone and stairs keep Catwalk's own options (no axis or
  circle shape yet).
- Stairs (geomops.stairsShape) are built as Bungie's are: Oni characters can't climb a
  step, since any vertical face they collide with stops them however low it is. They walk
  on an invisible ramp (flagged Stairs) from the bottom of the first riser up to the top
  height 4 units before the end, then an invisible flat cap; the steps' treads, risers
  and backs don't collide with characters. The early top keeps a wall under the top edge
  (a landing's front) from catching the feet. Ramps steeper than 60° are no floor to
  characters, so such stairs get solid steps instead. The Stairs flag itself does nothing
  in the game; OniSplit uses it at build. Tested in the game with tmp/stairs2.
- The cylinder is TrenchBroom's BrushBuilder, worked out in its Z-up frame (TB x, y, z =
  Oni x, -z, y) with vm's rounding order, so ties pick the same corners. Faces come
  straight from the corners in float64; TB's own hull aborts or drops corners on a few
  very flat cylinders where Catwalk's are exact.
- Triangle fan ends stay a brush with several faces on one plane: tools that rebuild a
  brush from its planes (extrude, CSG, vertex edits) merge each end back into one face.
- Spin extrude (src/spinextrude.nim, not a TrenchBroom tool; Blender's Spin made of
  brushes) builds each segment from the face turned to its two ends, in float64, never
  from planes (solidFromPlanes merges corners closer than 0.1, which dense segments near
  the axis are). Corners within 0.01 of the axis stay put (wedges); a side swept from a
  skew edge is twisted and becomes two triangles, split on the diagonal that keeps the
  brush convex; every segment is checked convex before anything is made. A face turns
  the way it faces and is refused when part of it would turn backward. Side textures run
  on around the bend: a corner's UV is the neighbour face's at its start, plus that
  face's UV gradient along the way the corner set off times the arc it travelled, so
  segments and the source piece meet without seams. Inner faces invisible (the strip's
  eye button, layout.json `spinInnerInvisible`) runs Inward Faces on what the spin made
  once it's pushed (see Inward Faces). Rings (`ringStrips`) first clips the face into
  strips of equal width along the direction from the axis to the face's middle
  (Sutherland-Hodgman, each corner tagged with the face edge it lies on); each strip spins
  on its own, its sides along face edges taking that edge's neighbour look, those along a
  cut the face's own (they end up inside: Inner faces invisible hides them). Rings 1 gives
  exactly what the tool made before Rings existed.
- Trigger volume boxes are drawn from Position to Position + Size, turned with the
  object; the game's exact reading of Size isn't confirmed.
- Build writes every coordinate within 0.001 of the 1/8 grid on it (geometry.nim
  `snapDrift`; the project keeps its own values). Edits leave float rounding
  (-191.99996 for -192), and OniSplit leaves a quad that close to an octree leaf's face
  out of the leaves it runs through; Oni draws only quads a visibility ray found in a
  leaf, so walls vanished from some views (Condemned, 2026-11-19). A quad about 0.006
  from a leaf face (some furniture strips) or a sloped one can still be left out:
  check a built level with `tools/octree_scan.py <project>/build/geometry/xml/AKEV<name>.xml`.

## Baked lighting: fit and smooth light

Oni only has the corner colors, mixed across each quad's two triangles, and the driver
picks the diagonal (`GL_QUADS`). Both settings are worked out in lighting.nim at bake time;
the game gets nothing new.

- Fit light to faces (`Project.fitLight`, project.json `fitLight`, missing = off, so older
  levels keep their bake): faces wider than 8 units get a sample grid (about 8 apart, at
  most 256, at least two rows across any side of 2 units or more, 0.5 in from the edges),
  shaded with the corners and kept with them in the incremental cache. Samples under a
  solid (dark and buried) are dropped. The corners are the least-squares fit of the samples
  through both diagonals (faces over 4 corners as Build's `daePieces` quads), plus a small
  weight on each corner's own light. Corners in the same spot and plane share one color
  unless a shadow ray between them is blocked; a corner inside a neighbour's edge is pulled
  toward that edge's mix. Each corner is bounded by the light measured near it (its own
  spot and the samples it dominates), and its patch solved again with the bounded ones
  held: a straight mix through a step would otherwise take the dim end darker than
  anything there. Solved per patch with Jacobi-preconditioned conjugate gradients; which
  corners share and the T-junctions are kept while the faces' records stay the same.
  Incremental bakes give exactly what full ones do (tmp/lightfit rigs).
- Smooth light (`FaceLight.smooth`, degrees, geometry.json `fl` fifth value): each corner's
  normal is the corner-angle-weighted sum of the smoothed lit faces meeting there within
  the smaller of the two angles (not transitive, as ericw-tools' `_phong`); samples blend
  their face's corner normals. Only the light's angle uses it: shadow rays still leave the
  face itself. The smooth normals go into each face's record, so a neighbour's change
  rebakes it; the fit shares colors across smoothed faces within their angles.

## .bslx scripts

A `.bslx` in `IGMD/<env>/` is BSL with more to it (src/bslx.nim; the language is in
[docs/bslx.md](docs/bslx.md)). Build compiles every `.bslx` of the level together into a `.bsl`
of the same name (a `.bsl` already named so is an error) before it adds the level's fog and
music to `main()`; the game, Oni.exe and players need nothing new. The Scripts panel checks
`.bslx` with the same compiler as you type, and its BSL preview (status bar) shows the `.bsl`
Build writes, keeping the last error-free one while the file has errors.

The output uses only forms that ran right in retail Oni.exe (hidden runs, 2026-11-20 and -29):

- No `var` in function bodies: running one makes every skipped assignment run until the
  script sleeps. Locals and the compiler's own values are extra trailing parameters (callers
  leave them out, so they start at 0), past 8 parameters globals of that function, `main`'s
  always globals. A function with no parameters of its own gets `string bx_name` first, for
  the character name callbacks pass.
- No `else` and no nested `{ }` (else also runs when the taken branch holds an `if`; the 7th
  nested brace crashes): each block keeps whether it runs in an int flag, and its statements
  are `if (flag) statement;`. An early `return` clears the flags of the blocks around it; the
  function's only `return` is its last line.
- One operation per line into temporaries (the evaluator pops one operator, takes 4, and a
  call inside an argument list replaces the outer call), ints made floats before mixing,
  bools stored as ints (bool variables keep 3 garbage bytes), operators spaced (`x-1` doesn't
  lex). `&&`, `||`, `and`, `or` and `?:` evaluate only the side they need.
- A `.bslx` function a plain `.bsl` calls gets a wrapper that detects that caller's `var`
  (a skipped assignment that ran) and then runs the body through `fork`, which starts clean.
- Checked at Build: calls nesting past 6 per script (commands count), 8192 words per file
  (big files are split into `_partN.bsl`), the level's 32 KB word table, names the game
  reads as numbers (`f1x`), unknown commands and argument types.

## Decals

A decal is a PART whose class has `Appearance/DisplayType` Decal (44 of level 0's 921
classes, all named `d_*`). levelobjects.nim `decalInfo` reads that (and the class's
Scale/YScale) from the project's `classes/` then the particle cache, falling back to the
`d_` prefix before the cache exists; `layer` puts decals in the `DECAL` layer (no object
type of its own: visibility, locks, gizmo types, Build's `leftOut` and the browser's
Decals heading all go by layer).

The game (OniFoxed BFW_EnvParticle.c `EPrNewDecal`, BFW_Particle3.c, BFW_Decal.c
`P3rCreateDecal`): a ray along the object's -Y, 10 units (`EPcDecal_FindWallDistance`),
skipping NoCollision/NoObjectCollision faces; no hit, or a NoDecals face, means no decal.
The decal lies on the hit face's plane, up = the object's +Z, right = normal x up, half
extents Scale x DecalScale.x and YScale x DecalScale.y, u = 0 at +right. appstate.nim
`decalLanding` does the same (from half a unit in front: 3 of Level1's 119 decals sit
up to 0.43 inside their wall), cached per geometry version and pose, a few per frame;
viewtools.nim draws it and findIssues warns. The realtime preview drops decals with no
wall in reach and draws U along -X (it was mirrored before 2026-12-04).

Decals draw without Realtime preview too: `updateParticles` runs the visible decal objects
(`ParticleSource.decal`) whenever their layer shows, and the rest only with it on (a switch
starts the sim over). In the game a decal is a few wall triangles made once (P3rCreateDecal
clips the quad to the faces it covers), drawn with the level; here it's one textured quad,
less than a single level face's worth of work, and its wall ray runs once. P3rCreateDecal
reads Scale, YScale, Alpha and Tint once; particlesim rolls a decal's look once too (seeded
by its object, so a restart keeps it), not per frame: d__BULLETHOLE's and d__PHASEBURN2's
random Scale and Alpha made them flicker. The gizmo frame takes a random range's Max
(a bell curve's mean + 2 deviations). Level decal textures are extracted from `oni/` one
by one as they turn up (placing a game decal copies its TXMP in), and again when the TXMP
is newer than the extracted copy; the sim belongs to one project's `oni/` folder.

Picking (appstate.nim `decalPickRay`, used by `candidates`, `pickAt`): not the particle box
(1.5 + 1 around the origin: small next to most decals, and reaching into the wall, so a
paint selection crossing a decal's picture picked the wall). A decal is hit on its
landing rectangle 0.05 off the wall (before the wall from in front, after it from behind)
or in the box from the object back to 0.05 short of the wall; 2D views give the
rectangle half a unit each way, as they see walls edge-on. `decalBounds` (the drawn
gizmo's box) stands in for pickBox for 2D area picking and rectangle selection; pickBox
itself is unchanged (rotation pivots, focus, group bounds). A paint selection that starts
on a decal (`Drag.paintDecals`) adds only decals: painting from one to the next crosses
their wall, which TrenchBroom's rule (every node under the mouse) would select too.

Dropping from the Entity Browser (viewtools.nim dkPlace): up the surface where
|normal.y| < 0.99, else the world axis nearest the camera's level forward on a floor and
nearest its level backward on a ceiling, which is what reads upright on screen (a
ceiling's far side is toward the bottom of the screen). `decalUp`; it used to take the
mouse ray, so a decal on a floor turned as it followed the mouse, and ceilings came out
upside down. Alt
holds it at `placeAt` and turns it about `placeN` toward the mouse (`placeTurn`, rotate
tool steps, 6 px dead zone); the turn stays when Alt is let go.

Light (OniFoxed BFW_Decal.c; the retail decompile's FUN_0044f070 is the same: the lighting
flag from decal flag 0x10, then each vertex's shade or 0xffffffff): `P3gDecalDoLighting =
!(flags & FullBright)`, FullBright being the class's DecalFullBrightness. Lit, each decal
point takes the hit quad's (and each wrapped quad's) corner shades, `m3Quad.shades`, by
barycentric interpolation over the quad's 0/1/2 or 0/2/3 triangle; unlit, white. They're
copied into the decal when it's made, so Arklite's vertex_light.c, which rewrites the AGQG
corner colors every frame, never reaches a decal. MSrGeomContext_Method_Decal_Draw sets the
decal's Tint as the constant color and draws split-vertex triangles; OpenGL's
`_geom_draw_mode_split` (gl_geometry_draw_method.c `SUBMIT_COLOR_SPLIT`) sends each vertex's
shade with glColor4ub, which replaces that constant color: on the PC the tint never shows,
only the alpha. particlesim.nim `shadeDecal` samples the wall on a grid over the decal
(cells at most 2 units, 32 a side at most): from half a unit in front, the first face
facing the decal's wall (dot > 0.5), its `shownColor` (what Build writes as the quad's
shades: baked color, Unlit, tint) across the fan triangle holding the point, as the views
draw that face; a point over no face takes the nearest spot of the wall (`wallFace`). Gouraud
within a face is linear, so a cell inside one triangle matches exactly. The shades are
recomputed when the decal moves or resizes and when the level changes (`updateGrid` also
sends placed decals back to their objects to find their walls again: an edit or a bake).
render.nim draws a lit decal as that grid, its colors times the texture, with the view's
Brightness as the walls get it (`uGain` in the decal pass), and flat white for a full
bright class, the Unlit and Solid modes and View > Render > Unlit decals
(`ViewOptions.decalsUnlit`, kept in layout.json; Take Photo ignores it).

A decal's Unlit row in Properties is its class's `Appearance/DecalFullBrightness`, the
game's only switch for it: one undo step on the class, so every decal of that class
follows. A stock class edited this way builds as `<name>_cw` like any edited particle
class; an imported one (`d_CW_`, only in the project's classes/) opens in the Classes
panel too, with no "Use game values" (its classOrig is "").

Import (project.nim `importDecalsJob`, MCP `import_decals`): the picture fitted to powers
of 2 (`decals/CW_DC_<NAME>.tga`, a square preview PNG and a JSON with the class, texture,
source and starting half size), `-create:txmp` into `oni/` as BGRA4444 if any pixel is
see-through, else BGR555 (the stock decals' formats), and `classes/BINA3RAPd_cw_<name>.xml`
from the stock decal layout (every stock decal is d_WH_DCTRBND but its name and
texture). TexGeom is 32 bytes, so `CW_DC_<NAME>` stays within 31 characters. The class
is new to level 0, so Build packs it as an edited class (`d_CW_<NAME>_cw`); the texture is
the project's own and ships as is.

## Animated textures

Oni keeps a texture's animation in the texture: TXMP +0x94 links a TXAN (+0x14 ticks per
frame, +0x1c frame count, +0x20 the frames' TXMP links, the first being the texture itself),
and the TXMP's flags (+0x88) say how it plays: bit 6 PingPong (OniSplit `AnimBackToBack`),
7 RandomFrame (`AnimRandom`), 8 RandomStart (`AnimUseLocalTime`), 14 DontAnimate
(`AnimIgnoreGlobalTime`). The game picks the frame wherever the texture is drawn
(M3rDraw_State_Commit -> M3iResolveTexture), walls and decals alike; RandomStart adds a
per-particle offset that walls don't have.

The game's wall textures with an animation: ENV_GAS06 (level 10), GOO (3), GOO2 (13),
NEWSGUY02 (12), PROP (6); ROTORBLADES (8, 19) is a model's. Level 0's 53 are particle and
console textures.

`-extract:dae` writes only the first frame, so texanim.nim reads the others straight from
the level's .dat/.raw and keeps them beside the TGA: `<dir>/anim/<NAME>/anim.json` (ticks,
frames, flags, source level) and `<k>.tga` for k >= 1 (checked pixel for pixel against
OniSplit's `-extract:xml`). Lists of a folder's textures (`*.tga`) don't see them. They
are written for the Texture Browser's level collections (marker `.anim`), for a project
made from a game level, and for a new level's textures; adoptTexture copies them with
the texture, dropUnusedAdopted removes them. A project from before (marker `env/images/.anim`
missing) reads its own level's once, and takes a collection's for any texture whose TGA
is the same bytes.

The views load the frames as textures of their own (render.nim `texAnims`) and bind the
one `frameAt` picks at draw time: on the game's 60ths of a second, always, as decals
with an animated texture already played in the particle sim. The Texture Browser's
Animated button lists them; their tiles show the frame count, their tip the frame rate.

Build leaves the game's textures out of the package (dropGameTextures) and the game lends
its own, frames and all: Arklite keeps the TXMP and TXAN instances of the levels named in
level.ini `[textures] levels=` (checked in the game: NEWSGUY02 on a wall plays). A texture
with frames that the game doesn't have (anim.json level 0) is made again after
`-create:level` from OniSplit's XML of the one-frame version plus the frames, `<Speed>`
and the flags (`animatedTextureSteps`).

## Texture filters

A texture can have a filter (texfilter.nim): scan lines (evenly spaced lines drifting down
or up) and a sweep line (one line crossing the texture, then waiting Interval seconds),
each with thickness, feather, speed, color, opacity and a layer mode (Normal, Add,
Multiply, Screen, Overlay, Difference); the scan lines also have their spacing. Properties
shows them under a selected face's texture, and under a decal's texture (its class's
TexGeom); the Texture Browser marks filtered textures "Filter". They are saved in
project.json `textureFilters` by texture name, as the level's settings are (one undo step
per change), in texture heights (speed: heights a second), shown in the texture's pixels.

Oni draws with fixed-function OpenGL, so Arklite (texture_filter.c) doesn't change how a
surface is drawn: every frame it draws the texture itself again on the GPU, its own pixels
(read back once) with the lines over them, into the GL texture Oni binds; walls, decals,
furniture and animation frames then show it, lit, fogged and blended by Oni as before.
The views do the same (render.nim `updateFilters`: a copy per filtered texture or frame,
which `shownTexture` binds), with the same shader (`FilterGlsl`) and uniforms
(`filterUniforms`); texture_filter.c has copies of both. "Down" is from the picture's top
row; the game and the views agree on it (checked on a decal: the band moves the same way).
While a filtered texture is in view, frames come 60 times a second instead of 10.

Build writes `texfilters.bin` (magic `CWTF`, version 1, then one 104-byte record per
texture with a filter on: TXMP name char[32], scan lines spacing/thickness/feather/speed
(+ down), color, opacity, layer mode, sweep thickness/feather/speed/interval, color,
opacity, layer mode). Arklite filters every loaded TXMP of that name (the level's, level
0's, the lent game levels') and its animation frames; the clock is the PC's, stopped while
the game is paused.

## Ratio locks

Every vector field that isn't a color has a lock (panels.nim, "ratio locks"): the Entity
tab's pose rows, `isVecField` rows (three numbers: Center, Box Min/Max, Size, a patrol
point's Point; attributes count too now, colors by name stay out), `fkPair` (DecalScale),
`tripleOf` rows (three number fields named stem+X/Y/Z on one element or as attributes:
patrol X/Y/Z, emitter Offset X/Y/Z, MoveDrift DirX/Y/Z; AvoidWalls' AxisX/Y/Z name
variables, so they're text and have none; the lock shows on the X row), the Face tab's
Shift and Scale, and the tool strip's x y z fields (Move by, Spin anchor, Rotate center,
Scale furniture by, Scale objects). The key is the field's, for every object: "Position",
"Rotation", "Scale", "<TAG> <path without indices>[ .attr]", "<TAG> <stem path>XYZ",
"Face Shift", "Face Scale", "Tool <field>"; `App.ratioLocks`, saved in layout.json.

appstate.nim `keepRatio`: component i set, the others times the same factor; from 0 only i
changes, unless all were 0 (they stay alike); the factor stops where any component would
leave the field's range (Scale: MinScale..MaxScale), so the ratio holds at the limits.
Several objects: each scales its own. Locked Face fields drop `live` (a keystroke's "0" on
the way to "0.5" would zero the ratio); a tool strip field compares its text with what it
held when focused and scales only when one number changed. Handles: the furniture scale
gizmo behaves as with Shift; `keepVolumeRatio` (viewtools.nim) keeps a TRGV Size's ratio,
the axis that changed most leading and the others growing about their middle, and scales
a sound's Box Min or Max as a whole; the UV view's grid-line scale and outline resize act
as with Shift. The UV view's Grid (line counts) is a setting, not a vector: no lock.

## Imported models

File > Import > Models (src/modelimport.nim; MCP `import_model`) makes each file a FURN
object owning the model's faces, as the game's own furniture is made (there are no
furniture classes; the class is the file's name), or, with Import as: Level geometry
(MCP `"as": "geometry"`), one new piece of the level's own geometry
(appstate.addImportedGeometry).

- Furniture or geometry: the faces are the same; geometry drops the Furniture and
  NoOcclusion flags and has no owner. Oni's visibility rays stop at any quad without
  NoOcclusion (BFW_Akira_Render.c, AKcGQ_Flag_Occlude_Skip), so geometry hides what's
  behind it and furniture never does; sound occlusion also treats furniture apart
  (Oni_Sound2.c). The renderer draws at most 8192 visible quads a frame
  (AKcMaxVisibleGQs; the rest are dropped). Measured 2026-12-01 (software-rendered
  hidden Oni, uncapped): a 300 x 120 wall in front of 8 hidden 8690-quad models, as
  geometry 724 FPS; as furniture 170 FPS, with only the first model drawn and the wall
  itself dropped. Geometry faces are edited face by face (face tool, clip, CSG); furniture
  moves, turns, scales and tints as one object.
- Each geometry face carries the model's name (Face.model, geometry.json `md`), kept by
  copies, cuts, clips and CSG pieces (FaceAttr.model), not by brushes drawn in a face's
  look (faceTemplate drops it). It is the model's key in the credits.

- Formats: OBJ + MTL (`map_Kd`, `Kd`; a Blender MTL's colors are linear and converted to
  sRGB), glTF 2.0 (.gltf with its .bin or data URIs, .glb; node transforms, sparse
  accessors, triangle strips and fans, `baseColorTexture`/`Factor`,
  `KHR_texture_transform`, `KHR_materials_pbrSpecularGlossiness`, `COLOR_0`), Collada
  through collada.nim (`<up_axis>`, `<unit>`, diffuse colors), binary FBX 7100+ (fbx.nim
  parses, modelimport.readFbx converts; written with Blender's io_scene_fbx as the
  reference, not copied from it): 32- and 64-bit (7500+) element headers, zlib arrays,
  `GlobalSettings` axes (Coord/Up/Front + signs; a left-handed set counts as Blender's
  Z up) and `UnitScaleFactor` (cm per unit), property templates, each Model's transform
  as the FBX SDK builds it (T Roff Rp Rpre R Rpost⁻¹ Rp⁻¹ Soff Sp S Sp⁻¹, parents, then
  the geometric transform, which isn't inherited; pre/post rotation and RotationOrder
  only with RotationActive), the first UV, normal and color layers (ByPolygonVertex,
  ByVertice, ByPolygon, AllSame; Direct or IndexToDirect), per-polygon materials in the
  Model's connection order, `DiffuseColor` (linear) and its texture (`RelativeFilename`,
  `FileName`, a Video's embedded `Content`, else found by name under the model's folder
  and its parent). A linked texture stands for the color (Blender writes 0.8 there).
  ASCII FBX is refused, as Blender does. Checked against glTF exports of the same Blender
  scenes (bounds, signed volume, points, materials; mirrored parent, Z up, cm, 7500).
- Units and axes: meters x 10 (OniSplit's own .dae files say `meter="0.1"`); Y up (Collada
  Z_UP and X_UP are turned); front faces counter-clockwise, as in all three formats. The
  object's origin is the model's bottom center.
- Faces: a polygon stays whole when it is flat (within 0.02), convex and has 3 or 4
  corners; flat convex ones with more become a fan of quads, as Build cuts any face;
  the rest are ear-clipped into triangles (a bent quad along its shorter good
  diagonal). Corners on the same spot share a point; a corner within 0.001 of the one
  before it is dropped, and faces with no area are left out. Flags:
  Furniture + NoOcclusion, as the game's furniture faces have.
- Textures: `CW_<picture name>`, fitted to 256x256 powers of 2 (stock Oni's upload limit,
  so no Arklite is needed); an identical picture already in the project is reused. A
  material without one gets `CW_MODEL_WHITE` and its color as the face tint. DDS and TIF go
  through OniSplit.
- Corner colors: 0.25-0.95 of white from a light above and in front (from the file's
  normals, else the face's), times its vertex colors, until Bake light relights them.
- Build matches the quads OniSplit writes back to Catwalk's faces by their corners;
  OniSplit returns points up to ~1e-4 off, so they are snapped to the project's points
  first (geometry.snapToModel). Without that, 147 of a Suzanne's 2472 faces lost their
  furniture link.
- Entity Browser (src/importedmodels.nim): each import is also saved to
  `<data>/catwalk/imported/<name>/` (next to the library, not in it): `entry.json` (name,
  class, normalized source path, size, save time), `geometry.json` (object space),
  the `.tga` textures and `preview.png` (thumbs.nim, rendered at once). They are presets
  with `imported` set (group "Imported models"); the preview's atlas key carries the save
  time, so a re-import shows its new preview. A folder is the class name; the same source
  file replaces it, another one takes `name_2`, ... (31 characters at most). Placing copies
  each texture into the project as a custom texture, or renames it `_2`, ... when the
  project has a different picture by that name, and points the faces at the new name.
- Credits (src/credits.nim): the import window's Credits text is kept per furniture class
  (or geometry model name) in project.json `credits` ({text, file}; blank lines dropped,
  they end an entry). appstate.syncCredits runs each frame on a new objEpoch (every edit,
  undo, redo, load) and makes `<project>/Third-party licenses.txt` list the credited
  classes that have FURN objects or faces (creditedModels): blocks are split by blank lines, a block starting `Model: <class>` is Catwalk's
  (added or removed, never rewritten), any other is the user's and stays; the file is
  deleted when empty. Additions and removals go to the Console. A credited import takes
  `<class>_2`, ... when the class or model name is already used by a differently credited model
  (creditedClass), so two `scene.gltf` downloads don't share one entry. entry.json keeps
  the credit; placing from the Entity Browser adds it to the project when the class has
  none. Build copies the file into the CustomLevels folder (or removes a stale one).

## TrenchBroom maps

File > Import > TrenchBroom map (src/tbmap.nim; MCP `import_map`) adds a .map file's
brushes to the open level where the map has them, as one undo step
(appstate.addTbMap), and selects them.

- Reading follows TrenchBroom's StandardMapParser: Standard and Valve 220 faces; the
  numbers Quake 2/3, Hexen 2 and Daikatana add after a face are passed over; brush
  primitives (brushDef) and patches (patchDef2/3) are left out and counted. Face points
  snap to whole numbers within 0.001 (vm::correct); a face's outward normal is
  (p3 - p1) x (p2 - p1).
- Brushes are solved in float64 in TrenchBroom units (tbmap.tbSolid: corners of every
  three planes inside all of them within 0.001), then scaled. geomops.solidFromPlanes
  wasn't used: it works in float32 Oni units and merges corners 0.1 apart, which after
  the scale bent and dented faces of small round brushes and gave linked copies different
  corners (LevelTwo: 7 bad faces; an arc's copies 3912 vs 3900 corners). Corners closer
  than 0.01 Oni units are one (Catwalk calls corners within 0.001 a repeated corner).
- Axes and scale: TrenchBroom (x, y, z) is Oni (x, z, -y) times the scale (Oni units per
  TrenchBroom unit, default 0.25). A turn, not a mirror, so faces keep their winding.
- UVs as UvCoordSystem::uvCoords: ((p . u) / scale.u + offset.u) / picture width, same
  for v, in TrenchBroom units before scaling, so a texture covers the same part of each
  face at any scale. A scale within 0.001 of 0 counts as 1 (safeScale). Standard faces
  take ParaxialUvCoordSystem's axes (first base normal with the greatest dot, turned by
  the rotation around v x u). Checked against qbsp's rotation (200,000 random faces,
  within TrenchBroom's own 0.001 rounding) and against map2glb renders in Blender.
- Groups: func_group with `_tb_type` `_tb_group` (`_tb_name`, parent `_tb_group`,
  `_tb_linked_group_id`, `_tb_transformation` row-major 4x4, converted as R A R^-1 and
  s R t). The map stores every linked copy's brushes in world space, so they're read as
  they are; the transformation only becomes Group.xform. Link ids become new Catwalk
  links per import, so importing a map twice doesn't link the two. Open groups are closed
  first, or the whole map would go into one (and its linked copies).
- Layers (`_tb_layer`, the outermost group or entity names it; loose brushes are inside
  the layer's entity): hidden layers' brushes start hidden (Piece.hidden, saved, so they
  stay out of the build: see "Hidden things");
  `_tb_layer_omit_from_export` layers are left out.
- Textures: CW_<last part of the name> (pictures.safeName), fitted to 256, saved with
  modelimport.saveTexture (an identical picture already in the project is reused).
  Looked up in the dialog's folder, then the map's game (`// Game:` header,
  TrenchBroom's Preferences.json `Games/<game>/Path` plus the `root` of its
  GameConfig.cfg materials, else `textures`), then `textures` next to the map and two
  folders up. Not found: a 64x64 checkerboard under the same name. WAD textures aren't
  read.
- Tool textures by name: skip, nodraw, caulk, clip, playerclip, monsterclip, botclip:
  Invisible; hint, hintskip, origin, trigger: Invisible + No collision. A brush entity's
  `collision_preset` "NoCollision" (the Generic game's UE collision property) gives No
  collision. Point entities aren't imported (listed in the Console).
- Linked groups (groups.nim) got cheaper for maps with hundreds of copies: faceSig hashes
  the numbers instead of writing them as text, linkedSig takes each group's pieces from
  GroupIndex.groupPieces instead of walking every piece, and subtree walks down a
  children table instead of calling inside() (groupAt is a linear search) for every
  group. On LevelTwo (279 linked copies) an edit went from about 300 to 100 ms (as
  without links).

Verified on LevelTwo.map (8031 brushes, 620 entities, 367 groups, 43 link sets):
headless (tmp/tbmap/t: every brush closed and convex, no face problems but splits of
faces over 4 corners, every linked copy on its copies through their xforms); GUI rig
tmp/tbmap/rig (nested KWin cw-tbmap, MCP 47491): dialog with libei typing, import in
1-2 s, undo/redo, an edit inside an open linked copy reaching the other three, Build
(OniSplit, 60697 quads). Its look matches a Blender render of map2glb's GLB from the same
camera. Not run in the game.

## Import Models' add-ons

File > Import > Models (panels.drawModelImport) has two columns: the files, Import as and
Credits on the left; the Splitter, High-to-Low Poly and Resizer add-ons on the right, each
a checkbox that shows its settings while it's on, then their output. panels.runModelAddOns
runs the ones that are on top to bottom, each as its own job on what the one before
wrote: App.pendingModelSteps holds the next step (a closure), which catwalk.nim starts
once the job before is no longer busy (a job's onDone runs inside it). The Splitter goes
first because the OBJs the others write keep no objects. Every step but the last writes
into <build>/import/addons (emptied at the start); the last writes the output: `<name>` +
`_low`/`_resized` (panels.outputPairs) without the Splitter, otherwise the pieces' own
names in each model's pieces folder (panels.splitPairs). The output field follows the
files until typed or picked, and forgets a typed one when its kind (file, folder of
files, pieces folder, folder of pieces folders: panels.modelOutKind) changes. Then
importModels takes the last step's files as furniture or level geometry, or Import as:
Files only leaves them on disk. Existing outputs (or non-empty pieces folders) ask once
more in yellow.

## High-to-Low Poly

The High-to-Low Poly add-on (src/lowpoly.nim) writes a model with fewer
faces as OBJ + MTL (meters, Y up, points/UVs/normals written once each so the mesh stays
joined; textures copied next to it, an existing different file of that name kept). The
job runs `catwalk --lowpoly KEEP RESULT.json WORK SRC DST [SRC DST ...]` so the editor
keeps drawing; the result file carries each model's counts or error (the process fails
only when every model does). Several sources go into one folder as `<name>_low.obj`
(`_low_2` for a repeated name). Import Models' list of files gets each model's
triangles (as triangleCount: a quad is two) from `catwalk --count-triangles RESULT.json
WORK FILE...`, one batch at a time (panels.pollTriangleCounts), cached by path and
recounted when a file's size or time changes; kept = round(total x Triangles kept), the
target simplify aims at.

Round shapes: findGrids splits the mesh into connected parts and tries each on the axes of
its points' spread and its face normals' spread (the center moved to where the normals'
lines meet, for arcs). A part is a grid when at least 75% of its points sit in rings
(same height and radius) with exactly one point per column (same angle), 6+ columns.
Grid points never move alone: a column goes onto its neighbor column, or a ring onto a
ring it shares edges with, each at its points' mean quadric cost; when none can go any
more and the target isn't reached, the grids are released to single collapses.
Flat-shaded corners in a grid part (same UV/color/material, under 60 degrees apart in the
rings, any on the axis) are merged first and get their face's flat normal on output.

## Splitter

The Splitter add-on (src/splitmodel.nim) writes each piece of a model as its
own OBJ + MTL (lowpoly.writeObj) in one folder, as `catwalk --split objects|loose
bottom|center RESULT.json WORK SRC DIR [SRC DIR ...]`; several sources each get a
`<name> pieces` folder (`<name> pieces 2` for a repeated name) in the output folder. The readers tag each polygon with its object
(ModelPoly.piece into Model.pieces): OBJ `o` (or `g` when there is no `o`), glTF nodes
with a mesh, Collada nodes with geometry (DaeVertex.node), FBX Models. Loose parts:
union-find over each object's polygons on shared corner points (exact floats, as the
readers compute them from one vertex). Each piece moves by its bounds' middle in X and Z
and its lowest point (or middle) in Y; turns and scales stay baked in.

Names: the object's, else the file's; made safe for Windows (reserved characters, CON and
the rest, no trailing dots or blanks), unique in any case and as furniture classes
(className keeps 31 characters, so a clash cuts the name to make room for `_2`). It never
replaces a file it didn't write: a name is free when its .obj and .mtl don't exist, or
the .obj's first line has "by Catwalk's Model Splitter" (and the .mtl is writeObj's for
it), and it isn't the source. Textures are copied once per source picture, blanks as `_`
(MTL readers split there), under a free name unless the same bytes are there already.
The import passes all the pieces (of every model) to one importModels call, so they stand
side by side. The window's file field holds one path, or several each in quotes
(panels.fileListText / parseFileList).

## Resizer

The Resizer add-on (src/resizemodel.nim) writes each model scaled about the
file's origin as an OBJ + MTL (lowpoly.writeObj, first line "... by Catwalk's Model
Resizer"), as `catwalk --resize percent|height|width|depth VALUE RESULT.json WORK SRC DST
[SRC DST ...]`. Sizes are Oni units as the import measures them: modelimport.modelSize,
the bounds of the faces' points times unit times OniUnitsPerMeter. Height, width and
depth set Y, X and Z; the factor is VALUE over that side, the same on all three axes,
so normals and UVs stay. A flat model (that side under 1e-6) fails with its error.
`catwalk --count-triangles` also writes each model's size ("sizes"), so the dialog's
list shows each model's size now and after, and picking a side starts it at the first
model's (after the Splitter, with a height, width or depth, the list leaves the "after"
out: each piece gets its own). Several models go into the output folder as
`<name>_resized.obj` (panels.outputPairs; `_low_resized` after High-to-Low Poly); an
existing output asks once more, a source is never replaced.

- Quadric error half-edge collapse (Garland & Heckbert 1997): a point moves onto a
  neighbor, so every kept corner keeps its own UV, normal and color. Corners are wedges
  (point + UV + normal + color + material); a collapse must map each wedge of the point
  that goes onto exactly one wedge of the target along their shared faces, which lets
  seams, hard edges and material borders shorten only along themselves.
- Refused: a point on an open border moving off it, non-manifold edges, the link
  condition failing, a remaining face turning more than ~78° or flipping in UV space.
  Face quadrics are area weighted; border and seam edges add perpendicular planes
  (weight 10 x length²).
- Afterwards, triangle pairs sharing an edge with the same wedges become quads when
  modelimport.flatConvex (the import's test, in Oni units) accepts them.
- 62,976-triangle Suzanne (Smart UV Project): 3% in ~0.7 s, texture layout intact in a
  Blender render; heavily seamed models stop above the target (the Console says so).

## Level Rescale

Run > Add-Ons > Level Rescale (panels.drawRescaleLevel, appstate.rescaleLevel; MCP
`rescale_level`) scales the whole level k times about an anchor, as one undo step:
hidden and locked parts too. The anchor is the world origin, a corner of the box around
the visible geometry (appstate.levelBounds: no hidden pieces, hidden objects' faces,
hidden markers or invisible faces; min or max per axis), or the one selected object's
position. Every point goes through p' = c + (p - c) k in float64 and is stored as float32.

- Scaled: every face's points except those of objects that keep their size, with UVs
  kept, so textures scale with the faces; an emissive face's radius. Furniture: position
  scaled, its Scale field times k (clamped to MinScale..MaxScale, a warning when that cuts
  it), its geometry already scaled with the rest. In object data: SNDG Box Min/Max, TRGV
  Size, PART DecalScale, light Radius, PATR `Point` attributes (world points of
  MoveToPoint, MoveThroughPoint, LookAtPoint). The project's soft shadows distance
  (an extra ckProject step in the same command).
- Moved only: every other object (characters, flags, weapons, power-ups, neutrals,
  particles' emitters...) at its scaled position, rotation kept. Doors, consoles,
  turrets and laser triggers are class models of a fixed size: their geometry moves
  rigidly with them (setPose; detachPoints first, so shared corners stay with the
  scaled side), a door's Center with it. Ranges that measure against characters stay:
  NEUT Ranges, DOOR SquaredActivationRadius, light sound radii, patrol Distance.
- Groups: every xform becomes S * xform (S the scale about c; open groups are closed
  first). linkedSig sees a new xform, so syncLinkedGroups doesn't take the change for an
  edit inside a linked copy.
- Geometry.mapScales: each TrenchBroom import (appstate.addTbMap) records its file and
  scale; a rescale multiplies them (12 significant digits). The dialog's "TrenchBroom map
  scale" takes k = new / now, now from the picked map's record, so a map imported at
  0.075 goes to 0.05 by k = 2/3 instead of 0.05 on top of 0.075. Maps imported before
  this was recorded: type the scale they were imported at. Kept with the geometry
  (geometry.json "mapScales"), so undo takes them back with the faces.
- Game levels (not scratch): Build still reads the original level's AI rooms
  (Project.bnvDae) and its AKEV, which a rescale doesn't touch. Geometry.origScale and
  origOffset (geometry.json "orig") record where the rescales put them (p s + t,
  composed: s' = s k, t' = t k + c (1 - k)). Build writes a scaled copy of the rooms
  (collada.rescaledDae: position sources and node translations times s, matrix
  translations times s, a translate t first in each top-level node; image paths made
  relative to the copy) into build/geometry/rooms, and puts the original AKEV's points
  through the same transform before remapLevelLinks matches door frames by corners.
  The views draw the rooms scaled the same way (appstate.refreshRooms, reread when the
  transform changes, undo included).
- The 3D cameras' positions and the 2D views' focus and zoom go through the same scale,
  so the views show the same spot.

Verified (rig tmp/rescale/rig, nested KWin cw-rescale, MCP 47493): LevelTwo.map imported
at 0.075, rescaled to 0.05: every point equals float32(p * 2/3) of the 0.075 import, UVs
and faces unchanged, the 279 linked copies still on their xforms (linkcheck.py). A fresh
import at 0.05 has ~1000 fewer sliver faces (the importer merges corners within 0.01 Oni
units, a different TrenchBroom distance at each scale). Undo and redo give geometry.json
back byte for byte. Level1 at 0.5 about Konoko: furniture Scale 0.5, sound boxes, trigger
volumes and decals halved, door Centers kept 16.5 above their doors; Build: OniSplit read
the 240 scaled rooms (within 1e-6 of the original times 0.5 plus the offset), all 29
doors matched their frames. Dialog with libei clicks and typing. Not run in the game.

## Inward Faces

Faces nobody can see, because the space just in front of them is inside a solid (the
sides where two brushes touch, a brush buried in another, a model's parts sunk into
each other), get the Invisible flag or are removed. inwardfaces.nim finds them; four
places use it:

- Run > Add-Ons > Inward Faces (panels.drawInwardFaces, appstate.inwardFaces; MCP
  `inward_faces`, with dry_run): Target Level or Selection (the selected faces, or every
  face of the selected pieces), Action "Apply invisible flag" or "Remove face". One undo
  step.
- File > Import > TrenchBroom map's Inward Faces checkbox (appstate.addTbMap; MCP
  `import_map` inward): runs on the new pieces' faces against the level they land in,
  in the import's own undo step.
- File > Import > Models' Inward Faces add-on (MCP `import_model` inward): as furniture
  or level geometry, on the model's own faces once placed (only its own closed parts
  hide them); Files only removes them (an OBJ has no Invisible flag) and writes
  `<name>_noinward.obj` (inwardFilesJob, withoutInwardPolys: a polygon goes when all of
  its triangles are inward).
- Spin extrude's Inner faces invisible (viewtools.applySpin, appstate.hideInnerFaces):
  after the push (which has copied the brushes into every linked copy), on
  touchedFaces: the new pieces' faces and every other face with a part in or on one of
  them (the faces they were spun from, a rail's end the last segment meets). Invisible
  only, linked copies alike, merged into the spin's undo step (storeLinkSigs, then the
  step's geoAfter).

Candidates: the level's own faces (objectId -1), not Ghost, door frames, markers or
hidden pieces' faces. Solids, the things that hide a face:

- Brushes (Piece.brush: closed and convex), exact. The face is clipped by every brush
  near it (sides grown by Tol 0.002, plus bevels); a part inside one is hidden unless
  it lies on one of the brush's sides that faces the way the face does (inFront: the
  brush behind it, back to back; only a side within 0.8° of parallel counts). No probe
  in front of the face: a spin's wedge segments are thinner than any probe near the
  axis, and the old 0.05 probe left a strip there on every cap. Bevels: a plane along
  each sharp edge (sides meeting at under 60°) facing out between them, since growing
  the sides moves such an edge out by Tol / sin(half the angle), 0.04 past the axis for
  a 5.6° wedge. The face is inward when nothing wider than MinWidth 0.005
  (2 * area / perimeter) is left: cutting along a grown side leaves Tol-wide strips
  where two solids meet, and a 0.02 strip showed in the views as a dashed line. A face
  cut into more than MaxFrags 4000 bits is kept (a ground under ~1500 brushes took
  11 s). A cheap pass first: the face's center and corners (5% in), Probe 0.05 in front,
  must be within Probe of a solid, so faces whose center lies on a seam between two
  solids still pass it.
- Closed meshes: any other faces joined at their edges into a closed surface (union-find
  over edges; where more than two faces share an edge they pair by angle around it, so
  two touching boxes stay two meshes). What the brushes leave is sampled every 1 unit and
  along its edges; a sample is hidden when its front is inside the mesh (vertical ray
  parity, the majority of three rays; triangles in an X/Z grid).
- Not solids: Invisible, Transparent, Ghost, door frame and scripted faces, objects'
  faces (doors move), hidden pieces. A face is never hidden by its own piece or mesh.
- A brush with Invisible sides is a solid while one of its sides is drawn: an Invisible
  side is taken as one nobody looks through (a floor's bottom over the void, a wall's
  back, the sides an earlier run hid). Before, any Invisible side that could be seen
  turned the brush off, and the spin's segments, each hidden by the next, went off one
  after another: Lab Island's spins had their outer walls or bottoms made Invisible and
  the add-on found none of their caps. The cost: a face seen only through a face made
  Invisible by hand can get hidden too (377 of the 13654 more Lab Island now gives).
- settle, for brushes Invisible all round (clips, blockers, ones buried on every side):
  a solid while each of its sides is itself hidden by the other solids, a greatest fixed
  point (all on, a brush turned off when one of its sides isn't hidden, until nothing
  changes). A clip brush in the open hides nothing.

Remove keeps the pieces' numbers and makes a piece that lost a face stop being a brush
(it's open now); Invisible pieces stay brushes. Lab Island with LevelTwo.map: ~1.1 s to
find, ~1.4 s with settle.

Linked groups: syncLinkedGroups copies an edited copy over the others, so per-copy
results would spread. appstate.linkedInward matches each face to the same face of every
other copy (through the group xforms, corners within 0.05) and changes it in all of them
when it's inward in all of them, else in none ("N left alone: not inward in every linked
copy"). Faces it can't match are left alone. storeLinkSigs runs before the push, so the
sync sees no edit.

Seams: Oni and the editor draw faces as triangles, and where a face's corner lies on
another face's side (a T-junction) the rasterizer leaves pixel cracks a hidden face
behind used to fill. With the faces gone or Invisible, those cracks show the sky or
what's behind; in the editor they show as the cyan Invisible tint when Editor-only >
Invisible faces is on.

Verified: tmp/inward/t.nim (25 headless cases: touching, overlapping, half covered,
buried, stacked on a floor, meshes, Invisible and clip brushes, second runs, removal,
model polygons) and tmp/inward/f.nim (Files only: sunk.obj 18 polygons, 11 written back,
a missing file's error). Rig tmp/inwardrig (nested KWin cw-inward, MCP 47497) on Lab
Island + LevelTwo.map: 15249 faces made Invisible, six views compared before and after
(0.2-0.8% of pixels differ, all at T-junction cracks), and tmp/inwardlab/r2.nim casts a
ray through every changed pixel: none of the flagged faces is the first thing it hits.
TrenchBroom import with the add-on is one undo step; sunk.obj as furniture and as level
geometry, both actions; both dialogs with libei clicks and typing. Not run in the game.

Spins (2026-12-09, tmp/inwardspin): on the user's Lab Island the six spin groups' faces
lying face to face with another of the same spin are all found (one 16-segment strip
Invisible all round is see-through, so the faces against it rightly stay). Whole level:
19015 inward against 5361 before, none of the old ones lost; v3.nim casts 64 rays from
the center and corners of each of the 13654 new ones (after flagging): 13277 blocked
every way, 377 seen only through a face that was Invisible before, none seen otherwise.
tmp/inward/t.nim now 31 cases (one Invisible side, a wedge spin meeting a rail: 34 inner
faces, touchedFaces). Rig tmp/inwardspin/rig (nested KWin cw-inspin, MCP 47498): a 2x2
rail spun 90° in 16 segments onto a second rail gives 264 inner faces with the toggle
(256 of the spin, the 4 it turned from, the 4 of the rail it meets), the add-on then
finds only the rails' own 16; one undo gives the rails' faces and points back as they were, redo the 264.
In a linked copy (its duplicate 60 units away): 516 changed, 256 in each copy, the 4 end
caps that meet the rail in one copy only left alone; a later edit leaves both alone.

## Logs and crash reports

Catwalk keeps a log of each run, and a report of each crash, in
`~/.local/state/catwalk/logs`, on Windows `%LOCALAPPDATA%\catwalk\logs` (Help > Open logs folder). To report a bug, send the crash
report with what you were doing. Project and object names appear in it, so read it first
if they're private. The [guide](Guide.draft.md#logs-and-crash-reports) says what each file holds.

## MCP server

Catwalk can serve the [Model Context Protocol](https://modelcontextprotocol.io), so
Claude Code can drive the open editor: read the level's objects and faces, create brushes
and objects, move the selection and the cameras, run any menu item, save, build and take
screenshots. Turn it on in **View > Settings > General > MCP Server**, then tell Claude
Code about it once:

```
claude mcp add catwalk -- catwalk --mcp
```

The server listens on `http://127.0.0.1:<port>/mcp` only and refuses requests from web
pages (Host and Origin are checked), but every program on this computer can reach it
while it's on. The [guide](Guide.draft.md#mcp-server) has the rest: the port, the Run menu
entries and `start_catwalk`.

# Catwalk guide (draft)

How to use each part of Catwalk. The [README](README.md) has the overview, building and
installing.

## First run

The first time Catwalk starts (or whenever no AE folder is set), a **Set up Catwalk** window
asks where Oni is:

- **AE folder:** Oni's Anniversary Edition folder, the one with `Tools/OniSplit.exe` and
  `GameDataFolder`. Build writes your maps into it. The line under it warns when Arklite
  isn't installed there.
- **Game:** what Play starts: Oni.exe (Catwalk runs it with Wine, in the Wine prefix it sits
  in), or a script that starts the game.

**Auto-detect** looks where Oni usually is: Wine prefixes (`~/.wine`, Lutris and Heroic
under `~/Games`, Bottles, PlayOnLinux, Steam's Proton prefixes) and Program Files. It
prefers an install with Arklite and fills in that install's Oni.exe. The folder buttons pick
by hand. Cancel leaves both empty, and the window comes back on the next start. Both can be
changed later in View > Settings > General.

## Window

- **Toolbar:** on the right, the spawn point, the start point (beginning or a save
  point), **Build** and **Play**.
- **Tool bar:** floating at the top-left of the first view: the tools, duplicate and
  flips, UV lock, local axes, snap, multisurface snapping and the grid size. Drag its
  right edge for one to three buttons a row, its bottom edge for bigger or smaller
  buttons, or its corner for both. Dragged all the way left it hides behind a small
  arrow, which brings it back at the size it had. In a view too small for it, its buttons
  shrink until the view grows again.
- **Tool options row:** floating at the top of the views, right of the tool bar, as wide as what it
  holds: settings for the current tool (with no tool: the shape new brushes get, and Move
  objects by). Cylinders take TrenchBroom's options: axis, sides, circle shape, hollow
  walls, and Triangle fan (ends made of triangles around the middle). Group joins a
  shape's brushes; Apply rebuilds the selection. A tool's hint comes after its controls,
  cut short with "…" when the view is narrow (hover it for all of it).
- **Map views:** 1–4 panes (View menu, or the pane layouts dropdown at the right end of a
  view header), in the **Viewport** panel. The 2D views share zoom and pan.
- **Slices:** the Top, Front and Side views each have a slider down their right edge, with
  two knobs. Drag the top one down and the view hides what lies in front of it: above that
  height in Top, nearer than that depth in Front and Side. Drag the bottom one up and it
  hides what lies behind it, so only the stretch between the two shows: one floor, one
  room's depth. Each knob's label says where it is (e.g. Y 48, Z 64, X -100). What's
  hidden can't be clicked in that view either, so what's behind something can be seen and
  picked: the floor under a ceiling, a brush's bottom corners under its top ones with the
  vertex tool. Faces and boxes going through a knob's depth show where it cuts them. A
  knob follows the mouse, on the grid while snapping, never past the other one; hold Shift
  to move it 4× finer. A click elsewhere on the slider brings the nearer knob there, and
  the wheel moves that one a grid step. Right-click a knob to put it back at its end;
  right-click elsewhere on the slider for **Reset**, which puts both back (so does a
  double-click). It runs over the level's depth; the red mark beside it is the
  selection's. While it's hovered or dragged, the other 2D views show where its knobs cut.
  A selection it hides whole shows no handles or size in that view. A brush drawn, an
  object placed or a paste in a sliced view, at a depth the slice would hide all of, goes
  just inside the slice instead. Focus camera on selection (.) moves a knob that hides the
  whole selection until it shows. Each view kind keeps its own slice; a level opens with
  none.
- **View header:** each view has buttons for Realtime preview (right-click it to choose
  what it plays: animated lighting, Sound objects, level music, particles and fog),
  **Gizmos** (object boxes,
  light shapes, direction arrows and volumes; right-click it to hide single object types;
  selected objects always show theirs) and **Editor-only** (the eye: what the game never
  draws, faces flagged Invisible, such as invisible walls and stair ramps, and objects'
  Notes in the 3D view; right-click it to choose which and how close to the camera Notes
  start to show; hidden faces can't be clicked). View
  options also has **Entity directions**: arrows for the way characters, flags, turrets,
  particles and lights face. A 3D view's camera button on the right (**Take Photo**) saves
  that view as the game draws it (no grid, selection, gizmos or editor-only faces) as the
  project's `preview.png`; Build puts it next to the level (level.ini `preview=`), and
  Arklite shows it as the map's picture on the Join page, fitted into 200×75. Right-click
  it to untick **konoko_generic**: the photo then leaves out characters of that class (the
  button gets a dashed outline while it does; the views still show them).
  **Bake Light**, next to it, bakes the lighting (blue while there's something to bake);
  right-click it for **Bake automatically** and **Indirect light too**. Its outline shows
  automatic baking: solid with the indirect light, dashed without it.
  At the header's right end, always shown however narrow the view: **Overlays** (the
  layers icon: the grid's color, opacity and thickness, and entity directions) and the
  pane layouts dropdown (a drawing of the current layout: one to four panes, or maximize
  the current view).
- **Panels:** Viewport, Properties, Map, Files, Classes, Entity Browser, Texture Browser,
  Texture Collections, Sound Browser, Console, Issues and Scripts. Drag a panel's tab onto
  another panel's tabs (or its middle) to tab it there, or onto a side of a panel or of the
  whole window to split that side off. Right-click a row of tabs for **Add panel**, which
  lists every panel: the one picked joins those tabs, from wherever it was (or from
  closed). View > Panels turns each panel on or off and resets the layout, which Catwalk
  remembers. Tabs that don't fit get shorter names (the full name shows on hover). Every
  panel scrolls with a slim scrollbar over its right edge.
- **Status bar:** while Ctrl, Shift or Alt is held, it lists what the mouse and keys
  do with those modifiers (scroll it with the wheel).
- **Settings:** View > Settings.

Every divider between panes and panels can be dragged. The window title shows `*` while
there are unsaved changes.

### Console and Issues

Below the views by default (Ctrl+4). In the Console, drag selects text, double-click a
word, triple-click or Ctrl+A the whole log; Ctrl+C copies it, without the times.

Issues lists the level's problems with their time and severity (error, warning, info),
errors first. After a Build, the Console says how many there were and Issues opens; click
a face in a message to select it.

### Properties

Ctrl+2 (Ctrl+5 turns it on or off). What's selected, as rows of name and value under a
breadcrumb trail of arrows from the level to it: **Level**, the groups it's in, then the
selection, as in `Level > Piece 511`, `Level > DecoFloor3 > (13 pieces)` or
`Level > konoko_generic_1`. Click **Level** to select nothing and show the level's
settings, or a group to select that group and show its page (not while Properties is
locked). The pages:

- **Level** (nothing selected): its name in the Custom Game list, sky, music,
  lighting and fog.
- Objects (one by its name, several as `(3 characters)`): their fields, with a search;
  several objects show what they share (Position, Rotation, a furniture's Scale and Tint,
  and the fields that mean the same in each), with a value that differs left blank;
  typing one sets it on all of them. A Particle object has **Edit class**, which opens
  its class in Classes. Furniture also has **Surface flags**: the Face tab's flags
  (No shadow, No collision, ...) for every face it owns.
- **Group** (click a group's row on the Map tab or its arrow in the trail): name, Spin,
  what it holds, its linked copies and size, and Ungroup.
- Faces or pieces (`Piece 511`, `Face 1204`, `(13 pieces)`): the UV view, texture shift, scale and rotation, Face and
  World align, flips and 90° turns, script id, shade, tint, unlit, smooth light, emissive and surface flags.

Rows that belong together sit under a heading, moved in under it, as in Classes: Fog,
Surface flags, Light animation, a texture's Filter and its Scan lines and Sweep line, and
fields kept inside another (a light's Animation: SoundKind, Sound, ...). Clicking a heading
folds it (Shift+click folds or opens everything under it too), and it stays that way next
time. While the search has text, every heading is open.

Every value made of several numbers that isn't a color has a lock by its name: Position,
Rotation and Scale, a door's Center, a sound's Box Min and Max, a trigger volume's Size, a
decal's DecalScale, a patrol point's Point (or X, Y and Z), a particle emitter's Offset X,
Y and Z and Drift's DirX, DirY and DirZ (on the X row), the Face tab's Shift and Scale, and
the tool options row's x y z fields. Locked, changing one of its numbers in any way (typed,
worked out, the wheel, Up/Down) scales the others with it, so their ratio holds: a 20 40
20 trigger volume given X 30 becomes 30 60 30. With several objects selected each keeps its
own ratio. The handles that change the same value keep it too: a locked Size or Box Min/Max
when dragging a volume's face, a locked Scale with the furniture scale gizmo, a locked Face
Scale in the UV view. A number at 0 can't set a ratio: changing it changes only it (unless
they're all 0: they stay alike). A lock is for that field of every object, and is kept
between sessions. In a tool options row field, changing one of the numbers scales the others;
change several at once and they're taken as typed.

#### UV view

With one face selected, the top of the Face page shows it from the front with its texture
spread over the whole view, as TrenchBroom's UV editor does:

- **Drag** anywhere to move the texture (Shift: along one axis). It snaps a corner onto a
  grid line, or else moves in whole texels.
- **Drag a grid line** to scale the texture from the origin (Shift: both axes alike).
  Lines can be grabbed once they're drawn far enough apart: zoom in on a face of many repeats.
- **Drag the ring** around the origin, or **Ctrl+drag** anywhere, to turn the texture
  about it (Shift: 15° steps). It snaps a texture axis along one of the face's edges.
- **Drag the origin** (the yellow dot or its red lines) to move the pivot of scaling and
  turning. It snaps to the corners, the grid and the face's middle.
- **Alt+drag a grid line** to shear the texture.
- **Right- or middle-drag** pans, the **wheel** zooms, **Frame** shows the whole face again.
- **Ctrl** turns snapping off, **Esc** cancels a drag. Each drag is one undo step.

The strip under the view makes it taller. **Grid** sets the lines per texture repeat
along U and V (1–16). The buttons under the view work on every selected face: **Face
align** projects the texture onto the face's own plane (slopes aren't stretched),
**World align** from the nearest axis, **Flip U**/**Flip V** mirror it, **90° left**/**90°
right** turn it about the face's middle. UV lock (tool bar, U) is kept between sessions.
- **Vertex** (handles in the vertex, edge or face tool): the corners' vertex color,
  unlit factor, Override lights and light animation.

Number fields accept arithmetic (`64*3`).

The lock on the Properties tab keeps it on what it shows when you click it: the selected
objects, the group picked on the Map tab, or the level when nothing is selected (faces
and vertices can't be locked). Select other things and Properties stays on those; its
fields still edit them. Click the lock again and it shows the selection once more. If a
locked object is deleted, Properties says so until you undo or unlock.

When Properties and Classes are tabs of the same panel and you select objects none of
which has a class (anything but characters and Particle objects), Properties comes to the
front.

### Map

Ctrl+1. Layers as a tree (geometry and each object type, with counts). Open a layer to
see its groups, pieces and objects; click, Ctrl+click and Shift+click select,
double-click focuses. Eye and lock icons hide and lock. Whatever is hidden (here, with
View > Hide selection or Isolate, or a whole layer) stays out of the game: Build leaves it
out, Bake light ignores it, and the project keeps it hidden next time it's opened.
Groups are folders inside their
layer: clicking one selects the group, and a member's row opens the groups around it so
the member alone is selected. A selection made in the views opens the folders it is in.
A Particle object unfolds to the classes its effect spawns, nested; these aren't objects
in the level, and clicking one opens it in Classes.

The search at the right of the Layers header (Ctrl+F with the mouse over the tab) shows
only the rows whose name holds what you type, or with `#123` the object with that id (a
plain number finds both). Layers and groups holding a match open, and each layer counts
its matches. Enter selects what it found and frames it; Escape clears it.

### Classes

Ctrl+3. **Characters** edits character classes: the values every character of a type
(Konoko, each striker, ...) starts with, such as Health, AI and sounds. **Particles**
does the same for particle classes: lifetime, look, variables, emitters, events and
action values.

- Pick a class from the searchable list, or select a character or Particle object (its
  class opens). The class's fields have their own search, and clicking a heading folds it
  (Shift+click folds or opens everything under it too).
- The lock on the Classes tab keeps the open class whatever you select (and keeps
  Classes in front). Unlocked, it opens the class of the last character or Particle
  object selected meanwhile. **Edit class** in Properties unlocks it to show that class.
- A particle class's **Events** list what it does and when: + adds an event or action,
  the arrows set the order they run in, and × removes them.
- An emitter's Lifetime is how long it keeps emitting; **Spawned particles**, above the
  fields, lists what it creates with each class's Lifetime and fade time, so what it
  spawns can vanish sooner.
- The row of arrows above the class name shows what spawns it, back to the outermost
  parent; click one to open it, or use the small menu on an arrow when a class has
  several parents.
- The **XML** button shows any class as text to edit by hand; Apply checks it and makes
  it the class.
- Edited classes are saved in the project's `classes/` folder and only affect this level.
  "Use game values" puts a class back. A character's AdditionalHealth adds to its class's
  Health.
- Build packs an edited particle class and the classes that emit it under new names for
  this level's Particle objects. A weapon or character that uses the class keeps the
  game's version.

With a Particle object selected, the panel at the 3D view's bottom right plays it from
the start (even one that waits for a script, with or without Realtime preview), stops its
emission, and loops it. With Realtime preview's particles on, the views show each class
edit as you make it, and particles that a trigger volume's Entry or Inside script starts
(such as level 19's snow) run as if the player had walked in.

In a game level (a copy or a preview), right click **Realtime preview** and turn on
**Preview dormant emitters** to see the particles that wait for the game: those not
initially created, and those the level's scripts start, pulse or explode, each sent what
its script sends. It is on by default in game levels; off, the preview plays as in a
level of your own.

**View > Render > Sound effect**, under **Gizmos**, plays the Sound objects and marks
each with a note in the views (in 3D, the near ones a wall doesn't hide); hover a note
for its sound. Turning it on starts Realtime preview; turning it off leaves the rest
of the preview playing. In the Entity Browser the Sound object has a note too, and a
particle's tooltip lists the sounds its class plays.

### Entity Browser

Ready-to-use entities in collapsible groups, with a search field. Drag one into a view,
or click to place it. Built in: a generic object of each type, the game's characters
(players, enemies, TCTF, civilians, with their usual team and weapon), weapons,
power-ups, turrets, particles (lights, fire, steam, sparks, weather) and decals.
Furniture, consoles, doors and triggers come from the entity library, which the
browser's button builds from the game files (about 15 s, into
`~/.local/share/catwalk/library/`, on Windows `%LOCALAPPDATA%\catwalk\library\`). It starts with the Warehouse's (level 1); each
game level you add in Texture Collections adds its furniture, consoles, doors and
triggers too, in the same few seconds that extract its textures. The game has no
furniture classes: each piece is level geometry linked to its object, so the library
keeps that geometry and its textures, and placing one adds them to the level.

**File > Import > Models...** brings in your own models the same way: OBJ
(with its MTL), glTF (.gltf, .glb), Collada (.dae) and binary FBX files, from Blender or
anywhere else. Pick the files in the window that opens; each model becomes one piece of
furniture where the view looks (several go side by side), standing on its bottom: a meter becomes 10 Oni units (Konoko is about 17
tall), so resize it with the Scale tool or the Scale row if it comes in too big or too
small. Its textures are added to the project's own (Custom), at most 256×256 so the
furniture needs nothing from Arklite in the game; a material with no texture keeps its
color as the faces' tint. Faces Oni can't take whole (bent or dented polygons) are cut
into triangles. The model gets a plain light from above until you bake the level's
lights.

Under **Import as**, pick **Level geometry** instead to make the model part of the level
itself: its faces are edited one by one like any other (retexture, clip, cut with
brushes), and in the game it hides what's behind it, so Oni skips drawing that. Furniture
never hides anything, so a large model (a building, a big rock, a wall) is better as level
geometry, and small props are better as furniture, which moves, turns and scales as one
object. Oni draws at most 8192 faces at once: past that, faces start disappearing.

Imported models also stay in the Entity Browser, in the Imported models group, to place
again in this level or any other (they're kept in `~/.local/share/catwalk/imported/`, on
Windows `%LOCALAPPDATA%\catwalk\imported\`, apart from the library, so rebuilding it
keeps them). Importing the same file again replaces its entry; another file with the same
name gets `_2`. Right click one to remove it from the browser: furniture already placed
from it stays. When a level already has a different picture under one of the model's
texture names, placing the model adds its own as `_2` and uses that.

Turn on **Credits** in the import window to type or paste the models' credit, such as
`"Model" (link) by Author is licensed under Creative Commons Attribution (link).`. The
project's `Third-party licenses.txt` then lists it under `Model: <name>` for as
long as the model is in the level: delete the furniture (or every face of a model imported
as level geometry) and its entry goes (the Console
says so), undo and it comes back. Your own lines in that file, after a blank line, stay as
they are, and so does an entry you edit. Build copies the file next to the level, so it
ships with the map. The credit stays with the model in the Entity Browser too.

**File > Import > TrenchBroom map...** adds a map made in TrenchBroom (a .map file) to the
level, where the map has it. Every brush comes in as a Catwalk brush with its textures
lined up as in TrenchBroom, groups stay groups and linked groups stay linked, so an edit
inside one copy still reaches the others. Brushes on a layer hidden in TrenchBroom start
hidden, so they stay out of the game until you show them (View > Show all), and a layer
marked "Omit from export" is left out.
**Scale** sets how many Oni units one TrenchBroom unit becomes: at 0.25, the 16-unit grid
becomes 4 and a Quake-sized player 14 units tall (Konoko is 17). Textures are found the way
TrenchBroom finds them, in the map's game folder, then next to the map; pick a **Textures
folder** to look there first. A texture that isn't found comes in as a checkerboard
under its own name. Tool textures work as in Quake: skip, nodraw, caulk and clip faces are
invisible but solid; hint, origin and trigger faces are invisible and let everything
through.

The right half of the **File > Import > Models...** window holds three **add-ons** that
change the models before they come in. Tick one to show its settings under it. They run
top to bottom, each on what the one before made, and write the results as OBJs with their
textures copied next to them, to the output under them: one model gives a file, several
go into one folder as `<name>_low.obj`, `<name>_resized.obj` or `<name>_low_resized.obj`,
and with the Splitter each model's pieces go into a folder (`<name> pieces` when there
are several models). Writing over files asks once more. The results are then imported as
the window says; pick **Files only** under **Import as** to only save them. The models
are listed under the field, each with its triangles and size, and with what the add-ons
make of them; a cross takes one out of the list.

**Splitter** takes a model with many things in it (an asset pack of cans, crates or
chairs) and makes each one its own model, named after it. **Pieces** picks what counts as
one: the file's **Objects**, or **Loose parts** (faces that don't touch, within each
object). Each piece is centered; **Origin** puts it at the **Lowest point**, so the piece
stands where it's placed, or in its **Center**. It runs first, while the file still has
its objects. On its own it replaces pieces from an earlier split and leaves any other file
(a piece whose name is taken gets `_2`); with another add-on after it, that one writes the
pieces and replaces files of the same names.

**High-to-Low Poly** makes models with fewer faces: pick how many of their triangles to
keep. Every corner it keeps is one of the model's own, so the textures stay where they
were; UV seams, open edges and material borders keep their shape, and pairs of triangles
that lie flat become quads again. Round shapes (cylinders, pipes, tires, cones) lose whole
sides and rings at a time, so they stay round with fewer sides. Some models can't go as
low as asked without tearing those apart: the Console says how many it kept.

**Resizer** brings models to another size: by a **Percent**, or to a **Height**, **Width**
(X) or **Depth** (Z) in Oni units, the other sides following so the model keeps its
shape. Konoko is 17.15 units tall. After the Splitter, each piece gets that height, width
or depth. Picking Height, Width or Depth starts at the first model's own. Furniture
already in the level resizes with its **Scale** in Properties.

**Run > Add-Ons > Level Rescale...** makes the whole level bigger or smaller, hidden and
locked parts too, in one step you can undo. **Scale by** a **Factor** (0.5 halves the level),
or by **TrenchBroom map scale**: a map imported with File > Import > TrenchBroom map keeps
the scale it was imported at, so for a map imported at 0.075 that you want at 0.05, type
0.05 in **New** and the level is scaled from 0.075 to 0.05, not by 0.05 again. With several
maps in the level, pick the one **Now** comes from; for a map imported before Catwalk kept
its scale, type the scale you imported it at. The **Anchor** is the point that stays where
it is: the **World origin**, a **Corner of the level** (the box around what's visible; pick
the low or high side of X, Y and Z), or the **Selected object** when one object is selected.
The geometry and furniture are scaled, their textures with them. Characters, weapons,
doors, consoles, turrets and the rest keep their size and move with the level, so they
stay where they were in it. Trigger volumes, sounds' boxes, lights' reach and patrol paths
follow, and so do a game level's AI rooms when you build. The views keep showing the same
spot.

The first time a level is open, Catwalk loads what it takes from the game in the
background while you work: the entity library, then level 0's skies, one at a time (once
per computer). Level 0's particles and sounds are read as soon as a level with Particle
objects (decals too) or Sound objects is open, else the first time something needs them:
Realtime preview, a sound's preview, the Classes page's particles, or Build when the level
plays a recording. Tick **Preload its sounds and particles** in View > Settings >
General to have them read in the background with the rest instead. The status bar shows
what is loading, with a bar and its progress (a percentage, done/total); the Entity Browser
and the Classes page show theirs too. The 3D view's top right corner lists every load,
under the Poly count when it's shown: "Loading particles.....30%", then "Loading
particles.....done", which fades out after 2 seconds. Realtime preview is greyed out until its sounds and
particles (it plays both unless you turn them off) are loaded, and Build or Play pressed while something it
needs loads starts by itself once that's done. Loading pauses while a job you started
(a new project, Build) runs.

The slider next to the search field sets the preview size: all the way left is a compact
list of names; further right shows each entity's model (characters in their idle pose,
weapons, power-ups, turrets, doors, furniture, consoles and triggers), as TrenchBroom
does. Particles show a still frame of what they emit (glows, fire, smoke, sparks,
decals). The library build renders these previews, by itself the first time they're
needed.


### Decals

A decal is a picture the game lays on a wall, floor or ceiling: a sign, a crack, a
scorch mark. In the level file it's a Particle whose class draws a decal, but Catwalk
keeps decals apart: they have their own heading in the Entity Browser, their own Decal
layer on the Map panel (hide it and Build leaves them out), their own entry in the
Gizmos menu and their own color.

Dropped on a surface, a decal turns to face it, upright, a unit off it. On a floor or
ceiling it lines up with the world axes, the way up that reads upright from where you
look (a floor's top away from the camera, a ceiling's toward it).
Hold Alt while dragging it to keep it where it is and turn it about its normal: its top
points toward the mouse, in the rotate tool's steps. Let go of Alt and it follows the
mouse again, keeping the turn. The game looks
for the decal's surface along its -Y, at most 10 units away, and lays the picture where
it hits: the gizmo shows that stretch as a box, and the picture's place on the surface as
a rectangle around it; a click or a paint selection anywhere on the picture or that box
picks the decal. A yellow box means there's no surface within reach (or it has the No
decals flag), so the game draws nothing; Build lists those under Issues. DecalScale is
half the decal's width and height. The 3D views draw decals' pictures whether Realtime
preview is on or off: in the game they're part of the walls, and they cost about as much.

A decal takes its wall's light, as in the game: each spot of it is as bright and colored
as the wall under it (the wall's baked corner colors, with their Unlit and tint), so a sign
in a dark corridor is dark. The game reads that light once, when it makes the decal at the
level's start, so animated lights don't change it. A class with **Full bright decal**
(Appearance) ignores the light, and so does any decal in the Unlit render mode. The class's
Tint doesn't color a decal: the game draws the wall's light in its place. View > Render >
**Unlit decals** shows every decal at full brightness, to see them clearly in a dark spot
(photos still show them lit).

File > Import > Decal images... (or the button at the bottom of the Entity Browser)
makes a decal from each picture you pick (PNG, JPG, BMP, GIF, QOI, PPM, TGA, DDS,
TIFF). They're the project's own, under Imported decals, 10 units across to begin with,
in the picture's shape. See-through pixels stay see-through.

### Texture Browser and Texture Collections

Red border: current texture, yellow: used in the level. Click one to apply it to the
selected faces; right-click it to select the faces or pieces that use it, or copy its
name. **Refresh** in that menu reads the texture's picture again (the file it was imported
from, or its collection's picture, else its TGA), and **Live editing** does so each time
you save that file in a paint program, until you untick it or close Catwalk. For a texture
imported before Catwalk kept its picture, it looks for the one picture named like it in the
project folder; if there's none, or more than one, it asks you to pick it, once. **Group** heads the textures by collection, **Used** keeps the ones the level
uses, and the alpha button keeps the see-through ones. **Import** adds your own pictures
(PNG, JPG, BMP, GIF, QOI, PPM, TGA, DDS, TIFF) as `CW_<NAME>` textures: each side becomes
a power of 2, at most 1024 (Arklite lifts the game's 256×256 limit; alpha is kept).
Every import's file dialog opens in the folder that import last took its files from.

**Texture Collections** sets what the browser lists, as in TrenchBroom. Add moves a
collection from Available to Enabled (double-click does too) and Up / Down set its
order: this level's textures, your imported ones, and any other game level's, which are
extracted once (adding that level's entities to the Entity Browser) and copied into the
project when first used. **Clean up unused** (in the
browser) drops level collections no face uses.

**Add file...** and **Add folder...** make a collection of your own pictures: one picture,
or every picture in a folder (not in its subfolders), in the same formats as Import. They
are read in the background into `CW_<NAME>` textures (sides made powers of 2, at most
1024) and listed like the others; a texture becomes one of the map's own when a face
first uses it. Pictures that can't be read are named in the Console. **Reload** reads the
enabled ones again after you change their pictures. Removed from Enabled, they stay under
Available for this map; **Forget** takes the selected ones off the list (textures the map
already uses stay).

Game textures are only extracted so the editor can show them. Build leaves them out: a
map names them, and Arklite loads them from the player's own game, so a map can be shared
without carrying Oni's textures. Only imported `CW_` textures go inside it.

### Sound Browser

Every sound the level can name, in lists you can fold: **Sound object ambients** (the
looping ones a Sound object plays, then your own), **Music**, **Played once** (dialogue,
cutscene effects), **Impulses** and every single **Recording** (`rec_<name>`). Search
filters them; **Used** keeps the ones the level's Sound objects, neutral characters'
speech, lights and music use, and each row says how often.

Drag a looping ambient or a recording into a view to place a Sound object that plays it.
Click one to give it to the selected Sound objects (the current one is highlighted). The
play button or a double-click listens to it (again stops it). Right-click a sound to
play it, give it to the selected Sound objects, place a Sound object, copy its name, or
duplicate it as a new ambient of your own (**Edit ambient...** for yours). **Import**
is File > Import > Sounds...: pick sound files, and each becomes a recording that every
sound field lists.

### Scripts

Ctrl+6; opens beside the views. A code editor for the level's scripts, the `.bsl` files
in `IGMD/<level>/` that Oni reads when the level loads (double-click one in Files, or
pick it from Open...).

- It colors the language and the game's own commands and variables, which it reads from
  your Oni.exe with their descriptions and argument lists. Hover a word to see what it
  does; for a game command or variable that also shows a line of the game's own scripts
  using it, and the level that line is from.
- Typing lists what fits there (Ctrl+Space asks), each with what it is (game function,
  function, variable, keyword, value...), including the level's characters, trigger
  volumes, patrol paths, flags, doors and the like for the arguments that name them, and
  the values the game's own scripts use. Enter or Tab takes one; a function comes with
  its parentheses, the cursor inside them when it takes arguments. Typing ) there steps
  over its ), and Backspace in an empty () removes both.
- A box above the cursor follows it as you type: the function call it's in, with the
  part you're on underlined (its name, then each argument), and what the word at the
  cursor is (a game function, a variable and its type, an argument, a number...). Esc
  hides it until you type again.
- Names of the level's objects are drawn in their type's color: Ctrl+click one to select
  it, show its Properties and its Map row, and frame it in the views. Ctrl+click or F12 on
  a function or variable goes to where it's declared, in any of the level's files (a local
  variable or argument: in its function).
- Hovering a declaration (a function's or variable's name after `func` or `var`, or an
  argument) says where it's used. Ctrl+click it for the list of every use, in this file
  and the others, plus the characters, trigger volumes and patrol paths that call a
  function by name: click one (or Up/Down and Enter) to go there; Esc closes the list.
  Shift+F12 lists the uses of the name at the cursor from anywhere.
- Ctrl+click a sound's name (after `sound_dialog_play`, `sound_ambient_start`,
  `sound_impulse_play`, `sound_music_start`, `chr_talk` and the like), or a sound in the
  suggestions list, to open it in a small player at the bottom-right of the text: play or
  pause, stop (back to the start), a seek bar, the place in seconds and a volume slider
  (0 to 1, the same scale as a script's volume argument). It plays one run
  of the sound. The sound's names in the file and the player get a green outline. Esc
  stops it; Esc again, or its X, closes the player. Tick "Play on Ctrl+click" to have it
  play at once.
- Problems the game would report (unknown commands, arguments it can't convert, missing
  braces) get a wavy underline. Click the count in the status line to go to the next one.
  A `return` inside an `if` or `else` gets a warning: the game ends the function there
  even when the condition is false. Code that never runs gets one too: everything after a
  function's first `return`, the body of `if (false)` / `if (0)` and the `else` of
  `if (true)`.
- Right-click the text for its menu: go to the declaration, list the uses, Rename (F2),
  Extract function, cut, copy, paste, comment and find. Rename changes a function's or
  variable's name everywhere it's declared and used, in every script file (files that
  weren't open open with the change, unsaved) and in the characters, trigger volumes
  and neutrals that call the function by name. A name already used in the scripts is
  refused, with where. Extract function moves the selected lines into a new function
  below the one they're in and calls it where they were; the variables they use become
  its arguments. A selection that would work differently that way (it has a `return`, or
  changes a variable the lines after it read) is refused, saying why.
- When the cursor is on something it can rewrite without changing what the script does,
  the menu starts with suggestions: merge or split nested ifs, invert an if with an else,
  chain ifs on one variable with `else if` (BSL has no switch), merge `else { if }` into
  `else if`, join or split a variable's declaration and its first assignment, remove an
  unused variable, and inline a call: the call to one of the level's functions becomes
  that function's body, its arguments filled in (or declared as variables when the body
  changes them). Not offered for a forked call, a call whose function returns a value or
  returns early, or when the body's names are already used in the calling function.
  Ctrl+Z undoes each.
- Several cursors: Ctrl+D selects the word at the cursor, then adds its next occurrence
  each time (whole words; with your own selection, the text as selected). Alt+click adds
  a cursor and Alt+drag a selection (one that overlaps another merges with it),
  Ctrl+Alt+Up/Down a cursor on the line above/below. Typing, deleting, Enter, Tab,
  paste and the arrows act at every cursor; Esc or a click goes back to one.
  Ctrl+Shift+D duplicates the lines the cursors are on, Ctrl+T swaps the selections'
  texts (with one cursor: the characters either side of it).
- Ctrl+Shift+Up/Down moves the lines the cursors are on (and whole selected lines) up or
  down one row.
- The brackets, braces or quotes the cursor is between get a thin outline.
- Ctrl+F finds (Enter / Shift+Enter: next / previous; the bar shows which match of how
  many the selection is on, as 3/12). Its Aa and ab buttons, or Alt+C and Alt+W while
  typing in it, match the case and whole words only. Ctrl+/ comments lines, Tab / Shift+Tab indent, Ctrl+wheel changes the
  text size (Ctrl+0 resets it). Ctrl+S (or Save) writes the scripts along with the
  project.

Fields that name a script function (a character's Scripts, a trigger volume's
Entry/Inside/Exit, an event's Function) have a `<>` button that opens the function.

## Projects

The welcome screen (File ▸ New project, Ctrl+N) starts a project in two ways:

- **Empty level:** like a new map in TrenchBroom: one floor brush and a player start
  (Konoko, `IsPlayer`) at the origin, plus a `main()` script. Pick the game levels whose
  environment textures go into the texture browser (all of them by default) and a sky.
  **None (add them later)** starts with no textures at all: the floor has none, and
  textures come later from Texture Collections (a game level, a picture file or a
  folder). Issues lists faces still without a texture, and Build needs one on each.
  Character classes, weapons and skies are linked by name from level 0.
- **Copy of an Oni level:** an editable copy of one of the game's levels. Maps that AE
  packages installed are listed by name under them, in **Maps from AE packages** (also
  File > Import map from AE).

File > Open Recent lists the last projects (View > Settings > General sets how many).

## Skies

Pick the sky under Level in Properties: one of level 0's (afternoon, sunset, night,
crapsky) or none, in any project. **Import custom sky...** takes a folder with five or six
pictures: a popup lists them with the side each goes on, worked out from how their edges
join, then their names, then their order. A bottom face needs Arklite.

**Run > Add-Ons > Skybox Converter...** makes those faces from one picture: a cylindrical
or equirectangular panorama, a cube cross or a cube strip, with a bottom face that the
game draws with Arklite.

Level also sets the sky's brightness, blend mode and tint, live in the 3D view: the
images stay as they are, and Build applies these to copies.

## Music and sounds

Either kind of level can play one of the game's music tracks (from level 0) from the
moment it loads: pick it and its volume under Level in Properties (nothing selected).
Build adds the `sound_music_start` line to the built copy of `main()`; the project's
scripts are left as they are. The play button next to the track previews it (intro, then
its loop pieces in random order, as Oni plays them) through `pw-cat`, `paplay` or
`aplay`. The first preview extracts level 0's music into `~/.cache/catwalk/music` (about
36 MB, a few seconds).

Sound fields (Sound objects, character and particle sounds, scripts) also take any single
recording as `rec_<name>`, and a **Recording pitch** row under the field changes its pitch
for this map. **File > Import > Sounds...** (or Import sound... in a sound field's list)
adds your own: WAV, MP3, OGG, FLAC, AIFF, M4A and more (through `ffmpeg`), converted to
22050 Hz MS ADPCM like Oni's own and listed as `rec_cw_<name>`. They are kept in the
project (`oni/` and `sounds/`) and Build packs the ones the level plays into it.

### Your own ambient sounds

When a stock ambient plays sounds that don't fit, make your own copy: open any sound
list that takes ambients (a light's or Sound object's sound, for example), right-click a
sound and pick **Duplicate as new ambient...**. The editor opens on a copy with a free
name. Pick which recordings each part plays:

- **In sound** and **Out sound** play once when it starts and stops.
- **Base track 1** and **Base track 2** loop.
- **Detail track** plays one random sound every **Gap** seconds, up to **Spread** units
  around the sound.

For each recording you can set how often it's picked (**Weight**) and a volume and pitch
range. Remove recordings with ×, and add game recordings or your imported ones with the
search field. **Listen** plays the copy as it stands. **Save** adds it to the level and
puts it in the field you opened the list from.

Your ambients are marked "this level's ambient" in sound lists. Right-click one and pick
**Edit ambient...**, or use **File > Ambient sounds**, to change or delete it. They're
kept in the project's `ambients.json`, and Build defines them in the level, so they need
Arklite in the game.

## Fog

Oni's fog is the game's own: a color the distance fades into, and where it starts and is
complete. Properties > Level (nothing selected) shows the fog the level starts with. That's
what its `main()` script sets (`gl_fog_red`, `gl_fog_green`, `gl_fog_blue`, `gl_fog_start`
and `gl_fog_end`, as in every Bungie level), or Oni's default when no script sets it:
gray 0.25 from 0.975 to 1. Oni puts the default back whenever a level unloads.

Start and End are Oni's projected depth: 0 at the camera, 1 at the far plane. Next to
each, Catwalk says how far that is in world units (with the far plane `main()` sets with
`gs_farclipplane_set`, 10000 by default). Most of the range sits close to 1: Bungie's
levels start their fog between 0.975 and 0.995, a few hundred units away.

Changing the fog here takes over at Build: it's set at the start of the built `main()`,
and `main()`'s own fog lines are commented out in the built copy; your scripts stay as
they are. **Use the script's** (or **Use Oni's default**) goes back. Scripts can still
change the fog later, smoothly with `gl_fog_start_changeto` and `gl_fog_end_changeto`.

With Realtime preview on (and its **Fog** ticked in the button's right-click menu), the 3D
view shows this fog as the game draws it, in the textured render modes: on the level,
objects and particles, not on the sky, sky particles (Draw as sky), lens flares or
additive (glowing) particles, which the game never fogs, from
the same depth to distance as Oni's camera. What only the editor draws (grid, markers,
invisible faces, gizmos) stays clear.

## Baked lighting

Oni lights its levels with colors baked into every face corner (texture × vertex color).
Catwalk can bake them from lights you place from the view's context menu (Create object ▸
Lights) or the entity browser:

- **Point light:** `Color` (0–255 each), `Intensity`, `Radius` (its light fades to nothing
  there; the selected light shows it as a sphere) and `Shadows` (1 or 0).
- **Spot light:** a point light that shines in a cone, `Angle` wide, with `Softness` at
  its edge.
- **Directional light:** a sun: the same light everywhere, coming from one direction, with
  `Color`, `Intensity` and `Shadows`. Turn it with its Rotation (X tilts it down, Y turns
  its heading); its arrow points the way the light travels.

Color fields (a light's, a flag's, a trigger's laser, Ambient, Tint) have a number field
for each of red, green and blue (type, or scroll over one), a swatch that opens a color
picker (saturation/value square, hue bar, RGB, HSV and hex) and an eyedropper that takes
the color of anything in Catwalk's window: click it, then click any pixel (Esc or a right
click cancels). Each channel field takes a number or arithmetic (`200+16`); with several
objects selected, one whose values differ is blank and setting it changes only that
channel. Picker changes show live; closing the picker leaves one undo step, and Esc puts
the color back.

Each light has an **Enabled** checkbox at the top of its Properties: an off light is drawn
dimmed and left out of the bake. A light's animation (Flicker, Pulse, ...) has a **Seed**:
lights with different seeds flicker and fail apart even with the same timing. Under Level
in Properties (nothing selected):

- **Ambient:** the color every face gets before the lights' light.
- **Soft shadows:** how many units around a corner it takes its light from. Shadows get
  soft edges, which corners can show, where hard ones come out in steps. 0 = hard; baking
  gets slower.
- **Fit light to faces:** on, the bake measures the light across every face bigger than
  8 units, not only at its corners, and picks the corner colors that show it best: no
  bright or dark wedge across a face because one corner sits in a thin shadow, and no
  seam where faces in the same plane meet. On in new projects; levels made before it
  start with it off. Baking gets slower.
- **Bake automatically:** on, every change to a light (moving, rotating, enabling), the
  ambient color or the geometry rebakes at once (big levels rebake a few times a second
  while you drag geometry; a dragged light rebakes once, when you let go). Off, the lighting changes only when you press **Bake light**, which is
  one undo step. A view header's **Bake Light** does the same, and its right-click menu
  turns automatic baking on or off.

A bake replaces the vertex colors of every visible face, including an original level's
own lighting. Lights are Catwalk's own: they're kept in the project's `lights.xml` and are
never built into the level; only the colors they bake are.

A face's **Tint** (Face in Properties) colors the surface itself: the light its corners
get, from the lights, the ambient or by hand, is multiplied by it (255 255 255 = no tint),
so a tinted wall stays lit and shadowed like before, only in its color. Bakes don't change
it, and it also colors the face's light animations and unlit corners, in the views and in
the game.

A face's **Unlit** (0–1) works like a corner's Unlit factor for the whole face, and adds to
its corners' own (0.5 and 0.5 make 0.75). **Emissive** makes the face give light: Bake
light puts a light just in front of each of its corners (behind too when Two-sided), of
its **Emissive color** shared out among them and reaching **Emissive radius** from each,
with shadows. It lights everything around the face but not the face itself, so give a
glowing panel some Unlit too.

**Smooth light** lights the face as if the surface were curved, like Blender's smooth
shading or Quake's `_phong`: a cylinder or a curved wall made of flat faces gets one even
sweep of light instead of a band per face. Smoothed faces share their light where they meet
at up to **Smooth angle** (89° when turned on): a cylinder's gentle bends blend, a box's
square corners stay sharp, and two faces go by the smaller of their angles. Select a piece
to set it on all its faces. Shadows still fall as the flat faces cast them.

Corners are all Oni lights, so a big face can't show a pool of light or a shadow in its
middle, even fitted. Give the light more corners where it needs them: cut the faces
(Ctrl+Shift+drag, see Controls), across the whole floor so cuts don't stop halfway, or for
a spun floor use Spin extrude's **Rings**.

### Light sounds

A light with an animation can play a sound: pick it in **Animation/Sound** on the light
(an impulse, or `rec_<name>` for one recording), with **SoundPitch** (0.5 is an octave
down), **SoundPitchMax** (each play picks a pitch from SoundPitch to this, the same on
every PC; empty for none) and **SoundVolume**. It plays when a Flicker's failure starts, or
at each Pulse, on the same tick as the flash. A Flicker with Stability 0 never fails, so
it stays silent: use a high Stability for something sporadic. Point and spot lights play
it from where they are; directional lights are heard everywhere. Needs Arklite.

Point and spot lights can play an ambient instead: set **SoundKind** to Ambient and pick a
looping sound in **Animation/Sound**. On a Flicker it plays while the light is failing: it
starts with each failure and stops when the light works again (Stability is the share of
the time it works, so 0.25 means it fails, and sounds, three quarters of the time;
Stability 0 fails all the time). Any other light loops it for as long as it's enabled.
It's loudest within **SoundMinRadius** and silent beyond **SoundMaxRadius** (world units,
like Radius), at **SoundVolume**, and at **SoundPitch**: with **SoundPitchMax** set, each
start (each failure, on a Flicker) picks a pitch from SoundPitch to SoundPitchMax, the
same on every PC, and the whole ambient (in sound, loops, details, out sound) keeps it
until it stops. Build places it in the level as an ordinary Sound object; Arklite makes a
flickering light's follow the failures and applies the pitch (without Arklite it loops
all the time at its own pitch, and a `rec_<name>` recording needs Arklite anyway). The
realtime preview plays it the same way.

## Groups

Groups and linked groups work as in TrenchBroom: an edit inside one linked copy is made
in all of them, and the views outline the other copies an edit will change. Cutting a
face in a linked copy keeps the cut in that copy: its group leaves the link set (undo
links it again).

Double-click a group to open it. While it's open, everything outside it is locked and
drawn in TrenchBroom's locked look: faces bluer, objects' boxes in blue, models tinted
blue and no direction arrows. Double-click anything outside it (or empty space) to close
it.

### Spinning groups

To make geometry turn in the game, select its group on the **Map** tab and type the
seconds per turn into **Spin** on the group's Properties page (negative turns the other
way, empty stops it). It turns around the vertical axis through the group's center, and a
group inside a spinning group turns with it.

Oni only moves physics objects, so Build takes those faces out of the environment and
writes them as one looping object, and adds `obj_create` to the level's `main()`. In the
game the group has no collision, so characters fall through it (Oni only finds floors in
the environment), keeps no baked lighting and gives AI no floor. Catwalk's views show it
still. Levels made in Catwalk only.

Particle objects in the group turn with it, around the center of its faces and particles
together, and a group can hold particles alone. Only the object's own particle moves:
what it already emitted stays behind, and new emissions leave from the new place and
direction. A particle class that moves its own placed particle stops moving, and decals
stay where they are. Build writes `spinparticles.bin` and Arklite does the turning, so
this needs Arklite. Realtime preview shows the particles turning, while the geometry
stays still.

## Controls (TrenchBroom defaults)

As in TrenchBroom, a left press is a click until the mouse moves, then a drag. With
no tool active:

| | |
|---|---|
| Click | Select a piece or object (empty space: select nothing) |
| Ctrl+click | Add to / remove from the selection |
| Double-click | Everything in that layer (Ctrl: add) |
| Shift+click, Ctrl+Shift+click | Select a face, add/remove a face |
| Shift+double-click, Shift+Alt+double-click | All faces of a piece, connected coplanar faces (Shift+Alt with one face selected: see below) |
| Alt+click, Alt+drag, Alt+double-click | With one face selected: copy its texture, flags, tint and alignment to the clicked face, to every face the mouse passes over while the button is held, or to the whole piece (Alt+Ctrl: texture only; Alt+Shift: the alignment wraps around corners, and a drag turns it along curved strips) |
| Drag the selection | Move (Alt: vertically in 3D, Shift: lock to one axis, Ctrl: duplicate first) |
| Ctrl+drag | Paint select (Ctrl+Shift, with no face selected: faces; started on a decal, only decals join) |
| Shift+drag with faces selected | Paint more faces into the selection |
| Ctrl+Shift+drag with faces selected | Cut them in two with a line parallel to the edge nearest the mouse, through every selected face the line crosses; dragged out past the edge instead, it adds a new face on the same plane, its texture running on, and so does every other selected face's open edge at the same distance. The piece stops being a brush: its faces stay separate, but CSG and removing corners no longer work on it. With Multisurface snapping on (tool bar, Edit menu), the line snaps to another selected face's parallel edge when it comes within 10 pixels of it, shown in cyan |
| Drag with nothing selected | Draw a brush in the chosen shape. 2D: its depth comes from the last selection (just inside the view's slice when that would hide all of it). 3D: on the surface under the mouse, one grid step high; Alt changes the height, Shift makes it square, Shift+Alt a cube. |
| Shift+drag a selected brush's face | Extrude it, along with the other selected brushes' faces on the same plane (Ctrl: split off a new brush, Alt: move the face, Ctrl+Alt: stamp a new brush) |
| Drag a volume's face handle | Resize a sound or trigger volume (a trigger volume turns with its object) |
| Right click | View menu: create objects there, select all of a type, select faces with the same properties, reveal a texture, Separate, hide, isolate |
| Ctrl+wheel (3D) | Select the next thing behind / in front |
| Ctrl+Alt+wheel | Grid size |
| Drag a slice slider knob (right edge of the Top, Front and Side views, any tool) | Slice the view: the top knob hides what's in front of it, the bottom knob what's behind it; what's hidden takes no clicks (Shift: 4× finer; click elsewhere on the slider: the nearer knob comes there; wheel: the nearer knob a grid step) |
| Right-click a slice slider | On a knob: put it back at its end; elsewhere: a menu with Reset (both knobs, as a double-click) |

**Separate** (right-click menu, Edit): selected pieces fall apart into one piece per face;
selected faces leave their piece together as one new piece. Those pieces stop being
brushes.

Tools (press the key again or Esc to leave; Shift+Esc always leaves):

| | |
|---|---|
| B | Brush tool: click faces to place points (on the grid in 2D views), double-click a face for its corners, drag for a rectangle, Shift+drag to stretch the shape; Enter builds the brush |
| V, E, F | Vertex, edge, face tools: click/drag handles (Ctrl toggles), drag empty space to lasso, arrows move them, Delete removes corners. Brushes stay convex. |
| C | Clip: click or drag points (2D anywhere, 3D on faces), drag them to adjust, double-click a face to clip along it; Enter applies, Ctrl+Enter switches the side kept, Delete removes the last point. With faces selected it cuts those faces instead of whole pieces; parts dropped are deleted, and their pieces stop being brushes |
| Spin extrude (tool bar, Tools menu) | Turns the selected faces (Shift+click) around an anchor into a bend made of brushes, one per segment: a rail's end face round its inner corner makes the curve to the next rail. Click or drag to place the anchor (it snaps to a corner within 12 pixels, else onto the face under the mouse or the grid), or type it; arrows nudge it. The tool options row sets the world axis through it (X, Y, Z), the angle (up to 360°), the segments (up to 64) and the rings (up to 32: each face cut into that many strips out from the axis before it turns, so a spun floor gets corners all the way out for its light), shows why it can't be made when it can't, and draws the brushes textured until Enter or Apply makes them. A face turns the way it faces. Each segment's sides look like the face beside the edge they come from (the rail's top and sides), their texture running on around the bend; its ends look like the face. With Group on, several brushes become one group, unless the face's piece is in a group: then they join it. With Inner faces invisible on (the eye button next to Group), the faces nobody can see once it's made get the Invisible flag in the same step: where the segments meet, the faces they turned from and the end of a rail the bend meets. Esc removes the anchor, then leaves the tool |
| R | Rotate: drag the ring(s) around the center handle, drag the center to move it, or Apply an angle |
| T | Scale: drag the box's sides, edges or corners (Shift: proportional, Alt: from the center), or Apply a size |
| T (furniture only) | Scale furniture: drag a gizmo handle to scale along the furniture's own axis (Shift: all three axes), or the middle square for all three (right or up grows, left or down shrinks); steps of 0.05 while snapping to the grid. Or Apply factors, or type its Scale in Properties |

Keys:

| | |
|---|---|
| Esc | Cancel the drag in progress, then the tool's points or handles, then the tool, then the selection |
| Ctrl+J / K / Shift+K / L | CSG merge / subtract / hollow (walls one grid step thick) / intersect |
| Ctrl+K on any surface | Subtract also cuts what isn't a brush (the level's own walls and floors, open or concave pieces): faces lose the part inside the selected brushes and keep their texture and lighting. Faces it only touches, such as the floor it stands on, stay whole. Where a cut goes through a wall's two sides, the cut ends get faces with the brush's texture, and no face goes where one already is. The brushes stay selected; objects' faces and room links aren't cut |
| Ctrl+J on faces of one plane | Join the touching ones into one face, as far as the shape stays convex (Oni's limit). Pieces from which a face moved stop being brushes: no CSG or corner removal on them |
| L | Local axes: the move arrows and the 3D rotate rings follow the first selected object's own rotation (grid steps along those axes), and Shift+drag moves a sloped face along its normal; press again for the world's, where Shift+drag moves it along the world axis nearest its normal (a slope straight up or down). Kept between sessions |
| Arrows, PgUp/PgDn | Move the selection one grid step (Ctrl: duplicate and move). With only faces selected, they move and rotate textures (Shift coarse, Ctrl fine). |
| Alt+arrows, Alt+PgUp/PgDn | Yaw, roll, pitch by 90° (by the rotate tool's angle about its center while it is active) |
| Ctrl+D, Ctrl+X/C/V, Ctrl+Alt+V, Del | Duplicate in place, cut/copy, paste under the mouse, paste at the original position, delete |
| Ctrl+C, Ctrl+Shift+V (faces selected) | Copy a face's surface properties, paste them (texture, alignment, flags, script id, tint; not shade) onto the selected faces |
| Ctrl+F, Ctrl+Alt+F | Flip horizontally / vertically (textures, with only faces selected). Over the Map tab, Ctrl+F goes to its search |
| Shift+R | Reset texture alignment |
| Ctrl+B, Ctrl+T, Ctrl+E | Select siblings; select what the selected brushes touch / contain (the brushes are removed) |
| Ctrl+Alt+M | Move objects by a typed offset |
| + −, 1–9, 0, Alt+0 | Grid size, show grid, snap |
| Ctrl+I, Ctrl+Alt+I, Ctrl+Shift+I | Isolate, hide, show all |
| H, Alt+H | Hide the selection, show all |
| Alt+I | Save a screenshot of each shown viewport (File > Save screenshot...), one PNG per view |
| ., Shift+. | Focus on selection (the camera glides to a clear view), reset cameras |
| Space, Ctrl+Space | Switch the view under the mouse, maximize it |
| Z (hold) | Render mode pie: point toward a mode, let go of Z or click. Tap Z to keep it open; 1–9 pick by numpad direction, Esc cancels |
| 3D view | WASD walk (no modifiers, nothing typed into), RMB look, LMB+RMB carry the selection while looking/flying (grid-snapped; Esc puts it back), RMB+WASD/QE fly (wheel: speed), Alt+RMB orbit, MMB pan, wheel forward/back, Shift+wheel zoom (Ctrl+Alt+Z resets) |
| 2D views | RMB/MMB pan, wheel zoom |
| Scripts panel | Ctrl+click or F12 on a name: go to its declaration (on a declaration: list its uses), Shift+F12: list the uses of the name at the cursor, Ctrl+click an object's name: select it, F2: rename, right-click: its menu (refactorings and suggestions), Enter / Tab: take the highlighted suggestion (a function gets its parentheses), Esc: close the suggestions, then hide the box above the cursor |
| Scripts panel, lines | Ctrl+Shift+Up/Down: move the cursors' lines up / down |
| Scripts panel, Find bar | Enter / Shift+Enter: next / previous match, Alt+C: match case, Alt+W: whole word, Esc: close |
| Scripts panel, several cursors | Ctrl+D: add the next occurrence, Alt+click / Alt+drag: add a cursor / a selection, Ctrl+Alt+Up/Down: add one above/below, Ctrl+Shift+D: duplicate the cursors' lines, Ctrl+T: swap the selections' texts, Esc: one cursor |
| Ctrl+Z / Ctrl+Shift+Z | Undo / redo (objects and geometry) |

## How a level goes through Catwalk

| Step | What happens |
|---|---|
| Import | `OniSplit -export` copies the level's instances. Objects become XML. The environment (AKEV) is dumped to XML and turned into `geometry.json`, keeping every face's UVs, baked lighting, flags, script id and object link. |
| Edit | Objects are edited as XML. Geometry is edited in Catwalk's own model. Furniture, doors, consoles, turrets and triggers own their geometry, which moves, duplicates and deletes with them. |
| Build (F7) | Objects are compiled with `OniSplit -create`. If the geometry changed, Catwalk writes it as `.dae` files grouped by flags and script id, plus a level XML; `OniSplit -create:level` rebuilds the environment (collision, octree, AI rooms); Catwalk then puts the object links back into the binary. The game's own textures are left out (Arklite loads them from the player's game). Everything is packed into `AE/GameDataFolder/CustomLevels/<project>/`. |
| Build, empty level | `OniSplit -create:level` makes the whole level from `geometry.json`: environment, ONLV and the textures used. AI rooms are generated, one per walkable floor face. Objects are compiled as above. It is packed as `level50_Final.dat` (Custom Game mounts it under a free number). |
| Play (F5) | Build, then start the game (Oni.exe through Wine, with `-noswitch -debugfiles`, or your script) with `ARKLITE_AUTOSTART=<project>`, `ARKLITE_SAVEPOINT=<n>`, `ARKLITE_DEBUG_KEYS=1` and, with a spawn point chosen, `ARKLITE_SPAWN=<object id>`. Its output goes to the project's `build/game.log`. |

Starting at a save point uses the map's own saved game for that save point, made
when you reached it while playing the map, or else your saved game from the original
level. Without either, the level still starts at that save point, set up by the map's
script alone (Konoko where the script puts her, with what she has at the beginning);
Arklite's log in `AE/logs/` says which happened. A map's own saves are kept in `AE/saves/<project>.sav`, apart from
the game's, and Custom Game lists them under the map. For a copy of level 1, the
beginning is Chapter 01 (the Warehouse, save point 1); Combat Training has its own
entry, "Start: Combat Training".

To test one spawn point, pick it in the **Spawn** dropdown left of the start point, or
right-click a player placement (a character with the IsPlayer flag) and choose
**Use as Play's spawn point** (choose it again to go back). Play then starts Konoko at
that placement instead of the one Arklite picks at random on a map with two or more.
Only the first spawn of each load goes there: respawns pick as usual, and a save point's
script can still move her.

While a level started with Play runs, played alone, these keys help you get around it:

| Key | What |
|---|---|
| PageDown / PageUp | Konoko goes to the next / previous player placement (in the Spawn dropdown's order), facing its way. The first press goes on from the placement nearest her |
| V | Fly: the movement keys take her where the camera looks, jump and crouch straight up and down, the walk key slowly. Walls, floors and ceilings stop her |
| Shift+V | Fly through everything |
| The same key again | She lands: she falls from where she is, unhurt. V and Shift+V switch between the two |

A line at the top of the screen shows the mode, and the placement she went to. A movement
key you hold as she starts flying waits until you let it go.

## Logs and crash reports

Catwalk keeps its logs in `~/.local/state/catwalk/logs` (Help > Open logs folder):

- `session-<date>-<process>.log`: one for each run, with what the Console showed and
  every edit. A session that ended normally finishes with `Clean exit`.
- `crash-<date>-<process>.txt`: written when Catwalk crashes, with where it crashed, what
  the editor was doing, your system and graphics card, and the last 200 log lines.

After a crash, the next launch shows it in the Issues panel; click it to find the report.
Your home folder appears as `~`, but project names and object names stay in the file, so
read it first if they're private. The newest 20 of each kind are kept.

## MCP server

Turn it on in **View > Settings > General > MCP Server**. It's off by default and starts
with Catwalk (saving the setting also starts or stops it at once). **Run > MCP server**
shows whether it's active, and Start and End turn it on or off for this run without
changing the setting. If the port is taken or blocked, the Console says so and an Error
appears under Issues; clicking it opens Settings on the port field. The toggle is
`"mcpEnabled"` in `~/.config/catwalk/config.json`, next to `"mcpPort"` (default 47350).

`catwalk --mcp` has no window: it's a bridge between Claude Code and the running editor.
Its `start_catwalk` tool opens Catwalk with the server on (`catwalk --mcp-server
[project]`) for that run, whatever the setting says. Every edit it makes is one undo step,
and what it does is logged in the Console.

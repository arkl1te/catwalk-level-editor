## Catwalk's editor state and the operations every part of the UI shares:
## loading and saving projects, selection, picking, undo/redo (objects and
## geometry together), and keeping object-owned geometry with its object.

import std/[os, strutils, strformat, math, tables, sets, algorithm, times, xmltree, xmlparser, sequtils, json, hashes]
import silky, vmath, bumpy, pixie
import ui, dialogs, menutree, pictures, skyconvert, skyfit
import crashlog
import collada, levelobjects, project, jobs, camera, render, geometry, geomops, objtemplates, tga,
  presets, library, fieldchoices, lighting, files, scriptedit, particlesim, modelimport,
  importedmodels, tbmap, texanim, texfilter, inwardfaces
from classes import ParticlePrefix
from music import setMusicVolume, setProjectAmbients
from std/osproc import Process
import ambients, credits

const
  GridSizes* = [0.125'f32, 0.25, 0.5, 1, 2, 4, 8, 16, 32, 64, 128, 256]
  NoSlices*: array[ViewKind, float32] = [vk3D: Inf.float32, vkTop: Inf.float32,
                                         vkFront: Inf.float32, vkSide: Inf.float32]
  NoFarSlices*: array[ViewKind, float32] = [vk3D: -Inf.float32, vkTop: -Inf.float32,
                                            vkFront: -Inf.float32, vkSide: -Inf.float32]
  GridKeyBase* = 3                  ## GridSizes index that number key 2 selects (grid 1); keys 2–9 = grid 1–128.
  GridHalfIndex* = GridKeyBase - 1  ## Grid 0.5, selected by key 1.
  MinFlySpeed* = 1'f32
  MaxFlySpeed* = 20000'f32
  ViewHeader* = 44'f32              ## Height of a map view's header bar.
  SplitW* = 8'f32                   ## Thickness of the dividers between panes.
  DefaultFlySpeed* = 500'f32       ## Fly speed factor 1 (Settings > Mouse > Fly mode).
  FlyWheelStep* = 1.25'f32         ## Fly speed change per wheel notch while flying.
  StartFlySpeed* = DefaultFlySpeed / (FlyWheelStep * FlyWheelStep * FlyWheelStep * FlyWheelStep *
                   FlyWheelStep * FlyWheelStep * FlyWheelStep)
    ## The fly speed to begin with: factor 0.21 (seven wheel notches below 1).
  WheelMoveShare* = 0.2'f32        ## 3D wheel: share of the distance to what's aimed at, per notch.
  WheelMinStep* = 1'f32            ## 3D wheel: smallest move per notch, so it still gets through.
  MinTexThumb* = 32'f32            ## Texture browser tile sizes Ctrl+wheel zooms between.
  MaxTexThumb* = 256'f32
  DefaultTexThumb* = 56'f32
  MinUvViewH* = 120'f32            ## Heights the Face tab's UV view can be dragged to.
  MaxUvViewH* = 1200'f32
  DefaultUvViewH* = 260'f32
  MaxUvGrid* = 16                  ## Grid lines per texture repeat (TrenchBroom's Grid X/Y range).
  CodeFontSizes* = [9, 10, 11, 12, 13, 14, 16, 18, 20, 22, 24, 28, 32]  ## Scripts editor text sizes Ctrl+wheel steps through.
  DefaultCodeFontSize* = 14
  SpotMarkTime* = 4.0             ## Seconds a spot the views were sent to (App.spotMarks) stays marked.
  PictureLevel* = -1               ## TexCollection.level of a picture file or folder.
  UiLevel* = -2                    ## ... of level 0's menu pictures (UiCollection).
  UiCollection* = "game:ui"
  MaxGeometryUndo = 80

type
  Tool* = enum
    toolSelect = "Select"     ## No modal tool: click selects, drag moves or draws.
    toolBrush = "Brush"       ## Builds a brush from points placed on faces (TrenchBroom's B).
    toolVertex = "Vertex"
    toolEdge = "Edge"
    toolFace = "Face"
    toolClip = "Clip"
    toolSpin = "Spin extrude" ## Turns the selected faces around an anchor into brushes (spinextrude.nim).
    toolArray = "Array"       ## Copies the selection in a row out to an end point (arraySelection).
    toolRotate = "Rotate"
    toolScale = "Scale"


  PanelKind* = enum
    pkViewport = "Viewport", pkProperties = "Properties", pkClasses = "Classes", pkMap = "Map", pkFiles = "Files",
    pkEntityBrowser = "Entity Browser", pkTextureBrowser = "Texture Browser",
    pkTextureCollections = "Texture Collections", pkSoundBrowser = "Sound Browser",
    pkConsole = "Console", pkIssues = "Issues", pkScripts = "Scripts"

  DockNode* = ref object
    ## The panel layout: a leaf is a stack of tabbed panels (tabs non-empty),
    ## any other node splits its rect between two kids.
    tabs*: seq[PanelKind]
    active*: int
    row*: bool                      ## Split: kids side by side (else stacked).
    frac*: float32                  ## Split: the first kid's share.
    kids*: seq[DockNode]
    r*: Rect                        ## This frame's rect (layoutDock).
    divider*: Rect                  ## Split: the bar between the kids.

  DockZone* = enum dzNone, dzTabs, dzLeft, dzRight, dzTop, dzBottom
  PaneLayout* = enum pl1 = "One pane", pl2 = "Two panes", pl3 = "Three panes", pl4 = "Four panes"

  ViewPane* = object
    cam*: Camera
    last3D*: Camera                 ## The 3D camera this pane had before Space cycled it to 2D.
    rect*: Rect

  ShapeKind* = enum
    shCuboid = "Cuboid", shCylinder = "Cylinder", shCone = "Cone", shStairs = "Stairs"

  DragKind* = enum
    dkNone, dkMove, dkBox, dkLook, dkOrbit, dkPan, dkDraw, dkHandles, dkExtrude, dkRotate,
    dkScale, dkClipPoint, dkPaint, dkPaintFaces, dkSlide, dkSplit, dkStamp, dkRotateCenter,
    dkClipNew, dkAssembleRect, dkAssembleDup, dkPlace, dkPaintTexture, dkGizmo, dkBoxFace, dkSelRect, dkCut, dkIgnore,
    dkScaleObj, dkSpinAnchor, dkArrayEnd

  Press* = object
    ## A left button press in a map view: a click until it moves 2 pixels,
    ## then a drag (TrenchBroom's rule).
    active*: bool
    dragging*: bool
    view*: int
    pos*: Vec2
    time*: float

  PreviewPart* = enum
    ## What Realtime preview plays (right click its button to choose).
    ppLights = "Animated lighting", ppSounds = "Sound objects", ppMusic = "Level music",
    ppParticles = "Particles", ppFog = "Fog"
  EditorOnlyPart* = enum
    ## What the Editor-only button shows (right click it to choose): things
    ## the game never draws.
    eoInvisible = "Invisible faces", eoNotes = "Notes"

  ClassXmlDraft* = object
    text*, base*, error*: string       ## What's typed, the class it started from, why Apply refused it.

  CtxMenu* = object
    pos*: Vec2
    view*: int
    point*: Vec3                       ## World point under the right click.
    obj*: LevelObject                  ## Object under it, if any.
    face*: int                         ## Geometry face under it, or -1.
    groupHit*: int32                   ## Group of the nearest unselected thing under it (0 = none).
    file*: string                      ## Opened in the Files tab: the path under it (else "").
    realtime*: bool                    ## Opened on a view's Realtime preview button.
    gizmos*: bool                      ## Opened on a view's Gizmos button.
    editorOnly*: bool                  ## Opened on a view's Editor-only button.
    photo*: bool                       ## Opened on a 3D view's Take Photo button.
    bake*: bool                        ## Opened on a view's Bake Light button.
    slice*: bool                       ## Opened on a view's slice slider, off its knobs.
    panes*: bool                       ## Opened on a view's pane layouts button.
    classAdd*: string                  ## Opened on a class's + button: "+" for an event, else the event an action goes in.
    classParentsOf*: string            ## Opened on a breadcrumb: the class whose other parents it lists.
    ambient*: string                   ## Opened on a sound list's ambient: duplicating or editing it.
    ambientPick*: proc(v: string)      ## ...and that list's field, which a duplicate's name goes in.
    texture*: string                   ## Opened on a Texture Browser tile: its texture.
    importedModel*: string             ## Opened on an entity browser tile of an imported model: its folder.
    sound*: string                     ## Opened on a Sound Browser row: its sound.
    soundGroup*: int                   ## ...and which of its lists it's in (SoundGroup).
    dockLeaf*: DockNode                ## Opened on a panel stack's tab bar: that stack.
    scripts*: bool                     ## Opened on the Scripts panel's text.
    mapMenu*: bool                     ## Opened on the Map tab's list:
    mapColl*: int32                    ## ...on this collection's row (0: another row),
    mapHome*: int32                    ## ...or on a row in this collection.
    mapFold*: bool                     ## ...on a row that folds (a layer, collection or group):
    mapObjs*: seq[LevelObject]         ## ...what it holds, for Select All and Deselect All.
    mapPieces*: seq[int32]
    mapGroup*: int32                   ## ...the group's id, on a group's row.

  DragPiece* = object
    ## Extrude-type drags: one piece with faces on the dragged face's plane.
    piece*: int32
    planes*: seq[Plane]                ## Brush: its planes at the start, else empty.
    planeIndex*: int                   ## Brush: the plane being moved.
    maps*: seq[UVMap]
    faces*: seq[(seq[Vec3], FaceAttr)] ## Corners and look of each face on the plane.

  ClipPoint* = object
    pos*: Vec3
    help*: seq[Vec3]   ## Axes it was placed along (TrenchBroom's help vectors): pick
                       ## the plane's third point when there are only two.

  TexHold* = seq[tuple[face: int, frame: TexFrame, uvs: seq[Vec2]]]
    ## UV lock off: moved faces' texture mappings from before the move (holdTextures).

  Drag* = object
    kind*: DragKind
    view*: int
    startMouse*: Vec2
    startWorld*: Vec3
    lastDelta*: Vec3
    built*: bool                       ## Extrude / slide / split / stamp / cut: geometry rebuilt yet...
    builtMove*: Vec3                   ## ...for this move (it starts over from geoBefore, so unbaked).
    planeNormal*: Vec3                 ## Extrude / split / stamp across a plane: its normal.
    extrudeLine*: bool                 ## Extrude / slide / split / stamp: the distance is the point
                                       ## on startWorld + axis*s nearest the mouse ray (TrenchBroom).
    vertical*: bool
    moved*: bool
    anchorWasSet*: bool                ## Spin anchor or array end drag: one was there before (Esc puts it back).
    objs*: seq[LevelObject]
    startPose*: seq[(Vec3, Vec3)]
    startScales*: seq[Vec3]            ## Furniture scale gizmo: each of objs' scale at the start.
    objBefore*: seq[string]
    geoBefore*: Geometry
    startPoints*: Table[int32, Vec3]   ## Moving geometry: original positions.
    pivot*: Vec3
    orbitDist*: float32
    clipIndex*: int
    clipBefore*: seq[ClipPoint]        ## Clip point drags: the points at the start, to cancel.
    handleOffset*: Vec3                ## Clip point drags in 2D: press point minus the point.
    extent*: (Vec3, Vec3)              ## Scale: original selection bounds.
    scaleAxes*: Vec3                   ## Scale: which bounds sides move (-1, 0, +1 per axis).
    startTime*: float
    axis*: Vec3                        ## Rotate: axis; extrude: the direction the face moves (its
                                       ## normal, or with local axes off the world axis nearest it);
                                       ## gizmo: arrow axis.
    faceNormal*: Vec3                  ## Extrude / slide / split / stamp: the dragged face's normal.
    along*: float32                    ## Gizmo: where the press was along the arrow's line.
    onPlane*: bool                     ## Gizmo: a square was grabbed; axis is its plane's normal.
    axisIdx*: int                      ## Gizmo / rotate ring: which of frame's axes is dragged.
    frame*: array[3, Vec3]             ## Gizmo: its axes at the press (world or the object's own).
    face*: int                         ## Extrude / slide: the dragged face; box face: 0..5 (boxHandles).
    boxStart*: seq[(Vec3, Vec3)]       ## Box faces: each of objs' volumeRange at the start.
    boxBase*: seq[Vec3]                ## Box faces: each of objs' position at the start.
    free*: bool                        ## Box faces: some move along another axis than the grabbed
                                       ## one, so the drag moves freely (like the vertex tool's).
    rectMode*: int                     ## Rectangle select: 0 nothing touched yet, 1 sound face
                                       ## handles, 2 entities (whichever it touched first).
    piece*: int32
    planes*: seq[Plane]                ## Extrude / split: the brush's planes at the start.
    planeIndex*: int
    maps*: seq[UVMap]
    selBefore*: (seq[LevelObject], HashSet[int32], HashSet[int])  ## Paint select: to cancel.
    faceBefore*: (int, FaceAttr)    ## Paint select: lastFace and faceTemplate, to cancel.
    handlesBefore*: HashSet[string]
    dup*: bool                         ## Ctrl+drag: the move follows a duplicate.
    alignArmed*: bool                  ## Move: Ctrl wasn't held since the drag began (else it duplicated).
    alignOk*: bool                     ## Move: alignBox holds the moved selection's bounds.
    alignBox*: (Vec3, Vec3)            ## Move: the bounds at the start; Ctrl pressed mid-drag puts them on the grid.
    carry*: bool                       ## Look drag with both buttons: the selection rides
                                       ## along with the camera (a move, startWorld = its center).
    carryLocal*: Vec3                  ## Carry: the center in the camera's frame (right, up, forward).
    xform*: Affine                     ## Move / rotate / scale: what the drag did so far
                                       ## (groups moved whole take it at the end).
    texHold*: TexHold                  ## Move / rotate / scale with UV lock off.
    placed*: LevelObject               ## Entity browser drag: the new object.
    preset*: Preset                    ## Entity browser drag: what it places.
    placeRef*: (Vec3, Vec3)            ## ...in a 2D view, on this box's far side: the latest
                                       ## selection's bounds when the drag began (taken then: the
                                       ## new object is the selection while it's dragged).
    paintDecals*: bool                 ## Paint selection that started on a decal: only decals join.
    placeTurn*: float32                ## ...a decal's turn about its normal (degrees), set with Alt.
    placeHeld*: bool                   ## ...Alt is down: the decal stays at placeAt and turns.
    placeAt*, placeHit*, placeN*, placeUp*: Vec3  ## ...where it stays, the surface point under
                                       ## it, the surface's normal, and its unturned up.
    corners*: seq[Vec3]                ## Brush tool: polygon being stretched.
    angle*: float32
    painted*: HashSet[int]             ## Alt+drag: faces given the texture so far.
    paintShifts*: seq[(int, Vec3)]     ## Alt+drag: each painted face and how far its
                                       ## alignment moved (copyShift).
    wrap*: bool                        ## Alt+Shift+drag: alignment folds around edges.
    wrapChain*: seq[(int, UVMap, Vec3)] ## Alt+Shift+drag: the source and each face painted since,
                                       ## its alignment and the way the strip runs through it
                                       ## (stripThrough, in its plane; zero when not known).
    lastMouse*: Vec2
    extrudes*: seq[DragPiece]          ## Extrude / slide / split / stamp: every piece moved.
    cutEdge*: (Vec3, Vec3)             ## Cut: the edge the cut leaves from (axis points away from it).
    cutEdges*: seq[(int, Vec3, Vec3)]  ## Cut: selected faces' open edges extending with it, it first.
    cutLines*: seq[(Vec3, Vec3)]       ## Cut: where it crosses the selected faces now.
    cutOutward*: bool                  ## Cut: dragged out past the edge, so it extends the surface.
    cutSnaps*: seq[(float32, Vec3, Vec3)] ## Cut: selected faces' edges parallel to it (distance along
                                       ## the axis, edge), for multisurface snapping.
    cutSnapped*: seq[(Vec3, Vec3)]     ## Cut: the edges it snapped to now.
    snapLines*: seq[(Vec3, Vec3)]      ## Extrude / slide / split / stamp: (point, unit direction)
                                       ## each dragged corner travels, snapped onto grid planes.

  Affine* = object
    ## An affine map: images of the X, Y and Z axes, then the translation.
    m*: array[3, Vec3]
    t*: Vec3

  LinkSig* = (Hash, Hash, Affine)    ## A linked group's objects, geometry and xform (linkedSig).

  Group* = object
    ## TrenchBroom's group: objects and pieces selected, moved and edited as
    ## one until opened (double-click). Groups nest. Groups sharing a link are
    ## linked duplicates: an edit inside one is copied into the others, each
    ## placed by its own xform.
    id*: int32
    name*: string
    parent*: int32                     ## Enclosing group, 0 = none.
    link*: string                      ## Link set; unique unless linked.
    xform*: Affine                     ## Where the group was moved, rotated or flipped to
                                       ## (the link set's contents map through it).
    spin*: float32                     ## Seconds per turn around its center's vertical
                                       ## axis in the game, negative = the other way; 0 = fixed.
    objs*: seq[LevelObject]            ## Member objects (pieces carry their group).

  CmdKind* = enum
    ckEdit, ckAdd, ckRemove, ckGeometry
    ckSelect                    ## Selection only: not a change to the level (TrenchBroom's SelectionCommand).
    ckVisibility                ## Hidden objects, pieces and layers, locked layers (TrenchBroom's
                                ## SetVisibilityCommand / SetLockStateCommand): not a modification.
    ckProject                   ## The Level page's settings. project.json is written as they change,
                                ## so they never leave unsaved changes.

  ProjSettings* = object
    ## What the Level page edits.
    title*, sky*, music*: string
    musicVolume*: float
    autoBake*: bool
    ambient*: array[3, int]
    softShadows*: float
    bounces*: int
    bounceStrength*: float
    bounceTint*, autoBounce*, fitLight*: bool
    skyGrade*: SkyGrade
    fog*: Fog
    texFilters*: Table[string, TexFilter]

  MapColl* = object
    ## A Map panel collection (Blender's): a named folder for objects and
    ## pieces of any type, for sorting them. Collections nest; their order in
    ## App.colls is the panel's. Members carry theirs (LevelObject.coll, Piece.coll).
    id*: int32
    name*: string
    parent*: int32                     ## Enclosing collection, 0 = none.

  VisState* = object
    ## What is hidden or locked, and the Map panel's collections.
    objs*: seq[LevelObject]
    pieces*: HashSet[int32]
    layers*, locked*: HashSet[string]
    lockedObjs*: HashSet[LevelObject]
    shownObjs*: HashSet[LevelObject]   ## Shown on their own in a hidden layer (LevelObject.shown).
    lockedPieces*: HashSet[int32]
    colls*: seq[MapColl]
    objColl*: Table[LevelObject, int32]
    pieceColl*: Table[int32, int32]

  SelState* = object
    ## What is selected: objects, geometry pieces and faces, and the face clicked last.
    objs*: seq[LevelObject]
    pieces*: HashSet[int32]
    faces*: HashSet[int]
    lastFace*: int

  PropsLockKind* = enum
    plNone,                            ## Not locked: Properties shows the selection.
    plObjects,                         ## These objects.
    plGroup,                           ## A group picked in the Map tab.
    plLevel                            ## The level (nothing was selected).

  PropsLock* = object
    ## Properties' lock (the lock on its tab): what it keeps showing, whatever
    ## gets selected.
    kind*: PropsLockKind
    objs*: seq[LevelObject]
    group*: int32

  LiveTexture* = object
    ## A texture under live editing: its file's last seen state.
    file*: string
    stamp*: (Time, int64)        ## Modification time and size last read.
    changedAt*: float            ## When a new stamp was first seen (0 = none waiting).

  TexCollection* = object
    ## Textures the Texture Browser can list: a game level's ("game:<n>", the
    ## level's own among them), level 0's menu pictures ("game:ui"), a picture
    ## file or folder's ("path:..."), or the ones imported into the project
    ## ("custom", with any of the project's own no collection has). A game
    ## level's stay in their collection when used; a picture's are copied into
    ## the project (the game doesn't have them).
    id*, name*: string
    level*: int                  ## Game level; 0 for the project's own, PictureLevel, UiLevel.
    source*: string              ## The picture file or folder (level -1).
    dir*: string
    ready*: bool                 ## Its textures are there (a game level's are extracted first).
    textures*: seq[string]

  CamAnim* = object
    ## The cameras gliding to a new place (animateCameras). Moving one by hand
    ## leaves it where it is.
    on*: bool
    start*: float
    target*: Vec3                ## The point they turn around.
    fromCam*, toCam*, shown*: array[4, Camera]
    fromFocus*, toFocus*, shownFocus*: Vec3
    fromZoom*, toZoom*, shownZoom*: float32

  Cmd* = object
    label*: string
    kind*: CmdKind
    objs*: seq[LevelObject]
    before*, after*: seq[string]
    indices*: seq[int]
    geoBefore*, geoAfter*: Geometry
    hasSel*: bool               ## Undo and redo put back selBefore / selAfter.
    selBefore*, selAfter*: SelState
    hasGroups*: bool            ## Undo and redo put back grpBefore / grpAfter.
    grpBefore*, grpAfter*: seq[Group]
    extra*: seq[Cmd]            ## Linked groups brought in line with this edit (done after it).
    projBefore*, projAfter*: ProjSettings   ## ckProject.
    visBefore*, visAfter*: VisState         ## ckVisibility.
    merge*: string              ## Widget whose further changes amend this step (see editProject).

  TriangleCount* = object
    ## A model's triangles and size for Import Models' list of files.
    stamp*: string              ## Its size and time when counted: a change counts it again.
    count*: int
    size*: Vec3                 ## Its bounds in Oni units.
    error*: string              ## Why it couldn't be read ("" = counted).

  LogLine* = object
    text*: string
    error*: bool                ## Red: something failed or can't be done.
    warning*: bool              ## Yellow: it was done, but look at this.
    time*: float

  Issue* = object
    severity*: Severity
    text*: string
    time*: float                    ## When it was first found.
    obj*: LevelObject
    face*: int
    corner*: int = -1               ## Corner of face to put under the vertex tool.
    mcpPort*: bool                  ## The MCP server's port: clicking opens it in Settings.
    report*: string                 ## A crash report: clicking shows it in its folder.

  FieldDrop* = object
    ## The Entity tab's list under the focused field: what the game accepts there.
    id*: string                     ## Field it belongs to ("" = none).
    live*: bool                     ## The field asked for it this frame.
    items*: seq[Choice]
    base*: string                   ## Field text when it opened: unchanged = no filter.
    filter*: string                 ## Text the visible rows were filtered by.
    visible*: seq[int]              ## Indices into items.
    hi*: int                        ## Highlighted visible row (-1 = none).
    scroll*: int                    ## First visible row shown.
    width*: float32                 ## Widest value and note.
    anchor*: Rect                   ## The field.
    left*: float32                  ## How far left the list may grow (the field row's start).
    right*: float32                 ## How far right it may grow (the panel's edge; 0: the field's).
    pick*: proc(v: string)          ## Commits a picked value.
    sound*: LevelObject             ## A Sound object's Class: rows get a preview button.
    soundField*: bool               ## A class's sound: the same, played at full volume.
    impulse*: bool                  ## That sound is an impulse.
    ambients*: bool                 ## It lists ambients: a row's right click can duplicate one.
    command*: proc()                ## Runs its command row (Import sound...).

  AmbientEdit* = ref object
    ## The ambient sound editor (Duplicate as new ambient, Edit ambient or File > Ambient
    ## sounds).
    amb*: CustomAmbient
    original*: string               ## The project's ambient being edited ("" = a new one).
    track*: AmbTrack                ## The track whose sounds show.
    addText*: string                ## The Add sound field.
    error*: string
    scroll*: float32
    pick*: proc(v: string)          ## The field it was opened from: gets a new ambient's name on Save.
    confirmDelete*: bool

  PieMenu* = object
    ## The render-mode pie (hold Z), after Blender's pie menus (pie.nim).
    open*: bool
    center*: Vec2                   ## Where it's drawn: the press point, moved to fit the window.
    init*: Vec2                     ## The press point.
    openedAt*: float                ## epochTime when it opened (spawn animation, tap timeout).
    clickStyle*: bool               ## Z was tapped: it stays open until a click.
    dragStyle*: bool                ## The mouse moved since it opened: releasing Z confirms.
    keyLock*: bool                  ## Closed with Z still down: it can't open again until Z comes up.
    hover*: int                     ## Item under the cursor's direction, -1 = none (in the center).

  NewKind* = enum           ## What the welcome screen's Create makes.
    nkScratch, nkCopy, nkPreview

  Load* = ref object
    ## A cache made in the background, one at a time, while the user works
    ## (they wait while a job the user started runs): the entity library,
    ## level 0's skies, particles, sounds and classes.
    key*: string                    ## "library", "sky", "particles", "sounds", "classes", "levels".
    title*: string
    make*: proc(): Job              ## When its turn comes; nil: nothing to do any more.
    done*: seq[proc()]              ## Run when it's made.
    job*: Job                       ## nil until it starts.

  UvTool* = enum
    ## What a drag in the Face tab's UV view does (TrenchBroom's Uv*Tool).
    utNone, utOffset, utOrigin, utScale, utRotate, utShear, utEdge, utPan, utResize

  UvDrag* = object
    kind*: UvTool
    face*: int
    geo*: Geometry
    version*: int                   ## geo.version after its last change (another edit cancels it).
    before*: Geometry               ## For the undo step.
    uvs*: seq[Vec2]                 ## The face's UVs when it began.
    map*: UvAffine                  ## Their mapping then.
    mouse*: Vec2                    ## Where it began (UI units).
    axes*: array[2, bool]           ## The axes it works on (origin, scale and shear handles).
    lines*: array[2, float]         ## Scale and shear: the grabbed grid lines' U and V.
    origin*: Vec2                   ## The origin handle then (face coordinates).
    center*: Vec2                   ## Pan: the camera then.
    height*: float32                ## Resize: the view's height then.
    grab*: seq[int]                 ## Edge: the face outline's edges it moves (two from a corner)...
    corner*: int                    ## ...the corner grabbed, or -1...
    outA*: array[4, float]          ## ...and the outline drawn over the still texture:
    outB*: array[2, float]          ## p' = outA·p + outB (face coordinates).
    changed*: bool

  UvView* = object
    ## The Face tab's UV view (TrenchBroom's UvView and UvViewHelper): one
    ## face seen from the front, its texture spread over the whole view.
    geo*: Geometry                  ## With face: what it shows; the camera and origin
    face*: int                      ## reset when either changes.
    fitted*: bool                   ## zoom was worked out for a view of real size.
    center*: Vec2                   ## Camera: the face coordinates at the view's middle,
    zoom*, fitZoom*: float32        ## UI units per world unit, and the one framing the face.
    origin*: Vec2                   ## The origin handle (face coordinates): scale and rotate pivot.
    grid*: array[2, int]            ## Grid lines per texture repeat along U and V (Grid X, Y).
    height*: float32                ## Of the view (the strip under it resizes it).
    drag*: UvDrag
    lastFrame*: int                 ## App.frameNo it was last drawn in.
    originSet*: bool                ## origin was placed on the face shown.
    normal*: Vec3                   ## That face's normal when the camera framed it.

  App* = ref object
    window*: Window
    sk*: Silky
    ui*: Ui
    rend*: Renderer
    cfg*: Config
    proj*: Project
    files*: seq[ObjectFile]
    objects*: seq[LevelObject]
    geo*: Geometry
    geoSavedVersion*: int
    textures*: seq[string]          ## Texture names available (from env/images).
    thumbsLoaded*: bool
    texSizes*: Table[string, (int, int)]  ## Texture name -> width, height (filled with the thumbnails).
    texAlpha*: Table[string, bool]  ## Texture name -> has see-through pixels (filled with the thumbnails).
    texAnimated*: Table[string, TexAnim]  ## Texture name -> its animation, for the animated ones (refreshCollections).
    liveTextures*: Table[string, LiveTexture]  ## Texture Browser's Live editing: textures whose
                                    ## file is watched and read again on change. Never saved:
                                    ## closing Catwalk (or the project) turns them all off.
    liveCheck*: float               ## When the live textures' files were last looked at.
    texOriginPending*: tuple[name: string, live: bool]  ## A texture whose picture the open
                                    ## file dialog asks for, and whether for Live editing.
    densities*: Table[string, float32]
    views*: array[4, ViewPane]
    layout*: PaneLayout
    maximized*: int
    focus2D*: Vec3                  ## Linked 2D views: shared point and zoom.
    zoom2D*: float32
    slice2D*: array[ViewKind, float32]  ## Each 2D view kind's slice (the slider at its right
                                    ## edge, its top knob): the depth (camera.depth) past
                                    ## which, toward the viewer, nothing shows or takes
                                    ## clicks; Inf = none. Not kept: a level opens with none.
    sliceFar2D*: array[ViewKind, float32]  ## ...and its far cut (the bottom knob): nothing
                                    ## farther than this depth shows; -Inf = none.
    sliceHot*: int                  ## The view whose slice slider the mouse is over or drags, else -1.
    sliceDrag*: tuple[far: bool, y, lastY: float32]  ## Dragging a slice slider's knob: which
                                    ## one, where it is on the bar as the mouse moved it so
                                    ## far (Shift moves it a quarter as far), the mouse's last height.
    sliceClick*: tuple[time: float, view: int, y: float32]  ## The last press on a slider (a
                                    ## second one there soon after shows everything).
    polyCountRect*: Rect            ## Where the poly count was drawn this frame (empty: not shown).
    loadLinesRect*: Rect            ## Where the loading lines (under the poly count) were drawn this frame.
    flySpeed*: float32              ## 3D fly speed (units/s); wheel changes it while flying.
    winPos*, winSize*: IVec2        ## Window outer corner and content size when not maximized
    winMaximized*: bool             ## (winSize 0 = none saved yet).
    hoverView*: int
    activeView*: int
    tool*: Tool
    gridIndex*: int
    snap*: bool
    uvLock*: bool
    gizmoLocal*: bool               ## Gizmo arrows and rotate rings on the selected object's own axes.
    multiSnap*: bool                ## Multisurface snapping: a cut snaps to the selected faces' parallel edges.
    showGrid*: bool
    opts*: ViewOptions
    layerHidden*: HashSet[string]
    layerLocked*: HashSet[string]
    colls*: seq[MapColl]            ## The Map panel's collections (mapcolls.nim).
    mapExtra*: HashSet[LevelObject] ## Hidden or locked objects selected on the Map panel: the
    mapExtraPieces*: HashSet[int32] ## views can't select them, the panel's eyes and locks act on them.
    collsPicked*: HashSet[int32]    ## Collections selected on the Map panel.
    collRename*: int32              ## The collection being renamed on the Map panel (0 = none).
    selPieces*: HashSet[int32]
    selOrder*: seq[int32]           ## selPieces in the order they were selected (syncSelOrder), for Extrude subtract.
    selFaces*: HashSet[int]         ## Face selection (Shift+click).
    lastFace*: int                  ## Face clicked last; the Face tab shows it.
    selHandles*: HashSet[string]    ## Vertex/edge/face tool handles (by position key).
    selBoxFaces*: seq[tuple[obj: LevelObject, face: int]]  ## Selected volume face handles.
    clipPoints*: seq[ClipPoint]
    clipFace*: seq[Vec3]            ## Clip along a double-clicked face: its corners (else empty).
    clipSide*: Side
    clipAxisLock*: array[3, bool]   ## Clip X/Y/Z toggles: the cut plane's tilt along that world axis flattened.
    clipAtEnd*: bool                ## With Lock tilt: the straightened cut goes through the end edge (the default), else the start edge.
    dock*: DockNode                 ## The panel layout (dock.nim).
    dockPress*: tuple[on: bool, kind: PanelKind, at: Vec2]  ## A press on a panel's tab.
    dockDragging*: bool             ## That tab is being dragged to another place.
    propsLock*: PropsLock           ## Properties' tab lock.
    soundFilter*: string            ## Sound Browser: the search,
    soundScroll*: float32
    soundCursor*: int               ## ...its keyboard cursor (a row),
    soundOpen*: set[SoundGroup]     ## ...the lists unfolded,
    soundUsedOnly*: bool            ## ...only the sounds the level uses,
    soundCurrent*: string           ## ...the sound picked last,
    soundPress*: tuple[on: bool, value: string, group: SoundGroup, at: Vec2]  ## ...a press on a row,
    soundClick*: tuple[value: string, at: float]  ## ...and the last click (a second one soon after plays it).
    soundList*: seq[SoundEntry]     ## Its rows, read again every few seconds (soundListAt).
    soundListAt*: float
    soundUsed*: CountTable[string]  ## Lower-case sound values the level's objects and music use.
    soundUsedStamp*: (int, int, int, string)
    classLock*: bool                ## Classes' tab lock: the class shown stays, whatever gets selected.
    classLockFollow*: LevelObject   ## While it's on: the last object whose class would have opened.
    tabSelSeen*: seq[LevelObject]   ## Selected objects as of the last frame the panels drew.
    viewsArea*: Rect                ## The map views' area this frame (empty: Viewport not shown).
    log*: seq[LogLine]
    logDropped*: int                ## Lines trimmed off the top: a selection counts from the first ever.
    logAnchor*, logCaret*: (int, int)  ## Console selection: (line + logDropped, byte), caret moving.
    logWordStart*, logWord*: (int, int)  ## Double-click: the word's two ends.
    logDrag*: int                   ## The press selecting: its click count, else 0.
    logPressAt*: Vec2               ## Where it started.
    logLink*: (int, int)            ## A face link under that press (face, corner); face -1: none.
    issues*: seq[Issue]
    issuesTime*: float              ## When findIssues last ran (0: never).
    undoStack*, redoStack*: seq[Cmd]
    cleanAt*: int
    selRecorded*: SelState          ## Selection as of the last undo step (recordSelection).
    pushCount*, selSeenPush*: int   ## Commands pushed, and how many recordSelection has seen.
    mergeLive*: string              ## Widget still editing the last ckProject step ("" = none).
    musicUndone*: bool              ## Undo or redo changed the level's track: the preview follows.
    drag*: Drag
    job*: Job                       ## The job the user started (Build, a new project...).
    jobDone*: proc()
    loads*: seq[Load]               ## Caches being made while the user works: the first runs.
    loadsEnded*: seq[tuple[name: string, at: float, failed: bool]]  ## Loads that ended in the last
                                    ## LoadLineGone seconds: their loading line says done, fading.
    soundAutoBuild*: bool           ## Level 0's sounds were extracted (or tried) unasked.
    buildAfterLoad*: int            ## Build (1) or Play (2) pressed while a load it needs ran.
    menuSys*: MenuSystem            ## Menu bar and context menu popups (their own windows).
    menuTree*: MenuNode             ## This frame's menu bar tree.
    menuOpenedAt*: float            ## When the open menus opened, else 0.
    focusLostAt*: float             ## When the window lost focus, else 0.
    animUntil*: float               ## Frames come at the display's rate until then (short animations).
    settingsOpen*: bool
    mcpPortIssue*: string           ## Why the MCP server's port can't be used ("" = it can).
    crashReport*: string            ## Report of a crash in an earlier run, until the next launch.
    settingsPortMark*: bool         ## Settings outlines the port field (the issue was clicked).
    settingsSaved*: bool            ## Saved this frame: the MCP server follows (catwalk.nim).
    setupWin*: Window               ## Setup window (setupwin.nim): where Oni is, asked on the first run.
    setupSk*: Silky
    setupUi*: Ui
    setupAe*, setupGame*: string    ## Its fields.
    setupNote*: string              ## What Auto-detect found, or why Save refused.
    setupNoteBad*: bool
    mcpForced*: bool                ## --mcp-server: the server runs whatever the settings say.
    afterFrame*: seq[proc()]        ## Run once the views are drawn, before the buffers swap.
    pie*: PieMenu                   ## Render-mode pie menu (hold Z over the views).
    realtime*: bool                 ## Realtime preview: Sound objects play, light animations run.
    realtimeStart*: float           ## epochTime when it was turned on (the animations' clock).
    previewParts*: set[PreviewPart] ## What it plays (lights, sounds and particles by default; never empty).
    previewSoundVolume*: float      ## Its Sound objects' and the sound fields' previews' volume (Oni's 0..1; not the level's).
    previewMusicVolume*: float      ## Its level music's volume (Oni's 0..1; not the level's).
    realtimeMusic*: string          ## The level music it started ("" = none).
    particleSim*: ParticleSim       ## Its particles (particlesim.nim), while they're on.
    particleRestart*: bool          ## Start them all over next frame.
    particleClock*: float           ## epochTime of their last step.
    particlePlaying*: HashSet[SourceId]  ## Objects played from the particle panel: they run without Realtime preview.
    particlePlayNext*: seq[SourceId]     ## Play pressed: for updateParticles.
    particleHaltNext*: seq[SourceId]     ## Stop pressed: for updateParticles.
    particleLoop*: bool                  ## The panel's Loop.
    particleScriptTags*: HashSet[string] ## Tags the trigger volumes' scripts start (trgvStartedTags): they get Start.
    previewDormant*: bool                ## Realtime preview's Preview dormant emitters: Particle objects that wait
                                         ## for the game (Not initially created, or a script's event) play too.
    placedEvents*: Table[string, set[PreviewEvent]]  ## Game levels: what the level's scripts send each tag.
    particleAutoBuild*: bool        ## Level 0's particles were extracted for it.
    particleLevelTried*: HashSet[string]  ## "<oni folder>|<texture>": decal textures extracted for the preview.
    particleLevelCheckAt*: float          ## When oni/ was last looked in for missing ones.
    particleWasLive*: bool                ## updateParticles ran the whole Realtime preview last frame.
    particleSimDir*: string               ## The oni folder particleSim was made for.
    particleStaleCheck*: bool             ## Look for decal textures changed in oni/ since extracted.
    dupFlashAt*: float              ## When Ctrl+D last duplicated in place: the selection's lines flash white.
    spotMarks*: seq[Vec3]           ## Places with no object of their own the views were sent to (a level particle a
    spotMarksAt*: float             ## script names): marked in the views for SpotMarkTime seconds from then.
    sceneKey*: string               ## Realtime sound: "" (off), "extracting" (level 0's sounds) or "playing".
    windowTitle*: string            ## What updateWindowTitle last set.
    savePrompt*: proc()             ## Unsaved-changes prompt is up; runs this after Yes or No.
    quitConfirmed*: bool            ## The prompt (or a clean project) allowed the window to close.
    settingsEdit*: Config           ## The settings dialog's copy; the views preview it.
    settingsPage*: int              ## Settings dialog page: 0 General, 1 View, 2 Mouse.
    settingsFly*: float32           ## The dialog's copy of flySpeed.
    newName*: string
    newLevel*: int
    newKind*: NewKind               ## Welcome screen: from scratch, a copy of game level newLevel or a preview of it.
    newTexLevel*: int               ## New empty level: textures from this game level (0 = all, -1 = none).
    newSky*: string                 ## New empty level: sky ("" = none).
    dialog*: Dialog
    pendingSave*: (string, string)  ## (dialog purpose, folder) of a Save As waiting for a job.
    hoverObj*: LevelObject
    fieldText*: Table[string, string]
    fieldObj*: LevelObject
    fieldSel*: seq[LevelObject]     ## Objects the multi-object field table shows.
    currentTexture*: string
    faceTemplate*: FaceAttr         ## The last selected face's look; geometry drawn from scratch takes it.
    texFilter*: string
    texScroll*, entityScroll*, layersScroll*, propsScroll*, logScroll*, faceScroll*,
      issuesScroll*, levelScroll*: float32
    moveBy*: string
    rotateAngle*: float
    scaleBy*: string
    brushHeight*: float             ## Depth of a brush drawn in 2D before anything was selected.
    clipboard*: seq[string]
    clipboardGeo*: Geometry
    faceClip*: FaceAttr               ## Ctrl+C with faces selected: the last one's look, for Ctrl+Shift+V.
    hasFaceClip*: bool
    lastTime*: float
    texFrames*: Table[int, TexFrame] ## Face tab: selected faces' texture mappings,
    texFramesFor*: tuple[geo: Geometry, version: int, faces: seq[int]]  ## valid for this geometry and selection.
    uvView*: UvView                 ## The Face tab's UV view.
    faceUndo*: tuple[label: string, geo: Geometry, version, depth: int, faces: seq[int]]
                                    ## Last live Face tab edit; more of the same merge into its undo step.
    shade*: array[3, float]
    vertShade*: array[3, float]     ## Entity tab: the selected corners' vertex color.
    openDropdown*: string           ## Id of the open dropdown list, if any.
    dropdownHi*: int                ## Its row picked with the keyboard (-1: none).
    ## Keyboard cursors of the lists that are one Tab stop each.
    layersCursor*, entityCursor*, texCursor*, logCursor*, issuesCursor*, projectCursor*,
      levelCursor*: int
    savePointList*: seq[int]        ## Save points the level's scripts handle.
    press*: Press
    rmbPress*: Press                ## Right button: a click opens the context menu.
    lastClick*: tuple[time: float, pos: Vec2, view: int]
    lastSel*: tuple[ok: bool, lo, hi: Vec3]  ## Bounds of the latest selection (new brush depth).
    extrudeHover*: int              ## Face Shift+drag would extrude, or -1.
    extrudeHoverFaces*: seq[int]    ## It and the selection's other faces on its plane.
    cutHover*: seq[(int, Vec3, Vec3)] ## The edges Ctrl+Shift+drag would cut from or extend.
    hoverHandle*: string
    assemblePoints*: seq[Vec3]      ## Brush tool points.
    rotCenter*: Vec3
    rotCenterText*: string
    rotAxis*: int                   ## Rotate tool Apply: 0 X, 1 Y, 2 Z.
    scaleText*: string
    scaleBySize*: bool
    objScaleText*: string           ## Scale tool's factors for furniture (scaleObjects).
    ratioLocks*: HashSet[string]    ## Vector fields whose ratio is locked (panels.nim ratio keys; layout.json).
    toolBarColumns*: int            ## The views' tool bar: buttons a row, 1..3; kept while it's hidden (layout.json).
    toolBarHidden*: bool            ## Its edge dragged all the way left: only its arrow shows (layout.json).
    toolBarButton*: int             ## Its buttons' side, ToolBarMinButton..ToolBarMaxButton (layout.json).
    toolBarDragCols*: int           ## While its edge or corner is dragged: its columns on release (0: hidden),
    toolBarDragButton*: int         ## and its buttons' side.
    toolBarDragStep*: float32       ## Its columns' spacing when that drag began: the mouse picks columns by it.
    toolRowW*: float32              ## The floating tool options row's width, as its controls measured last frame.
    toolHintW*: float32             ## The tool hint row's width under it, as measured last frame (0: no hint).
    floatSpan*: (int, int)          ## The UI vertices of the tool bar and that row: raised over the views' overlays.
    shape*: ShapeKind
    shapeSides*: float
    shapeSteps*: float
    shapeClimb*: int                ## Stairs: which way they go up, viewtools.ClimbNames (0 = longer side).
    shapeAxis*: int                 ## Cylinder: its axis, 0 X, 1 Y (up), 2 Z (TrenchBroom's Axis).
    shapeCircle*: CircleMode        ## Cylinder: edge aligned, vertex aligned or scalable.
    shapePrecision*: int            ## Cylinder, scalable circle: 0..3 for 12, 24, 48, 96 sides.
    shapeHollow*: bool              ## Cylinder: wedges around a hole, shapeThickness thick.
    shapeThickness*: float
    shapeFan*: bool                 ## Cylinder, not hollow: ends as triangle fans around the middle.
    shapeGroup*: bool               ## Shapes of more than one brush become a group (layout.json).
    spinAnchor*: Vec3               ## Spin extrude: the point the faces turn around...
    spinAnchorSet*: bool            ## ...once one is placed (clicked, dragged or typed),
    spinAnchorText*: string         ## ...as its field shows it,
    spinAxis*: int                  ## ...the world axis through it, 0 X, 1 Y (up), 2 Z,
    spinAngle*: float               ## ...how far they turn (degrees, 1..360),
    spinSegments*: float            ## ...in how many brushes,
    spinRings*: float               ## ...each face first cut into this many rings out from the axis,
    spinRise*: float                ## ...each segment raised this much more along the axis (stairs),
    spinCarve*: bool                ## ...or taken out of the brushes it goes into, along its cuts (not saved),
    spinInner*: bool                ## ...the faces nobody sees then made Invisible (layout.json),
    spinHover*: tuple[ok: bool, pos: Vec3, view: int]  ## ...and where a click would put the anchor.
    arrayEnd*: Vec3                 ## Array: where the last copy's base goes (selectionBase)...
    arrayEndSet*: bool              ## ...once one is placed (clicked, dragged or typed),
    arrayEndText*: string           ## ...as its field shows it,
    arrayCopies*: float             ## ...how many copies (the selection not counted),
    arraySnap*: bool                ## ...each copy's offset on the grid (layout.json),
    arraySnapEnds*: bool            ## ...and with it, the start and end bases on grid points (layout.json),
    arrayFixed*: bool               ## ...or each copy arrayCells grid cells past the one before (layout.json),
    arrayCells*: float              ## ...that many (not saved),
    arrayHover*: tuple[ok: bool, pos: Vec3, view: int]  ## ...and where a click would put the end.
    splitX*, splitY*: float32       ## Map view dividers (fractions).
    entityBrowserH*: float32        ## Classes page: the class list's height.
    classListFolded*: bool          ## Classes page: the class list is down to its title.
    classFolded*: HashSet[string]   ## Classes page: folded headings ("c:" or "p:" and the path), for every class.
    propFolds*: Table[string, bool] ## Properties: headings folded (true) or opened by hand; the others as the page has them.
    splitDrag*: string              ## Divider being dragged.
    splitGrab*: float32
    hintScroll*: float32
    hintScrollKey*: string
    expanded*: HashSet[string]      ## Open layers in the Map tab tree.
    treeAnchor*: int                ## Shift+click range start in the layer tree.
    treeAnchorKey*: string          ## ...that row's rowKey, so folds opened or shut keep it.
    ctx*: CtxMenu
    fileCache*: FileCache           ## Files tab: folder listings.
    filesOpen*: HashSet[string]     ## Files tab: expanded folders (relative paths).
    filesSel*: string               ## Files tab: the selected path (relative).
    filesFilter*: string
    filesScroll*: float32
    filesCursor*: int
    frameNo*: int
    texUsedOnly*: bool
    texAlphaOnly*: bool             ## Texture Browser: only textures with see-through pixels.
    texAnimOnly*: bool              ## Texture Browser: only animated textures.
    texThumb*: float32              ## Texture browser tile size (pixels); Ctrl+wheel zooms it.
    codeFontSize*: int              ## Scripts editor text size (one of CodeFontSizes); Ctrl+wheel zooms it.
    scriptSoundAutoplay*: bool      ## Scripts panel: Ctrl+click on a sound plays it at once in the sound player.
    scriptBslPreview*: bool         ## Scripts panel: a .bslx shows the .bsl Build makes of it beside it.
    scriptSoundVolume*: float       ## Scripts panel's sound player volume (Oni's 0..1, as a script's volume argument).
    showObjectNames*: bool
    showPolyCount*: bool            ## View > Poly count: the view's top right corner counts the selection's and the built level's geometry.
    browserPress*: (int, Vec2)      ## Entity browser: preset pressed (-1 = none) and where.
    presets*: seq[Preset]           ## Entity browser: built in, then the library's.
    catalog*: Catalog               ## Entity tab: values each field accepts.
    soundObj*: LevelObject          ## Sound object whose ambient the preview plays.
    soundClass*: string             ## soundObj's Class when its preview started or last followed it.
    drop*: FieldDrop
    soundImportPick*: proc(v: string)   ## The sound field whose Import sound... dialog is open.
    browserOpen*: HashSet[string]   ## Entity browser: expanded groups.
    entityFilter*: string
    mapFilter*: string              ## Map tab search: a part of a row's name, or #id.
    mapFilterSeen*: string          ## mapFilter as of the Map tab's last frame.
    entityPreview*: float           ## Entity browser preview size: 0 = list, up to 1, in steps of 1/8.
    previewStamp: string            ## Library build the loaded previews are from.
    previewTried: HashSet[string]   ## Preview atlas keys loaded or missing.
    previewAutoBuild*: bool         ## The entity library was built for missing previews.
    skyAutoBuild*: bool             ## The sky images were extracted for the 3D view.
    fieldFilter*: string            ## Entity tab: only the fields matching it show.
    classFilter*: string            ## Classes page: only the classes matching it show.
    ctxPending*: bool               ## ctx is set: its menu opens after this frame's menu update.
    classXml*: bool                 ## Classes page: the open class shows as its XML.
    classXmlDrafts*: Table[string, ClassXmlDraft]   ## The XML view's text by class, until applied.
    classFieldFilter*: string       ## Classes page: only the class fields matching it show.
    className*: string              ## Classes page: the class shown ("" = none); a particle class has ParticlePrefix.
    classParticles*: bool           ## Classes page: the Particles side is up.
    classOther*: string             ## The class shown on the other side.
    particleClasses*: seq[string]   ## Classes page: level 0's particle classes.
    particleEditStamp*: (int, int, int)  ## The undo state particleSim's edited classes are from.
    particleEditKey*: string        ## Those classes' XML.
    classFor*: LevelObject          ## The character whose class the page followed last.
    classes*: Table[string, LevelObject]  ## Classes opened since the project was (undo points at them).
    classOrig*: Table[string, string]     ## Level 0's version of each of them (snapshot).
    classOnDisk*: HashSet[string]   ## Classes the project's classes/ changes, read once.
    classOnDiskRead*: bool
    classMarks*: HashSet[string]    ## Edited classes as of classMarkStamp.
    classMarkStamp*: (int, int, int)
    classTrail*: seq[string]        ## Classes page: the open particle class's ancestors, outermost first.
    level0Spawns*: Table[string, seq[string]]  ## What level 0's particle classes spawn (read once).
    soundBadgeCache: Table[string, seq[string]]  ## particleSounds, by class, as of soundBadgeStamp.
    soundBadgeStamp: (int, int, int)
    classParentMap*: Table[string, seq[string]]  ## Every particle class's parents as of classParentStamp.
    classParentStamp*: (int, int, int)
    classText*: Table[string, string]
    classTextFor*: LevelObject
    classAsText*: HashSet[string]   ## Color fields shown as text, to name a variable.
    classScroll*, classListScroll*: float32
    classCursor*: int
    classAutoBuild*: bool           ## Level 0's classes were extracted (or tried) unasked.
    classList*: seq[string]         ## Level 0's class names (from the class cache).
    bakeKey*: string                ## Lights, ambient and geometry version as of the last bake...
    bounceKey*: string              ## ...and of the last one with the bounced light (Indirect light
                                    ## automatically off: automatic bakes leave it out).
    texturesChanged*: int           ## Counts textures read again from disk: their colors bounce.
    albedos*: Table[string, (Time, int64, Vec3)]  ## Texture file -> its stamp and average color.
    bakeAt*, bakeTook*: float       ## When the last automatic bake ran, and how long it took.
    groups*: seq[Group]
    groupsRecorded*: seq[Group]     ## Groups as of the last undo step.
    openGroups*: seq[int32]         ## Opened groups, outermost first (TrenchBroom's current group).
    openSet*: HashSet[int32]        ## The innermost open group and the groups inside it.
    linkSigs*: Table[int32, LinkSig] ## Linked groups as of the last sync.
    namePrompt*: proc(name: string) ## Group name prompt is up; runs this after OK.
    namePromptTitle*, namePromptText*: string
    namePromptBack*: string           ## Focus id the prompt gives the keyboard back to when it closes.
    skyImportDir*: string           ## The sky folder popup is up for this folder ("" = closed).
    skyImportFiles*: seq[string]    ## Its pictures.
    skyImportSides*: seq[int]       ## Index into SkySides per picture, -1 = not used.
    skyImportTurns*: seq[int]       ## Quarter turns clockwise per picture, -1 = from the edges.
    skyImportFit*: SkyFit           ## Their edges, nil when one couldn't be read.
    skyImportScroll*: float32
    skyConvertOpen*: bool           ## Run > Add-Ons > Skybox Converter is up.
    aeMapOpen*: bool                ## File > Import map from AE is up.
    modelImportOpen*: bool          ## File > Import > Models is up.
    modelImportAs*: int             ## Its Import as: 0 furniture, 1 level geometry, 2 files only
                                    ## (the add-ons' results only saved).
    modelImportFile*: string        ## Its model files (panels.fileListText).
    modelImportCreditOn*: bool      ## Its Credits toggle...
    modelImportCredit*: string      ## ...and text.
    modelImportError*: string
    modelImportAsk*: bool           ## modelImportError is the "again to replace" note (yellow).
    modelImportListScroll*: float32 ## Its list of model files.
    modelImportOut*: string         ## Where the add-ons write their results (panels.modelOutKind).
    modelImportOutTyped*: bool      ## The output was typed or picked: it no longer follows the files...
    modelImportOutKind*: int        ## ...for this panels.modelOutKind.
    splitOn*: bool                  ## Its Splitter add-on...
    splitLoose*: bool               ## ...pieces are loose parts, not the file's objects...
    splitCenter*: bool              ## ...origin at the middle, not the bottom center.
    lowPolyOn*: bool                ## Its High-to-Low Poly add-on...
    lowPolyKeep*: float             ## ...percent of the triangles kept.
    resizeOn*: bool                 ## Its Resizer add-on...
    resizeBy*: int                  ## ...resizemodel.ResizeBy: percent, height, width or depth...
    resizePercent*: float           ## ...percent of its size...
    resizeSize*: float              ## ...or height, width or depth in Oni units.
    tbMapOpen*: bool                ## File > Import > TrenchBroom map is up.
    tbMapFile*: string              ## Its .map file...
    tbMapScale*: float              ## ...Oni units per TrenchBroom unit (0 = not set yet)...
    tbMapTextures*: string          ## ...and a folder to look for its textures in first ("" = none).
    tbMapError*: string
    triangleCounts*: Table[string, TriangleCount]  ## Source models' triangles, by path.
    triangleCounting*: Process      ## The catwalk --count-triangles counting them, nil = none.
    triangleCountFiles*: seq[(string, string)]     ## ...its (file, stamp) pairs...
    triangleCountResult*: string    ## ...and the file it writes them to.
    rescaleOpen*: bool              ## Run > Add-Ons > Level Rescale is up.
    rescaleBy*: int                 ## 0: a factor (rescaleFactor), 1: a TrenchBroom map scale
                                    ## (rescaleFrom to rescaleTo).
    rescaleFactor*: float           ## Times the level's size.
    rescaleFrom*: float             ## Oni units per TrenchBroom unit the level is at now...
    rescaleTo*: float               ## ...and the one it gets.
    rescaleFromMap*: string         ## The map rescaleFrom was taken from ("" = typed).
    rescaleAnchor*: int             ## 0: the world origin, 1: a corner of the visible geometry's
                                    ## box, 2: the one selected object.
    rescaleCorner*: array[3, bool]  ## The corner: the high side of X, Y and Z.
    rescaleError*: string
    joinOpen*: bool                 ## Edit > Join... is up: which join, Enter to confirm.
    joinMode*: int                  ## 0: the default join (ends meet halfway), 1: bridge loop.
    inwardOpen*: bool               ## Run > Add-Ons > Inward Faces is up.
    inwardTarget*: int              ## 0: the whole level, 1: the selection.
    inwardAction*: int              ## 0: the Invisible flag, 1: remove (InwardAction; shared with
                                    ## the imports' Inward Faces).
    inwardError*: string
    tbMapInward*: bool              ## File > Import > TrenchBroom map runs Inward Faces on the map.
    modelInwardOn*: bool            ## Import Models' Inward Faces add-on.
    inwardDone*: int                ## How many faces the last import's Inward Faces changed...
    inwardLeft*: int                ## ...and left alone for their linked copies.
    roomsKey*: string               ## The AI rooms' transform the views show (refreshRooms).
    pendingModelSteps*: seq[proc()]  ## Import Models' next add-on or the import, once the current job ends.
    creditsSeen*: (int, string)     ## objEpoch and project dir syncCredits last looked at.
    aeMapLevels*: seq[int]          ## Its AE maps (level numbers), looked up when it opened.
    aeMapTitles*: Table[int, string] ## Their names, from level 0.
    aeMapPick*: int                 ## Index into aeMapLevels (-1 = none).
    aeMapName*: string              ## The new project's folder name.
    aeMapSuggested*: string         ## The name Catwalk suggested: it follows the pick until changed.
    aeMapScroll*: float32
    ambientEdit*: AmbientEdit       ## The ambient sound editor, nil when closed.
    skyConvertFile*: string         ## Its source picture.
    skyConvertKind*: SkySource
    skyConvertUse*: bool            ## Its Use skybox toggle.
    skyConvertError*: string
    skyConvertShown*: string        ## The picture the preview was last looked up for.
    skyPreviews*: Table[string, tuple[w, h: int, srcW, srcH: int]]
      ## Picture path -> preview (in pixels on screen) and picture sizes; the preview is
      ## atlas entry "skysrc:<path>".
    scripts*: ScriptEditor          ## Scripts panel: open script files and its state (scriptpanel.nim).
    mapReveal*: LevelObject         ## The Map tab scrolls to this object's row next frame.
    mapSeen*: SelState              ## Selection as of the Map tab's last frame: a change means
                                    ## it was made elsewhere, and the tab jumps to it.
    groupPicked*: int32             ## Group whose row was clicked in the Map tab (Properties shows it).
    groupNameText*: string          ## Properties' group name while it's typed.
    groupSpinText*: string          ## Properties' group spin while it's typed.
    camAnim*: CamAnim
    texCollections*: seq[TexCollection]  ## Every collection there is (refreshCollections).
    texGroup*: bool                 ## Texture Browser: headed by collection (TrenchBroom's Group).
    texClosed*: HashSet[string]     ## Texture Browser: folded collection groups (collection ids).
    texReveal*: string              ## Texture Browser: a texture to scroll to when it's drawn next (the Face tab's link).
    collAvailable*, collEnabled*: HashSet[string]  ## Texture Collections: selected rows.
    collScroll*: array[2, float32]  ## ...and their lists' scroll.
    showDirections*: bool           ## Entities show where they point.
    showGizmos*: bool               ## Entities draw their gizmos (boxes, light shapes, arrows, volumes).
    overlaysOpen*: bool             ## The Overlays popover (a view header's Overlays button) is open.
    overlaysView*: int              ## ...under the header of this view,
    overlaysAnchor*: Rect           ## ...whose button is here,
    overlaysAnchorFrame*: int       ## ...as drawn in this frame (frameNo).
    overlaysUnsaved*: bool          ## It changed a.cfg; saved once no drag or picker is on.
    gizmoHidden*: HashSet[string]   ## Object types left out of them (right click the Gizmos button).
    showEditorOnly*: bool           ## The Editor-only button: Invisible faces and objects' Notes...
    editorOnlyParts*: set[EditorOnlyPart]  ## ...which of them (never empty).
    notesRange*: float32            ## How far from the 3D camera objects' Notes start to show.
    photoNoKonoko*: bool            ## Take Photo leaves out konoko_generic characters (right click it).

# --- basics -------------------------------------------------------------------------------

proc hash*(o: LevelObject): Hash = hash(cast[pointer](o))

proc ctrl*(w: Window): bool = w.buttonDown[KeyLeftControl] or w.buttonDown[KeyRightControl]
proc alt*(w: Window): bool = w.buttonDown[KeyLeftAlt] or w.buttonDown[KeyRightAlt]
proc grid*(a: App): float32 = GridSizes[a.gridIndex]
proc meta*(w: Window): bool = w.buttonDown[KeyLeftSuper] or w.buttonDown[KeyRightSuper]
proc snapTo*(v, g: float32): float32 = round(v / g) * g
proc snapV*(a: App, v: Vec3): Vec3 =
  if not a.snap: return v
  let g = a.grid
  vec3(snapTo(v.x, g), snapTo(v.y, g), snapTo(v.z, g))

proc say*(a: App, msg: string, error = false, warning = false) =
  ## A Console line: plain, an error (red: failed, can't) or a warning
  ## (yellow: done, but worth a look).
  a.log.add LogLine(text: msg, error: error, warning: warning and not error, time: epochTime())
  logLine(msg, error, warning and not error)
  if a.log.len > 2000:
    a.log.delete(0)
    inc a.logDropped

proc busy*(a: App): bool = a.job != nil and a.job.state == jsRunning

proc loading*(a: App, key: string): bool =
  ## Whether the cache key names (see Load) is being made or waits its turn.
  for l in a.loads:
    if l.key == key: return true

proc loadPercent*(l: Load): int =
  ## How far along it is, as its progress bar shows it (100 only once it's done).
  if l.job == nil: 0 else: clamp(int(l.job.progress * 100), 0, 99)

proc loadState*(l: Load): string =
  ## "Building the entity library 38% (12/31)", or "... (waiting)" before it starts.
  if l.job == nil: return l.title & " (waiting)"
  let (done, all) = l.job.progressCount
  &"{l.title} {l.loadPercent}% ({done}/{all})"

proc loadName*(l: Load): string =
  ## What the view's loading lines call it: "Loading <name>.....30%".
  case l.key
  of "library": "entity library"
  of "sky": "skies"
  of "sounds": "sounds"
  of "particles": "particles"
  of "classes": "character classes"
  else:
    if l.key.startsWith("library "): "levels " & l.key["library ".len .. ^1].split(' ').join(", ") &
                                     " into the entity library"
    elif l.key.startsWith("texrefresh:"): "texture " & l.key["texrefresh:".len .. ^1]
    elif l.key.startsWith("texsource:"): "textures from " & l.key["texsource:".len .. ^1].lastPathPart
    else: l.title

proc loadingText*(a: App, key: string): string =
  for l in a.loads:
    if l.key == key: return l.loadState

proc isModification(c: Cmd): bool = c.kind notin {ckSelect, ckVisibility, ckProject}

proc hiddenChanged(c: Cmd): bool =
  ## A visibility step that hides or shows something (not only locking a
  ## layer): what Build leaves out changes, so it's an unsaved change too. So
  ## are member locks and collections, which the project keeps.
  if c.kind != ckVisibility: return false
  let (x, y) = (c.visBefore, c.visAfter)
  if x.pieces != y.pieces or x.layers != y.layers or x.objs.len != y.objs.len or
     x.shownObjs != y.shownObjs: return true
  for o in x.objs:
    if o notin y.objs: return true
  # Member locks and collections are kept in the project too.
  if x.lockedObjs != y.lockedObjs or x.lockedPieces != y.lockedPieces or x.colls != y.colls or
     x.objColl != y.objColl or x.pieceColl != y.pieceColl: return true

proc changesLevel(c: Cmd): bool = c.isModification or c.hiddenChanged

proc dirty*(a: App): bool =
  # Selection steps between the saved state and now don't count.
  let n = a.undoStack.len
  if a.cleanAt < 0: return true
  if n >= a.cleanAt:
    for i in a.cleanAt ..< n:
      if a.undoStack[i].changesLevel: return true
  else:
    let k = a.cleanAt - n
    if k > a.redoStack.len: return true
    for i in a.redoStack.len - k ..< a.redoStack.len:
      if a.redoStack[i].changesLevel: return true
  if a.geo != nil and a.geo.version != a.geoSavedVersion: return true
  for f in a.files:
    if f.dirty: return true
  if a.scripts.anyDirty: return true

proc defaultFov*(a: App): float32 =
  ## The 3D view's field of view from the preferences (radians).
  a.cfg.fov.float32.degToRad

proc setupOpen*(a: App): bool = a.setupWin != nil and a.setupWin.visible

proc modalOpen*(a: App): bool = a.setupOpen or a.settingsOpen or a.savePrompt != nil or a.namePrompt != nil or a.skyConvertOpen or a.skyImportDir.len > 0 or a.ambientEdit != nil or a.aeMapOpen or a.modelImportOpen or a.tbMapOpen or a.rescaleOpen or a.inwardOpen or a.joinOpen

proc toggleRealtime*(a: App) =
  ## Realtime preview: Sound objects play (panels.updateRealtime) and the
  ## corners' light animations run in the views, from 0 s when turned on.
  a.realtime = not a.realtime
  a.realtimeStart = epochTime()

proc soundEffectsOn*(a: App): bool =
  ## View > Render > Sound effect: Realtime preview plays the Sound objects,
  ## and the views mark them with a note.
  a.realtime and ppSounds in a.previewParts

proc togglePreviewPart*(a: App, p: PreviewPart) =
  ## Turns one of Realtime preview's parts on or off. Turning off the last one
  ## ends the preview and leaves Animated lighting on, but for the Sound objects:
  ## the preview keeps running silent, so turning them on again plays the same.
  if p in a.previewParts: a.previewParts.excl p else: a.previewParts.incl p
  if a.previewParts == {} and p != ppSounds:
    a.previewParts = {ppLights}
    if a.realtime: a.toggleRealtime()

const
  MinNotesRange* = 100'f32       ## The Editor-only menu's Notes distance bar: its ends...
  MaxNotesRange* = 2100'f32
  NotesRangeStep* = 100'f32      ## ...and its steps (the menu slider's 5 %).
  DefaultNotesRange* = 600'f32

proc showInvisible*(a: App): bool =
  ## Faces flagged Invisible are drawn (and can be clicked).
  a.showEditorOnly and eoInvisible in a.editorOnlyParts

proc showNotes*(a: App): bool =
  ## Objects' Notes float over them in the 3D view.
  a.showEditorOnly and eoNotes in a.editorOnlyParts

proc switchEditorOnly*(a: App) =
  ## The Editor-only button: on or off.
  a.showEditorOnly = not a.showEditorOnly
  if a.geo != nil: a.geo.bump()

proc toggleEditorOnlyPart*(a: App, p: EditorOnlyPart) =
  ## Shows or hides one of the Editor-only things. Hiding the last one turns
  ## the button off and leaves that one on.
  if p in a.editorOnlyParts: a.editorOnlyParts.excl p else: a.editorOnlyParts.incl p
  if a.editorOnlyParts == {}:
    a.editorOnlyParts = {p}
    a.showEditorOnly = false
  if a.geo != nil: a.geo.bump()

proc toggleGizmoKind*(a: App, tag: string) =
  ## Shows or hides one object type's gizmos. Hiding the last type turns the
  ## gizmos off and leaves that type on.
  if tag in a.gizmoHidden: a.gizmoHidden.excl tag else: a.gizmoHidden.incl tag
  if Categories.allIt(it.tags.allIt(it in a.gizmoHidden)):
    a.gizmoHidden.excl tag
    a.showGizmos = false

proc whenSaved*(a: App, action: proc()) =
  ## Runs action now, or after asking whether to save the open project's changes.
  ## A preview's changes are never kept, so it doesn't ask.
  if a.proj != nil and a.dirty and not a.proj.preview:
    a.savePrompt = action
    a.ui.navId = ""  # Keys go to the prompt, not a widget behind it.
  else: action()

proc selection*(a: App): seq[LevelObject] =
  for o in a.objects:
    if o.selected: result.add o

proc hasSelection*(a: App): bool =
  a.selPieces.len > 0 or a.selFaces.len > 0 or a.selection.len > 0

proc syncSelOrder*(a: App) =
  ## Brings selOrder up to selPieces: pieces no longer selected leave it,
  ## newly selected ones join its end (several at once in piece order). Run
  ## every frame, so a piece clicked before another stays ahead of it.
  var keep: seq[int32]
  var seen: HashSet[int32]
  for pc in a.selOrder:
    if pc in a.selPieces and pc notin seen:
      keep.add pc
      seen.incl pc
  if keep.len != a.selPieces.len:
    var fresh: seq[int32]
    for pc in a.selPieces:
      if pc notin seen: fresh.add pc
    fresh.sort
    keep.add fresh
  a.selOrder = keep

proc clearSelection*(a: App) =
  for o in a.objects: o.selected = false
  a.selPieces.clear()
  a.mapExtra.clear()
  a.mapExtraPieces.clear()
  a.collsPicked.clear()
  a.selFaces.clear()
  a.selHandles.clear()
  a.selBoxFaces.setLen 0

proc currentSel*(a: App): SelState =
  SelState(objs: a.selection, pieces: a.selPieces, faces: a.selFaces, lastFace: a.lastFace)

proc sameSel*(x, y: SelState): bool =
  if x.pieces != y.pieces or x.faces != y.faces or x.objs.len != y.objs.len: return false
  if x.objs == y.objs: return true   # selection lists objects in level order
  for o in x.objs:
    if o notin y.objs: return false
  true

proc setSel*(a: App, s: SelState) =
  ## Puts back a selection; pieces and faces the geometry no longer has are dropped.
  for o in a.objects: o.selected = o in s.objs
  a.selPieces.clear()
  a.selFaces.clear()
  if a.geo != nil:
    for p in s.pieces:
      if p in 0'i32 .. a.geo.pieces.high.int32: a.selPieces.incl p
    for f in s.faces:
      if f in 0 .. a.geo.faces.high: a.selFaces.incl f
  a.lastFace = s.lastFace

proc visible*(a: App, o: LevelObject): bool =
  ## Not hidden, and its Map layer isn't, unless it's shown on its own.
  not o.hidden and (o.shown or o.layer notin a.layerHidden)

proc ensureVisible*(a: App, o: LevelObject) =
  ## TrenchBroom's Node::ensureVisible: an object that can't be seen (a new one
  ## in a hidden layer, one a link goes to) is shown on its own; the rest of its
  ## layer stays hidden.
  if a.visible(o): return
  o.hidden = false
  if o.layer in a.layerHidden: o.shown = true

proc entityGizmo*(a: App, o: LevelObject): bool =
  ## Whether o draws its gizmo. A selected object always does, or it couldn't be seen.
  o.selected or (a.showGizmos and o.layer notin a.gizmoHidden)

proc particleSpins(a: App): Table[int, SpinGroup] =
  ## The spinning groups, by the ids of their Particle objects.
  if a.groups.allIt(it.spin == 0): return
  var parent = initTable[int32, int32]()
  var spin = initTable[int32, float32]()
  var members: seq[SpinMember]
  for g in a.groups:
    parent[g.id] = g.parent
    spin[g.id] = g.spin
    for o in g.objs:
      if o.tag == "PART": members.add (o.id, g.id, o.pos)
  for s in collectSpins(if a.geo != nil: a.geo else: Geometry(), parent, spin, members):
    for id in s.particles: result[id] = s

proc particleSource(a: App, o: LevelObject, nth: int): ParticleSource =
  let cls = o.node.xpath("OSD/Class").str.strip
  let flags = try: parseInt(o.node.xpath("OSD/Flags").str.strip) except ValueError: 0
  let ds = strutils.splitWhitespace(o.node.xpath("OSD/DecalScale").str)
  var decal = vec2(1, 1)
  if ds.len == 2:
    try: decal = vec2(parseFloat(ds[0]), parseFloat(ds[1]))
    except ValueError: discard
  # The game compares tags exactly (strcmp in EPrTagHash_Retrieve).
  let tag = o.node.xpath("OSD/Tag").str.strip
  let started = tag == AutoStartTag or tag in a.particleScriptTags
  let m = objectMatrix(vec3(0, 0, 0), o.rot)
  ParticleSource(id: (o.id, nth), cls: cls, pos: o.pos, flags: flags, decalScale: decal,
    started: started, decal: o.isDecal, audition: a.previewDormant,
    events: (if a.previewDormant: a.placedEvents.getOrDefault(tag) else: {}),
    axes: [(m * vec3(1, 0, 0)).normalize, (m * vec3(0, 1, 0)).normalize, (m * vec3(0, 0, 1)).normalize])

proc particleSources*(a: App, only: seq[LevelObject] = @[]): seq[ParticleSource] =
  ## The visible Particle objects, or those of them in only.
  var nth: Table[int, int]
  let spins = a.particleSpins
  for o in a.objects:
    if o.tag != "PART" or not a.visible(o): continue
    nth.mgetOrPut(o.id, -1).inc
    if only.len == 0 or o in only:
      var src = a.particleSource(o, nth[o.id])
      if o.id in spins:
        src.spin = spins[o.id].seconds
        src.pivot = spins[o.id].center
      result.add src

proc particleSounds*(a: App, cls: string): seq[string] =
  ## The sounds a particle class plays (fly-by, impulse and ambient actions),
  ## its emitters' and collision effects' classes' included, sorted.
  let stamp = (a.pushCount, a.undoStack.len, a.redoStack.len)
  if stamp != a.soundBadgeStamp:
    a.soundBadgeCache.clear()
    a.soundBadgeStamp = stamp
  let root = cls.strip.toLowerAscii
  if root.len == 0: return
  if root in a.soundBadgeCache: return a.soundBadgeCache[root]
  if not hasParticleCache(): return
  var pending = @[root]
  var visited: HashSet[string]
  proc remember(sounds: var seq[string], value: string) =
    let sound = value.strip
    if sound.len > 0 and sound notin sounds: sounds.add sound
  while pending.len > 0:
    let name = pending.pop()
    if name.len == 0 or name in visited: continue
    visited.incl name
    let obj = a.classes.getOrDefault(ParticlePrefix & name)
    var node: XmlNode
    if obj != nil: node = obj.node
    else:
      var path = originalParticlePath(name)
      if a.proj != nil and fileExists(a.proj.particlePath(name)): path = a.proj.particlePath(name)
      try: node = loadXml(path).child("Particle")
      except CatchableError: continue
    if node == nil: continue
    result.remember(node.xpath("Options/FlyBySoundName").str)
    for act in node.findAll("ImpulseSound") & node.findAll("AmbientSound"):
      result.remember(act.xpath("Sound").str)
    for emitter in node.findAll("Emitter"):
      pending.add emitter.xpath("Class").str.strip.toLowerAscii
    for act in node.findAll("CollisionEffect"):
      pending.add act.xpath("Effect").str.strip.toLowerAscii
  result.sort()
  a.soundBadgeCache[root] = result

# --- groups: membership and locking ----------------------------------------------------------

var groupAtIndex: Table[int32, int]   ## Group id -> index in a.groups, as last seen.

proc groupAt*(a: App, id: int32): int =
  ## Index of group id in a.groups, or -1. Asked per row and per piece every
  ## frame (the Map tab, group boxes): a search through a map's hundreds of
  ## groups each time took milliseconds a frame. The index is checked on every
  ## hit and made again when a group isn't where it says.
  if id == 0: return -1
  let i = groupAtIndex.getOrDefault(id, -1)
  if i >= 0 and i < a.groups.len and a.groups[i].id == id: return i
  for k, g in a.groups:
    if g.id == id:
      groupAtIndex.clear()
      for j, h in a.groups: discard groupAtIndex.hasKeyOrPut(h.id, j)   # the first, as the search found
      return k
  -1

proc objGroup*(a: App, o: LevelObject): int32 =
  ## The group o is directly in, or 0.
  for g in a.groups:
    if o in g.objs: return g.id

proc pieceGroup*(a: App, pc: int32): int32 =
  if a.geo == nil or pc < 0 or pc >= a.geo.pieces.len: 0'i32 else: a.geo.pieces[pc].group

proc refreshOpenSet*(a: App) =
  ## Drops opened groups that no longer exist (undo), then which groups are
  ## inside the innermost open one.
  var k = 0
  while k < a.openGroups.len and a.groupAt(a.openGroups[k]) >= 0: inc k
  a.openGroups.setLen k
  a.openSet.clear()
  if k == 0: return
  a.openSet.incl a.openGroups[^1]
  var grew = true
  while grew:
    grew = false
    for g in a.groups:
      if g.parent in a.openSet and g.id notin a.openSet:
        a.openSet.incl g.id
        grew = true

proc groupLocked*(a: App, gid: int32): bool =
  ## Whether things directly in group gid are outside the open group (TrenchBroom
  ## locks everything but the open group's contents).
  a.openGroups.len > 0 and gid notin a.openSet

proc unitOf*(a: App, gid: int32): int32 =
  ## What a click on a thing directly in group gid selects: the outermost
  ## closed group around it (0 = the thing itself).
  result = 0
  var g = gid
  var guard = 0
  while g != 0 and g notin a.openGroups and guard < 1000:
    result = g
    let i = a.groupAt(g)
    g = if i >= 0: a.groups[i].parent else: 0
    inc guard

proc pieceLocked*(a: App, pc: int32): bool =
  a.groupLocked(a.pieceGroup(pc)) or
    (a.geo != nil and pc >= 0 and pc < a.geo.pieces.len and a.geo.pieces[pc].locked)

const DecalColor = [180'u8, 150, 255, 255]   ## Decals' gizmos and layer (rgba(180, 150, 255)).

proc look*(o: LevelObject): tuple[half: Vec3, lift: float32, col: array[4, uint8]]

var objEpoch* = 0   ## Bumped by every edit, undo, redo and project load.

type ObjInfo = object
  ## What an object's box comes from in its data, kept until it changes (see
  ## objInfo): picking and drawing ask for every object every frame.
  epoch, models: int               ## objEpoch and library.modelEpoch when made; models 0 = empty.
  hasModel: bool
  lo, hi: Vec3                     ## The model's bounds in object space.
  half: Vec3                       ## The marker box's, without a model.
  lift: float32

var objInfos: Table[LevelObject, ObjInfo]

proc objInfo(o: LevelObject): ObjInfo =
  ## o's ObjInfo, made again after an edit (any undo step), undo, redo, a
  ## project load or a library build.
  let epoch = objEpoch
  let models = modelEpoch + 1
  objInfos.withValue(o, c):
    if c.epoch == epoch and c.models == models: return c[]
  if objInfos.len > 0:
    # Entries of an older epoch go together.
    for v in objInfos.values:
      if v.epoch != epoch or v.models != models:
        objInfos.clear()
      break
  result = ObjInfo(epoch: epoch, models: models)
  let (ok, m) = o.objectModel
  if ok: (result.hasModel, result.lo, result.hi) = (true, m.lo, m.hi)
  let l = o.look
  (result.half, result.lift) = (l.half, l.lift)
  objInfos[o] = result

proc hasModel*(o: LevelObject): bool =
  ## Whether the library has a model for o (objectModel's first value, kept).
  o.objInfo.hasModel

proc objectsChanged*() =
  ## Forgets the kept object data: objects were edited outside push, undo
  ## and redo (those forget it themselves).
  inc objEpoch

proc pickable*(a: App, o: LevelObject): bool =
  a.visible(o) and not o.locked and o.layer notin a.layerLocked and not a.groupLocked(a.objGroup(o))

proc viewPickable*(a: App, o: LevelObject): bool =
  ## Whether a click in a view can hit o: there has to be something to click.
  a.pickable(o) and (a.entityGizmo(o) or (a.opts.models and o.hasModel))

proc geometryVisible*(a: App): bool = a.geo != nil and GeometryLayer notin a.layerHidden
proc geometryEditable*(a: App): bool = a.geometryVisible and GeometryLayer notin a.layerLocked

proc faceVisible*(a: App, fi: int): bool =
  let f = a.geo.faces[fi]
  if f.piece >= 0 and f.piece < a.geo.pieces.len and a.geo.pieces[f.piece].hidden: return false
  if f.isMarkerFace and not a.opts.markers: return false
  if f.isInvisibleFace and not a.showInvisible: return false
  true

# --- objects and their geometry ------------------------------------------------------------

proc objectCode*(o: LevelObject): int32 =
  ## The ObjectId the level's geometry uses for this object, or -1.
  let t = GunkTypes.getOrDefault(o.tag, 0)
  if t == 0: -1'i32 else: int32((t shl 24) or (o.id and 0xffffff))

proc facePickable*(a: App, locked = false): proc(fi: int): bool =
  ## Faces a click can hit: the visible ones, plus selected faces that are only
  ## hidden as marker or invisible faces (they're still drawn highlighted).
  ## locked: also the faces the open group locks (TrenchBroom's clip tool
  ## takes its points and face from any visible brush).
  var codes: HashSet[int32]
  for o in a.objects:
    if o.selected and o.objectCode != -1: codes.incl o.objectCode
  let app = a
  let locking = a.openGroups.len > 0 and not locked
  result = proc(fi: int): bool =
    if locking and app.geo.faces[fi].objectId == -1 and app.pieceLocked(app.geo.faces[fi].piece):
      return false
    if app.faceVisible(fi): return true
    let f = app.geo.faces[fi]
    if f.piece >= 0 and f.piece < app.geo.pieces.len and app.geo.pieces[f.piece].hidden: return false
    fi in app.selFaces or f.piece in app.selPieces or f.objectId in codes

var pieceBox: seq[(Vec3, Vec3)]
var pieceBoxGeo: Geometry
var pieceBoxVersion = -1

proc piecesHit*(a: App, r: Ray): seq[bool] =
  ## Per piece, whether r passes through its bounds: a ray's faces are only
  ## looked for in those (a level has tens of thousands). The bounds are kept
  ## until the geometry changes.
  if a.geo == nil: return
  let g = a.geo
  if pieceBoxGeo != g or pieceBoxVersion != g.version or pieceBox.len != g.pieces.len:
    pieceBox = newSeq[(Vec3, Vec3)](g.pieces.len)
    for b in pieceBox.mitems: b = (vec3(Inf.float32), vec3(-Inf.float32))
    for f in g.faces:
      if f.piece notin 0 ..< pieceBox.len.int32: continue
      for v in f.verts:
        pieceBox[f.piece][0] = min(pieceBox[f.piece][0], g.points[v])
        pieceBox[f.piece][1] = max(pieceBox[f.piece][1], g.points[v])
    pieceBoxGeo = g
    pieceBoxVersion = g.version
  result = newSeq[bool](pieceBox.len)
  const pad = vec3(0.01, 0.01, 0.01)   # flat pieces have no thickness
  for i, (lo, hi) in pieceBox:
    result[i] = lo.x <= hi.x and r.rayBox(lo - pad, hi + pad) >= 0

proc facePickable*(a: App, vi: int, r: Ray, locked = false): proc(fi: int): bool =
  ## The same for ray r in view vi, which also passes through back faces where
  ## the view culls them (render.drawView), so a camera inside a wall picks
  ## what it sees past the wall. Only faces of pieces the ray goes through.
  ## As in TrenchBroom, a solid's faces are one-sided even when Invisible or
  ## markers (geometry.solidPieces): from inside one, clicks go out through it.
  let pickable = a.facePickable(locked)
  let hit = a.piecesHit(r)
  let app = a
  if a.views[vi].cam.kind != vk3D or a.opts.mode.wireframe:
    return proc(fi: int): bool =
      let p = app.geo.faces[fi].piece
      p in 0 ..< hit.len.int32 and hit[p] and pickable(fi)
  let solid = a.geo.solidPieces
  result = proc(fi: int): bool =
    let p = app.geo.faces[fi].piece
    if p notin 0 ..< hit.len.int32 or not hit[p] or not pickable(fi): return false
    let f = app.geo.faces[fi]
    (f.flags and gfTwoSided) != 0 or
      ((f.isMarkerFace or f.isInvisibleFace) and not (p < solid.len.int32 and solid[p])) or
      app.geo.normal(f).dot(r.dir) < 0

proc ownerOf*(a: App, objectId: int32): LevelObject =
  if objectId == -1: return nil
  for o in a.objects:
    if o.objectCode == objectId: return o

var objFaceIndex: Table[int32, seq[int]]
var objFaceGeo: Geometry
var objFaceVersion = -1

proc ownedFaces*(a: App, o: LevelObject): seq[int] =
  ## The level geometry's faces o owns (its ObjectId), from an index kept
  ## until the geometry changes: a level has tens of thousands of faces.
  let code = o.objectCode
  if code == -1 or a.geo == nil: return
  if objFaceGeo != a.geo or objFaceVersion != a.geo.version:
    objFaceIndex.clear()
    for i, f in a.geo.faces:
      if f.objectId != -1: objFaceIndex.mgetOrPut(f.objectId, @[]).add i
    objFaceGeo = a.geo
    objFaceVersion = a.geo.version
  objFaceIndex.getOrDefault(code)

proc hasGeometry*(a: App, o: LevelObject): bool = a.ownedFaces(o).len > 0

proc setPose*(a: App, o: LevelObject, pos, rot: Vec3, moveGeometry = true) =
  ## Moves an object and the level geometry it owns.
  if moveGeometry and a.geo != nil and o.objectCode != -1 and (pos != o.pos or rot != o.rot):
    a.geo.moveObjectGeometry(o.objectCode, o.pos, o.rot, pos, rot)
  if o.tag == "DOOR" and (pos != o.pos or rot != o.rot):
    # The door's activation center moves with it.
    let c = o.node.xpath("OSD/Center")
    let m = objectMatrix(pos, rot) * objectMatrix(o.pos, o.rot).inverse
    if c != nil: c.setText(fmtVec3(m * parseVec3(c.str)))
  o.pos = pos
  o.rot = rot
  o.syncToNode()

proc canScale*(o: LevelObject): bool = o.tag in ScaleTags

proc setScale*(a: App, o: LevelObject, s: Vec3) =
  ## Sets a furniture's scale (ScaleField) and rescales the geometry it owns.
  if not o.canScale: return
  var s = s
  for i in 0 .. 2: s[i] = clamp(s[i], MinScale, MaxScale)
  if s == o.scale: return
  if a.geo != nil and o.objectCode != -1:
    a.geo.scaleObjectGeometry(o.objectCode, o.pos, o.rot, o.scale, s)
  o.scale = s
  o.syncToNode()

proc canTint*(a: App, o: LevelObject): bool =
  ## Furniture with geometry: its Tint row is the tint of the faces it owns.
  o.tag == "FURN" and a.hasGeometry(o)

proc objectTints*(a: App, o: LevelObject): seq[array[3, uint8]] =
  ## The different tints of the faces o owns (at most 32).
  for fi in a.ownedFaces(o):
    let t = a.geo.faces[fi].tint
    if t notin result:
      result.add t
      if result.len >= 32: return

proc setObjectTint*(a: App, o: LevelObject, c: array[3, int], ch = -1): bool =
  ## Tints every face o owns (ch: only that channel; -1 all three). Each face
  ## keeps its own tint in the geometry, so the game gets it like a face's
  ## Tint. False when nothing changed.
  for fi in a.ownedFaces(o):
    var t = a.geo.faces[fi].tint
    for k in 0 .. 2:
      if ch < 0 or ch == k: t[k] = uint8(clamp(c[k], 0, 255))
    if t != a.geo.faces[fi].tint:
      a.geo.faces[fi].tint = t
      result = true
  if result: a.geo.bump()

proc objectFlags*(a: App, o: LevelObject): tuple[any, all: uint32] =
  ## Surface flags of the faces o owns: set on at least one face, set on all.
  result.all = not 0'u32
  var have = false
  for fi in a.ownedFaces(o):
    let f = a.geo.faces[fi].flags
    result.any = result.any or f
    result.all = result.all and f
    have = true
  if not have: result.all = 0

proc setObjectFlag*(a: App, o: LevelObject, bit: uint32, on: bool): bool =
  ## Sets or clears a surface flag on every face o owns, as the Face tab's
  ## flags do. False when nothing changed.
  for fi in a.ownedFaces(o):
    let f = a.geo.faces[fi].flags
    let n = if on: f or bit else: f and not bit
    if n != f:
      a.geo.faces[fi].flags = n
      result = true
  if result: a.geo.bump()

proc look*(o: LevelObject): tuple[half: Vec3, lift: float32, col: array[4, uint8]] =
  ## Marker box for an object: half extents, height of its center, color.
  case o.tag
  of "CHAR": (vec3(4, 9, 4), 9'f32, rgba(255, 196, 64))
  of "NEUT": (vec3(4, 9, 4), 9'f32, rgba(170, 170, 255))
  of "FURN": (vec3(3, 3, 3), 0'f32, rgba(170, 175, 185))
  of "FLAG":
    let c = strutils.splitWhitespace(o.node.xpath("OSD/Color").str)
    var col = rgba(80, 255, 80)
    if c.len == 3:
      try: col = rgba(parseInt(c[0]), parseInt(c[1]), parseInt(c[2]))
      except ValueError: discard
    (vec3(1.5, 6, 1.5), 6'f32, col)
  of "PART":
    (vec3(1.5, 1.5, 1.5), 0'f32, if o.isDecal: DecalColor else: rgba(255, 110, 255))
  of DecalLayer: (vec3(1.5, 1.5, 1.5), 0'f32, DecalColor)
  of "DOOR": (vec3(3, 3, 3), 0'f32, rgba(215, 150, 80))
  of "CONS": (vec3(3, 3, 3), 0'f32, rgba(80, 225, 205))
  of "TRIG": (vec3(3, 3, 3), 0'f32, rgba(255, 80, 80))
  of "TURR": (vec3(4, 4, 4), 0'f32, rgba(255, 150, 80))
  of "PWRU": (vec3(2.5, 2.5, 2.5), 2.5'f32, rgba(120, 255, 200))
  of "WEAP": (vec3(4, 1.5, 1.5), 1.5'f32, rgba(255, 255, 120))
  of "SNDG": (vec3(3, 3, 3), 0'f32, rgba(90, 190, 255))
  of "TRGV": (vec3(3, 3, 3), 0'f32, rgba(120, 255, 120))
  of "PATR": (vec3(2, 2, 2), 0'f32, rgba(255, 220, 120))
  of PointLightTag, SpotLightTag, DirLightTag:
    let c = strutils.splitWhitespace(o.node.xpath("OSD/Color").str)
    var col = rgba(255, 236, 210)
    if c.len == 3:
      try: col = rgba(clamp(parseInt(c[0]), 0, 255), clamp(parseInt(c[1]), 0, 255),
                      clamp(parseInt(c[2]), 0, 255))
      except ValueError: discard
    let half = if o.tag == DirLightTag: vec3(5, 5, 5) elif o.tag == SpotLightTag: vec3(3, 3, 3)
               else: vec3(2, 2, 2)
    (half, 0'f32, col)
  else: (vec3(2, 2, 2), 0'f32, rgba(200, 200, 200))

type DecalLanding* = object
  ## Where a decal object lands, as the game finds it (EPrNewDecal).
  known*: bool          ## False: not worked out yet (drawn without its wall).
  hit*: bool            ## A wall within DecalReach behind it.
  noDecals*: bool       ## ...whose face has the No decals flag: the game draws nothing.
  dist*: float32        ## How far behind it the wall is.
  center*, normal*, right*, up*: Vec3   ## The decal's rectangle: center +- right +- up.
  key: (int, Vec3, Vec3, Vec2)

var decalLandings: Table[LevelObject, DecalLanding]

proc decalLanding*(a: App, o: LevelObject, budget: var int): DecalLanding =
  ## A ray along the object's -Y, DecalReach long, to the first face the game
  ## collides with; the decal lies on that face's plane, upright along the
  ## object's +Z (P3iCreateEffect: right = normal x up). Kept until the
  ## geometry or the object changes; working one out costs a unit of budget.
  let half = o.decalScale
  let version = if a.geo != nil: a.geo.version else: -1
  let key = (version, o.pos, o.rot, half)
  let old = decalLandings.getOrDefault(o)
  if old.known and (old.key == key or budget <= 0): return old
  if budget <= 0: return DecalLanding()
  dec budget
  result = DecalLanding(known: true, key: key)
  let m = objectMatrix(vec3(0, 0, 0), o.rot)
  let back = (m * vec3(0, -1, 0)).normalize
  let zAxis = (m * vec3(0, 0, 1)).normalize
  let g = a.geo
  if g != nil:
    # From half a unit in front, as the preview looks (particlesim.snapDecal):
    # the game's levels have decals up to that far inside their walls.
    const Lead = 0.5'f32
    let start = o.pos - back * Lead
    let r = Ray(origin: start, dir: back)
    let tip = o.pos + back * DecalReach
    let (lo, hi) = (min(start, tip), max(start, tip))
    var best = DecalReach + Lead
    var face = -1
    for i, f in g.faces:
      if f.verts.len < 3 or (f.flags and (gfNoCollision or gfNoObjectCollision)) != 0: continue
      if f.piece >= 0 and f.piece < g.pieces.len and g.pieces[f.piece].hidden: continue
      var flo = g.points[f.verts[0]]
      var fhi = flo
      for v in f.verts:
        flo = min(flo, g.points[v])
        fhi = max(fhi, g.points[v])
      if fhi.x < lo.x or fhi.y < lo.y or fhi.z < lo.z or flo.x > hi.x or flo.y > hi.y or flo.z > hi.z:
        continue
      let p0 = g.points[f.verts[0]]
      for k in 1 ..< f.verts.len - 1:
        let t = r.rayTriangle(p0, g.points[f.verts[k]], g.points[f.verts[k + 1]])
        if t >= 0 and t <= best:
          best = t
          face = i
    if face >= 0:
      result.hit = true
      result.noDecals = (g.faces[face].flags and gfNoDecals) != 0
      result.dist = max(best - Lead, 0)
      result.center = start + back * best
      var n = g.normal(g.faces[face]).normalize
      if dot(n, back) > 0: n = -n   # The side the decal is on.
      result.normal = n
      var right = cross(n, zAxis)
      if right.lengthSq < 1e-8:
        right = vec3(-n.z, 0, n.x)                   # the game's fallback: world up
        if right.lengthSq < 1e-8: right = vec3(0, 0, 1)
      right = right.normalize
      result.right = right * half.x
      result.up = cross(right, n).normalize * half.y
  decalLandings[o] = result

proc decalLanding*(a: App, o: LevelObject): DecalLanding =
  ## decalLanding, worked out now if it has to be.
  var budget = 1
  a.decalLanding(o, budget)

proc localRay(r: Ray, at: Vec3, ax: array[3, Vec3]): Ray =
  ## r in the frame at `at` with orthonormal axes ax (distances along it stay the same).
  let d = r.origin - at
  Ray(origin: vec3(dot(d, ax[0]), dot(d, ax[1]), dot(d, ax[2])),
      dir: vec3(dot(r.dir, ax[0]), dot(r.dir, ax[1]), dot(r.dir, ax[2])))

proc decalPickRay*(a: App, o: LevelObject, r: Ray, thick = false): float32 =
  ## Distance along r to a decal as its gizmo draws it, or -1: the picture's
  ## rectangle a little off its wall (hit before the wall from in front, after
  ## it from behind) and the box from the object out to it. thick (2D views,
  ## which see walls edge-on): the rectangle half a unit deep either way.
  ## Not the particle box: it's small next to most decals and reaches into the wall.
  let land = a.decalLanding(o)
  var best = -1'f32
  template take(t: float32) =
    if t >= 0 and (best < 0 or t < best): best = t
  let half = o.decalScale
  if land.hit:
    let c = land.center + land.normal * 0.05
    let (rl, ul) = (land.right.length, land.up.length)
    if rl > 1e-6 and ul > 1e-6:
      let ax = [land.right / rl, land.up / ul, land.normal]
      let depth = if thick: 0.5'f32 else: 0'f32
      take(localRay(r, c, ax).rayBox(vec3(-rl, -ul, -depth), vec3(rl, ul, depth)))
  # The box from the object back to the wall (stopping just short of it), or
  # the whole reach when there's no wall.
  let reach = if land.hit: land.dist - 0.05 else: DecalReach
  if reach > 0.01:
    let m = objectMatrix(vec3(0, 0, 0), o.rot)
    let ax = [(m * vec3(1, 0, 0)).normalize, (m * vec3(0, 1, 0)).normalize, (m * vec3(0, 0, 1)).normalize]
    take(localRay(r, o.pos, ax).rayBox(vec3(-half.x, -reach, -half.y), vec3(half.x, 0, half.y)))
  best

proc decalBounds*(a: App, o: LevelObject): (Vec3, Vec3) =
  ## The world box around what a decal's gizmo draws (its picture and the box
  ## out to the object), for picking by screen area and rectangle selection.
  let land = a.decalLanding(o)
  let half = o.decalScale
  var lo = o.pos
  var hi = o.pos
  let m = objectMatrix(o.pos, o.rot)
  let reach = if land.hit: land.dist else: DecalReach
  for k in boxCorners(vec3(0, -reach / 2, 0), vec3(half.x, reach / 2, half.y), 0):
    let p = m * k
    lo = min(lo, p)
    hi = max(hi, p)
  if land.hit:
    for sx in [-1'f32, 1]:
      for sy in [-1'f32, 1]:
        let p = land.center + land.right * sx + land.up * sy
        lo = min(lo, p)
        hi = max(hi, p)
  (lo, hi)

proc corners*(o: LevelObject): array[8, Vec3] =
  ## The object's box: its model's bounds, or else its marker box.
  let c = o.objInfo
  if c.hasModel:
    let t = objectMatrix(o.pos, o.rot)
    var i = 0
    for x in [c.lo.x, c.hi.x]:
      for y in [c.lo.y, c.hi.y]:
        for z in [c.lo.z, c.hi.z]:
          result[i] = t * vec3(x, y, z)
          inc i
    return
  if o.tag == "PART":
    # Particles turn about all three axes (an emitter's direction is its local +Y).
    let t = objectMatrix(o.pos, o.rot)
    for i, k in boxCorners(vec3(0, c.lift, 0), c.half, 0): result[i] = t * k
    return
  boxCorners(o.pos + vec3(0, c.lift, 0), c.half, o.rot.y)

proc lightBall*(o: LevelObject): float32 =
  ## Lights pick by their gizmo's ball (0: not a light). A point light's is
  ## exactly its ball, so brushes next to it stay clickable.
  case o.tag
  of PointLightTag: PointBall
  of SpotLightTag: SpotBall
  of DirLightTag: SunBall
  else: 0

proc pickBox*(o: LevelObject): (Vec3, Vec3) =
  let ball = o.lightBall
  if ball > 0: return (o.pos - vec3(ball), o.pos + vec3(ball))
  let k = o.corners
  var lo = k[0]
  var hi = k[0]
  for p in k:
    lo = min(lo, p)
    hi = max(hi, p)
  (lo - vec3(1, 1, 1), hi + vec3(1, 1, 1))

proc pickRay*(o: LevelObject, r: Ray): float32 =
  ## Distance along the ray to the object's pick shape, or -1.
  let ball = o.lightBall
  if ball > 0: return r.raySphere(o.pos, ball)
  let (lo, hi) = o.pickBox
  r.rayBox(lo, hi)

proc pickRay*(o: LevelObject, r: Ray, box: (Vec3, Vec3)): float32 =
  ## pickRay with o.pickBox worked out already.
  let ball = o.lightBall
  if ball > 0: return r.raySphere(o.pos, ball)
  r.rayBox(box[0], box[1])

proc pointing*(o: LevelObject): (bool, Vec3) =
  ## The way an object faces, for those that have one: a character's and a
  ## flag's facing is their Y rotation (Oni: sin, 0, cos), a turret aims along
  ## its local +Z, a particle emits along its local +Y.
  case o.tag
  of "CHAR", "NEUT", "FLAG":
    let ang = o.rot.y.float64.degToRad
    (true, vec3(sin(ang).float32, 0, cos(ang).float32))
  of "TURR":
    let t = objectMatrix(vec3(0, 0, 0), o.rot)
    (true, (t * vec3(0, 0, 1)).normalize)
  of "PART":
    let t = objectMatrix(vec3(0, 0, 0), o.rot)
    (true, (t * vec3(0, 1, 0)).normalize)
  else: (false, vec3(0, 0, 0))

proc ratioLocked*(a: App, key: string): bool =
  ## Whether the vector field named key keeps its ratio: changing one of its
  ## values scales the others with it (panels.nim's lock buttons).
  key in a.ratioLocks

proc keepRatio*(old: openArray[float], i: int, value: float, lo = -Inf, hi = Inf): seq[float] =
  ## A ratio-locked vector: old with component i set to value and the others
  ## scaled as much, so their ratios hold. From 0 no scale can be worked out:
  ## then only i changes, unless all of them were 0 (they stay alike). The
  ## scale stops where a component would leave lo..hi.
  result = @old
  if old[i] == 0:
    if old.allIt(it == 0):
      for v in result.mitems: v = value
    else: result[i] = value
    return
  let want = value / old[i]
  var (kLo, kHi) = (-Inf, Inf)
  for v in old:
    if v > 0: (kLo, kHi) = (max(kLo, lo / v), min(kHi, hi / v))
    elif v < 0: (kLo, kHi) = (max(kLo, hi / v), min(kHi, lo / v))
  let k = if kLo <= kHi: clamp(want, kLo, kHi) else: want
  for j, v in old: result[j] = v * k
  if k == want: result[i] = value

proc keepRatio*(old: Vec3, i: int, value: float32, lo = -Inf, hi = Inf): Vec3 =
  ## keepRatio for a Vec3.
  let r = keepRatio([old.x.float, old.y.float, old.z.float], i, value.float, lo, hi)
  vec3(r[0].float32, r[1].float32, r[2].float32)

proc extentBox*(o: LevelObject): (bool, Vec3, Vec3) =
  ## Volumes some objects carry in their data (sounds, trigger volumes).
  case o.tag
  of "SNDG":
    let lo = parseVec3(o.node.xpath("OSD/Box/Min").str)
    let hi = parseVec3(o.node.xpath("OSD/Box/Max").str)
    if lo != hi: return (true, o.pos + lo, o.pos + hi)
  of "TRGV":
    let s = parseVec3(o.node.xpath("OSD/Size").str)
    if s != vec3(0, 0, 0): return (true, o.pos, o.pos + s)
  else: discard
  (false, vec3(0, 0, 0), vec3(0, 0, 0))

proc volumeTurn*(o: LevelObject): Mat4 =
  ## How the object's volume is turned around its position: the game rotates a
  ## trigger volume with the object, a sound's Box stays on the world axes.
  if o.tag == "TRGV": objectMatrix(vec3(0, 0, 0), o.rot) else: mat4()

proc volumeRange*(o: LevelObject): (bool, Vec3, Vec3) =
  ## The object's volume in its own axes, relative to its position.
  let (has, a, b) = o.extentBox
  if not has: return
  let (lo, hi) = (a - o.pos, b - o.pos)
  (true, min(lo, hi), max(lo, hi))

proc volumeCorners*(o: LevelObject, lo, hi: Vec3): array[8, Vec3] =
  ## World corners of a volumeRange.
  let half = (hi - lo) / 2
  result = boxCorners((lo + hi) / 2, half, 0)
  let turn = o.volumeTurn
  for p in result.mitems: p = o.pos + turn * p

proc setVolumeRange*(a: App, o: LevelObject, base, lo, hi: Vec3) =
  ## Gives o the volume lo .. hi around base, its position when lo and hi were
  ## measured. A trigger volume starts at its position, so its Min side moves it.
  case o.tag
  of "SNDG":
    let (bmin, bmax) = (o.node.xpath("OSD/Box/Min"), o.node.xpath("OSD/Box/Max"))
    if bmin == nil or bmax == nil: return
    bmin.setText(fmtVec3(lo))
    bmax.setText(fmtVec3(hi))
  of "TRGV":
    let size = o.node.xpath("OSD/Size")
    if size == nil: return
    size.setText(fmtVec3(hi - lo))
    a.setPose(o, base + o.volumeTurn * lo, o.rot, moveGeometry = false)
  else: return
  o.file.dirty = true

# --- undo ----------------------------------------------------------------------------------

proc trimGeometryUndo(a: App) =
  var n = 0
  for i in countdown(a.undoStack.high, 0):
    if a.undoStack[i].geoBefore != nil:
      inc n
      if n > MaxGeometryUndo:
        a.undoStack[i].geoBefore = nil
        a.undoStack[i].geoAfter = nil
        for e in a.undoStack[i].extra.mitems:
          e.geoBefore = nil
          e.geoAfter = nil

proc syncLinkedGroups(a: App, c: var Cmd)
proc storeLinkSigs(a: App)

proc captureGroups(a: App, c: var Cmd) =
  ## The command remembers what the groups were before and after it.
  if a.groups != a.groupsRecorded:
    if not c.hasGroups: c.grpBefore = a.groupsRecorded
    c.hasGroups = true
    c.grpAfter = a.groups
    a.groupsRecorded = a.groups

proc showCrashReport*(a: App) =
  ## At launch: says so if an earlier run crashed.
  let report = unseenCrash()
  if report.len == 0: return
  a.crashReport = report
  a.issues.add Issue(severity: sevError, text: CrashIssue, time: epochTime(), face: -1, report: report)
  a.say("Catwalk crashed in an earlier run. Report: " & report, warning = true)

proc push*(a: App, c: Cmd) =
  var c = c
  if c.isModification: logLine("Edit: " & c.label)
  if c.isModification: a.syncLinkedGroups(c)
  a.captureGroups(c)
  if a.cleanAt > a.undoStack.len:
    # The saved state is in the redo stack, which goes: still clean only if
    # everything undone since then was selection.
    let k = a.cleanAt - a.undoStack.len
    var gone = k > a.redoStack.len
    if not gone:
      for i in a.redoStack.len - k ..< a.redoStack.len:
        if a.redoStack[i].changesLevel: gone = true
    a.cleanAt = if gone: -1 else: a.undoStack.len
  a.undoStack.add c
  a.redoStack.setLen 0
  inc a.pushCount
  inc objEpoch
  a.trimGeometryUndo()

proc snapshotObjects*(objs: seq[LevelObject]): seq[string] =
  for o in objs: result.add o.snapshot

proc editCmd*(label: string, objs: seq[LevelObject], before: seq[string],
              geoBefore: Geometry = nil, geo: Geometry = nil): Cmd =
  result = Cmd(label: label, kind: ckEdit, objs: objs, before: before, geoBefore: geoBefore)
  for o in objs: result.after.add o.snapshot
  if geoBefore != nil and geo != nil: result.geoAfter = geo.clone

proc geoCmd*(label: string, before, after: Geometry): Cmd =
  Cmd(label: label, kind: ckGeometry, geoBefore: before, geoAfter: after.clone)

proc projSettings*(p: Project): ProjSettings =
  ProjSettings(title: p.title, sky: p.sky, music: p.music, musicVolume: p.musicVolume,
               autoBake: p.autoBake, ambient: p.ambient, softShadows: p.softShadows,
               bounces: p.bounces, bounceStrength: p.bounceStrength, bounceTint: p.bounceTint,
               autoBounce: p.autoBounce, fitLight: p.fitLight, skyGrade: p.skyGrade, fog: p.fog, texFilters: p.texFilters)

proc editProject*(a: App, label: string, before: ProjSettings, merge = "") =
  ## After a change to the level's settings: saves them and leaves an undo
  ## step. Further changes from the same widget while it's still focused or
  ## dragged (merge = its id) amend that step, so typing a name is one step.
  let after = a.proj.projSettings
  if after == before: return
  a.proj.save()
  if merge.len > 0 and merge == a.mergeLive and a.redoStack.len == 0 and a.undoStack.len > 0 and
     a.undoStack[^1].kind == ckProject and a.undoStack[^1].merge == merge:
    if after == a.undoStack[^1].projBefore:
      # Edited back to where it started: no step left.
      discard a.undoStack.pop
      a.cleanAt = min(a.cleanAt, a.undoStack.len)
    else:
      a.undoStack[^1].projAfter = after
  else:
    a.push Cmd(label: label, kind: ckProject, merge: merge, projBefore: before, projAfter: after)
  a.mergeLive = merge

proc endMerge*(a: App) =
  ## Once a frame: a widget that let go (lost focus, drag released) ends its step.
  if a.mergeLive.len > 0 and a.ui.focusId != a.mergeLive and a.ui.activeId != a.mergeLive:
    a.mergeLive = ""

proc visState*(a: App): VisState =
  for o in a.objects:
    if o.hidden: result.objs.add o
    if o.shown: result.shownObjs.incl o
    if o.locked: result.lockedObjs.incl o
    if o.coll != 0: result.objColl[o] = o.coll
  if a.geo != nil:
    for i, p in a.geo.pieces:
      if p.hidden: result.pieces.incl i.int32
      if p.locked: result.lockedPieces.incl i.int32
      if p.coll != 0: result.pieceColl[i.int32] = p.coll
  result.layers = a.layerHidden
  result.locked = a.layerLocked
  result.colls = a.colls

proc sameVis(x, y: VisState): bool =
  if x.pieces != y.pieces or x.layers != y.layers or x.locked != y.locked or
     x.objs.len != y.objs.len or x.shownObjs != y.shownObjs: return false
  if x.lockedObjs != y.lockedObjs or x.lockedPieces != y.lockedPieces or x.colls != y.colls or
     x.objColl != y.objColl or x.pieceColl != y.pieceColl: return false
  for o in x.objs:
    if o notin y.objs: return false
  true

proc settleMapSelection*(a: App)

proc setVis(a: App, s: VisState) =
  var hidden: HashSet[pointer]
  for o in s.objs: hidden.incl cast[pointer](o)
  for o in a.objects:
    o.hidden = cast[pointer](o) in hidden
    o.shown = o in s.shownObjs
    o.locked = o in s.lockedObjs
    o.coll = s.objColl.getOrDefault(o)
  if a.geo != nil:
    for i in 0 ..< a.geo.pieces.len:
      a.geo.pieces[i].hidden = i.int32 in s.pieces
      a.geo.pieces[i].locked = i.int32 in s.lockedPieces
      a.geo.pieces[i].coll = s.pieceColl.getOrDefault(i.int32)
    a.geo.bump()
  a.layerHidden = s.layers
  a.layerLocked = s.locked
  a.colls = s.colls
  a.settleMapSelection()

proc pushVisibility*(a: App, label: string, before: VisState) =
  ## After hiding, showing, locking or unlocking: one undo step, if anything changed.
  let after = a.visState
  if not sameVis(before, after):
    a.push Cmd(label: label, kind: ckVisibility, visBefore: before, visAfter: after)

proc removeFromList(a: App, o: LevelObject) =
  let i = a.objects.find(o)
  if i >= 0: a.objects.delete(i)

proc refreshRooms*(a: App) =
  ## The game level's AI rooms in the views, scaled as Level Rescale left the
  ## geometry (Geometry.origScale): read again only when that changes.
  if a.proj == nil: return
  let key = if a.geo != nil and a.geo.origMoved: $a.geo.origScaleNow & " " & $a.geo.origOffset else: ""
  if key == a.roomsKey: return
  a.roomsKey = key
  if not fileExists(a.proj.bnvDae): return
  try:
    var scene = readDae(a.proj.bnvDae)
    if a.geo != nil and a.geo.origMoved: scene.rescale(a.geo.origScaleNow, a.geo.origOffset)
    a.rend.setRooms(scene)
  except CatchableError as e: a.say("Could not read rooms: " & e.msg, true)

proc applyCmd(a: App, c: Cmd, undo: bool) =
  if undo:
    for i in countdown(c.extra.high, 0): a.applyCmd(c.extra[i], true)
  case c.kind
  of ckEdit:
    for i, o in c.objs: o.restore(if undo: c.before[i] else: c.after[i])
  of ckAdd, ckRemove:
    let removing = (c.kind == ckAdd) == undo
    if removing:
      for o in c.objs:
        discard o.detach()
        o.selected = false
        a.removeFromList(o)
    else:
      for i in countdown(c.objs.high, 0): c.objs[i].attach(c.indices[i])
      for o in c.objs: a.objects.add o
  of ckProject:
    let p = a.proj
    let s = if undo: c.projBefore else: c.projAfter
    if s.music != p.music: a.musicUndone = true
    elif s.musicVolume != p.musicVolume: setMusicVolume(s.musicVolume)
    (p.title, p.sky, p.music, p.musicVolume, p.autoBake, p.ambient, p.softShadows, p.skyGrade, p.fog) =
      (s.title, s.sky, s.music, s.musicVolume, s.autoBake, s.ambient, s.softShadows, s.skyGrade, s.fog)
    (p.bounces, p.bounceStrength, p.bounceTint, p.autoBounce, p.fitLight) =
      (s.bounces, s.bounceStrength, s.bounceTint, s.autoBounce, s.fitLight)
    p.texFilters = s.texFilters
    p.save()
  of ckVisibility: a.setVis(if undo: c.visBefore else: c.visAfter)
  of ckGeometry, ckSelect: discard
  let g = if undo: c.geoBefore else: c.geoAfter
  if g != nil:
    let v = a.geo.version
    a.geo = g.clone
    a.geo.version = v + 1
    a.refreshRooms()
    a.selPieces.clear()
    a.mapExtraPieces.clear()
    a.selFaces.clear()
    a.selHandles.clear()
  if not undo:
    for e in c.extra: a.applyCmd(e, false)
  if c.hasGroups:
    a.groups = if undo: c.grpBefore else: c.grpAfter
    a.groupsRecorded = a.groups
    a.refreshOpenSet()
  if c.hasSel: a.setSel(if undo: c.selBefore else: c.selAfter)
  a.fieldObj = nil

proc restoreTextures*(a: App)
proc dropUnusedAdopted*(a: App): seq[string]

proc undoTextures(a: App): string =
  ## After an undo or redo: copies the faces need back, unused copies gone.
  a.restoreTextures()
  let gone = a.dropUnusedAdopted()
  if gone.len > 0: result = " (removed the unused texture " & gone.join(", ") & ")"

proc undo*(a: App) =
  if a.undoStack.len == 0: return
  let c = a.undoStack.pop
  a.applyCmd(c, undo = true)
  let note = a.undoTextures()
  inc objEpoch
  a.storeLinkSigs()
  a.redoStack.add c
  a.selRecorded = a.currentSel
  a.selSeenPush = a.pushCount
  a.say "Undo " & c.label & note

proc redo*(a: App) =
  if a.redoStack.len == 0: return
  let c = a.redoStack.pop
  a.applyCmd(c, undo = false)
  let note = a.undoTextures()
  inc objEpoch
  a.storeLinkSigs()
  a.undoStack.add c
  a.selRecorded = a.currentSel
  a.selSeenPush = a.pushCount
  a.say "Redo " & c.label & note

proc plural(n: int, one, many: string): string = &"{n} " & (if n == 1: one else: many)

proc selLabel(before, after: SelState): string =
  ## Names a selection step like TrenchBroom's SelectionCommand.
  if after.objs.len == 0 and after.pieces.len == 0 and after.faces.len == 0: return "Select None"
  var objsIn, objsOut = 0
  for o in after.objs:
    if o notin before.objs: inc objsIn
  for o in before.objs:
    if o notin after.objs: inc objsOut
  let piecesIn = (after.pieces - before.pieces).len
  let piecesOut = (before.pieces - after.pieces).len
  let facesIn = (after.faces - before.faces).len
  let facesOut = (before.faces - after.faces).len
  if objsIn + piecesIn > 0: "Select " & plural(objsIn + piecesIn, "Object", "Objects")
  elif facesIn > 0: "Select " & plural(facesIn, "Face", "Faces")
  elif objsOut + piecesOut > 0: "Deselect " & plural(objsOut + piecesOut, "Object", "Objects")
  else: "Deselect " & plural(facesOut, "Face", "Faces")

proc recordSelection*(a: App) =
  ## Once a frame, outside drags: a selection change becomes its own undo
  ## step, and a command pushed since the last call remembers the selection
  ## before and after it, so undoing an edit puts its selection back.
  if a.proj == nil or a.drag.kind != dkNone or a.press.active: return
  let cur = a.currentSel
  if a.pushCount != a.selSeenPush:
    if a.undoStack.len > 0:
      a.undoStack[^1].hasSel = true
      a.undoStack[^1].selBefore = a.selRecorded
      a.undoStack[^1].selAfter = cur
  elif not sameSel(cur, a.selRecorded):
    a.push Cmd(label: selLabel(a.selRecorded, cur), kind: ckSelect, hasSel: true,
               selBefore: a.selRecorded, selAfter: cur)
  a.selSeenPush = a.pushCount
  a.selRecorded = cur

# --- textures ---------------------------------------------------------------------------------

proc texturePath*(a: App, name: string): string =
  if a.proj == nil: return ""
  if name.startsWith("_marker"): a.proj.markersDir / name & ".tga"
  else: a.proj.imagesDir / name & ".tga"

proc collectionCopy*(a: App, name: string): string =
  ## The texture's image in a collection outside the level (a game level's or
  ## a picture collection's, enabled or not), else "".
  for c in a.texCollections:
    if c.ready and c.level != 0 and fileExists(c.dir / name & ".tga"): return c.dir / name & ".tga"

proc textureFile*(a: App, name: string): string =
  ## Where a listed texture's image is: the project's, or else a collection's.
  result = a.texturePath(name)
  if fileExists(result): return
  let copy = a.collectionCopy(name)
  if copy.len > 0: return copy

proc migrateLevelCollection(a: App) =
  ## A project from before "This level" went (id "level"): the game levels
  ## its own textures come from are enabled in its place, the level's own
  ## first; what no game level has is under Custom textures.
  let p = a.proj
  let at = p.textureCollections.find("level")
  if at < 0: return
  p.textureCollections.delete(at)
  var need: HashSet[string]
  for t in a.textures:
    if t notin p.customTextures: need.incl t
  var ids: seq[string]
  if not p.scratch: ids.add "game:" & $p.levelNumber
  for c in a.texCollections:
    if c.level > 0 and c.id notin ids and c.textures.anyIt(it in need): ids.add c.id
  var i = at
  for id in ids:
    if id notin p.textureCollections and a.texCollections.anyIt(it.id == id):
      p.textureCollections.insert(id, i)
      inc i
  if "custom" notin p.textureCollections: p.textureCollections.insert("custom", i)
  p.save()

proc refreshCollections*(a: App) =
  ## Rereads what each collection holds; the textures of enabled ones get
  ## thumbnails.
  a.texCollections.setLen 0
  a.texAnimated.clear()
  if a.proj == nil: return
  let p = a.proj
  # Animated textures' frames (texanim.nim), for caches and projects made before them.
  var gameDirs: seq[string]
  for n in a.cfg.gameLevels:
    ensureLevelAnims(a.cfg, n)
    gameDirs.add levelTexturesDir(n)
  ensureProjectAnims(a.cfg, p, gameDirs)
  for n in a.cfg.gameLevels:
    var c = TexCollection(id: "game:" & $n, name: "Level " & $n, level: n, dir: levelTexturesDir(n),
                          ready: levelTexturesReady(n))
    if c.ready:
      for f in walkFiles(c.dir / "*.tga"): c.textures.add f.splitFile.name
      c.textures.sort
    elif n == p.levelNumber and not p.scratch:
      # The level's own, not in the cache yet: its textures, which the import put in env/images.
      c.dir = p.imagesDir
      c.ready = true
      for t in a.textures:
        if t notin p.customTextures: c.textures.add t
    a.texCollections.add c
  if fileExists(a.cfg.gameData / "level0_Final.dat"):
    # The menu's background pictures: level 0 has them, so every player does.
    var c = TexCollection(id: UiCollection, name: "UI backgrounds", level: UiLevel, dir: uiTexturesDir(),
                          ready: uiTexturesReady())
    if c.ready:
      for f in walkFiles(c.dir / "*.tga"): c.textures.add f.splitFile.name
      c.textures.sort
    a.texCollections.add c
  for src in p.textureSources:
    # A picture file or a folder of them, turned into textures in the cache.
    let name = if dirExists(src) or not fileExists(src) and src.splitFile.ext.len == 0: src.lastPathPart & "/"
               else: src.extractFilename
    var c = TexCollection(id: SourcePrefix & src, name: name, level: PictureLevel, dir: sourceTexturesDir(src),
                          ready: sourceTexturesReady(src), source: src)
    if c.ready:
      for f in walkFiles(c.dir / "*.tga"): c.textures.add f.splitFile.name
      c.textures.sort
    a.texCollections.add c
  # The project's own textures: imported ones, and any no collection has (a
  # level made before textures stayed in their collections keeps its copies,
  # listed under the collection that has them).
  var inCollection: HashSet[string]
  for c in a.texCollections:
    for t in c.textures: inCollection.incl t
  var custom: seq[string]
  for t in a.textures:
    if t in p.customTextures or t notin inCollection: custom.add t
  a.texCollections.insert(TexCollection(id: "custom", name: "Custom textures", dir: p.imagesDir, ready: true,
                                        textures: custom), 0)
  a.migrateLevelCollection()
  for c in a.texCollections:
    if not c.ready or not dirExists(c.dir / "anim"): continue
    let listed = c.textures.toHashSet
    for d in walkDirs(c.dir / "anim" / "*"):
      let name = d.lastPathPart
      if name notin listed or name in a.texAnimated: continue
      let an = readTexAnim(c.dir / name & ".tga")
      if an.frames > 1: a.texAnimated[name] = an
  a.thumbsLoaded = false

proc enabledTextures*(a: App): seq[(string, int)] =
  ## The enabled collections' textures, each once: (name, index in texCollections).
  if a.proj == nil: return
  var seen: HashSet[string]
  for id in a.proj.textureCollections:
    for ci, c in a.texCollections:
      if c.id == id and c.ready:
        for t in c.textures:
          if not seen.containsOrIncl(t): result.add (t, ci)

proc pictureCollectionHas(a: App, name: string): bool =
  ## A picture file or folder's collection has it (a texture the game doesn't).
  for c in a.texCollections:
    if c.level == PictureLevel and c.ready and fileExists(c.dir / name & ".tga"): return true

proc hasTexture*(a: App, name: string): bool =
  ## The level's own (env/images), or a collection's: what Build can find (project.textureImage).
  name in a.textures or a.collectionCopy(name).len > 0

proc adoptTexture*(a: App, name: string) =
  ## A picture collection's texture was used: the level gets its own copy (the
  ## game doesn't have it; Build packs env/images). A game level's stays in
  ## its collection: the views and Build read it there.
  if name in a.textures or a.proj == nil: return
  if not fileExists(a.texturePath(name)) and not a.pictureCollectionHas(name): return
  let dst = a.texturePath(name)
  try:
    let src = a.textureFile(name)
    if not fileExists(dst):
      createDir(dst.parentDir)   # A level made with no textures has no env/images yet.
      copyFile(src, dst)
      copyTexAnim(src, dst)   # An animated texture's other frames.
      # Recorded: the copy goes again once no face uses it (dropUnusedAdopted).
      if src != dst and not name.startsWith("_marker") and name notin a.proj.adoptedTextures:
        a.proj.adoptedTextures.add name
        a.proj.save()
    a.textures.add name
    a.textures.sort
    # From a picture file or folder: it's one of the level's custom textures now.
    for c in a.texCollections:
      if c.level == PictureLevel and src.parentDir == c.dir and name notin a.proj.customTextures:
        a.proj.customTextures.add name
        # Its picture, for Refresh and Live editing once the collection is gone.
        let files = sourcePictures(c.source)
        let i = sourceTextureNames(files).find(name)
        if i >= 0: a.proj.textureOrigins[name] = files[i]
        a.proj.save()
        break
    let keep = a.thumbsLoaded
    a.refreshCollections()
    a.thumbsLoaded = keep   # It has its thumbnail already.
  except CatchableError as e: a.say("Could not copy texture " & name & ": " & e.msg, true)

var savedTexPath: string
var savedTexTime: Time
var savedTex: HashSet[string]

proc savedTextures(a: App): (bool, HashSet[string]) =
  ## The textures the faces in geometry.json use, as last saved; false when
  ## it can't be read.
  let path = a.proj.geometryPath
  if not fileExists(path): return (true, initHashSet[string]())
  try:
    let t = getLastModificationTime(path)
    if path != savedTexPath or t != savedTexTime:
      var s: HashSet[string]
      for f in loadGeometry(path).faces: s.incl f.texture
      (savedTexPath, savedTexTime, savedTex) = (path, t, s)
    result = (true, savedTex)
  except CatchableError:
    result = (false, initHashSet[string]())

proc dropUnusedAdopted*(a: App): seq[string] =
  ## Removes the copies adoptTexture made that no face uses, in the geometry
  ## being edited or in the saved one, and that a collection still has (a face
  ## that takes one again gets it back: restoreTextures). Returns their names.
  if a.proj == nil or a.geo == nil or a.proj.adoptedTextures.len == 0: return
  var used: HashSet[string]
  for f in a.geo.faces: used.incl f.texture
  let unused = a.proj.adoptedTextures.filterIt(it notin used)
  if unused.len == 0: return
  let (ok, saved) = a.savedTextures
  if not ok: return
  for t in unused:
    if t in saved or a.collectionCopy(t).len == 0: continue
    try:
      removeFile(a.texturePath(t))
      removeTexAnim(a.texturePath(t))
    except OSError as e:
      a.say("Could not remove the texture " & t & ": " & e.msg, true)
      continue
    result.add t
  if result.len == 0: return
  let gone = result.toHashSet
  a.proj.adoptedTextures.keepItIf(it notin gone)
  a.proj.customTextures.keepItIf(it notin gone)
  a.proj.save()
  a.textures.keepItIf(it notin gone)
  let keep = a.thumbsLoaded
  a.refreshCollections()
  a.thumbsLoaded = keep   # The collections' tiles show the same thumbnails.

var restoredGeo: Geometry
var restoredVersion = -1

proc restoreTextures*(a: App) =
  ## Faces with a texture the level has no copy of (a Redo after the copy
  ## went, a paste) get the copy back from a collection.
  if a.proj == nil or a.geo == nil: return
  if restoredGeo == a.geo and restoredVersion == a.geo.version: return
  (restoredGeo, restoredVersion) = (a.geo, a.geo.version)
  let known = a.textures.toHashSet
  var missing: HashSet[string]
  for f in a.geo.faces:
    if f.texture notin known and f.texture != "NONE" and not f.texture.startsWith("_marker") and
       not f.isMarkerFace and not f.isInvisibleFace:
      missing.incl f.texture
  for t in missing:
    if fileExists(a.texturePath(t)) or a.pictureCollectionHas(t):
      a.adoptTexture(t)
      a.rend.forgetMissingTexture(a.texturePath(t))

proc density*(a: App, tex: string): float32 =
  if tex notin a.densities: a.densities[tex] = a.geo.textureDensity(tex)
  a.densities[tex]

proc densityFn*(a: App): proc(tex: string): float32 =
  let app = a
  result = proc(tex: string): float32 = app.density(tex)

proc updateFaceTemplate*(a: App) =
  ## Keeps faceTemplate in step with the last selected face (lastFace), so
  ## edits made to it while it stays selected count too.
  if a.geo == nil or a.lastFace notin a.selFaces or a.lastFace notin 0 .. a.geo.faces.high: return
  let f = a.geo.faces[a.lastFace]
  var t = attrOf(f)
  t.frame = a.geo.texFrame(f, a.density(f.texture))
  t.model = ""   # new geometry drawn in its look isn't part of an imported model
  a.faceTemplate = t

proc newFaceAttr*(a: App): FaceAttr =
  ## How faces of geometry drawn from scratch look: like the last selected
  ## face, else plain with the texture browser's current texture.
  if a.faceTemplate.texture.len > 0: a.faceTemplate else: defaultAttr(a.currentTexture)

proc thumbImage(t: TgaImage): Image =
  ## A texture's Texture Browser tile: see-through pixels over a checkerboard,
  ## as image editors show them (8 squares across, whatever the texture's
  ## size); square, at the texture's own size up to the largest zoom.
  var img = newImage(t.width, t.height)
  let cell = max(1, max(t.width, t.height) div 8)
  for i in 0 ..< t.width * t.height:
    let al = t.rgba[i * 4 + 3].int
    let bg = if ((i mod t.width) div cell + (i div t.width) div cell) mod 2 == 0: 200 else: 120
    proc ch(c: uint8): uint8 = uint8((c.int * al + bg * (255 - al)) div 255)
    img.data[i] = rgbx(ch(t.rgba[i * 4]), ch(t.rgba[i * 4 + 1]), ch(t.rgba[i * 4 + 2]), 255)
  let side = clamp(max(t.width, t.height), 1, MaxTexThumb.int)
  result = if t.width == side and t.height == side: img else: img.resize(side, side)

proc loadThumbnails*(a: App) =
  ## Texture browser thumbnails go into the UI atlas (one upload).
  if a.thumbsLoaded: return
  a.thumbsLoaded = true
  let sk = a.sk
  if sk.builder == nil: sk.builder = newAtlasBuilderFromAtlas(sk.atlas, sk.image)
  var names = a.textures
  var listed = names.toHashSet
  for (name, _) in a.enabledTextures:
    if not listed.containsOrIncl(name): names.add name
  # Used lists the level's textures from disabled collections too.
  if a.geo != nil:
    for f in a.geo.faces:
      if f.texture != "NONE" and not f.texture.startsWith("_marker") and not listed.containsOrIncl(f.texture) and
         a.collectionCopy(f.texture).len > 0:
        names.add f.texture
  for name in names:
    let key = "tex:" & name
    try:
      let data = readFile(a.textureFile(name))
      a.texSizes[name] = tgaSize(data)
      if key in sk.atlas.entries and name in a.texAlpha: continue
      let t = readTga(data)
      a.texAlpha[name] = t.seeThrough
      if key in sk.atlas.entries: continue
      let thumb = thumbImage(t)
      if not sk.builder.addImage(key, thumb):
        sk.builder.growAtlas(sk.builder.size * 2)
        discard sk.builder.addImage(key, thumb)
    except CatchableError: discard
  sk.image = sk.builder.atlasImage
  sk.atlas = sk.builder.atlas
  sk.uploadAtlas()

proc reloadThumbnail*(a: App, name: string) =
  ## A texture's TGA changed: its tile, size and alpha are read again. A tile
  ## of the same size is drawn over the old one; another size gets a new place.
  if not a.thumbsLoaded: return   # They're all read on the next draw.
  let key = "tex:" & name
  let t = readTga(readFile(a.textureFile(name)))
  a.texSizes[name] = (t.width, t.height)
  a.texAlpha[name] = t.seeThrough
  let thumb = thumbImage(t)
  let sk = a.sk
  if sk.builder == nil: sk.builder = newAtlasBuilderFromAtlas(sk.atlas, sk.image)
  let e = sk.atlas.entries.getOrDefault(key)
  if key in sk.atlas.entries and e.width == thumb.width and e.height == thumb.height:
    sk.builder.atlasImage.draw(thumb, translate(vec2(e.x.float32, e.y.float32)), OverwriteBlend)
  elif not sk.builder.addImage(key, thumb):
    sk.builder.growAtlas(sk.builder.size * 2)
    discard sk.builder.addImage(key, thumb)
  sk.image = sk.builder.atlasImage
  sk.atlas = sk.builder.atlas
  sk.uploadAtlas()

proc textureOrigin*(a: App, name: string): tuple[file: string, copies: seq[string]] =
  ## The file a texture is made from, and its TGA copies made from it: the
  ## picture of a file or folder collection, the picture an import took, else
  ## the texture's own TGA (copies empty: there's nothing to convert). An
  ## imported texture whose picture isn't known (imported before Catwalk kept
  ## it, or the picture moved) gives file "": see textureOriginGuesses.
  if a.proj == nil: return
  var copies: seq[string]
  let own = a.texturePath(name)
  if fileExists(own): copies.add own
  for c in a.texCollections:
    if c.level == PictureLevel and c.ready and name in c.textures:
      let files = sourcePictures(c.source)
      let i = sourceTextureNames(files).find(name)
      if i >= 0:
        copies.add c.dir / name & ".tga"
        return (files[i], copies)
  let o = a.proj.textureOrigins.getOrDefault(name)
  if o.len > 0 and fileExists(o): return (o, copies)
  if name in a.proj.customTextures: return ("", copies)
  (a.textureFile(name), @[])

proc textureOriginGuesses*(a: App, name: string): seq[string] =
  ## Pictures an imported texture may have been made from: those its name
  ## comes from (CW_<NAME>, with or without a _2, _3... ending), in the
  ## project's folder and its subfolders (not Catwalk's own) and in the
  ## folder textures were last imported from.
  if a.proj == nil: return
  var bases = @[name]
  let us = name.rfind('_')
  if us > 3 and us < name.high and name[us + 1 .. ^1].allCharsInSet(Digits): bases.add name[0 ..< us]
  proc matches(f: string): bool =
    f.isPictureFile and ("CW_" & safeName(f)) in bases
  var hits: seq[string]
  const Own = ["env", "build", "oni", "objects", "classes", "IGMD", "sky", "sounds"]
  for k, f in walkDir(a.proj.dir):
    if k in {pcFile, pcLinkToFile}:
      if matches(f): hits.add f
    elif k == pcDir and f.lastPathPart notin Own:
      for g in walkDirRec(f):
        if matches(g): hits.add g
  let dir = a.cfg.importDirs.getOrDefault("textures")
  if dir.len > 0 and dirExists(dir):
    for k, f in walkDir(dir):
      if k in {pcFile, pcLinkToFile} and matches(f): hits.add f
  var seen: HashSet[string]
  for f in hits:
    let full = try: f.expandFilename except OSError: f
    if not seen.containsOrIncl(full): result.add full
  result.sort

proc setTextureOrigin*(a: App, name, file: string) =
  ## Keeps the picture an imported texture is made from (project.json).
  if a.proj == nil or a.proj.textureOrigins.getOrDefault(name) == file: return
  a.proj.textureOrigins[name] = file
  a.proj.save()

proc loadSkyPreview*(a: App, path: string, maxW, maxH: float32, key = "") =
  ## The picture's preview goes into the UI atlas, once, under key (default:
  ## path). A picture that can't be read gets no entry in skyPreviews.
  let key = if key.len > 0: key else: path
  if key in a.skyPreviews: return
  try:
    if path.splitFile.ext.toLowerAscii.strip(chars = {'.'}) notin DirectFormats or
       not fileExists(path): return
    let t = readPicture(path)
    if t.width == 0 or t.height == 0: return
    let k = min(1'f32, min(maxW / t.width.float32, maxH / t.height.float32))
    let (w, h) = (max(1, int(t.width.float32 * k)), max(1, int(t.height.float32 * k)))
    # The atlas holds device pixels.
    let sc = a.sk.atlasScale.float
    let thumb = t.resized(max(1, int(w.float * sc)), max(1, int(h.float * sc)))
    var img = newImage(thumb.width, thumb.height)
    for i in 0 ..< thumb.width * thumb.height:
      img.data[i] = rgbx(thumb.rgba[i * 4], thumb.rgba[i * 4 + 1], thumb.rgba[i * 4 + 2], 255)
    let sk = a.sk
    if sk.builder == nil: sk.builder = newAtlasBuilderFromAtlas(sk.atlas, sk.image)
    if not sk.builder.addImage("skysrc:" & key, img):
      sk.builder.growAtlas(sk.builder.size * 2)
      discard sk.builder.addImage("skysrc:" & key, img)
    sk.image = sk.builder.atlasImage
    sk.atlas = sk.builder.atlas
    sk.uploadAtlas()
    a.skyPreviews[key] = (w, h, t.width, t.height)
  except CatchableError: discard

proc texSizeText*(a: App, name: string): string =
  ## "256×128", or "" when the texture's size isn't known.
  if name notin a.texSizes: return ""
  let (w, h) = a.texSizes[name]
  $w & "×" & $h

include dock

# --- project loading and saving ------------------------------------------------------------------

proc frameAll*(a: App)

# Editor state kept outside the projects: the window layout (one for all maps)
# and where each map's 3D camera was left.
proc layoutPath(): string = configPath().parentDir / "layout.json"
proc camerasPath(): string =
  when defined(windows): configPath().parentDir / "cameras.json"
  else:
    let state = getEnv("XDG_STATE_HOME", getHomeDir() / ".local/state")
    state / "catwalk" / "cameras.json"

proc readJson(path: string): JsonNode =
  try: parseFile(path) except CatchableError: newJObject()

proc loadLayout*(a: App) =
  let j = readJson(layoutPath())
  if j.kind != JObject: return
  if j.hasKey("layout"):
    for l in PaneLayout:
      if $l == j["layout"].getStr: a.layout = l
  a.splitX = j{"splitX"}.getFloat(a.splitX).float32
  a.splitY = j{"splitY"}.getFloat(a.splitY).float32
  a.dock = dockFromJson(j{"dock"})
  if j{"dockVersion"}.getInt < 2:
    # Saved before Texture Collections existed: it goes with the Texture Browser.
    let l = a.dock.leafOf(pkTextureBrowser)
    if l != nil and a.dock.leafOf(pkTextureCollections) == nil: l.tabs.add pkTextureCollections
  if j{"dockVersion"}.getInt < 3:
    # Saved before the Sound Browser existed: it goes with the other browsers.
    for k in [pkEntityBrowser, pkTextureBrowser]:
      let l = a.dock.leafOf(k)
      if l != nil and a.dock.leafOf(pkSoundBrowser) == nil: l.tabs.add pkSoundBrowser
  a.texGroup = j{"textureGroup"}.getBool(true)
  if j{"textureGroupsClosed"} != nil and j["textureGroupsClosed"].kind == JArray:
    a.texClosed.clear()
    for g in j["textureGroupsClosed"]: a.texClosed.incl g.getStr
  a.entityBrowserH = j{"entityBrowserH"}.getFloat(a.entityBrowserH).float32
  a.classListFolded = j{"classListFolded"}.getBool(false)
  if j{"classFolded"} != nil and j["classFolded"].kind == JArray:
    for n in j["classFolded"]: a.classFolded.incl n.getStr
  if j{"propFolds"} != nil and j["propFolds"].kind == JObject:
    for k, v in j["propFolds"]: a.propFolds[k] = v.getBool
  # Saved under a new name since step 6 became the default (the old one was mostly 0).
  a.entityPreview = clamp(j{"entityPreviewSize"}.getFloat(a.entityPreview), 0, 1)
  a.texThumb = clamp(j{"texThumb"}.getFloat(a.texThumb), MinTexThumb, MaxTexThumb).float32
  if j{"codeFontSize"}.getInt in CodeFontSizes: a.codeFontSize = j{"codeFontSize"}.getInt
  a.scriptSoundAutoplay = j{"scriptSoundAutoplay"}.getBool(false)
  a.scriptBslPreview = j{"scriptBslPreview"}.getBool(true)
  a.scriptSoundVolume = clamp(j{"scriptSoundVolume"}.getFloat(1.0), 0, 1)
  a.flySpeed = clamp(j{"flySpeed"}.getFloat(a.flySpeed), MinFlySpeed, MaxFlySpeed).float32
  for m in RenderMode:
    if $m == j{"renderMode"}.getStr: a.opts.mode = m
  if j{"realtimePreview"} != nil and j["realtimePreview"].kind == JArray:
    var parts: set[PreviewPart]
    for n in j["realtimePreview"]:
      for p in PreviewPart:
        if $p == n.getStr: parts.incl p
    if parts != {}: a.previewParts = parts
  a.showGizmos = j{"gizmos"}.getBool(a.showGizmos)
  a.opts.decalsUnlit = j{"decalsUnlit"}.getBool(a.opts.decalsUnlit)
  a.showPolyCount = j{"polyCount"}.getBool(a.showPolyCount)
  if j{"ratioLocks"} != nil and j["ratioLocks"].kind == JArray:
    a.ratioLocks.clear()
    for n in j["ratioLocks"]: a.ratioLocks.incl n.getStr
  a.toolBarColumns = clamp(j{"toolBarColumns"}.getInt(a.toolBarColumns), 1, 3)
  a.toolBarHidden = j{"toolBarHidden"}.getBool(a.toolBarHidden)
  a.toolBarButton = clamp(j{"toolBarButton"}.getInt(a.toolBarButton), 24, 64)
  a.uvLock = j{"uvLock"}.getBool(a.uvLock)
  a.shapeGroup = j{"groupShapes"}.getBool(a.shapeGroup)
  a.spinInner = j{"spinInnerInvisible"}.getBool(a.spinInner)
  a.arraySnap = j{"arraySnap"}.getBool(a.arraySnap)
  a.arraySnapEnds = j{"arraySnapEnds"}.getBool(a.arraySnapEnds)
  a.arrayFixed = j{"arrayFixed"}.getBool(a.arrayFixed)
  a.gizmoLocal = j{"gizmoLocal"}.getBool(a.gizmoLocal)
  a.multiSnap = j{"multisurfaceSnap"}.getBool(a.multiSnap)
  a.uvView.height = clamp(j{"uvViewHeight"}.getFloat(a.uvView.height), MinUvViewH, MaxUvViewH).float32
  let ug = j{"uvGrid"}
  if ug != nil and ug.kind == JArray and ug.len == 2:
    for i in 0 .. 1: a.uvView.grid[i] = clamp(ug[i].getInt(1), 1, MaxUvGrid)
  if j{"gizmosHidden"} != nil and j["gizmosHidden"].kind == JArray:
    a.gizmoHidden.clear()
    for n in j["gizmosHidden"]: a.gizmoHidden.incl n.getStr
  a.showEditorOnly = j{"editorOnly"}.getBool(a.showEditorOnly)
  if j{"editorOnlyParts"} != nil and j["editorOnlyParts"].kind == JArray:
    var parts: set[EditorOnlyPart]
    for n in j["editorOnlyParts"]:
      for p in EditorOnlyPart:
        if $p == n.getStr: parts.incl p
    if parts != {}: a.editorOnlyParts = parts
  a.notesRange = clamp(j{"notesRange"}.getFloat(a.notesRange), MinNotesRange, MaxNotesRange).float32
  a.photoNoKonoko = not j{"photoKonokoGeneric"}.getBool(not a.photoNoKonoko)
  a.previewSoundVolume = clamp(j{"realtimeSoundVolume"}.getFloat(a.previewSoundVolume), 0, 1)
  a.previewMusicVolume = clamp(j{"realtimeMusicVolume"}.getFloat(a.previewMusicVolume), 0, 1)
  let w = j{"window"}
  if w != nil and w.kind == JObject:
    a.winPos = ivec2(w{"x"}.getInt.int32, w{"y"}.getInt.int32)
    a.winSize = ivec2(w{"width"}.getInt.int32, w{"height"}.getInt.int32)
    a.winMaximized = w{"maximized"}.getBool
  if j{"soundGroupsOpen"} != nil and j["soundGroupsOpen"].kind == JArray:
    a.soundOpen = {}
    for n in j["soundGroupsOpen"]:
      for g in SoundGroup:
        if $g == n.getStr: a.soundOpen.incl g
  a.soundUsedOnly = j{"soundUsedOnly"}.getBool(a.soundUsedOnly)
  if j.hasKey("entityGroupsOpen"):
    a.browserOpen.clear()
    for g in j["entityGroupsOpen"]: a.browserOpen.incl g.getStr
    if "Generic" in a.browserOpen:   # one group before the categories
      for c in Categories: a.browserOpen.incl c.generic

proc saveLayout*(a: App) =
  try:
    createDir(layoutPath().parentDir)
    writeFile(layoutPath(), pretty(%*{"layout": $a.layout, "splitX": a.splitX, "splitY": a.splitY,
      "dock": a.dock.toJson, "dockVersion": 3, "textureGroup": a.texGroup,
      "textureGroupsClosed": a.texClosed.toSeq.sorted, "entityBrowserH": a.entityBrowserH,
      "classListFolded": a.classListFolded, "classFolded": a.classFolded.toSeq.sorted, "propFolds": a.propFolds,
      "entityPreviewSize": a.entityPreview, "texThumb": a.texThumb, "codeFontSize": a.codeFontSize, "scriptSoundAutoplay": a.scriptSoundAutoplay, "scriptBslPreview": a.scriptBslPreview, "scriptSoundVolume": a.scriptSoundVolume, "entityGroupsOpen": a.browserOpen.toSeq.sorted,
      "soundGroupsOpen": a.soundOpen.toSeq.mapIt($it), "soundUsedOnly": a.soundUsedOnly,
      "flySpeed": a.flySpeed, "renderMode": $a.opts.mode,
      "realtimePreview": a.previewParts.toSeq.mapIt($it),
      "gizmos": a.showGizmos, "gizmosHidden": a.gizmoHidden.toSeq.sorted, "ratioLocks": a.ratioLocks.toSeq.sorted,
      "toolBarColumns": a.toolBarColumns, "toolBarHidden": a.toolBarHidden, "toolBarButton": a.toolBarButton, "decalsUnlit": a.opts.decalsUnlit, "polyCount": a.showPolyCount,
      "uvLock": a.uvLock, "groupShapes": a.shapeGroup, "spinInnerInvisible": a.spinInner, "arraySnap": a.arraySnap, "arraySnapEnds": a.arraySnapEnds, "arrayFixed": a.arrayFixed, "gizmoLocal": a.gizmoLocal, "multisurfaceSnap": a.multiSnap, "uvViewHeight": a.uvView.height, "uvGrid": a.uvView.grid,
      "editorOnly": a.showEditorOnly, "editorOnlyParts": a.editorOnlyParts.toSeq.mapIt($it),
      "notesRange": a.notesRange, "photoKonokoGeneric": not a.photoNoKonoko,
      "realtimeSoundVolume": a.previewSoundVolume, "realtimeMusicVolume": a.previewMusicVolume, "window": {"x": a.winPos.x, "y": a.winPos.y,
        "width": a.winSize.x, "height": a.winSize.y, "maximized": a.winMaximized}}))
  except CatchableError as e: a.say("Could not save the layout: " & e.msg, true)

proc camera3D*(a: App): ptr Camera =
  for i in 0 .. 3:
    if a.views[i].cam.kind == vk3D: return addr a.views[i].cam
  for i in 0 .. 3:
    if a.views[i].last3D.fovY > 0: return addr a.views[i].last3D

proc saveCamera*(a: App) =
  ## Remembers the open map's 3D camera, keyed by its project folder.
  let cam = a.camera3D
  if a.proj == nil or cam == nil or a.proj.preview: return
  var j = readJson(camerasPath())
  if j.kind != JObject: j = newJObject()
  j[a.proj.dir] = %*{"pos": [cam.pos.x, cam.pos.y, cam.pos.z], "yaw": cam.yaw, "pitch": cam.pitch}
  try:
    createDir(camerasPath().parentDir)
    writeFile(camerasPath(), pretty(j))
  except CatchableError as e: a.say("Could not save the camera: " & e.msg, true)

proc restoreCamera(a: App) =
  let cam = a.camera3D
  if a.proj == nil or cam == nil: return
  let c = readJson(camerasPath()){a.proj.dir}
  if c == nil or c.kind != JObject: return
  let p = c{"pos"}
  if p == nil or p.kind != JArray or p.len != 3: return
  cam.pos = vec3(p[0].getFloat.float32, p[1].getFloat.float32, p[2].getFloat.float32)
  cam.yaw = c{"yaw"}.getFloat(cam.yaw).float32
  cam.pitch = c{"pitch"}.getFloat(cam.pitch).float32

proc refreshDecalPresets*(a: App)

proc closeProject*(a: App) =
  ## Leaves the open map, keeping its 3D camera for next time.
  if a.proj == nil: return
  forgetBakes()
  let preview = if a.proj.preview: a.proj.dir else: ""
  a.saveCamera()
  a.proj = nil
  a.liveTextures.clear()
  if preview.len > 0:
    try: removeDir(preview)
    except CatchableError: discard
  openSoundsDir = ""
  decalDirs = ("", particleCacheDir() / "classes")
  forgetDecalClasses()
  decalLandings.clear()
  a.refreshDecalPresets()
  a.ambientEdit = nil
  setProjectAmbients(@[])

# --- baked lighting ---------------------------------------------------------------------------

proc lightOn*(o: LevelObject): bool =
  ## A light's Enabled field (missing = on).
  o.node.xpath("OSD/Enabled").str.strip.toLowerAscii notin ["0", "false", "no", "off"]

proc lightDir*(o: LevelObject): Vec3 =
  ## A spot or directional light's direction: its forward axis.
  (objectMatrix(vec3(0, 0, 0), o.rot) * vec3(0, 0, 1)).normalize

proc spotAngles*(o: LevelObject): (float32, float32) =
  ## A spot light's half angles in degrees: where its light ends, and where it
  ## starts fading toward that edge (Angle is the full cone, Softness 0..1).
  proc num(path: string, default: float): float =
    try: parseFloat(o.node.xpath(path).str.strip) except ValueError: default
  let outer = clamp(num("OSD/Angle", 60), 1, 179).float32 / 2
  (outer, outer * (1 - clamp(num("OSD/Softness", 0.3), 0, 1).float32))

proc lightAnim*(o: LevelObject): CornerAnim =
  ## A light object's OSD/Animation, as a corner's animation would have it
  ## (color 0–255, before Intensity).
  proc num(path: string, default: float): float32 =
    try: parseFloat(o.node.xpath("OSD/Animation/" & path).str.strip).float32
    except ValueError: default.float32
  proc word(path: string): string = o.node.xpath("OSD/Animation/" & path).str.strip.toLowerAscii
  result.mode = case word("Mode")
                of "pulse": amPulse
                of "flicker": amFlicker
                else: amNone
  result.interp = case word("Interpolation")
                  of "linear": aiLinear
                  of "step": aiStep
                  else: aiSmooth
  let c = strutils.splitWhitespace(o.node.xpath("OSD/Animation/Color").str)
  if c.len == 3:
    for i in 0 .. 2:
      try: result.color[i] = uint8(clamp(parseFloat(c[i]), 0, 255))
      except ValueError: discard
  result.period = max(0.01'f32, num("Period", 2))
  result.offset = num("Offset", 0)
  result.seed = clamp(num("Seed", 0), 0, MaxAnimSeed.float32).uint32
  result.low = clamp(num("Min", 0), 0, 1)
  result.high = clamp(num("Max", 1), 0, 1)
  result.stability = clamp(num("Stability", 0), 0, 1)
  result.faultLen = max(0'f32, num("FaultLength", 1))

proc setLightAnim*(o: LevelObject, m: CornerAnim) =
  ## Writes m into the light's OSD/Animation (made if missing).
  let osd = o.node.xpath("OSD")
  if osd == nil: return
  var an = osd.child("Animation")
  if an == nil:
    an = newElement("Animation")
    osd.add an
  proc put(tag, value: string) =
    var e = an.child(tag)
    if e == nil:
      e = newElement(tag)
      an.add e
    e.setText(value)
  proc num(v: float32): string =
    result = formatFloat(v.float64, ffDecimal, 3)
    result.trimZeros()
  const modes: array[AnimMode, string] = ["Off", "Pulse", "Flicker"]
  const interps: array[AnimInterp, string] = ["Smooth", "Linear", "Step"]
  put "Mode", modes[m.mode]
  put "Color", &"{m.color[0]} {m.color[1]} {m.color[2]}"
  put "Period", num(m.period)
  put "Offset", num(m.offset)
  put "Seed", $m.seed
  put "Interpolation", interps[m.interp]
  put "Min", num(m.low)
  put "Max", num(m.high)
  put "Stability", num(m.stability)
  put "FaultLength", num(m.faultLen)
  o.file.dirty = true

proc light*(o: LevelObject): Light =
  ## A light object's light: Color (0–255 each) times Intensity; a point or
  ## spot light's reaches out to Radius, a spot's and a directional light's go
  ## along lightDir. Its Animation goes toward Animation/Color times Intensity.
  proc num(path: string, default: float): float =
    try: parseFloat(o.node.xpath(path).str.strip) except ValueError: default
  proc rgb(path: string, default: Vec3): Vec3 =
    result = default
    let c = strutils.splitWhitespace(o.node.xpath(path).str)
    if c.len == 3:
      try: result = vec3(parseFloat(c[0]), parseFloat(c[1]), parseFloat(c[2])) / 255
      except ValueError: discard
  proc word(path: string): string = o.node.xpath(path).str.strip.toLowerAscii
  let intensity = max(0, num("OSD/Intensity", 1)).float32
  result = Light(kind: (case o.tag
                        of DirLightTag: lkDirectional
                        of SpotLightTag: lkSpot
                        else: lkPoint),
                 pos: o.pos, dir: (if o.tag in AimedTags: o.lightDir else: vec3(0, 0, 0)),
                 color: rgb("OSD/Color", vec3(1, 1, 1)) * intensity,
                 radius: max(0, num("OSD/Radius", if o.tag == SpotLightTag: 300 else: 200)).float32,
                 shadows: word("OSD/Shadows") notin ["0", "false", "no", "off"])
  if o.tag == SpotLightTag:
    let (outer, inner) = o.spotAngles
    result.cosOuter = cos(outer.degToRad)
    result.cosInner = cos(inner.degToRad)
  result.anim = o.lightAnim
  result.other = rgb("OSD/Animation/Color", vec3(0, 0, 0)) * intensity

proc addMissingLightFields*(o: LevelObject) =
  ## Lights saved before a field was added get it from their template, so the
  ## Entity tab shows it (the file isn't marked changed: the values are defaults).
  if o.tag notin LightTags: return
  let osd = o.node.xpath("OSD")
  if osd == nil: return
  proc fill(have, t: XmlNode) =
    for i in 0 ..< t.len:
      let c = t[i]
      if c.kind != xnElement: continue
      let h = have.child(c.tag)
      if h == nil: have.insert(c, min(i, have.len))
      elif c.len > 0 and c[0].kind == xnElement: fill(h, c)   # Animation's fields
  fill(osd, parseXml(Templates[o.tag]).xpath("OSD"))

proc lights*(a: App): seq[Light] =
  ## The lights that are on; a hidden light isn't in the level (Build leaves it out).
  for o in a.objects:
    if o.tag in LightTags and o.lightOn and a.visible(o): result.add o.light

proc lightingKey*(a: App): string =
  ## Everything a bake depends on; a different key means the lighting is stale.
  if a.geo == nil or a.proj == nil: return ""
  result = $a.geo.version & "|" & $a.proj.ambient & "|" & $a.proj.softShadows & "|" & $a.proj.fitLight
  if a.proj.bounces > 0:
    result.add &"|{a.proj.bounces}|{a.proj.bounceStrength}|{a.proj.bounceTint}|{a.texturesChanged}"
  for o in a.objects:
    if o.tag in LightTags: result.add "|" & o.snapshot & (if a.visible(o): "" else: "|hidden")

proc indirectStale*(a: App): bool =
  ## Light bounces, and it wasn't baked since the last change (Indirect light
  ## automatically is off, or the last bake left it out).
  a.proj != nil and a.geo != nil and a.proj.bounces > 0 and a.bounceKey != a.lightingKey

proc ambientColor(a: App): Vec3 =
  vec3(a.proj.ambient[0].float32, a.proj.ambient[1].float32, a.proj.ambient[2].float32) / 255

proc textureColor(a: App, name: string): Vec3 =
  ## The texture's average color (0..1), read again when its file changes; mid
  ## grey when it can't be read.
  result = vec3(0.5, 0.5, 0.5)
  let path = a.textureFile(name)
  if path.len == 0: return
  var stamp: (Time, int64)
  try: stamp = (getLastModificationTime(path), getFileSize(path))
  except CatchableError: return
  if path in a.albedos:
    let (t, size, c) = a.albedos[path]
    if (t, size) == stamp: return c
  try:
    let img = readTga(readFile(path))
    let pixels = img.rgba.len div 4
    if pixels > 0:
      let stride = max(1, pixels div 16384)
      var sum: array[3, float]
      var n = 0
      for i in countup(0, pixels - 1, stride):
        for k in 0 .. 2: sum[k] += img.rgba[i * 4 + k].float
        inc n
      result = vec3(float32(sum[0] / (n.float * 255)), float32(sum[1] / (n.float * 255)),
                    float32(sum[2] / (n.float * 255)))
  except CatchableError: discard
  a.albedos[path] = (stamp[0], stamp[1], result)

proc bounce(a: App, on: bool): Bounce =
  ## The bake's light bouncing (none unless on): each face gives back its
  ## texture's average color times its tint, or with Colored bounces off, the
  ## brightness (Rec. 601 luma) of that.
  if not on or a.proj.bounces <= 0: return
  result = Bounce(passes: a.proj.bounces, strength: a.proj.bounceStrength.float32)
  var colors: Table[string, Vec3]
  result.albedo = newSeq[Vec3](a.geo.faces.len)
  for fi, f in a.geo.faces:
    if f.texture notin colors: colors[f.texture] = a.textureColor(f.texture)
    let t = f.tint
    var c = colors[f.texture] * (vec3(t[0].float32, t[1].float32, t[2].float32) / 255)
    if not a.proj.bounceTint:
      let y = 0.299'f32 * c.x + 0.587'f32 * c.y + 0.114'f32 * c.z
      c = vec3(y, y, y)
    result.albedo[fi] = c

proc bakeLights*(a: App) =
  ## Bake light: replaces every visible face corner's color with the ambient
  ## color plus the lights' light and the light bouncing off the faces, as one
  ## undo step. Works out every corner again (automatic bakes only the ones a
  ## change reaches).
  if a.proj == nil or a.geo == nil:
    a.say("This project has no editable geometry to light", true)
    return
  let before = a.geo.clone
  let t0 = epochTime()
  let lights = a.lights
  let n = a.geo.bakeLighting(lights, a.ambientColor, a.proj.softShadows.float32, a.bounce(true), full = true,
                                fit = a.proj.fitLight)
  if n > 0: a.push geoCmd("Bake lighting", before, a.geo)
  a.bakeKey = a.lightingKey
  a.bounceKey = a.bakeKey
  let ms = int((epochTime() - t0) * 1000)
  let bounced = if a.proj.bounces > 0: &" and {a.proj.bounces} bounce(s)" else: ""
  a.say &"Baked lighting from {lights.len} light(s){bounced}: {n} corner color(s) changed ({ms} ms)"

proc setAutoBake*(a: App, on: bool) =
  ## Bake automatically (Level properties' Lighting rows, the view header's
  ## Bake Light menu), as an undo step; turned on, bakes what's not baked yet.
  if a.proj == nil or a.proj.autoBake == on: return
  let before = a.proj.projSettings
  a.proj.autoBake = on
  a.editProject(if on: "Turn On Automatic Baking" else: "Turn Off Automatic Baking", before)
  if on and (a.bakeKey != a.lightingKey or (a.proj.autoBounce and a.indirectStale)):
    a.bakeLights()   # one undo step to get back to

proc setAutoBounce*(a: App, on: bool) =
  ## Indirect light: Calculate automatically, as an undo step; turned on with
  ## Bake automatically on, bakes the bounced light that's not baked yet.
  if a.proj == nil or a.proj.autoBounce == on: return
  let before = a.proj.projSettings
  a.proj.autoBounce = on
  a.editProject(if on: "Turn On Automatic Indirect Light" else: "Turn Off Automatic Indirect Light", before)
  if on and a.proj.autoBake and a.indirectStale: a.bakeLights()   # one undo step to get back to

proc bakeWaits*(a: App): bool =
  ## Automatic baking is on but won't run this frame: since it waits as long as
  ## the last bake took, a big level's bakes leave frames between them.
  a.proj.autoBake and epochTime() - a.bakeAt < a.bakeTook

proc autoBake*(a: App) =
  ## Once a frame: with automatic baking on, rebakes when a light, the ambient
  ## color or the geometry changed (with the bounced light only when Indirect
  ## light automatically is on), working out again only the corners the change
  ## reaches. No undo step: the lighting follows the edit that changed it. On
  ## big levels it waits as long as the last bake took.
  if a.proj == nil or a.geo == nil or not a.proj.autoBake: return
  # Lights being dragged: once, when they are let go.
  if a.drag.kind in {dkMove, dkGizmo, dkRotate} and a.drag.objs.len > 0 and
      a.drag.objs.allIt(it.tag in LightTags): return
  let key = a.lightingKey
  let withBounce = a.proj.autoBounce
  if key == a.bakeKey and not (withBounce and a.indirectStale): return
  if a.bakeWaits: return
  let t0 = epochTime()
  discard a.geo.bakeLighting(a.lights, a.ambientColor, a.proj.softShadows.float32, a.bounce(withBounce),
                          fit = a.proj.fitLight)
  a.bakeAt = epochTime()
  a.bakeTook = a.bakeAt - t0
  a.bakeKey = a.lightingKey
  if withBounce: a.bounceKey = a.bakeKey

proc lockKey(a: App): Hash =
  ## Which groups are open and what is inside them: the geometry is uploaded
  ## again when it changes, to draw what's outside bluer.
  result = hash(a.openGroups)
  for g in a.openSet: result = result +% hash(g)

var shownLockKey: Hash

proc geometryStale*(a: App): bool =
  a.geo != nil and (a.rend.geometryVersion != a.geo.version or a.lockKey != shownLockKey)

proc refreshGeometry*(a: App) =
  if a.geo == nil: return
  let app = a
  shownLockKey = a.lockKey
  var locked: proc(fi: int): bool = nil
  if a.openGroups.len > 0:
    # TrenchBroom draws what the open group locks bluer.
    var lockedCodes: HashSet[int32]
    for o in a.objects:
      if o.objectCode != -1 and a.groupLocked(a.objGroup(o)): lockedCodes.incl o.objectCode
    locked = proc(fi: int): bool =
      let f = app.geo.faces[fi]
      if f.objectId == -1: app.groupLocked(app.pieceGroup(f.piece)) else: f.objectId in lockedCodes
  a.rend.setGeometry(a.geo, proc(n: string): string = app.textureFile(n),
                     proc(fi: int): bool = not app.faceVisible(fi), locked)

proc updateWindowTitle*(a: App) =
  ## "<title> (<folder>) - Catwalk": the folder tells copies of one level apart.
  ## An asterisk after the name marks unsaved changes. Runs every frame; the
  ## window is only touched when the text changes.
  let title =
    if a.proj == nil: "Catwalk"
    else:
      let mark = if a.dirty: "*" else: ""
      if a.proj.preview: &"{a.proj.title} (preview){mark} - Catwalk"
      elif a.proj.title.len == 0 or a.proj.folder == a.proj.title: &"{a.proj.folder}{mark} - Catwalk"
      else: &"{a.proj.title}{mark} ({a.proj.folder}) - Catwalk"
  if title != a.windowTitle:
    a.windowTitle = title
    a.window.title = title

proc loadGroups(a: App)
proc saveGroups(a: App, dir: string)
proc loadCollections(a: App)
proc saveCollections(a: App, dir: string): bool

proc loadProject*(a: App, p: Project) =
  if a.proj != nil and a.proj != p: a.saveCamera()
  inc objEpoch
  a.rend.clearAll()
  a.proj = p
  a.previewDormant = p.preview or (not p.scratch and p.levelNumber in OriginalLevels)
  a.placedEvents = p.placedParticleEvents
  a.soundBadgeCache.clear()
  openSoundsDir = p.soundsDir
  decalDirs = (p.classesDir, particleCacheDir() / "classes")
  forgetDecalClasses()
  decalLandings.clear()
  a.refreshDecalPresets()
  setProjectAmbients(loadAmbients(p.ambientsPath))
  if not p.preview: a.cfg.noteOpened(p.dir)
  a.files.setLen 0
  a.scripts = nil
  a.mapReveal = nil
  a.fileCache.clear()
  a.filesOpen.clear()
  a.filesSel = ""
  a.filesScroll = 0
  a.objects.setLen 0
  a.undoStack.setLen 0
  a.redoStack.setLen 0
  a.cleanAt = 0
  a.fieldObj = nil
  a.classes.clear()
  a.classOrig.clear()
  a.classOnDiskRead = false
  a.classMarkStamp = (-1, -1, -1)
  a.classParentStamp = (-1, -1, -1)
  a.className = ""
  a.classOther = ""
  a.classParticles = false
  a.particleEditStamp = (-1, -1, -1)
  a.particleRestart = true
  a.classFor = nil
  a.classTextFor = nil
  a.propsLock = PropsLock()
  a.classLock = false
  a.classLockFollow = nil
  a.tabSelSeen.setLen 0
  a.soundListAt = 0
  a.soundUsedStamp = (-1, -1, -1, "")
  a.soundPress.on = false
  a.clearSelection()
  a.groups.setLen 0
  a.openGroups.setLen 0
  a.slice2D = NoSlices
  a.sliceFar2D = NoFarSlices
  a.selRecorded = SelState(lastFace: -1)
  a.selSeenPush = a.pushCount
  a.densities.clear()
  a.geo = nil
  a.thumbsLoaded = false
  a.texSizes.clear()
  a.texAlpha.clear()
  a.liveTextures.clear()
  try:
    (a.files, a.objects) = loadObjects(p.objectsDir)
  except CatchableError as e:
    a.say("Could not read objects: " & e.msg, true)
  if fileExists(p.lightsPath):
    try:
      let (f, objs) = loadObjectFile(p.lightsPath)
      for o in objs: o.addMissingLightFields()
      a.files.add f
      a.objects.add objs
    except CatchableError as e:
      a.say("Could not read lights: " & e.msg, true)
  if p.hasGeometry:
    try:
      a.geo = loadGeometry(p.geometryPath)
      a.geoSavedVersion = a.geo.version
    except CatchableError as e:
      a.say("Could not read geometry: " & e.msg, true)
  a.loadGroups()
  # What's hidden stays hidden (and out of the build) from one session to the next.
  a.layerHidden.clear()
  try:
    let h = loadHidden(p)
    for o in a.objects:
      o.hidden = hiddenKey(o.tag, o.id) in h.objects
      o.shown = not o.hidden and hiddenKey(o.tag, o.id) in h.shown
      o.locked = hiddenKey(o.tag, o.id) in h.locked
    a.layerHidden = h.layers
  except CatchableError as e:
    a.say(e.msg, true)
  a.loadCollections()
  a.roomsKey = "-"
  a.refreshRooms()
  a.faceTemplate = FaceAttr()
  a.lastFace = -1
  a.textures.setLen 0
  for f in walkFiles(p.imagesDir / "*.tga"):
    let n = f.splitFile.name
    if not n.startsWith("bnv_grid"): a.textures.add n
  a.textures.sort
  if a.currentTexture.len == 0 and a.textures.len > 0: a.currentTexture = a.textures[0]
  a.refreshCollections()
  if a.geo != nil: a.refreshGeometry()
  a.savePointList = p.savePoints
  a.bakeKey = a.lightingKey   # geometry.json was saved baked
  a.bounceKey = a.bakeKey
  a.frameAll()
  if not p.preview: a.restoreCamera()
  if p.preview:
    a.say &"Previewing {p.title}: nothing is kept unless you save it as a project (File > Save As...)"
  else:
    a.say &"Opened {p.folder}: {a.objects.len} objects" &
      (if a.geo != nil: &", {a.geo.faces.len} faces in {a.geo.pieces.len} pieces" else: "")

proc nextFreeProjectDir*(a: App): string

proc spawnPoints*(a: App): seq[LevelObject] =
  ## The level's player placements, in the order Oni walks them (the first is Konoko's own).
  for o in a.objects:
    if o.isSpawnPoint: result.add o

proc playSpawn*(a: App): LevelObject =
  ## The placement chosen as Play's debug spawn point, nil for the usual pick (or when it's
  ## gone or no longer a player placement).
  if a.proj == nil or a.proj.startSpawn == 0: return
  for o in a.objects:
    if o.id == a.proj.startSpawn: return (if o.isSpawnPoint: o else: nil)

proc spawnLabel*(o: LevelObject, points: int): string =
  ## Play's spawn point dropdown; points: how many the level has (two or more: Arklite picks one).
  if o != nil: &"Spawn: #{o.id} {o.label}"
  elif points >= 2: "Spawn: random"
  else: "Spawn: default"

proc saveHiddenState(a: App, dir: string): bool =
  ## hidden.json: the hidden objects and Map layers (hidden pieces are in geometry.json).
  ## True when the file changed.
  var objs, locked, shown: seq[(string, int)]
  for o in a.objects:
    if o.hidden: objs.add (o.tag, o.id)
    if o.locked: locked.add (o.tag, o.id)
    # Only where it matters: in a hidden layer.
    if o.shown and not o.hidden and o.layer in a.layerHidden: shown.add (o.tag, o.id)
  try: result = saveHidden(dir, objs, toSeq(a.layerHidden).sorted, locked, shown)
  except CatchableError as e: a.say("Could not save what's hidden: " & e.msg, true)

proc writeProjectFiles(a: App): int =
  ## Writes the open level's unsaved changes into its folder; the number of files.
  var n = 0
  for f in a.files:
    if f.dirty:
      f.save()
      inc n
  if a.geo != nil and a.geo.version != a.geoSavedVersion:
    a.geo.save(a.proj.geometryPath)
    a.geoSavedVersion = a.geo.version
    a.proj.geometryEdited = true
    inc n
  a.saveGroups(a.proj.dir)
  if a.saveCollections(a.proj.dir): inc n
  if a.saveHiddenState(a.proj.dir): inc n
  let scriptsSaved = a.scripts.saveAll
  n += scriptsSaved
  if scriptsSaved > 0: a.placedEvents = a.proj.placedParticleEvents
  a.proj.save()
  n

proc saveProject*(a: App) =
  if a.proj == nil: return
  if a.proj.preview:
    # A preview has no project to save into: ask for one.
    a.dialog = startDialog(dkSaveFile, "saveas", "Save the preview as a project", a.nextFreeProjectDir())
    a.say "A preview isn't saved: choose a folder to keep it as a project"
    return
  let n = a.writeProjectFiles()
  a.cleanAt = a.undoStack.len
  a.say(if n > 0: &"Saved ({n} file(s))" else: "Nothing to save")

proc saveForBuild*(a: App) =
  ## What Build and Play read: a project is saved; a preview's changes go into its
  ## throwaway copy, which closing the preview removes (it still counts as unsaved).
  if a.proj == nil: return
  if a.proj.preview: discard a.writeProjectFiles()
  else: a.saveProject()

proc copyName*(base: string, taken: proc(name: string): bool): string =
  ## A free name for a duplicate of base: base itself, then "<base>-Copy2", "-Copy3"...
  result = base
  var n = 2
  while taken(result):
    result = &"{base}-Copy{n}"
    inc n

proc nextFreeProjectDir*(a: App): string =
  ## "<folder>-Copy2", "-Copy3"... next to the open project: the save dialogs'
  ## suggestion. A preview's goes in the projects folder as "Level<n>" first.
  let parent = if a.proj.preview: a.cfg.projectsDir else: a.proj.dir.parentDir
  var base = if a.proj.preview: "Level" & $a.proj.levelNumber else: a.proj.folder
  let dash = base.rfind('-')
  if dash > 0:
    var tail = base[dash + 1 .. ^1]
    if tail.startsWith("Copy"): tail = tail["Copy".len .. ^1]
    if tail.len > 0 and tail.allCharsInSet(Digits): base = base[0 ..< dash]
  proc taken(name: string): bool =
    dirExists(parent / name) or fileExists(parent / name) or
      (not a.proj.preview and name == a.proj.folder)
  parent / copyName(base, taken)

proc copyProjectTree(src, dst: string) =
  ## The project's files, without build/ (Build recreates everything in it).
  createDir(dst)
  for kind, path in walkDir(src):
    let name = path.extractFilename
    if name == "build": continue
    case kind
    of pcDir, pcLinkToDir: copyDir(path, dst / name)
    else: copyFile(path, dst / name)

proc saveProjectAs*(a: App, target: string, keepWorking: bool) =
  ## Copies the open project, with its unsaved changes, to a new folder. Save As
  ## (keepWorking = false) then edits the copy; Save a copy stays on the original,
  ## leaving its unsaved changes unsaved.
  if a.proj == nil or target.len == 0: return
  let src = a.proj.dir.absolutePath.normalizedPath
  let dst = target.absolutePath.normalizedPath
  if dst == src:
    a.saveProject()
    return
  if dst.startsWith(src & DirSep):
    a.say("Cannot save a project inside its own folder", true)
    return
  if fileExists(dst) or (dirExists(dst) and toSeq(walkDir(dst)).len > 0):
    a.say(&"{dst} already exists; choose a new folder name", true)
    return
  try:
    copyProjectTree(src, dst)
    if keepWorking:
      for f in a.files:
        if f.dirty: f.saveTo(dst / f.path.absolutePath.relativePath(src))
      if a.scripts != nil:
        for b in a.scripts.buffers:
          if b.dirty:
            let to = dst / b.path.absolutePath.relativePath(src)
            createDir(to.parentDir)
            writeFile(to, b.text)
      let p = Project()
      p[] = a.proj[]
      p.dir = dst
      p.folder = dst.lastPathPart
      if p.preview: p.title = p.folder
      if a.geo != nil and a.geo.version != a.geoSavedVersion:
        a.geo.save(p.geometryPath)
        p.geometryEdited = true
      a.saveGroups(dst)
      discard a.saveCollections(dst)
      discard a.saveHiddenState(dst)
      p.save()
      a.say(&"Saved a copy as {dst}")
    else:
      a.saveCamera()
      for f in a.files: f.path = dst / f.path.absolutePath.relativePath(src)
      if a.scripts != nil:
        for b in a.scripts.buffers: b.path = dst / b.path.absolutePath.relativePath(src)
        a.scripts.disk.clear()
        a.scripts.files.setLen 0
      a.proj.dir = dst
      a.proj.folder = dst.lastPathPart
      if a.proj.preview:
        # The preview becomes a project: its copy in the cache isn't needed any more.
        a.proj.preview = false
        a.proj.title = a.proj.folder
        try: removeDir(src)
        except CatchableError: discard
      a.saveProject()
      a.cfg.noteOpened(dst)
      a.saveCamera()
      a.say(&"Saved as {dst}; now editing it")
  except CatchableError as e:
    a.say("Could not save the project: " & e.msg, true)

# --- cameras ------------------------------------------------------------------------------------

proc viewBody*(v: ViewPane): Rect = rect(v.rect.x, v.rect.y + ViewHeader, v.rect.w, v.rect.h - ViewHeader)

proc sync2D*(a: App) =
  ## 2D views share one zoom and pan together along shared axes.
  for i in 0 .. 3:
    if a.views[i].cam.kind != vk3D:
      a.views[i].cam.zoom = a.zoom2D
      a.views[i].cam.center = a.views[i].cam.kind.toPlane(a.focus2D)

proc frameBox*(a: App, lo, hi: Vec3) =
  let c = (lo + hi) / 2
  let size = max(max(hi.x - lo.x, hi.y - lo.y), max(hi.z - lo.z, 40))
  a.focus2D = c
  var minSide = 400'f32
  for v in a.views:
    if v.cam.kind != vk3D and v.rect.w > 1: minSide = min(minSide, min(v.rect.w, v.rect.h))
  a.zoom2D = clamp(minSide / (size * 1.2), 0.01, 40)
  for i in 0 .. 3:
    let cam = if a.views[i].cam.kind == vk3D: addr a.views[i].cam
              elif a.views[i].last3D.fovY > 0: addr a.views[i].last3D
              else: nil
    if cam == nil: continue
    cam.yaw = 0.6
    cam.pitch = -0.45
    cam.pos = c - cam[].forward * size * 1.1
  a.sync2D()

proc frameAll*(a: App) =
  let (glo, ghi) = if a.geo != nil: a.geo.bounds else: (vec3(1), vec3(0))
  if glo.x <= ghi.x:
    a.frameBox(glo, ghi)
  elif a.objects.len > 0:
    var lo = vec3(Inf.float32)
    var hi = vec3(-Inf.float32)
    for o in a.objects:
      lo = min(lo, o.pos)
      hi = max(hi, o.pos)
    a.frameBox(lo, hi)

proc facesOfPiece*(a: App, piece: int32): seq[int]

proc selectionBounds*(a: App): (bool, Vec3, Vec3) =
  var lo = vec3(Inf.float32)
  var hi = vec3(-Inf.float32)
  for o in a.selection:
    let (l, h) = o.pickBox
    lo = min(lo, l)
    hi = max(hi, h)
  # Only the selection's own faces: asked several times a frame, and a walk
  # over every face of a big level (52,000) took 2 ms each time.
  template grow(fi: int) =
    for v in a.geo.faces[fi].verts:
      lo = min(lo, a.geo.points[v])
      hi = max(hi, a.geo.points[v])
  if a.geo != nil:
    for p in a.selPieces:
      for fi in a.facesOfPiece(p): grow(fi)
    for fi in a.selFaces:
      if fi in 0 ..< a.geo.faces.len: grow(fi)
  (lo.x <= hi.x, lo, hi)

proc selectionCenter*(a: App): (bool, Vec3) =
  ## Rotation pivot, as TrenchBroom's RotateTool::resetRotationCenter: a lone
  ## object turns about its origin, anything else about its bounds' center.
  ## The center isn't grid-snapped: grid-aligned bounds already center on the
  ## half grid, and snapping to the full grid moved it off by half a cell.
  let geoSel = a.geo != nil and (a.selPieces.len > 0 or a.selFaces.len > 0)
  let sel = a.selection
  if sel.len == 1 and not geoSel: return (true, sel[0].pos)
  let (ok, lo, hi) = a.selectionBounds
  (ok, (lo + hi) / 2)

# Focusing the 3D view on the selection: the current direction if nothing is
# in the way, else the nearest one that shows the selection, found by casting
# rays from candidate spots around it through the same kind of grid the light
# bake and the sound preview use.

const
  CamAnimTime = 0.45
  FocusRays = 32                ## Most points of the selection tested per spot.

type FocusPoint = object
  pos, nrm: Vec3                ## nrm: a selected face's (it's only seen from the front).

var
  focusGrid: Grid
  focusStamp: seq[int32]
  focusRay = 0'i32
  focusGeo: Geometry
  focusVersion = -1

proc blocksView(f: Face): bool {.nimcall.} =
  f.isLit and (f.flags and gfTransparent) == 0

proc focusPoints(a: App, extra: seq[Vec3] = @[]): (seq[FocusPoint], seq[bool]) =
  ## Points of the selection (and extra) to see, and per face whether it can't
  ## get in the way (it's selected, hidden, or belongs to a selected object).
  var pts: seq[FocusPoint]
  for p in extra: pts.add FocusPoint(pos: p)
  var owned: HashSet[int32]
  for o in a.selection:
    let (lo, hi) = o.pickBox
    let c = (lo + hi) / 2
    pts.add FocusPoint(pos: c)
    pts.add FocusPoint(pos: c + vec3(0, (hi.y - lo.y) * 0.35, 0))
    pts.add FocusPoint(pos: c - vec3(0, (hi.y - lo.y) * 0.35, 0))
    owned.incl o.objectCode
  var skip: seq[bool]
  if a.geo != nil:
    skip = newSeq[bool](a.geo.faces.len)
    for i, f in a.geo.faces:
      if f.piece in a.selPieces or i in a.selFaces or f.objectId in owned or not a.faceVisible(i):
        skip[i] = true
      if (f.piece in a.selPieces or i in a.selFaces) and f.verts.len >= 3:
        var c = vec3(0, 0, 0)
        for v in f.verts: c += a.geo.points[v]
        c = c / f.verts.len.float32
        let n = a.geo.normal(f)
        pts.add FocusPoint(pos: c + n * 0.5, nrm: if i in a.selFaces: n else: vec3(0, 0, 0))
  let stride = max(1, pts.len div FocusRays)
  for i in countup(0, pts.high, stride): result[0].add pts[i]
  result[1] = skip

proc focusBlocked(p: FocusPoint, eye: Vec3, skip: seq[bool]): (bool, bool) =
  ## Whether a face the 3D view draws hides the point from eye, and whether
  ## any face lies between them (a back face isn't drawn, but it means the
  ## view comes from outside the level or from inside a wall).
  if p.nrm != vec3(0, 0, 0) and p.nrm.dot(eye - p.pos) <= 0: return (true, true)
  inc focusRay
  let d = (p.pos - eye).normalize
  for (t, fi) in crossings(addr focusGrid, eye, p.pos - d * 1.5, focusStamp, focusRay):
    if skip[fi]: continue
    result[1] = true
    if focusGeo.normal(focusGeo.faces[fi]).dot(d) < 0 or (focusGeo.faces[fi].flags and gfTwoSided) != 0:
      result[0] = true
      return

proc ensureFocusGrid(a: App) =
  if focusGeo != a.geo or focusVersion != a.geo.version:
    focusGrid = buildGrid(a.geo, blocksView)
    focusGeo = a.geo
    focusVersion = a.geo.version
    focusStamp = newSeq[int32](focusGrid.triangles)
    focusRay = 0

proc hiddenFrom*(a: App, p, eye: Vec3, owner = 0'i32): bool =
  ## Whether a face the 3D view draws lies between eye and p. Faces of the
  ## object coded owner (when non-zero) and hidden faces don't count.
  if a.geo == nil or a.geo.faces.len == 0: return false
  a.ensureFocusGrid
  let d = p - eye
  if d.length < 2: return false
  let n = d.normalize
  inc focusRay
  for (t, fi) in crossings(addr focusGrid, eye, p - n * 1.5, focusStamp, focusRay):
    let f = focusGeo.faces[fi]
    if (owner != 0 and f.objectId == owner) or not a.faceVisible(fi): continue
    if focusGeo.normal(f).dot(n) < 0 or (f.flags and gfTwoSided) != 0: return true

proc focusView(a: App, lo, hi: Vec3, extra: seq[Vec3] = @[]): (Vec3, float32, float32) =
  ## Where the 3D camera sees the box lo..hi framed with nothing in front of
  ## it: (position, yaw, pitch). Costs per spot: anything hidden first, then a
  ## turn away from the current view, then coming closer than the full frame.
  let cam = a.camera3D
  let c = (lo + hi) / 2
  let radius = max((hi - lo).length / 2, 24)
  var aspect = 1'f32
  for v in a.views:
    if v.cam.kind == vk3D and v.rect.h > 1: aspect = v.viewBody.w / max(v.viewBody.h, 1)
  let halfAngle = arctan(tan(cam.fovY / 2) * min(aspect, 1))
  let far = radius / sin(halfAngle) * 1.05
  let here = Camera(yaw: cam.yaw, pitch: clamp(cam.pitch, -1.45, 1.45))
  proc spot(yaw, pitch, dist: float32): Vec3 =
    c - Camera(yaw: yaw, pitch: pitch).forward * dist
  if a.geo == nil or a.geo.faces.len == 0: return (spot(here.yaw, here.pitch, far), here.yaw, here.pitch)
  a.ensureFocusGrid
  let (pts, skip) = a.focusPoints(extra)
  if pts.len == 0: return (spot(here.yaw, here.pitch, far), here.yaw, here.pitch)
  var best = Inf.float32
  var res = (spot(here.yaw, here.pitch, far), here.yaw, here.pitch)
  let f0 = here.forward
  var pitches = @[here.pitch]
  for p in [-0.25'f32, -0.55, -0.9, -1.25, 0.15, 0.45]: pitches.add p
  for pitch in pitches:
    for k in 0 ..< 16:
      let yaw = here.yaw + k.float32 / 16 * 2 * PI.float32
      let turn = arccos(clamp(Camera(yaw: yaw, pitch: pitch).forward.dot(f0), -1, 1)) / PI.float32
      for near in [1'f32, 0.7, 0.45, 0.25]:
        let dist = max(far * near, radius * 1.15 + 4)
        var cost = turn * 1.2 + (1 - near) * 0.5
        if cost >= best: continue
        let eye = spot(yaw, pitch, dist)
        var hidden, crossed = 0
        for p in pts:
          let (h, x) = p.focusBlocked(eye, skip)
          if h: inc hidden
          if x: inc crossed
          if cost + 6 * hidden.float32 / pts.len.float32 >= best: break
        cost += 6 * hidden.float32 / pts.len.float32 + 2 * crossed.float32 / pts.len.float32
        if cost < best:
          best = cost
          res = (eye, yaw, pitch)
  res

proc animateCameras(a: App, change: proc()) =
  ## Runs change, which puts the cameras somewhere else at once, and turns
  ## that into a glide from where they are now. The 2D views glide along.
  var an = CamAnim(on: true, start: epochTime(), fromFocus: a.focus2D, fromZoom: a.zoom2D)
  for i in 0 .. 3: an.fromCam[i] = a.views[i].cam
  change()
  (an.toFocus, an.toZoom, an.target) = (a.focus2D, a.zoom2D, a.focus2D)
  for i in 0 .. 3:
    an.toCam[i] = a.views[i].cam
    a.views[i].cam = an.fromCam[i]
  (a.focus2D, a.zoom2D) = (an.fromFocus, an.fromZoom)
  a.sync2D()
  for i in 0 .. 3: an.shown[i] = a.views[i].cam
  (an.shownFocus, an.shownZoom) = (a.focus2D, a.zoom2D)
  a.camAnim = an

proc updateCamAnim*(a: App) =
  ## Once a frame, before the views handle input. A camera moved by hand since
  ## the last frame ends the glide there.
  template an: untyped = a.camAnim
  if not an.on: return
  for i in 0 .. 3:
    let (c, s) = (a.views[i].cam, an.shown[i])
    if c.kind != s.kind or (c.kind == vk3D and (c.pos != s.pos or c.yaw != s.yaw or c.pitch != s.pitch)):
      an.on = false
      return
  if a.focus2D != an.shownFocus or a.zoom2D != an.shownZoom:
    an.on = false
    return
  let raw = clamp(float32((epochTime() - an.start) / CamAnimTime), 0, 1)
  let t = raw * raw * raw * (raw * (raw * 6 - 15) + 10)
  for i in 0 .. 3:
    if a.views[i].cam.kind != vk3D: continue
    let (p, q) = (an.fromCam[i], an.toCam[i])
    # Swings around the target instead of cutting straight across it.
    let (d0, d1) = ((an.target - p.pos).length, (an.target - q.pos).length)
    let look = mix(p.pos + p.forward * d0, q.pos + q.forward * d1, t)
    var dy = (q.yaw - p.yaw) mod (2 * PI.float32)
    if dy > PI.float32: dy -= 2 * PI.float32
    elif dy < -PI.float32: dy += 2 * PI.float32
    a.views[i].cam.yaw = p.yaw + dy * t
    a.views[i].cam.pitch = p.pitch + (q.pitch - p.pitch) * t
    a.views[i].cam.pos = look - a.views[i].cam.forward * (d0 + (d1 - d0) * t)
    if raw >= 1: (a.views[i].cam.pos, a.views[i].cam.yaw, a.views[i].cam.pitch) = (q.pos, q.yaw, q.pitch)
    an.shown[i] = a.views[i].cam
  a.focus2D = mix(an.fromFocus, an.toFocus, t)
  a.zoom2D = an.fromZoom * pow(an.toZoom / max(an.fromZoom, 1e-4), t)
  a.sync2D()
  (an.shownFocus, an.shownZoom) = (a.focus2D, a.zoom2D)
  if raw >= 1: an.on = false

proc sliceRange*(a: App, kind: ViewKind): (float32, float32)

proc frameSelection*(a: App, extra: seq[Vec3] = @[]) =
  ## Frames the selection, and the points extra with it (places with no object).
  var (ok, lo, hi) = a.selectionBounds
  for p in extra:
    lo = (if ok: min(lo, p - vec3(2)) else: p - vec3(2))
    hi = (if ok: max(hi, p + vec3(2)) else: p + vec3(2))
    ok = true
  if not ok:
    a.animateCameras(proc() = a.frameAll())
    return
  # A 2D view's slice that hides all of it moves until all of it shows: the
  # near cut out to its near side, or the far cut back to its far side (a
  # cut left at the level's end is gone, as the slider has it).
  var moved: seq[string]
  for k in vkTop .. vkSide:
    let (c, f) = (a.slice2D[k], a.sliceFar2D[k])
    let (d0, d1) = (k.depth(lo), k.depth(hi))
    let (nearSide, farSide) = (max(d0, d1), min(d0, d1))
    if farSide > c + SliceGap:
      var d = nearSide
      if a.snap: d = ceil(d / a.grid - 1e-4) * a.grid
      a.slice2D[k] = if d >= a.sliceRange(k)[1] - 1e-4: Inf.float32 else: d
    elif nearSide < f - SliceGap:
      var d = farSide
      if a.snap: d = floor(d / a.grid + 1e-4) * a.grid
      a.sliceFar2D[k] = if d <= a.sliceRange(k)[0] + 1e-4: -Inf.float32 else: d
    else: continue
    moved.add ($k).split(' ')[0]
  if moved.len > 0:
    a.say "Moved the " & moved.join(" and ") & (if moved.len > 1: " views' slices" else: " view's slice") &
          " so the selection shows"
  let (pos, yaw, pitch) = a.focusView(lo, hi, extra)
  a.animateCameras(proc() =
    a.frameBox(lo, hi)
    for i in 0 .. 3:
      let cam = if a.views[i].cam.kind == vk3D: addr a.views[i].cam
                elif a.views[i].last3D.fovY > 0: addr a.views[i].last3D
                else: nil
      if cam != nil: (cam.pos, cam.yaw, cam.pitch) = (pos, yaw, pitch))

proc resetCameras*(a: App) =
  a.animateCameras(proc() = a.frameAll())

# --- picking ------------------------------------------------------------------------------------

type
  HitKind* = enum hkNone, hkObject, hkFace
  Hit* = object
    kind*: HitKind
    obj*: LevelObject
    face*: int
    t*: float32
    point*: Vec3

proc viewRay*(a: App, vi: int, mouse: Vec2): Ray =
  let b = a.views[vi].viewBody
  a.views[vi].cam.ray(mouse.x - b.x, mouse.y - b.y, b.w, b.h)

# --- 2D view slices ---------------------------------------------------------------------------
# A Top, Front or Side view can be sliced (the slider at its right edge, two
# knobs): what lies in front of its near cut (toward the viewer) or behind its
# far cut isn't drawn there and can't be clicked there, so what's behind
# something, or between two depths, can be seen and picked. The 3D views
# never slice.

proc sliceCut*(a: App, vi: int): float32 =
  ## View vi's near cut as a depth (camera.depth), Inf when it has none.
  let k = a.views[vi].cam.kind
  if k == vk3D: Inf.float32 else: a.slice2D[k]

proc sliceFarCut*(a: App, vi: int): float32 =
  ## View vi's far cut, -Inf when it has none.
  let k = a.views[vi].cam.kind
  if k == vk3D: -Inf.float32 else: a.sliceFar2D[k]

proc isSliced*(a: App, vi: int): bool = a.sliceCut(vi) < Inf or a.sliceFarCut(vi) > -Inf

proc slicedBox*(a: App, vi: int, lo, hi: Vec3): bool =
  ## All of the box lo..hi (or the segment between two points, given as their
  ## corner-wise min and max) lies outside view vi's slice: in front of its
  ## near cut or behind its far cut. (A 2D view looks along a world axis, so
  ## lo and hi hold the nearest and farthest depth.)
  if not a.isSliced(vi): return false
  let k = a.views[vi].cam.kind
  let (d0, d1) = (k.depth(lo), k.depth(hi))
  min(d0, d1) > a.sliceCut(vi) + SliceGap or max(d0, d1) < a.sliceFarCut(vi) - SliceGap

proc sliced*(a: App, vi: int, p: Vec3): bool =
  ## p lies outside view vi's slice: hidden there.
  a.slicedBox(vi, p, p)

proc slicedSeg*(a: App, vi: int, p, q: Vec3): bool =
  ## The segment p..q lies wholly outside view vi's slice (none of it shows).
  a.slicedBox(vi, min(p, q), max(p, q))

proc pickRay*(a: App, vi: int, mouse: Vec2): Ray =
  ## viewRay for what a click hits: in a view with a near cut it starts on
  ## the cut, so what's in front of it lies behind the ray and nothing hits
  ## it; hits past pickFar are behind the far cut. (Drags keep viewRay: a ray
  ## from the cut would miss planes in front of it.)
  result = a.viewRay(vi, mouse)
  let c = a.sliceCut(vi)
  if c < Inf:
    let t = a.views[vi].cam.kind.axes.toViewer
    result.origin = result.origin - t * (result.origin.dot(t) - (c + SliceGap))

proc pickFar*(a: App, vi: int, r: Ray): float32 =
  ## How far along pick ray r (pickRay, which runs away from the viewer)
  ## view vi's far cut lies: farther hits are hidden. Inf without one.
  let f = a.sliceFarCut(vi)
  if f == -Inf: return Inf.float32
  a.views[vi].cam.kind.depth(r.origin) - (f - SliceGap)

proc intoSlice*(a: App, vi: int, lo, hi: Vec3): Vec3 =
  ## How far to move something new whose box is lo..hi (a point: lo = hi),
  ## made in view vi at a depth taken from elsewhere (the latest selection),
  ## so the view's slice doesn't hide all of it: nothing unless all of it lies
  ## outside the slice; then along the view until it ends on the near cut
  ## (from in front) or starts on the far cut (from behind), in whole grid
  ## steps while snapping.
  if not a.slicedBox(vi, lo, hi): return
  let k = a.views[vi].cam.kind
  let (d0, d1) = (k.depth(lo), k.depth(hi))
  let inFront = min(d0, d1) > a.slice2D[k] + SliceGap
  var s = if inFront: max(d0, d1) - a.slice2D[k] else: a.sliceFar2D[k] - min(d0, d1)
  if a.snap: s = ceil(s / a.grid - 1e-4) * a.grid
  k.axes.toViewer * (if inFront: -s else: s)

proc objSliced*(a: App, vi: int, o: LevelObject): bool =
  ## Object o lies wholly outside view vi's slice (by what clicks hit).
  if not a.isSliced(vi): return false
  let (lo, hi) = if o.isDecal: a.decalBounds(o) else: o.pickBox
  a.slicedBox(vi, lo, hi)

var levelBoxMemo: tuple[geo: Geometry, version: int, stamp: (int, int, int, int, pointer),
                        ok: bool, lo, hi: Vec3]

proc levelBox*(a: App): (bool, Vec3, Vec3) =
  ## The box around the level's faces and objects (what the slice sliders
  ## span), worked out again only once either changes.
  let stamp = (a.pushCount, a.undoStack.len, a.redoStack.len, a.objects.len, cast[pointer](a.proj))
  let version = if a.geo != nil: a.geo.version else: -1
  template m: untyped = levelBoxMemo
  if m.geo == a.geo and m.version == version and m.stamp == stamp: return (m.ok, m.lo, m.hi)
  var (lo, hi) = if a.geo != nil: a.geo.bounds else: (vec3(Inf.float32), vec3(-Inf.float32))
  for o in a.objects:
    let (l, h) = o.pickBox
    lo = min(lo, l)
    hi = max(hi, h)
  levelBoxMemo = (a.geo, version, stamp, lo.x <= hi.x, lo, hi)
  (lo.x <= hi.x, lo, hi)

proc sliceRange*(a: App, kind: ViewKind): (float32, float32) =
  ## The depths a 2D view's slice slider runs over: the level's, nearest the
  ## viewer at its top (no slice there).
  let (ok, lo, hi) = a.levelBox
  if not ok: return (-256'f32, 256'f32)
  let (d0, d1) = (kind.depth(lo), kind.depth(hi))
  result = (min(d0, d1), max(d0, d1))
  if result[1] - result[0] < 1: result = (result[0] - 8, result[1] + 8)

proc selectionSliced*(a: App, vi: int): bool =
  ## The whole selection lies outside view vi's slice: its handles, size
  ## and outlines don't show there either.
  if not a.isSliced(vi): return false
  let (ok, lo, hi) = a.selectionBounds
  ok and a.slicedBox(vi, lo, hi)

proc pickAt*(a: App, vi: int, mouse: Vec2, geometryToo = true): Hit =
  ## Nearest object or geometry face under the mouse (between a 2D view's
  ## slice's cuts). Faces owned by an object pick the object.
  let r = a.pickRay(vi, mouse)
  let far = a.pickFar(vi, r)
  result = Hit(kind: hkNone, t: Inf.float32, face: -1)
  for o in a.objects:
    if not a.viewPickable(o): continue
    let t = if o.isDecal: a.decalPickRay(o, r, thick = a.views[vi].cam.kind != vk3D) else: o.pickRay(r)
    if t >= 0 and t <= far and t < result.t:
      result = Hit(kind: hkObject, obj: o, t: t, face: -1)
  if geometryToo and a.geometryVisible:
    let (fi, t) = a.geo.pickFace(r, a.facePickable(vi, r))
    if fi >= 0 and t <= far and t < result.t:
      let owner = a.ownerOf(a.geo.faces[fi].objectId)
      if owner != nil:
        if a.pickable(owner): result = Hit(kind: hkObject, obj: owner, t: t, face: fi)
      elif a.geometryEditable:
        result = Hit(kind: hkFace, face: fi, t: t)
  if result.kind != hkNone: result.point = r.origin + r.dir * result.t

proc planeHit*(r: Ray, point, normal: Vec3): (bool, Vec3) =
  let d = r.dir.dot(normal)
  if abs(d) < 1e-6: return (false, vec3(0, 0, 0))
  let t = (point - r.origin).dot(normal) / d
  if t < 0: return (false, vec3(0, 0, 0))
  (true, r.origin + r.dir * t)

# --- shared editing operations ------------------------------------------------------------------

var pieceFaceIndex: seq[seq[int]]
var pieceFaceGeo: Geometry
var pieceFaceVersion = -1

proc facesOfPiece*(a: App, piece: int32): seq[int] =
  ## A piece's faces, from an index kept until the geometry changes.
  if a.geo == nil: return
  if pieceFaceGeo != a.geo or pieceFaceVersion != a.geo.version:
    pieceFaceIndex = a.geo.pieceFaces
    pieceFaceGeo = a.geo
    pieceFaceVersion = a.geo.version
  if piece in 0 ..< pieceFaceIndex.len.int32: pieceFaceIndex[piece] else: @[]

proc selectedFaceSet*(a: App): HashSet[int] =
  ## Faces of selected pieces plus individually selected faces. Called every
  ## frame: only the selection's own faces are looked at.
  if a.geo == nil: return
  for p in a.selPieces:
    for i in a.facesOfPiece(p): result.incl i
  for i in a.selFaces:
    if i in 0 ..< a.geo.faces.len: result.incl i

proc toggleGizmoLocal*(a: App) =
  ## World or local gizmo axes, kept between sessions like UV lock.
  a.gizmoLocal = not a.gizmoLocal
  a.saveLayout()
  a.say "Gizmo axes: " & (if a.gizmoLocal: "local (the selected object's own)" else: "world")

proc toggleMultiSnap*(a: App) =
  ## Multisurface snapping, kept between sessions like UV lock.
  a.multiSnap = not a.multiSnap
  a.saveLayout()
  a.say "Multisurface snapping " & (if a.multiSnap: "on: cuts snap to the selected faces' parallel edges" else: "off")

proc toggleShapeGroup*(a: App) =
  ## TrenchBroom's Editor/Group brushes created by shape tool: kept between
  ## sessions, saved at once.
  a.shapeGroup = not a.shapeGroup
  a.saveLayout()

proc togglePhotoKonoko*(a: App) =
  ## Take Photo with or without konoko_generic characters, kept between sessions.
  a.photoNoKonoko = not a.photoNoKonoko
  a.saveLayout()
  a.say "Take Photo " & (if a.photoNoKonoko: "leaves out" else: "includes") & " konoko_generic"

proc toggleUvLock*(a: App) =
  ## UV lock is kept between sessions (TrenchBroom's Editor/UV lock): saved at once.
  a.uvLock = not a.uvLock
  a.saveLayout()

proc holdTextures*(a: App, faces: HashSet[int]): TexHold =
  ## With UV lock off, notes each face's shift, scale and rotation on its world
  ## axes, for releaseTextures to put back after a move, turn, scale or flip, so
  ## textures stay put in the world (TrenchBroom without UV lock). Empty with UV
  ## lock on: the UVs ride along with the corners.
  if a.uvLock or a.geo == nil: return
  for fi in faces:
    let f = a.geo.faces[fi]
    let t = a.geo.texFrame(f, a.density(f.texture))
    if t.ok: result.add (fi, t, f.uvs)

proc releaseTextures*(a: App, hold: TexHold, restore = false) =
  ## Gives held faces their noted mappings back on their new corners. restore
  ## first puts back their UVs from the hold (drags, applied again every frame).
  for h in hold:
    if restore: a.geo.faces[h.face].uvs = h.uvs
    let cur = a.geo.texFrame(h.face, a.density(a.geo.faces[h.face].texture))
    if cur.ok: discard a.geo.setTexFrame(h.face, cur, h.frame)

proc deleteSelection*(a: App) =
  let sel = a.selection
  let geoSel = a.selPieces.len > 0 or a.selFaces.len > 0
  var linked = false
  for o in sel:
    if a.hasGeometry(o): linked = true
  if sel.len == 0 and not geoSel: return
  let geoBefore = if (geoSel or linked) and a.geo != nil: a.geo.clone else: nil
  if geoSel:
    a.geo.removeFaces(a.selectedFaceSet)
  var c = Cmd(label: "Delete", kind: ckRemove, objs: sel, geoBefore: geoBefore)
  for o in sel:
    c.indices.add o.detach()
    o.selected = false
    a.removeFromList(o)
    if a.geo != nil and o.objectCode != -1:
      a.geo.removeFaces(toHashSet(a.geo.objectFaces(o.objectCode)))
  if geoBefore != nil: c.geoAfter = a.geo.clone
  a.push c
  a.selPieces.clear()
  a.selFaces.clear()
  a.selHandles.clear()
  a.fieldObj = nil
  a.say &"Deleted {sel.len} object(s)" & (if geoSel: " and geometry" else: "")

proc copySelectedGroups(a: App, offset: Vec3, linked: bool): Table[int32, int32]
proc addToGroup(a: App, o: LevelObject, gid: int32)
proc expandGroupSelection*(a: App)

proc duplicateSelection*(a: App, offset: Vec3, linked = false, flash = false) =
  ## Ctrl+D. Selected closed groups are copied as groups (Ctrl+Shift+D: as
  ## linked duplicates); things inside the open group stay in it. With flash,
  ## the copy's lines go white and fade back (an in-place copy is otherwise
  ## invisible).
  a.expandGroupSelection()
  let sel = a.selection
  let geoSel = a.selPieces.len > 0 or a.selFaces.len > 0
  if sel.len == 0 and not geoSel: return
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  var c = Cmd(label: if linked: "Create Linked Duplicate" else: "Duplicate", kind: ckAdd,
              geoBefore: geoBefore)
  let groupMap = a.copySelectedGroups(offset, linked)
  var id = a.objects.nextId
  for o in sel: o.selected = false
  for o in sel:
    let d = o.duplicate(id)
    let og = a.objGroup(o)
    a.addToGroup(d, groupMap.getOrDefault(og, og))
    inc id
    if a.geo != nil and o.objectCode != -1:
      let faces = a.geo.objectFaces(o.objectCode)
      let added = a.geo.duplicateFaces(faces, vec3(0, 0, 0))
      for fi in added: a.geo.faces[fi].objectId = d.objectCode
    a.setPose(d, d.pos + offset, d.rot)
    d.selected = true
    a.objects.add d
    a.ensureVisible(d)
    c.objs.add d
    c.indices.add d.file.list.findChild(d.node)
  if geoSel:
    let src = a.selectedFaceSet.toSeq.sorted
    var hold = a.holdTextures(src.toHashSet)
    let added = a.geo.duplicateFaces(src, offset)
    # Each copy keeps its original's mapping (added is in src's order).
    for h in hold.mitems: h.face = added[src.binarySearch(h.face)]
    a.releaseTextures(hold)
    a.selPieces.clear()
    a.selFaces.clear()
    for fi in added:
      let pc = a.geo.faces[fi].piece
      a.selPieces.incl pc
      a.geo.pieces[pc].group = groupMap.getOrDefault(a.geo.pieces[pc].group, a.geo.pieces[pc].group)
  if a.geo != nil: c.geoAfter = a.geo.clone
  a.push c
  if flash: a.dupFlashAt = epochTime()
  a.say(if linked: "Created a linked duplicate" else: "Duplicated")

proc affineOf*(f: proc(p: Vec3): Vec3): Affine
proc transformSelectedGroups*(a: App, x: Affine)

proc moveSelection*(a: App, d: Vec3, label = "Move") =
  ## Moves selected objects (with their geometry) and selected geometry.
  let sel = a.selection
  let geoSel = (a.selPieces.len > 0 or a.selFaces.len > 0) and a.geo != nil
  if sel.len == 0 and not geoSel: return
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  let before = snapshotObjects(sel)
  for o in sel: a.setPose(o, o.pos + d, o.rot)
  if geoSel:
    let faces = a.selectedFaceSet
    let hold = a.holdTextures(faces)
    a.geo.detachPoints(faces)
    a.geo.movePoints(a.geo.pointsOf(faces), d)
    a.releaseTextures(hold)
  a.transformSelectedGroups(affineOf(proc(p: Vec3): Vec3 = p + d))
  a.push editCmd(label, sel, before, geoBefore, a.geo)

# --- array -------------------------------------------------------------------------------------

const
  MaxArrayCopies* = 256
  MaxArrayCells* = 4096.0

type ArrayPlan* = object
  ## Where Array's copies go (arrayPlan).
  start*: Vec3                ## The selection's base (selectionBase).
  shift*: Vec3                ## Snap ends: how far the selection moves to put that base on the grid.
  offsets*: seq[Vec3]         ## Each copy's offset from where the selection is now (shift included).
  err*: string                ## Why there's nothing to make ("" = offsets are ready).

proc selectionMedian*(a: App): (bool, Vec3) =
  ## Blender's Median Point for whole things: the average of each selected
  ## thing's own middle, an object's origin, a piece's corners averaged, a
  ## face that's selected on its own its corners averaged. A big piece counts
  ## as much as a small one.
  var sum = vec3(0, 0, 0)
  var n = 0
  for o in a.selection:
    sum += o.pos
    inc n
  if a.geo != nil:
    proc middle(a: App, faces: openArray[int]): (bool, Vec3) =
      var seen: HashSet[int32]
      var c = vec3(0, 0, 0)
      for fi in faces:
        for v in a.geo.faces[fi].verts:
          if not seen.containsOrIncl(v): c += a.geo.points[v]
      if seen.len > 0: result = (true, c / seen.len.float32)
    for pc in a.selPieces:
      let (ok, c) = a.middle(a.facesOfPiece(pc))
      if ok:
        sum += c
        inc n
    for fi in a.selFaces:
      if fi notin 0 ..< a.geo.faces.len or a.geo.faces[fi].piece in a.selPieces: continue
      let (ok, c) = a.middle([fi])
      if ok:
        sum += c
        inc n
  if n > 0: result = (true, sum / n.float32)

proc selectionBase*(a: App): (bool, Vec3) =
  ## Array's pivot: the bottom of the selection (its lowest point, Y is up)
  ## under its median point, so an end point clicked on a floor stands the
  ## last copy on it.
  let (ok, m) = a.selectionMedian
  let (bok, lo, _) = a.selectionBounds
  if ok and bok: result = (true, vec3(m.x, lo.y, m.z))
  elif ok: result = (true, m)

proc arrayPlan*(a: App): ArrayPlan =
  ## Array: copies spread evenly from the selection's base to the end point,
  ## the last one's base on the end; with Fixed distance, each copy
  ## arrayCells grid cells past the one before, toward the end point and on
  ## past it (the end only gives the way). Snap to grid moves each copy the
  ## least it takes, on each axis, to put its nearest edge (of its bounds) on
  ## a grid line, never its middle. Snap ends first does that to the
  ## selection itself (it moves there) and puts the end point on the grid.
  let geoSel = a.geo != nil and (a.selPieces.len > 0 or a.selFaces.len > 0)
  if a.selection.len == 0 and not geoSel:
    result.err = "Select what to copy (Ctrl+click adds or removes)"
    return
  let (ok, s) = a.selectionBase
  if not ok:
    result.err = "Select what to copy (Ctrl+click adds or removes)"
    return
  result.start = s
  if not a.arrayEndSet:
    result.err = "Click where the last copy's base goes"
    return
  let n = clamp(a.arrayCopies.int, 1, MaxArrayCopies)
  let g = a.grid
  let (_, lo, hi) = a.selectionBounds
  proc edgeSnapped(off: Vec3): Vec3 =
    # The selection's bounds moved by off, then on each axis by whichever is
    # less: its low edge onto the nearest grid line or its high edge.
    result = off
    for i in 0 .. 2:
      let l = lo[i] + off[i]
      let h = hi[i] + off[i]
      let dl = snapTo(l, g) - l
      let dh = snapTo(h, g) - h
      result[i] = result[i] + (if abs(dl) <= abs(dh): dl else: dh)
  var e = a.arrayEnd
  var s0 = s
  if a.arraySnap and a.arraySnapEnds:
    result.shift = edgeSnapped(vec3(0, 0, 0))
    s0 = s + result.shift
    e = vec3(snapTo(e.x, g), snapTo(e.y, g), snapTo(e.z, g))
  var dir = e - s0
  if a.arrayFixed:
    if dir.length < 1e-4:
      result.err = "The end point is on the selection's base: it gives no way to go"
      return
    dir = dir.normalize * (clamp(a.arrayCells, 1, MaxArrayCells).float32 * g)
  for k in 1 .. n:
    let d = if a.arrayFixed: dir * k.float32 else: dir * (k.float32 / n.float32)
    let off = s0 + d - s
    result.offsets.add(if a.arraySnap: edgeSnapped(off) else: off)
  let sh = result.shift
  if result.offsets.allIt((it - sh).length < 1e-4):
    result.err = "The end is on the selection's base: every copy would be in the same place"

proc arraySelection*(a: App): bool =
  ## Array's Apply: the copies arrayPlan says, as Ctrl+D makes them (groups
  ## copied as groups, a group's members stay in its open group, UV lock
  ## followed), and with Snap ends the selection's move onto the grid, all in
  ## one undo step. The selection stays selected and its copies join it.
  a.expandGroupSelection()
  let plan = a.arrayPlan
  if plan.err.len > 0:
    a.say("Could not make the array: " & plan.err, true)
    return
  let sel = a.selection
  let geoSel = a.geo != nil and (a.selPieces.len > 0 or a.selFaces.len > 0)
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  var c = Cmd(label: "Array", kind: ckAdd, geoBefore: geoBefore)
  if plan.shift.length >= 1e-6:
    # Snap ends: the selection itself onto the grid first (moveSelection's
    # work, its objects' change kept as a step inside this one).
    let before = snapshotObjects(sel)
    for o in sel: a.setPose(o, o.pos + plan.shift, o.rot)
    if geoSel:
      let faces = a.selectedFaceSet
      let hold = a.holdTextures(faces)
      a.geo.detachPoints(faces)
      a.geo.movePoints(a.geo.pointsOf(faces), plan.shift)
      a.releaseTextures(hold)
    let d = plan.shift
    a.transformSelectedGroups(affineOf(proc(p: Vec3): Vec3 = p + d))
    if sel.len > 0:
      var m = Cmd(label: "Array", kind: ckEdit, objs: sel, before: before)
      for o in sel: m.after.add o.snapshot
      c.extra.add m
  let src = if geoSel: a.selectedFaceSet.toSeq.sorted else: @[]
  var id = a.objects.nextId
  var madeObjs: seq[LevelObject]
  var madePieces: seq[int32]
  for off in plan.offsets:
    let d = off - plan.shift          # from where the selection is now
    let groupMap = a.copySelectedGroups(d, false)
    for o in sel:
      let dup = o.duplicate(id)
      let og = a.objGroup(o)
      a.addToGroup(dup, groupMap.getOrDefault(og, og))
      inc id
      if a.geo != nil and o.objectCode != -1:
        let faces = a.geo.objectFaces(o.objectCode)
        let added = a.geo.duplicateFaces(faces, vec3(0, 0, 0))
        for fi in added: a.geo.faces[fi].objectId = dup.objectCode
      a.setPose(dup, dup.pos + d, dup.rot)
      a.objects.add dup
      a.ensureVisible(dup)
      c.objs.add dup
      c.indices.add dup.file.list.findChild(dup.node)
      madeObjs.add dup
    if geoSel:
      var hold = a.holdTextures(src.toHashSet)
      let added = a.geo.duplicateFaces(src, d)
      # Each copy keeps its original's mapping (added is in src's order).
      for h in hold.mitems: h.face = added[src.binarySearch(h.face)]
      a.releaseTextures(hold)
      var seen: HashSet[int32]
      for fi in added:
        let pc = a.geo.faces[fi].piece
        if seen.containsOrIncl(pc): continue
        madePieces.add pc
        a.geo.pieces[pc].group = groupMap.getOrDefault(a.geo.pieces[pc].group, a.geo.pieces[pc].group)
  if a.geo != nil: c.geoAfter = a.geo.clone
  a.push c
  # The originals stay selected (the geometry undo puts back clears pieces,
  # so this is the state after it) and the copies join them.
  for o in madeObjs: o.selected = true
  for pc in madePieces: a.selPieces.incl pc
  let n = plan.offsets.len
  a.say &"Array: {n} cop" & (if n == 1: "y" else: "ies") &
        (if plan.shift.length >= 1e-6: ", the selection moved onto the grid" else: "")
  true

proc rotateSelection*(a: App, axis: Vec3, deg: float32, label = "Rotate") =
  ## Rotates the selection about its center (objects also turn in place).
  let sel = a.selection
  let geoSel = (a.selPieces.len > 0 or a.selFaces.len > 0) and a.geo != nil
  if sel.len == 0 and not geoSel: return
  let (ok, pivot) = a.selectionCenter
  if not ok: return
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  let before = snapshotObjects(sel)
  for o in sel:
    let r = turnRotation(o.rot, axis, deg)
    let p = if sel.len > 1 or geoSel: rotateAxis(o.pos, pivot, axis, deg) else: o.pos
    a.setPose(o, p, r)
  if geoSel:
    let faces = a.selectedFaceSet
    let hold = a.holdTextures(faces)
    a.geo.detachPoints(faces)
    a.geo.transformPoints(a.geo.pointsOf(faces), proc(p: Vec3): Vec3 = rotateAxis(p, pivot, axis, deg))
    a.releaseTextures(hold)
  a.transformSelectedGroups(affineOf(proc(p: Vec3): Vec3 = rotateAxis(p, pivot, axis, deg)))
  a.push editCmd(label, sel, before, geoBefore, a.geo)

proc boxCenter(o: LevelObject): Vec3 =
  let (lo, hi) = o.pickBox
  (lo + hi) / 2

proc flipSelection*(a: App, axis: int) =
  ## Mirrors the selection across its center on one world axis, like
  ## TrenchBroom's flipSelection: geometry (including what objects own) is
  ## mirrored exactly, each object's box center is mirrored, and its facing and
  ## up directions are mirrored (TrenchBroom's entityYawPitchRoll; the local X
  ## side axis follows, since the pose has to stay a rotation). The center is
  ## snapped to half the grid, so odd-sized selections don't shift (TrenchBroom
  ## issue 1495).
  let sel = a.selection
  let geoSel = (a.selPieces.len > 0 or a.selFaces.len > 0) and a.geo != nil
  if sel.len == 0 and not geoSel: return
  let (ok, lo, hi) = a.selectionBounds
  if not ok: return
  let half = a.grid / 2
  let mid = (lo + hi) / 2
  let c = vec3(snapTo(mid.x, half), snapTo(mid.y, half), snapTo(mid.z, half))
  proc mirror(p: Vec3): Vec3 =
    result = p
    result[axis] = 2 * c[axis] - p[axis]
  proc mirrorDir(d: Vec3): Vec3 =
    result = d
    result[axis] = -d[axis]
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  let before = snapshotObjects(sel)
  var faces = if geoSel: a.selectedFaceSet else: initHashSet[int]()
  for o in sel:
    if a.geo != nil and o.objectCode != -1:
      for fi in a.geo.objectFaces(o.objectCode): faces.incl fi
    let m = objectMatrix(vec3(0, 0, 0), o.rot)
    let rot = objectRotation(-mirrorDir(m * vec3(1, 0, 0)), mirrorDir(m * vec3(0, 1, 0)),
                             mirrorDir(m * vec3(0, 0, 1)))
    # Where the box center sits relative to the position once turned.
    let (oldPos, oldRot) = (o.pos, o.rot)
    let target = mirror(o.boxCenter)
    o.pos = vec3(0, 0, 0)
    o.rot = rot
    let offset = o.boxCenter
    o.pos = oldPos
    o.rot = oldRot
    var pos = target - offset
    let doorCenter = if o.tag == "DOOR": o.node.xpath("OSD/Center") else: nil
    let oldCenter = if doorCenter != nil: parseVec3(doorCenter.str) else: vec3(0, 0, 0)
    case o.tag
    of "SNDG":
      # The sound volume is an axis-aligned box around the position.
      let bmin = o.node.xpath("OSD/Box/Min")
      let bmax = o.node.xpath("OSD/Box/Max")
      if bmin != nil and bmax != nil:
        let (l, h) = (parseVec3(bmin.str), parseVec3(bmax.str))
        if l != h:
          pos = mirror(o.pos)
          var nl = l
          var nh = h
          nl[axis] = -h[axis]
          nh[axis] = -l[axis]
          bmin.setText(fmtVec3(nl))
          bmax.setText(fmtVec3(nh))
    of "TRGV":
      # The trigger volume spans position .. position + size.
      let s = parseVec3(o.node.xpath("OSD/Size").str)
      if s != vec3(0, 0, 0):
        pos = mirror(o.pos + s)
        pos[(axis + 1) mod 3] = o.pos[(axis + 1) mod 3]
        pos[(axis + 2) mod 3] = o.pos[(axis + 2) mod 3]
    else: discard
    a.setPose(o, pos, rot, moveGeometry = false)
    if doorCenter != nil: doorCenter.setText(fmtVec3(mirror(oldCenter)))
  if faces.len > 0:
    # Objects' own geometry is their model: its textures always go with it.
    let hold = if geoSel: a.holdTextures(a.selectedFaceSet) else: @[]
    a.geo.detachPoints(faces)
    a.geo.transformPoints(a.geo.pointsOf(faces), mirror)
    a.geo.reverseWinding(faces)
    a.releaseTextures(hold)
  a.transformSelectedGroups(affineOf(mirror))
  a.push editCmd("Flip", sel, before, geoBefore, a.geo)

proc scatterSelection*(a: App) =
  ## Lays the selected objects out in a square grid on the ground plane, each
  ## one grid step clear of its neighbours (cells fit the largest object).
  let sel = a.selection
  if sel.len < 2: return
  let g = a.grid
  var cell = 0'f32
  var origin = vec3(Inf.float32)
  for o in sel:
    var (lo, hi) = o.pickBox
    if a.geo != nil and o.objectCode != -1:
      for fi in a.geo.objectFaces(o.objectCode):
        for v in a.geo.faces[fi].verts:
          lo = min(lo, a.geo.points[v])
          hi = max(hi, a.geo.points[v])
    cell = max(cell, max(hi.x - lo.x, hi.z - lo.z))
    origin = min(origin, o.pos)
  cell = ceil(cell / g) * g + g
  origin = vec3(snapTo(origin.x, g), 0, snapTo(origin.z, g))
  let cols = ceil(sqrt(sel.len.float32)).int
  let geoBefore = if a.geo != nil: a.geo.clone else: nil
  let before = snapshotObjects(sel)
  for i, o in sel:
    let p = vec3(origin.x + (i mod cols).float32 * cell, o.pos.y,
                 origin.z + (i div cols).float32 * cell)
    a.setPose(o, p, o.rot)
  a.push editCmd("Scatter", sel, before, geoBefore, a.geo)
  a.say &"Scattered {sel.len} object(s) {cell:g} apart"

proc newObject(a: App, tag: string, pos: Vec3, xml: string): LevelObject =
  ## Adds an object made from xml to its type's file (no undo step). It gets
  ## the next free object id and, for types that have one, the next free script
  ## id (ConsoleId, DoorId, ...).
  var file: ObjectFile = nil
  for o in a.objects:
    if o.tag == tag:
      file = o.file
      break
  if file == nil:
    for f in a.files:
      if f.path.extractFilename == "BINACJBO" & FileNames[tag] & ".xml": file = f
  if file == nil and tag in LightTags:
    for f in a.files:
      if f.path == a.proj.lightsPath: file = f
  if file == nil:
    let path = if tag in LightTags: a.proj.lightsPath
               else: a.proj.objectsDir / "BINACJBO" & FileNames[tag] & ".xml"
    let root = parseXml("<Oni><Objects></Objects></Oni>")
    file = ObjectFile(path: path, root: root, list: root.xpath("Objects"), dirty: true)
    a.files.add file
  let o = LevelObject(tag: tag, file: file)
  o.node = newElement(tag)
  file.list.add o.node
  o.restore(xml)
  o.node.setAttr("Id", $a.objects.nextId)
  if tag in ScriptIdFields:
    let path = ScriptIdFields[tag]
    var top = 0
    for other in a.objects:
      if other.tag == tag:
        try: top = max(top, parseInt(other.node.xpath(path).str.strip))
        except ValueError: discard
    let n = o.node.xpath(path)
    if n != nil: n.setText($(top + 1))
  o.syncFromNode()
  o.pos = pos
  if tag notin AimedTags: o.rot = vec3(0, 0, 0)   # a sun or spot keeps its slant
  o.syncToNode()
  a.objects.add o
  a.ensureVisible(o)   # placed in a hidden layer: shown on its own, as TrenchBroom does
  o

proc addObject*(a: App, tag: string, pos: Vec3): LevelObject =
  ## Places a new object: a copy of the level's first object of this type, or a template.
  var source: LevelObject = nil
  for o in a.objects:
    if o.tag == tag:
      source = o
      break
  let o = a.newObject(tag, pos, if source != nil: source.snapshot else: Templates[tag])
  a.push Cmd(label: "Create " & typeName(tag), kind: ckAdd, objs: @[o],
             indices: @[o.file.list.findChild(o.node)])
  a.clearSelection()
  o.selected = true
  o

proc addOwnedGeometry(a: App, o: LevelObject, prefab: Geometry) =
  ## prefab's faces, in object space, become o's geometry (one new piece).
  let m = objectMatrix(o.pos, o.rot)
  let base = a.geo.points.len.int32
  let piece = a.geo.pieces.len.int32
  for q in prefab.points: a.geo.points.add m * q
  a.geo.pieces.add Piece()
  for f in prefab.faces:
    var nf = f
    for v in nf.verts.mitems: v += base
    nf.objectId = o.objectCode
    nf.piece = piece
    a.geo.faces.add nf
  a.geo.bump()

proc addProjectTextures(a: App, names: seq[string]) =
  ## Textures now in env/images that the Texture Browser and views don't know yet.
  var added = false
  for t in names:
    if t notin a.textures and fileExists(a.proj.imagesDir / t & ".tga"):
      a.textures.add t
      added = true
  if added:
    a.textures.sort
    a.thumbsLoaded = false

proc furnitureClasses*(a: App): HashSet[string] =
  ## Classes of the level's furniture.
  for o in a.objects:
    if o.tag == "FURN": result.incl o.node.xpath("OSD/Class").str.strip

proc geometryModels*(a: App): HashSet[string] =
  ## Models imported as level geometry with faces still in the level.
  if a.geo == nil: return
  for f in a.geo.faces:
    if f.model.len > 0: result.incl f.model

proc creditedModels*(a: App): HashSet[string] =
  ## What credits.nim lists: furniture classes and models imported as geometry.
  a.furnitureClasses + a.geometryModels

proc syncCredits*(a: App) =
  ## Keeps Third-party licenses.txt (credits.nim) to the credited models in the
  ## level, after every edit, undo, redo and project load, and says what changed.
  if a.proj == nil or a.proj.preview: return
  let key = (objEpoch, a.proj.dir)
  if key == a.creditsSeen: return
  a.creditsSeen = key
  let r = syncLicenses(a.proj.dir, a.proj.credits, a.creditedModels)
  if r.error.len > 0: a.say("Could not update " & LicensesFile & ": " & r.error, true)
  for cls in r.added: a.say(LicensesFile & ": added the credit of " & cls)
  for cls in r.removed:
    a.say(LicensesFile & ": removed the credit of " & cls & ", its model is no longer in the project")

proc creditedClass*(a: App, base, credit: string): string =
  ## The furniture class for a model named base with this credit: base,
  ## unless the level or the credits use it for a model credited otherwise
  ## (two "scene.gltf" downloads), then base_2 and so on.
  let present = a.creditedModels
  result = base
  var n = 2
  while (result in present or result in a.proj.credits) and
        a.proj.credits.getOrDefault(result).text != credit:
    let suffix = "_" & $n
    result = base[0 ..< min(base.len, 31 - suffix.len)] & suffix
    inc n

proc addImportedModel*(a: App, r: ImportedModel, pos: Vec3): LevelObject =
  ## A model from File > Import > Models (modelimport.nim): a new
  ## furniture object owning the model's faces, as one undo step. Nil (and a
  ## message) when the level can't take geometry. Leaves the selection alone.
  if a.geo == nil:
    a.say("This project has no editable geometry, so it can't take " & r.name, true)
    return nil
  let geoBefore = a.geo.clone
  let o = a.newObject("FURN", pos, furnitureXml(r.name))
  a.addOwnedGeometry(o, r.geo)
  a.addProjectTextures(r.textures)
  a.push Cmd(label: "Import " & r.name, kind: ckAdd, objs: @[o],
             indices: @[o.file.list.findChild(o.node)], geoBefore: geoBefore, geoAfter: a.geo.clone)
  o

proc addImportedGeometry*(a: App, r: ImportedModel, pos: Vec3): int32 =
  ## A model from File > Import > Models as level geometry: its faces become
  ## one new piece of the level's own geometry at pos (the model's bottom
  ## center), without furniture's flags, so they hide what's behind them and
  ## are edited face by face. Each face keeps r.name (Face.model) for its
  ## credit. One undo step; returns the piece, -1 (and a message) when the
  ## level can't take geometry. Leaves the selection alone.
  if a.geo == nil:
    a.say("This project has no editable geometry, so it can't take " & r.name, true)
    return -1
  let geoBefore = a.geo.clone
  let base = a.geo.points.len.int32
  result = a.geo.pieces.len.int32
  for q in r.geo.points: a.geo.points.add q + pos
  a.geo.pieces.add Piece()
  for f in r.geo.faces:
    var nf = f
    for v in nf.verts.mitems: v += base
    nf.flags = nf.flags and not FurnitureFlags
    nf.objectId = -1
    nf.piece = result
    nf.model = r.name
    a.geo.faces.add nf
  a.geo.bump()
  a.addProjectTextures(r.textures)
  a.push geoCmd("Import " & r.name, geoBefore, a.geo)

proc importedTextures(a: App, p: Preset, prefab: Geometry): seq[string] =
  ## Copies an imported model's textures into the project (as custom
  ## textures), each under its own name unless the project has a different
  ## picture by that name: then name_2 and so on, and prefab's faces follow.
  var renamed: Table[string, string]
  var added = false
  for t in p.textures:
    let src = p.imported / t & ".tga"
    if not fileExists(src): continue
    let bytes = readFile(src)
    var name = t
    var n = 2
    while fileExists(a.proj.imagesDir / name & ".tga") and readFile(a.proj.imagesDir / name & ".tga") != bytes:
      name = t & "_" & $n
      inc n
    if not fileExists(a.proj.imagesDir / name & ".tga"):
      createDir(a.proj.imagesDir)
      writeFile(a.proj.imagesDir / name & ".tga", bytes)
      if name notin a.proj.customTextures: a.proj.customTextures.add name
      added = true
    if name != t: renamed[t] = name
    result.add name
  for f in prefab.faces.mitems:
    if f.texture in renamed: f.texture = renamed[f.texture]
  if added:
    # In the Custom textures collection, as the import put them.
    a.addProjectTextures(result)
    a.refreshCollections()
    if "custom" notin a.proj.textureCollections: a.proj.textureCollections.add "custom"
    a.proj.save()

proc addPreset*(a: App, p: Preset, pos: Vec3): LevelObject =
  ## Places a preset from the entity browser, with the geometry, textures and
  ## files it brings. Nil (and a message) when the level can't take it.
  if p.generic: return a.addObject(p.tag, pos)
  if p.prefab.len > 0 and a.geo == nil:
    a.say("This project has no editable geometry, so it can't take " & p.label, true)
    return nil
  var prefab: Geometry = nil
  if p.prefab.len > 0:
    try: prefab = loadGeometry(p.prefabPath)
    except CatchableError as e:
      a.say("Could not read " & p.label & " from the entity " &
            (if p.imported.len > 0: "browser's imported models: " else: "library: ") & e.msg, true)
      return nil
  # An imported model's textures, by the name they have here.
  var textures = p.textures
  if p.imported.len > 0 and prefab != nil: textures = a.importedTextures(p, prefab)
  let geoBefore = if prefab != nil: a.geo.clone else: nil
  let o = a.newObject(p.tag, pos, p.presetXml)
  if o.tag == "CHAR":
    # Scripts address characters by name.
    o.node.xpath("OSD/Name").setText(o.node.xpath("OSD/Class").str & "_" & $o.id)
  if o.tag == "DOOR" and p.doorCenter.len > 0:
    o.node.xpath("OSD/Center").setText(fmtVec3(objectMatrix(pos, o.rot) * parseVec3(p.doorCenter)))
  if prefab != nil:
    a.addOwnedGeometry(o, prefab)
    for t in (if p.imported.len > 0: @[] else: p.textures):
      let src = libraryImages() / t & ".tga"
      let dst = a.proj.imagesDir / t & ".tga"
      if not fileExists(dst) and fileExists(src):
        createDir(a.proj.imagesDir)
        copyFile(src, dst)
    a.addProjectTextures(textures)
  for f in p.oniFiles:
    let src = libraryOni() / f
    let dst = a.proj.oniDir / f
    if fileExists(dst): continue
    if fileExists(src):
      createDir(a.proj.oniDir)
      copyFile(src, dst)
    else:
      a.say(&"{p.label}: {f} isn't in the entity library; build it to pack the texture", warning = true)
  # An imported model's credit (credits.nim) comes along to this project.
  if p.imported.len > 0 and p.credit.len > 0:
    let cls = o.node.xpath("OSD/Class").str.strip
    if cls.len > 0 and cls notin a.proj.credits:
      a.proj.credits[cls] = Credit(text: cleanCredit(p.credit), file: p.detail.split(" · ")[0])
      try: a.proj.save()
      except CatchableError: discard
  a.push Cmd(label: "Create " & p.label, kind: ckAdd, objs: @[o],
             indices: @[o.file.list.findChild(o.node)], geoBefore: geoBefore,
             geoAfter: if prefab != nil: a.geo.clone else: nil)
  a.clearSelection()
  o.selected = true
  o

const ImportedDecalsGroup* = "Imported decals"

proc refreshDecalPresets*(a: App) =
  ## The entity browser's decals made from pictures: the open project's own.
  a.presets.keepItIf(it.group != ImportedDecalsGroup)
  if a.proj == nil: return
  for d in a.proj.importedDecals:
    let png = a.proj.decalsDir / d.texture & ".png"
    a.presets.add Preset(group: ImportedDecalsGroup, label: d.cls[DecalClassPrefix.len .. ^1], detail: d.cls,
      tag: "PART", picture: (if fileExists(png): png else: ""),
      fields: @[("OSD/Class", d.cls), ("OSD/Flags", "12"), ("OSD/DecalScale", fmtFloat(d.half.x) & " " & fmtFloat(d.half.y))])

proc loadPresets*(a: App) =
  # The library may have been rebuilt: models are read again on next use.
  clearModelCache()
  if a.rend != nil: a.rend.clearModels()
  a.presets = builtinPresets()
  try: a.presets.add loadLibrary()
  except CatchableError as e: a.say("Could not read the entity library: " & e.msg, true)
  a.presets.add loadImported()
  a.refreshDecalPresets()
  # Atlas entries can't be replaced: a rebuilt library's previews get new keys.
  a.previewStamp = libraryStamp()

proc refreshImported*(a: App) =
  ## The entity browser's imported models after one was added or removed.
  a.presets.keepItIf(it.imported.len == 0)
  a.presets.add loadImported()

proc presetsCurrent*(a: App): bool =
  ## False once the library was rebuilt (by another Catwalk) since loadPresets.
  a.previewStamp == libraryStamp()

proc previewKey*(a: App, p: Preset): string =
  ## The preset's preview in the UI atlas ("" = it has none); see loadPreviews.
  let k = p.thumbKey
  if p.imported.len > 0 or p.picture.len > 0: "ent:" & k
  elif k.len > 0 and a.previewStamp.len > 0: "ent:" & a.previewStamp & ":" & k else: ""

proc loadPreviews*(a: App, wanted: seq[Preset]) =
  ## Adds the previews the entity browser shows to the UI atlas, once each.
  let sk = a.sk
  var added = false
  for p in wanted:
    let key = a.previewKey(p)
    if key.len == 0 or key in a.previewTried: continue
    let path = p.thumbPath
    # Missing while the previews are still being rendered: try again later.
    if not fileExists(path) and p.imported.len == 0 and p.picture.len == 0 and not hasPreviews(): continue
    a.previewTried.incl key
    if not fileExists(path): continue
    try:
      let img = readImage(path)
      if sk.builder == nil: sk.builder = newAtlasBuilderFromAtlas(sk.atlas, sk.image)
      if not sk.builder.addImage(key, img):
        sk.builder.growAtlas(sk.builder.size * 2)
        discard sk.builder.addImage(key, img)
      added = true
    except CatchableError: discard
  if added:
    sk.image = sk.builder.atlasImage
    sk.atlas = sk.builder.atlas
    sk.uploadAtlas()

# --- issues ----------------------------------------------------------------------------------

proc findIssues*(a: App, extra: seq[(Severity, string)] = @[]) =
  ## Fills the Issues list; `extra` adds lines from elsewhere (a build log's
  ## warnings) that the checks here don't already name. An issue that was
  ## already listed keeps the time it was first found.
  var seen: Table[string, float]
  for iss in a.issues: seen[iss.text] = iss.time
  a.issues.setLen 0
  # Build leaves hidden things out (pieces, objects, layers), so their checks are skipped.
  var ids: CountTable[int]
  var player = false
  var hiddenCodes: HashSet[int32]
  for o in a.objects:
    ids.inc o.id
    if not a.visible(o):
      if o.objectCode != -1: hiddenCodes.incl o.objectCode
      continue
    if o.tag == "CHAR" and "IsPlayer" in o.node.xpath("OSD/Flags").str: player = true
  if not player:
    a.issues.add Issue(severity: sevWarning, text: "No player start (a character with the IsPlayer flag)", face: -1)
  for o in a.objects:
    if ids[o.id] > 1:
      a.issues.add Issue(severity: sevError, text: &"{typeName(o.tag)} #{o.id}: duplicate object id", obj: o, face: -1)
    if a.visible(o) and o.tag in ["CHAR", "FURN", "WEAP", "PWRU", "CONS", "DOOR", "TURR", "TRIG"] and
       o.node.xpath("OSD/Class").str.strip.len == 0:
      a.issues.add Issue(severity: sevError, text: &"{typeName(o.tag)} #{o.id}: no class", obj: o, face: -1)
    if a.visible(o) and o.isDecal and a.geo != nil:
      # The game looks for a decal's wall along its -Y (EPrNewDecal).
      let land = a.decalLanding(o)
      if not land.hit:
        a.issues.add Issue(severity: sevWarning, obj: o, face: -1, text: &"Decal #{o.id}: no wall within " &
          &"{DecalReach:g} units behind it (its -Y), so the game draws nothing")
      elif land.noDecals:
        a.issues.add Issue(severity: sevWarning, obj: o, face: -1,
          text: &"Decal #{o.id}: its wall has the No decals flag, so the game draws nothing")
  if a.geo != nil and GeometryLayer notin a.layerHidden:
    let g = a.geo
    proc leftOut(fi: int): bool =
      let f = g.faces[fi]
      (f.piece >= 0 and f.piece < g.pieces.len and g.pieces[f.piece].hidden) or
        (f.objectId != -1 and f.objectId in hiddenCodes)
    var missing: CountTable[string]
    var found: Table[string, bool]   # Each texture looked up once.
    var untextured = 0
    var firstUntextured = -1
    for i, f in a.geo.faces:
      if leftOut(i): continue
      if f.verts.len < 3:
        a.issues.add Issue(severity: sevError, text: &"Face {i}: fewer than three corners", face: i)
      elif f.texture == "NONE":
        # As Build counts them: every face that doesn't become a marker.
        if markerMaterial(f).len == 0:
          inc untextured
          if firstUntextured < 0: firstUntextured = i
      elif f.isMarkerFace or f.isInvisibleFace: discard
      elif f.texture notin found:
        found[f.texture] = a.hasTexture(f.texture)
        if not found[f.texture]: missing.inc f.texture
      elif not found[f.texture]:
        missing.inc f.texture
    for t, n in missing:
      a.issues.add Issue(severity: sevWarning, face: -1,
        text: &"Texture {t} ({n} faces): not in env/images or any Texture Collection: enable the one that has it")
    if untextured > 0:
      # A level made with no textures: they come from Texture Collections.
      a.issues.add Issue(severity: sevWarning, face: firstUntextured,
        text: &"{untextured} face(s) have no texture yet, and Build needs one on each: enable a " &
              "collection in Texture Collections and give them one from the Texture Browser")
    for fp in a.geo.faceProblems:
      if leftOut(fp.face): continue
      a.issues.add Issue(severity: fp.severity, text: &"{fp.faceRef.capitalizeAscii}: {fp.text}", face: fp.face, corner: fp.corner)
  for (sev, l) in extra:
    let text = l.capitalizeAscii
    if a.issues.anyIt(it.text == text): continue
    let (face, corner) = if a.geo != nil: parseFaceRef(text) else: (-1, -1)
    a.issues.add Issue(severity: sev, text: text, face: face, corner: corner)
  if a.mcpPortIssue.len > 0:
    a.issues.add Issue(severity: sevError, text: a.mcpPortIssue, face: -1, mcpPort: true)
  if a.crashReport.len > 0:
    a.issues.add Issue(severity: sevError, text: CrashIssue, face: -1, report: a.crashReport)
  a.issues.sort(proc(x, y: Issue): int = cmp(x.severity, y.severity))   # Errors first; stable.
  let now = epochTime()
  a.issuesTime = now
  for iss in a.issues.mitems: iss.time = seen.getOrDefault(iss.text, now)

include groups
include mapcolls

proc inwardNote*(n: int, action: InwardAction): string =
  ## What Inward Faces did, for the status line.
  if n == 0: return "no inward faces"
  let what = if n == 1: "1 inward face" else: $n & " inward faces"
  case action
  of iaInvisible: what & " made Invisible"
  of iaRemove: what & " removed"

proc linkedInward(a: App, check: InwardCheck, found: seq[int]): tuple[faces: seq[int], left, unaligned: int] =
  ## Linked copies have to stay alike (an edit inside one is copied into the
  ## rest, syncLinkedGroups): a face of a link set changes in every copy when
  ## it's inward in every copy, else in none. Copies that don't line up face
  ## for face (as replaceContents pairs them, through their xforms) are left
  ## alone. left: faces of found left alone so; unaligned: those of them in
  ## copies that don't line up.
  result.faces = found
  if a.geo == nil: return
  let linked = a.linkedGroups
  if linked.len == 0: return
  let tree = a.groupTree
  let byPiece = a.geo.pieceFaces
  var bySet: Table[string, seq[int32]]
  for id in linked: bySet.mgetOrPut(a.groups[a.groupAt(id)].link, @[]).add id
  let foundSet = toHashSet(found)
  var banned, added: HashSet[int]
  for _, all in bySet:
    # The copies not inside another copy of the same set.
    var members: seq[int32]
    for m in all:
      if not all.anyIt(it != m and a.inside(m, it)): members.add m
    if members.len < 2: continue
    var lists: seq[seq[int]]
    for m in members:
      let set = tree.subtree(m)
      var fl: seq[int]
      for pc in 0 ..< a.geo.pieces.len:
        if a.geo.pieces[pc].group in set:
          for fi in byPiece[pc]:
            if a.geo.faces[fi].objectId == -1: fl.add fi
      lists.add fl
    # Line the copies up with the first: each of its faces, carried through
    # the copies' xforms, is a face of each copy with the same corners (in
    # any order: a copy's faces and corners needn't come in the same order).
    var aligned = lists.allIt(it.len == lists[0].len)
    if aligned:
      let back = a.groups[a.groupAt(members[0])].xform.inverse
      for k in 1 ..< members.len:
        let x = a.groups[a.groupAt(members[k])].xform * back
        proc key(p: Vec3): (int, int, int) =
          (int(floor(p.x * 4)), int(floor(p.y * 4)), int(floor(p.z * 4)))
        proc centerOf(fi: int): Vec3 =
          for v in a.geo.faces[fi].verts: result += a.geo.points[v]
          result /= max(1, a.geo.faces[fi].verts.len).float32
        var cells: Table[(int, int, int), seq[int]]
        for fi in lists[k]: cells.mgetOrPut(key(centerOf(fi)), @[]).add fi
        var order = newSeq[int](lists[0].len)
        var taken: HashSet[int]
        for i, f0 in lists[0]:
          let c = x.apply(centerOf(f0))
          let pts = a.geo.faces[f0].verts.mapIt(x.apply(a.geo.points[it]))
          let (kx, ky, kz) = key(c)
          var match = -1
          block search:
            for dx in -1 .. 1:
              for dy in -1 .. 1:
                for dz in -1 .. 1:
                  for fk in cells.getOrDefault((kx + dx, ky + dy, kz + dz)):
                    if fk in taken or a.geo.faces[fk].verts.len != pts.len: continue
                    var same = true
                    for v in a.geo.faces[fk].verts:
                      if not pts.anyIt((it - a.geo.points[v]).length <= 0.05):
                        same = false
                        break
                    if same:
                      match = fk
                      break search
          if match < 0:
            aligned = false
            break
          taken.incl match
          order[i] = match
        if not aligned: break
        lists[k] = order
    if not aligned:
      for l in lists:
        for fi in l:
          banned.incl fi
          if fi in foundSet: inc result.unaligned
      continue
    for i in 0 ..< lists[0].len:
      if not lists.anyIt(it[i] in foundSet): continue
      if lists.allIt(check.isInward(it[i])):
        for l in lists: added.incl l[i]
      else:
        for l in lists: banned.incl l[i]
  result.faces = @[]
  for fi in found:
    if fi in banned: inc result.left
    else: result.faces.add fi
  for fi in added:
    if fi notin banned and fi notin foundSet: result.faces.add fi

proc inwardFind*(a: App, faces: seq[int]): tuple[faces: seq[int], left, unaligned: int] =
  ## Of faces, the inward ones to change: every copy of a linked group alike
  ## (linkedInward). left: inward faces left alone for their linked copies.
  if a.geo == nil: return
  let check = inwardCheck(a.geo)
  var found: seq[int]
  for fi in faces:
    if check.isInward(fi): found.add fi
  a.linkedInward(check, found)

proc hideInnerFaces*(a: App, pieces: seq[int32]): tuple[made, left: int] =
  ## Spin extrude's Inner faces invisible, once its brushes are in (the push
  ## has copied them into every linked copy): of the new pieces' faces and
  ## the faces they cover (the ones they were spun from, a rail's end they
  ## meet: inwardfaces.touchedFaces), the ones nobody sees get the Invisible
  ## flag, every linked copy alike (linkedInward), in the same undo step.
  if a.geo == nil or a.undoStack.len == 0: return
  let (found, left, _) = a.inwardFind(a.geo.touchedFaces(pieces))
  result.left = left
  result.made = a.geo.applyInward(found, iaInvisible)
  if result.made > 0:
    # Every copy changed alike: nothing for the next sync to copy.
    a.storeLinkSigs()
    a.undoStack[^1].geoAfter = a.geo.clone

proc inwardFaces*(a: App, faces: seq[int], action: InwardAction, label = "Inward Faces"): int =
  ## Run > Add-Ons > Inward Faces (and MCP inward_faces): of faces, the ones
  ## nobody can see (inwardfaces.nim) get the Invisible flag or are removed,
  ## as one undo step. Returns how many changed (-1: no geometry).
  if a.geo == nil: return -1
  let (found, left, _) = a.inwardFind(faces)
  let before = a.geo.clone
  # Removing renumbers faces: the selected ones that stay keep their selection.
  var newIndex: seq[int]
  if action == iaRemove:
    let gone = toHashSet(found)
    var k = 0
    for i in 0 ..< a.geo.faces.len:
      newIndex.add(if i in gone: -1 else: k)
      if i notin gone: inc k
  result = a.geo.applyInward(found, action)
  let leftNote = if left > 0: &"; {left} left alone: not inward in every linked copy of their group" else: ""
  if result == 0:
    a.say(label & ": " & inwardNote(0, action) &
          (if left > 0: leftNote else: " (no face has a solid just in front of all of it)"))
    return
  if action == iaRemove:
    var sel: HashSet[int]
    for fi in a.selFaces:
      if fi < newIndex.len and newIndex[fi] >= 0: sel.incl newIndex[fi]
    a.selFaces = sel
    if a.lastFace >= 0 and a.lastFace < newIndex.len: a.lastFace = newIndex[a.lastFace]
  # Every linked copy changed alike: nothing for the sync to copy (it would
  # rebuild the copies, and their hidden pieces would show).
  a.storeLinkSigs()
  a.push geoCmd(label, before, a.geo)
  var note = label & ": " & inwardNote(result, action) & leftNote
  if action == iaInvisible and not a.showInvisible:
    note.add " (the Editor-only button's Invisible faces shows them)"
  a.say note

proc addTbMap*(a: App, r: TbImport, inward = -1): seq[int32] =
  ## A TrenchBroom map from File > Import > TrenchBroom map (tbmap.nim): its
  ## brushes become pieces where the map has them, its groups Catwalk groups
  ## (linked copies stay linked to each other, not to an earlier import of the
  ## same map), as one undo step. Open groups are closed first, so the map
  ## isn't put inside one (and copied into each of its linked copies).
  ## Returns the new pieces; empty (and a message) when the level can't take
  ## geometry. Leaves the selection alone.
  if a.geo == nil:
    a.say("This project has no editable geometry, so it can't take " & r.file.extractFilename, true)
    return
  if a.openGroups.len > 0:
    a.openGroups.setLen 0
    a.refreshOpenSet()
  let geoBefore = a.geo.clone
  let basePoint = a.geo.points.len.int32
  let basePiece = a.geo.pieces.len.int32
  let baseGroup = a.newGroupId
  var links: Table[string, string]
  for i, g in r.groups:
    var link = ""
    if g.link.len > 0:
      if g.link notin links: links[g.link] = a.newLink
      link = links[g.link]
    else: link = a.newLink
    a.groups.add Group(id: baseGroup + i.int32, name: g.name, link: link,
                       parent: (if g.parent >= 0: baseGroup + g.parent.int32 else: 0),
                       xform: Affine(m: g.m, t: g.t))
  a.geo.points.add r.geo.points
  for p in r.geo.pieces:
    var np = p
    np.group = if p.group > 0: baseGroup + p.group - 1 else: 0
    a.geo.pieces.add np
    result.add a.geo.pieces.high.int32
  for f in r.geo.faces:
    var nf = f
    for v in nf.verts.mitems: v += basePoint
    nf.piece += basePiece
    a.geo.faces.add nf
  # Its scale, which Level Rescale changes from (rather than on top of it).
  let name = r.file.extractFilename
  a.geo.mapScales.keepItIf(it.file != name)
  a.geo.mapScales.add MapScale(file: name, scale: parseFloat($r.scale))
  a.geo.bump()
  # Inward Faces on the map's faces (hidden by anything in the level), in the same undo step.
  a.inwardDone = 0
  a.inwardLeft = 0
  if inward >= 0:
    var mine: seq[int]
    for fi, f in a.geo.faces:
      if f.piece >= basePiece: mine.add fi
    let action = InwardAction(inward)
    let (found, left, _) = a.inwardFind(mine)
    a.inwardDone = a.geo.applyInward(found, action)
    a.inwardLeft = left
    a.storeLinkSigs()
  a.addProjectTextures(r.textures)
  a.push geoCmd("Import " & r.file.extractFilename, geoBefore, a.geo)

# --- Level Rescale ----------------------------------------------------------------------------

const
  MinRescale* = 0.001
  MaxRescale* = 1000.0

proc levelBounds*(a: App): (bool, Vec3, Vec3) =
  ## The box around the level's visible geometry (Level Rescale's corners):
  ## faces of hidden pieces, of hidden objects and hidden markers or invisible
  ## faces aren't in it.
  if a.geo == nil or not a.geometryVisible: return
  var hiddenOwners: HashSet[int32]
  for o in a.objects:
    if o.objectCode != -1 and not a.visible(o): hiddenOwners.incl o.objectCode
  var lo = vec3(Inf.float32, Inf.float32, Inf.float32)
  var hi = -lo
  var any = false
  for fi, f in a.geo.faces:
    if f.objectId != -1 and f.objectId in hiddenOwners: continue
    if not a.faceVisible(fi): continue
    for v in f.verts:
      lo = min(lo, a.geo.points[v])
      hi = max(hi, a.geo.points[v])
      any = true
  (any, lo, hi)

proc rescaleLevel*(a: App, k: float64, c: Vec3): string =
  ## Run > Add-Ons > Level Rescale: the whole level (hidden and locked parts
  ## too) k times its size about c, as one undo step. Geometry and furniture
  ## (its Scale) are scaled, UVs kept so textures scale with them; sizes in
  ## object data are scaled (trigger volumes, sound boxes, lights' and
  ## emissive faces' reach, decal sizes, soft shadows) and patrol path points
  ## moved; everything else keeps its size and moves with the level: its
  ## position is scaled about c, and doors, consoles, turrets and laser
  ## triggers take their own geometry along. Groups' xforms (so linked copies
  ## stay linked), the TrenchBroom maps' recorded scales, the game level's AI
  ## rooms and door frame links (at Build) and the views follow. Returns what
  ## it did.
  if a.geo == nil or not (k > 0) or k == 1: return ""
  if a.openGroups.len > 0:
    a.openGroups.setLen 0
    a.refreshOpenSet()
  let cd = dvec3(c.x, c.y, c.z)
  proc sc(p: Vec3): Vec3 =
    let r = cd + (dvec3(p.x, p.y, p.z) - cd) * k
    vec3(r.x.float32, r.y.float32, r.z.float32)
  proc scText(text: string): string =
    ## Numbers in object data times k.
    var parts: seq[string]
    for w in strutils.splitWhitespace(text):
      try:
        var t = formatFloat(parseFloat(w) * k, ffDecimal, 4)
        t.trimZeros()
        parts.add(if t == "-0": "0" else: t)
      except ValueError: parts.add w
    parts.join(" ")
  let objs = a.objects
  let geoBefore = a.geo.clone
  let before = snapshotObjects(objs)
  let projBefore = a.proj.projSettings
  # Faces of objects that keep their size go with them (setPose below), the
  # rest are scaled.
  var rigidCodes: HashSet[int32]
  for o in objs:
    if o.objectCode != -1 and not o.canScale: rigidCodes.incl o.objectCode
  var rigid, scaled: HashSet[int]
  for fi, f in a.geo.faces:
    if f.objectId != -1 and f.objectId in rigidCodes: rigid.incl fi
    else: scaled.incl fi
  if rigid.len > 0: a.geo.detachPoints(rigid)
  for v in a.geo.pointsOf(scaled): a.geo.points[v] = sc(a.geo.points[v])
  for fi in scaled:
    if a.geo.faces[fi].light.emitRadius > 0:
      a.geo.faces[fi].light.emitRadius = (a.geo.faces[fi].light.emitRadius * k).float32
  var moved, furniture, clamped = 0
  for o in objs:
    if o.canScale:
      a.setPose(o, sc(o.pos), o.rot, moveGeometry = false)
      let want = o.scale * k.float32
      var s = want
      for i in 0 .. 2: s[i] = clamp(s[i], MinScale, MaxScale)
      if s != want: inc clamped
      o.scale = s
      o.syncToNode()
      inc furniture
      continue
    a.setPose(o, sc(o.pos), o.rot)
    let node = o.node
    proc scaleField(path: string) =
      let e = node.xpath(path)
      if e != nil and e.str.strip.len > 0: e.setText(scText(e.str))
    case o.tag
    of "SNDG":
      scaleField("OSD/Box/Min")
      scaleField("OSD/Box/Max")
    of "TRGV": scaleField("OSD/Size")
    of "PART": scaleField("OSD/DecalScale")
    of "PATR":
      let pts = o.node.xpath("OSD/Points")
      if pts != nil:
        for e in pts:
          if e.kind == xnElement and e.attr("Point").len > 0:
            e.setAttr("Point", fmtVec3(sc(parseVec3(e.attr("Point")))))
    else:
      if o.tag in LightTags: scaleField("OSD/Radius")
    inc moved
    o.file.dirty = true
  # Groups: their xforms, so a linked copy still places its contents (and the
  # change isn't taken for an edit inside one).
  let x = Affine(m: [vec3(k.float32, 0, 0), vec3(0, k.float32, 0), vec3(0, 0, k.float32)],
                 t: c * (1 - k).float32)
  for g in a.groups.mitems: g.xform = x * g.xform
  for m in a.geo.mapScales.mitems: m.scale = parseFloat(formatFloat(m.scale * k, ffDefault, 12))
  if not a.proj.scratch: a.geo.rescaleOrig(k, cd)
  a.geo.bump()
  var cmd = editCmd("Rescale level", objs, before, geoBefore, a.geo)
  a.proj.softShadows *= k
  let projAfter = a.proj.projSettings
  if projAfter != projBefore:
    a.proj.save()
    cmd.extra.add Cmd(label: "Rescale level", kind: ckProject, projBefore: projBefore, projAfter: projAfter)
  a.push cmd
  a.refreshRooms()
  # The views keep showing the same spot.
  for i in 0 .. 3:
    if a.views[i].cam.kind == vk3D: a.views[i].cam.pos = sc(a.views[i].cam.pos)
  a.focus2D = sc(a.focus2D)
  a.zoom2D = (a.zoom2D / k).float32
  a.sync2D()
  result = &"Rescaled the level by {k:g} about {fmtVec3(c)}: {scaled.len} faces"
  if furniture > 0: result.add &", {furniture} furniture"
  if moved > 0: result.add &"; {moved} objects moved"
  if clamped > 0: result.add &"; {clamped} furniture at their Scale's limit ({MinScale:g}..{MaxScale:g}): their Scale field is off, their geometry isn't"
  a.say(result, warning = clamped > 0)

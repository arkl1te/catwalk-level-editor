## A split floor meets a wall. The two floor triangles use distinct vertex indices.
import std/sets
import vmath
import ../src/[geometry, geomops]

let mesh = Geometry(points: @[vec3(0, 0, 0), vec3(64, 0, 0), vec3(64, 64, 0),
    vec3(0, 0, 0), vec3(64, 64, 0), vec3(0, 64, 0), vec3(64, 0, 32)],
    faces: @[Face(verts: @[0'i32, 1, 2]), Face(verts: @[3'i32, 4, 5]),
             Face(verts: @[2'i32, 1, 6])])
let faces = [0, 1, 2].toHashSet
proc sharedEdgesMatch() =
  let f = mesh.faces
  doAssert dist(f[0].uvs[0], f[1].uvs[0]) < 0.0001
  doAssert dist(f[0].uvs[2], f[1].uvs[1]) < 0.0001
  doAssert dist(f[0].uvs[2], f[2].uvs[0]) < 0.0001
  doAssert dist(f[0].uvs[1], f[2].uvs[1]) < 0.0001
  doAssert dist(f[2].uvs[1], f[2].uvs[2]) > 0.1

for angle in [0'f32, 35'f32, 90'f32]:
  mesh.tileFaces(faces, 0, vec2(64, 32), vec2(0, 0), angle)
  sharedEdgesMatch()
  let corner = mesh.faces[2].uvs[2]
  let shift = vec2(0.25, -0.5)
  mesh.tileFaces(faces, 0, vec2(64, 32), shift, angle)
  doAssert dist(mesh.faces[2].uvs[2], corner + shift) < 0.0001
  let pivot = mesh.uvCenter(faces)
  for fi in faces:
    mesh.transformUVs(fi, pivot, vec2(0, 0), vec2(-1, 1), 15)
  sharedEdgesMatch()
echo "Texture tiling checks passed"

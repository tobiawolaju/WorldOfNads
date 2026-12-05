extends RefCounted
class_name MapPoiBuilder

## Builds one low-poly point of interest from merged boxes.
##
## Everything is baked into a single ArrayMesh per POI (one draw call) with
## vertex colours, and every box also becomes a BoxShape3D on one StaticBody3D.
## That keeps a large map cheap on the GL Compatibility/web renderer while still
## giving players real cover to fight around.

const WALL_COLOR := Color(0.44, 0.41, 0.36)
const ROOF_COLOR := Color(0.26, 0.24, 0.22)
const FLOOR_COLOR := Color(0.32, 0.30, 0.28)
const CRATE_COLOR := Color(0.48, 0.33, 0.16)
const CONTAINER_COLOR := Color(0.30, 0.24, 0.20)

static func build(
	parent: Node3D,
	center: Vector3,
	seed_value: int,
	material: Material,
	visibility_end: float = 130.0
) -> Node3D:
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_value

	var poi := Node3D.new()
	poi.name = "POI_%d_%d" % [int(center.x), int(center.z)]
	poi.position = center
	parent.add_child(poi)

	var body := StaticBody3D.new()
	body.name = "Collision"
	body.collision_layer = 1
	body.collision_mask = 1
	poi.add_child(body)

	var verts: Array[Vector3] = []
	var normals: Array[Vector3] = []
	var colors: Array[Color] = []
	var indices: Array[int] = []

	# Three shacks in a loose triangle leave the middle open for fights.
	var building_offsets: Array = [
		Vector3(-8.0, 0.0, -8.0),
		Vector3(8.0, 0.0, -8.0),
		Vector3(0.0, 0.0, 8.5),
	]
	for i in range(building_offsets.size()):
		var angle := float(rng.randi_range(0, 3)) * (PI * 0.5)
		var offset: Vector3 = building_offsets[i]
		var bt := Transform3D(Basis(Vector3.UP, angle), offset)
		_add_building(verts, normals, colors, indices, body, bt)

	# Shipping containers double as hard cover and landmarks.
	var container_offsets: Array = [
		Vector3(-10.0, 0.0, 9.0),
		Vector3(10.5, 0.0, 9.0),
	]
	for i in range(container_offsets.size()):
		var angle := float(rng.randi_range(0, 3)) * (PI * 0.5)
		var offset: Vector3 = container_offsets[i]
		var ct := Transform3D(Basis(Vector3.UP, angle), offset)
		_add_box(
			verts, normals, colors, indices, body,
			ct * Transform3D(Basis(), Vector3(0.0, 1.3, 0.0)),
			Vector3(6.0, 2.6, 2.6), CONTAINER_COLOR
		)
		_add_box(
			verts, normals, colors, indices, body,
			ct * Transform3D(Basis(), Vector3(3.8, 0.6, 0.0)),
			Vector3(1.2, 1.2, 1.2), CRATE_COLOR
		)

	var mesh := ArrayMesh.new()
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = PackedVector3Array(verts)
	arrays[Mesh.ARRAY_NORMAL] = PackedVector3Array(normals)
	arrays[Mesh.ARRAY_COLOR] = PackedColorArray(colors)
	arrays[Mesh.ARRAY_INDEX] = PackedInt32Array(indices)
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mesh.surface_set_material(0, material)

	var mi := MeshInstance3D.new()
	mi.name = "Mesh"
	mi.mesh = mesh
	mi.material_override = material
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	mi.visibility_range_end = visibility_end
	poi.add_child(mi)

	return poi


static func _add_building(
	verts: Array,
	normals: Array,
	colors: Array,
	indices: Array,
	body: StaticBody3D,
	bt: Transform3D
) -> void:
	# Floor.
	_add_box(verts, normals, colors, indices, body,
		bt * Transform3D(Basis(), Vector3(0.0, 0.1, 0.0)),
		Vector3(7.0, 0.2, 6.0), FLOOR_COLOR)
	# Back wall.
	_add_box(verts, normals, colors, indices, body,
		bt * Transform3D(Basis(), Vector3(0.0, 1.7, -2.85)),
		Vector3(7.0, 3.2, 0.3), WALL_COLOR)
	# Side walls.
	_add_box(verts, normals, colors, indices, body,
		bt * Transform3D(Basis(), Vector3(-3.35, 1.7, 0.0)),
		Vector3(0.3, 3.2, 6.0), WALL_COLOR)
	_add_box(verts, normals, colors, indices, body,
		bt * Transform3D(Basis(), Vector3(3.35, 1.7, 0.0)),
		Vector3(0.3, 3.2, 6.0), WALL_COLOR)
	# Partial front wall leaves a doorway.
	_add_box(verts, normals, colors, indices, body,
		bt * Transform3D(Basis(), Vector3(-2.4, 1.7, 2.85)),
		Vector3(2.2, 3.2, 0.3), WALL_COLOR)
	# Roof.
	_add_box(verts, normals, colors, indices, body,
		bt * Transform3D(Basis(), Vector3(0.0, 3.4, 0.0)),
		Vector3(7.6, 0.2, 6.6), ROOF_COLOR)
	# Interior crates.
	_add_box(verts, normals, colors, indices, body,
		bt * Transform3D(Basis(), Vector3(2.0, 0.8, 1.5)),
		Vector3(1.2, 1.2, 1.2), CRATE_COLOR)
	_add_box(verts, normals, colors, indices, body,
		bt * Transform3D(Basis(), Vector3(-1.6, 0.8, -1.6)),
		Vector3(1.2, 1.2, 1.2), CRATE_COLOR)


static func _add_box(
	verts: Array,
	normals: Array,
	colors: Array,
	indices: Array,
	body: StaticBody3D,
	xform: Transform3D,
	size: Vector3,
	color: Color
) -> void:
	var hx := size.x * 0.5
	var hy := size.y * 0.5
	var hz := size.z * 0.5

	var corners: Array = [
		Vector3(-hx, -hy, -hz),
		Vector3(hx, -hy, -hz),
		Vector3(hx, -hy, hz),
		Vector3(-hx, -hy, hz),
		Vector3(-hx, hy, -hz),
		Vector3(hx, hy, -hz),
		Vector3(hx, hy, hz),
		Vector3(-hx, hy, hz),
	]

	# Corner indices and outward normal for each face.
	var faces: Array = [
		[1, 2, 6, 5, Vector3(1.0, 0.0, 0.0)],
		[0, 4, 7, 3, Vector3(-1.0, 0.0, 0.0)],
		[4, 5, 6, 7, Vector3(0.0, 1.0, 0.0)],
		[0, 3, 2, 1, Vector3(0.0, -1.0, 0.0)],
		[3, 2, 6, 7, Vector3(0.0, 0.0, 1.0)],
		[0, 1, 5, 4, Vector3(0.0, 0.0, -1.0)],
	]

	var basis := xform.basis
	var origin := xform.origin
	for face in faces:
		var start := verts.size()
		var face_normal: Vector3 = face[4]
		var normal: Vector3 = (basis * face_normal).normalized()
		for j in range(4):
			var corner_index: int = face[j]
			var corner: Vector3 = corners[corner_index]
			verts.append(origin + basis * corner)
			normals.append(normal)
			colors.append(color)
		indices.append(start + 0)
		indices.append(start + 1)
		indices.append(start + 2)
		indices.append(start + 0)
		indices.append(start + 2)
		indices.append(start + 3)

	var shape := BoxShape3D.new()
	shape.size = size
	var cs := CollisionShape3D.new()
	cs.shape = shape
	cs.transform = xform
	body.add_child(cs)

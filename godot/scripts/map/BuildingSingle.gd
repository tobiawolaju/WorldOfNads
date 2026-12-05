@tool
extends Node3D
class_name BuildingSingle

## Editable single building piece. Use for artistic placement in the editor.
## type: 0 = shack, 1 = container

enum BuildingType { SHACK, CONTAINER }

const PoiBuilder := preload("res://scripts/map/MapPoiBuilder.gd")

@export var building_type: BuildingType = BuildingType.SHACK:
	set(v):
		if building_type == v:
			return
		building_type = v
		if is_inside_tree():
			_rebuild()

@export var seed_value: int = 1001:
	set(v):
		if seed_value == v:
			return
		seed_value = v
		if is_inside_tree():
			_rebuild()

## 0 disables visibility range culling (recommended for authored buildings).
@export var visibility_end: float = 0.0:
	set(v):
		if visibility_end == v:
			return
		visibility_end = v
		if is_inside_tree():
			_rebuild()

var _poi_material: StandardMaterial3D

func _ready() -> void:
	_ensure_material()
	_rebuild()

func _ensure_material() -> void:
	if _poi_material == null:
		_poi_material = StandardMaterial3D.new()
		_poi_material.vertex_color_use_as_albedo = true
		_poi_material.roughness = 1.0
		_poi_material.metallic = 0.0
		_poi_material.specular_mode = BaseMaterial3D.SPECULAR_DISABLED
		_poi_material.cull_mode = BaseMaterial3D.CULL_DISABLED

func _rebuild() -> void:
	if not is_inside_tree():
		return
	_ensure_material()
	var to_remove: Array[Node] = []
	for child in get_children():
		if child is Node3D and child.name.begins_with("_Generated_"):
			to_remove.append(child)
	for child in to_remove:
		child.free()

	var rng := RandomNumberGenerator.new()
	rng.seed = seed_value

	var root := Node3D.new()
	root.name = "_Generated_Building"
	add_child(root)

	var body := StaticBody3D.new()
	body.name = "Collision"
	body.collision_layer = 1
	body.collision_mask = 1
	root.add_child(body)

	var verts: Array[Vector3] = []
	var normals: Array[Vector3] = []
	var colors: Array[Color] = []
	var indices: Array[int] = []

	if building_type == BuildingType.SHACK:
		var angle := float(rng.randi_range(0, 3)) * (PI * 0.5)
		var bt := Transform3D(Basis(Vector3.UP, angle), Vector3.ZERO)
		PoiBuilder._add_building(bt, verts, normals, colors, indices, body)
	else:
		var angle := float(rng.randi_range(0, 3)) * (PI * 0.5)
		var ct := Transform3D(Basis(Vector3.UP, angle), Vector3.ZERO)
		PoiBuilder._add_box(ct, Vector3(6.0, 2.6, 2.6), Vector3(0, 1.3, 0), PoiBuilder.CONTAINER_COLOR, verts, normals, colors, indices, body)
		PoiBuilder._add_box(ct, Vector3(1.2, 1.2, 1.2), Vector3(3.8, 0.6, 0.0), PoiBuilder.CRATE_COLOR, verts, normals, colors, indices, body)

	var mesh := ArrayMesh.new()
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = PackedVector3Array(verts)
	arrays[Mesh.ARRAY_NORMAL] = PackedVector3Array(normals)
	arrays[Mesh.ARRAY_COLOR] = PackedColorArray(colors)
	arrays[Mesh.ARRAY_INDEX] = PackedInt32Array(indices)
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mesh.surface_set_material(0, _poi_material)

	var mi := MeshInstance3D.new()
	mi.name = "Mesh"
	mi.mesh = mesh
	mi.material_override = _poi_material
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	mi.visibility_range_end = visibility_end
	root.add_child(mi)

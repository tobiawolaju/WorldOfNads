@tool
extends Node3D
class_name PoiCompound

## Editable POI compound. Place/rotate/scale this in the editor for artistic control.
## The compound rebuilds its mesh + collision when exports change.

const PoiBuilder := preload("res://scripts/map/MapPoiBuilder.gd")

@export var seed_value: int = 1337:
	set(v):
		if seed_value == v:
			return
		seed_value = v
		if is_inside_tree():
			_rebuild()

## 0 disables visibility range culling (recommended for the few authored POIs).
@export var visibility_end: float = 0.0:
	set(v):
		if visibility_end == v:
			return
		visibility_end = v
		if is_inside_tree():
			_rebuild()

@export var rebuild_now: bool = false:
	set(v):
		rebuild_now = v
		if v and is_inside_tree():
			rebuild_now = false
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
	# Clear generated children only.
	var to_remove: Array[Node] = []
	for child in get_children():
		if child is Node3D and child.name.begins_with("_Generated_"):
			to_remove.append(child)
	for child in to_remove:
		child.free()
	# Build at local origin; the compound node's transform is the artistic control.
	var built := PoiBuilder.build(self, Vector3.ZERO, seed_value, _poi_material, visibility_end)
	if built:
		built.name = "_Generated_POI"
		# PoiBuilder sets position=center and adds as child of parent (self).
		# We want local origin.
		built.position = Vector3.ZERO

@tool
extends Node3D
class_name MapChunkStreamer

## Procedural, streamed 210 x 210 m map made from 35 m terrain chunks.
##
## Why this exists:
## - The old arena is one imported scene with every prop, mesh and collision
##   loaded at once. Scaling that up 3x across multiplies all of it by 9.
## - Here each chunk is a small heightmap mesh with a matching HeightMapShape3D
##   collision, so neighbouring chunks share exact edge vertices and heights.
##   Chunks near the player get collision and props; chunks further out are
##   visual-only. The visual mesh resolution is the same for both, so the seam
##   between a near chunk and a far chunk cannot crack.
## - POIs, grass and rocks are baked/instanced to keep draw calls low for the
##   GL Compatibility/web renderer.

const PoiBuilder := preload("res://scripts/map/MapPoiBuilder.gd")

enum Lod {
	UNLOAD = 0,
	LOW = 1,
	HIGH = 2,
}

@export_group("Map Size")
@export var chunk_size: float = 35.0
@export var map_chunks_x: int = 6
@export var map_chunks_z: int = 6

@export_group("Streaming")
@export var streaming_enabled: bool = true
## Chunks within this many chunks of the player get collision + props.
@export var near_radius: int = 2
## Chunks within this many chunks are kept as visual-only. Beyond: freed.
@export var far_radius: int = 4
@export var update_interval: float = 0.35
@export var max_builds_per_frame: int = 2

@export_group("Terrain")
@export var high_res: int = 16
## Kept equal to high_res by default: the map is small enough that visual LOD
## would save little, while mismatched resolutions can open seams.
@export var low_res: int = 16
@export var base_height: float = 1.4
@export var hill_height: float = 9.0
@export var hill_frequency: float = 0.008
@export var detail_height: float = 1.2
@export var detail_frequency: float = 0.06
@export var center_flat_radius: float = 38.0
@export var poi_flat_radius: float = 26.0
@export var flat_blend: float = 22.0
@export var edge_start_fraction: float = 0.84
@export var edge_height: float = 18.0
@export var noise_seed: int = 1337

@export_group("Terrain Material")
## Terrain shader material (default: res://terrin.tres). Assign your own ShaderMaterial to customize.
@export var terrain_material: Material
@export var terrain_texture_scale: float = 5.0
@export var terrain_grass_start: float = 0.0
@export var terrain_rock_start: float = 1.0
@export var terrain_snow_start: float = 2.0
@export var terrain_transition: float = 0.0
@export var terrain_blend_sharpness: float = 100.0
@export var terrain_breakup_scale: float = 18.0
@export var terrain_breakup_strength: float = 2.5
@export var terrain_grass_patch_height_percent: float = 0.25
@export var terrain_grass_patch_strength: float = 1.0
@export var terrain_grass_patch_scale: float = 100.0
@export var terrain_cliff_start: float = 0.35
@export var terrain_cliff_hardness: float = 8.0

@export_group("Props")
@export var generate_props: bool = true
@export var grass_per_chunk: int = 350
@export var rocks_per_chunk: int = 18
## Grass material (default: res://grss.tres).
@export var grass_material: Material
## Grass mesh (default: busyland grass blade mesh). If null, uses a billboard quad.
@export var grass_mesh_resource: Mesh
## Height range where grass is visible (grss.tres shader params).
@export var grass_start_height: float = 0.4
@export var grass_end_height: float = 30.0
## Grass density multiplier on web/mobile.
@export var grass_web_density: float = 0.6
## Rock density multiplier on web/mobile.
@export var rock_web_density: float = 0.7

@export_group("POIs")
## When true, generates procedural POI compounds at the default layout.
## Set false when you place authored PoiCompound scenes/markers in the editor.
@export var generate_pois: bool = true
## Optional container node with authored POI children/markers. If empty, the
## streamer scans its own children for nodes in group "map_poi".
@export var poi_container: NodePath = NodePath("POIs")

@export_group("Editor")
## Show a full terrain preview in the editor.
@export var editor_preview: bool = true
## Toggle in editor to rebuild the terrain preview after changing exports.
@export var editor_rebuild: bool = false:
	set(v):
		editor_rebuild = v
		if v and Engine.is_editor_hint() and is_inside_tree():
			editor_rebuild = false
			_rebuild_editor_preview()

var _half_x: float = 0.0
var _half_z: float = 0.0
var _hill_noise: FastNoiseLite
var _detail_noise: FastNoiseLite
var _terrain_material: Material
var _grass_material: Material
var _rock_material: StandardMaterial3D
var _poi_material: StandardMaterial3D
var _rock_mesh: SphereMesh
var _grass_mesh: QuadMesh
var _poi_centers: Array[Vector2] = []
var _chunks: Dictionary = {}
var _pending: Dictionary = {}
var _queue: Array[Dictionary] = []
var _update_timer: float = 0.0
var _target: Node3D = null
var _has_authored_pois: bool = false


func _ready() -> void:
	map_chunks_x = maxi(map_chunks_x, 1)
	map_chunks_z = maxi(map_chunks_z, 1)
	_half_x = chunk_size * map_chunks_x * 0.5
	_half_z = chunk_size * map_chunks_z * 0.5

	# Web/mobile builds are the most likely to hitch; spread chunk generation
	# over more frames there.
	if not Engine.is_editor_hint() and (OS.has_feature("web") or OS.has_feature("mobile")):
		max_builds_per_frame = 1

	_setup_noise()
	_setup_materials()
	_setup_meshes()
	_setup_poi_centers()

	if generate_pois:
		_build_pois()

	if Engine.is_editor_hint():
		# Editor preview: build the full map so terrain/POIs are visible while editing.
		if editor_preview:
			_build_all_chunks()
		return

	if streaming_enabled:
		_target = _find_target()
		var start := _target.global_position if _target else Vector3.ZERO
		_build_initial_chunks(start)
		_refresh_streaming()
	else:
		# Used by the minimap capture, which needs the whole map at once.
		_build_all_chunks()


func _process(delta: float) -> void:
	if Engine.is_editor_hint():
		return
	if not streaming_enabled:
		return

	_update_timer -= delta
	if _update_timer <= 0.0:
		_update_timer = update_interval
		_refresh_streaming()

	_process_build_queue()


# --- setup ---------------------------------------------------------------

func _setup_noise() -> void:
	_hill_noise = FastNoiseLite.new()
	_hill_noise.seed = noise_seed
	_hill_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	_hill_noise.frequency = hill_frequency
	_hill_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	_hill_noise.fractal_octaves = 4
	_hill_noise.fractal_gain = 0.5
	_hill_noise.fractal_lacunarity = 2.0

	_detail_noise = FastNoiseLite.new()
	_detail_noise.seed = noise_seed + 7919
	_detail_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	_detail_noise.frequency = detail_frequency
	_detail_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	_detail_noise.fractal_octaves = 2
	_detail_noise.fractal_gain = 0.5
	_detail_noise.fractal_lacunarity = 2.0


func _setup_materials() -> void:
	# Terrain uses the exported shader material (default: res://terrin.tres).
	var base_mat: Material = terrain_material
	if base_mat == null:
		base_mat = load("res://terrin.tres") as Material
	if base_mat != null:
		_terrain_material = base_mat.duplicate() as Material
	else:
		# Fallback if terrin.tres is missing.
		var fallback := StandardMaterial3D.new()
		fallback.albedo_color = Color(0.45, 0.55, 0.3, 1.0)
		fallback.roughness = 1.0
		_terrain_material = fallback
	_apply_terrain_shader_params()

	# Grass uses the exported material (default: res://grss.tres, busyland grass shader).
	var base_grass: Material = grass_material
	if base_grass == null:
		base_grass = load("res://grss.tres") as Material
	if base_grass != null:
		_grass_material = base_grass.duplicate() as Material
		var gmat := _grass_material as ShaderMaterial
		if gmat:
			gmat.set_shader_parameter("grass_start_height", grass_start_height)
			gmat.set_shader_parameter("grass_end_height", grass_end_height)
	else:
		# Fallback: simple billboard grass.
		var grass_tex := load("res://assets/models/lowpoly_grass_0.png") as Texture2D
		var gm := StandardMaterial3D.new()
		gm.albedo_texture = grass_tex
		gm.albedo_color = Color(0.85, 1.0, 0.72, 1.0)
		gm.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR
		gm.alpha_scissor_threshold = 0.5
		gm.cull_mode = BaseMaterial3D.CULL_DISABLED
		gm.billboard_mode = BaseMaterial3D.BILLBOARD_FIXED_Y
		gm.billboard_keep_scale = true
		gm.shading_mode = BaseMaterial3D.SHADING_MODE_PER_PIXEL
		gm.texture_filter = BaseMaterial3D.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
		_grass_material = gm


func _apply_terrain_shader_params() -> void:
	var mat := _terrain_material as ShaderMaterial
	if mat == null:
		return
	mat.set_shader_parameter("texture_scale", terrain_texture_scale)
	mat.set_shader_parameter("grass_start", terrain_grass_start)
	mat.set_shader_parameter("rock_start", terrain_rock_start)
	mat.set_shader_parameter("snow_start", terrain_snow_start)
	mat.set_shader_parameter("transition", terrain_transition)
	mat.set_shader_parameter("blend_sharpness", terrain_blend_sharpness)
	mat.set_shader_parameter("breakup_scale", terrain_breakup_scale)
	mat.set_shader_parameter("breakup_strength", terrain_breakup_strength)
	mat.set_shader_parameter("grass_patch_height_percent", terrain_grass_patch_height_percent)
	mat.set_shader_parameter("grass_patch_strength", terrain_grass_patch_strength)
	mat.set_shader_parameter("grass_patch_scale", terrain_grass_patch_scale)
	mat.set_shader_parameter("cliff_start", terrain_cliff_start)
	mat.set_shader_parameter("cliff_hardness", terrain_cliff_hardness)

	_rock_material = StandardMaterial3D.new()
	_rock_material.albedo_color = Color(0.43, 0.43, 0.40, 1.0)
	_rock_material.roughness = 1.0
	_rock_material.metallic = 0.0
	_rock_material.specular_mode = BaseMaterial3D.SPECULAR_DISABLED

	_poi_material = StandardMaterial3D.new()
	_poi_material.vertex_color_use_as_albedo = true
	_poi_material.roughness = 1.0
	_poi_material.metallic = 0.0
	_poi_material.specular_mode = BaseMaterial3D.SPECULAR_DISABLED
	_poi_material.cull_mode = BaseMaterial3D.CULL_DISABLED


func _setup_meshes() -> void:
	_rock_mesh = SphereMesh.new()
	_rock_mesh.radial_segments = 6
	_rock_mesh.rings = 3
	_rock_mesh.radius = 0.6
	_rock_mesh.height = 0.9

	_grass_mesh = null
	if grass_mesh_resource != null:
		_grass_mesh = grass_mesh_resource
	else:
		# Busyland grass blade mesh (pairs with res://grss.tres).
		_grass_mesh = load("res://scenes/busyland/res/ArrayMesh_icsd6.res") as Mesh
	if _grass_mesh == null:
		var q := QuadMesh.new()
		q.orientation = PlaneMesh.FACE_Z
		q.size = Vector2(0.9, 0.9)
		q.center_offset = Vector3(0.0, 0.45, 0.0)
		_grass_mesh = q


func _collect_authored_poi_nodes() -> Array[Node3D]:
	var nodes: Array[Node3D] = []
	var container := get_node_or_null(poi_container)
	if container:
		for child in container.get_children():
			if child is Node3D:
				nodes.append(child as Node3D)
	if nodes.is_empty():
		for child in get_children():
			if child is Node3D and child.is_in_group("map_poi"):
				nodes.append(child as Node3D)
	return nodes


func _setup_poi_centers() -> void:
	_poi_centers.clear()
	var authored := _collect_authored_poi_nodes()
	_has_authored_pois = not authored.is_empty()
	if _has_authored_pois:
		for node in authored:
			_poi_centers.append(Vector2(node.position.x, node.position.z))
		return

	# Default layout (used when no authored POIs are present).
	var fx := _half_x * 0.48
	var fz := _half_z * 0.48
	_poi_centers.append(Vector2(-fx, -fz))
	_poi_centers.append(Vector2(fx, -fz))
	_poi_centers.append(Vector2(-fx, fz))
	_poi_centers.append(Vector2(fx, fz))
	_poi_centers.append(Vector2(0.0, -_half_z * 0.68))
	_poi_centers.append(Vector2(0.0, _half_z * 0.68))


func _build_pois() -> void:
	# Authored POI scenes/markers are edited in the scene; do not duplicate them.
	if _has_authored_pois or not generate_pois:
		return
	var visibility_end := 0.0 if (not streaming_enabled or Engine.is_editor_hint()) else 130.0
	for i in range(_poi_centers.size()):
		var c := _poi_centers[i]
		var center := Vector3(c.x, base_height, c.y)
		PoiBuilder.build(
			self, center, noise_seed + i * 1013, _poi_material, visibility_end
		)


# --- streaming -----------------------------------------------------------

func _find_target() -> Node3D:
	var pm := get_tree().get_first_node_in_group("player_manager")
	if pm and pm.has_method("get_local_player_node"):
		var p = pm.get_local_player_node()
		if is_instance_valid(p) and p is Node3D and p.is_inside_tree():
			return p

	var local_pm := get_parent().get_node_or_null("PlayerManager")
	if local_pm and local_pm.has_method("get_local_player_node"):
		var p2 = local_pm.get_local_player_node()
		if is_instance_valid(p2) and p2 is Node3D and p2.is_inside_tree():
			return p2

	var local_player := get_tree().get_first_node_in_group("local_player")
	if is_instance_valid(local_player) and local_player is Node3D and local_player.is_inside_tree():
		return local_player

	var player := get_tree().get_first_node_in_group("player")
	if is_instance_valid(player) and player is Node3D and player.is_inside_tree():
		return player

	var cam := get_viewport().get_camera_3d()
	if cam:
		return cam

	return null


func _chunk_coord_at(pos: Vector3) -> Vector2i:
	var cx := int(floor((pos.x + _half_x) / chunk_size))
	var cz := int(floor((pos.z + _half_z) / chunk_size))
	return Vector2i(
		clampi(cx, 0, map_chunks_x - 1),
		clampi(cz, 0, map_chunks_z - 1)
	)


func _chunk_center(cx: int, cz: int) -> Vector3:
	return Vector3(
		float(cx) * chunk_size - _half_x + chunk_size * 0.5,
		0.0,
		float(cz) * chunk_size - _half_z + chunk_size * 0.5
	)


func _is_inside(cx: int, cz: int) -> bool:
	return cx >= 0 and cx < map_chunks_x and cz >= 0 and cz < map_chunks_z


func _build_initial_chunks(at: Vector3) -> void:
	var tc := _chunk_coord_at(at)
	for dz in range(-1, 2):
		for dx in range(-1, 2):
			var cx := tc.x + dx
			var cz := tc.y + dz
			if _is_inside(cx, cz):
				_apply_chunk(cx, cz, Lod.HIGH)


func _clear_generated_chunks() -> void:
	var to_remove: Array[Node] = []
	for child in get_children():
		if child is Node3D and child.name.begins_with("Chunk_"):
			to_remove.append(child)
	for child in to_remove:
		child.free()
	_chunks.clear()
	_pending.clear()
	_queue.clear()


func _rebuild_editor_preview() -> void:
	_clear_generated_chunks()
	_half_x = chunk_size * map_chunks_x * 0.5
	_half_z = chunk_size * map_chunks_z * 0.5
	_setup_noise()
	_setup_materials()
	_setup_meshes()
	_setup_poi_centers()
	_build_all_chunks()


func _build_all_chunks() -> void:
	for cz in range(map_chunks_z):
		for cx in range(map_chunks_x):
			_apply_chunk(cx, cz, Lod.HIGH)


func _refresh_streaming() -> void:
	if not streaming_enabled:
		return

	if not is_instance_valid(_target):
		_target = _find_target()
	if not is_instance_valid(_target):
		return

	var tc := _chunk_coord_at(_target.global_position)
	var wanted: Array[Dictionary] = []

	for cz in range(map_chunks_z):
		for cx in range(map_chunks_x):
			var key := Vector2i(cx, cz)
			var d := maxi(absi(cx - tc.x), absi(cz - tc.y))
			var lod := Lod.UNLOAD
			if d <= near_radius:
				lod = Lod.HIGH
			elif d <= far_radius:
				lod = Lod.LOW

			var current := Lod.UNLOAD
			if _chunks.has(key):
				current = int(_chunks[key]["lod"])

			var pending := -1
			if _pending.has(key):
				pending = int(_pending[key])

			# Already at the wanted LOD: cancel any stale queued request.
			if current == lod:
				if pending != -1:
					_pending.erase(key)
				continue

			if pending != lod:
				wanted.append({
					"cx": cx,
					"cz": cz,
					"lod": lod,
					"dist": d,
				})

	wanted.sort_custom(func(a, b): return int(a["dist"]) < int(b["dist"]))

	for item in wanted:
		var key := Vector2i(int(item["cx"]), int(item["cz"]))
		_pending[key] = int(item["lod"])
		_queue.append(item)


func _process_build_queue() -> void:
	var built := 0
	while built < max_builds_per_frame and not _queue.is_empty():
		var item: Dictionary = _queue.pop_front()
		var key := Vector2i(int(item["cx"]), int(item["cz"]))
		var lod := int(item["lod"])

		# A newer request may have superseded this one while it sat in the queue.
		if int(_pending.get(key, -1)) != lod:
			continue

		_pending.erase(key)
		_apply_chunk(key.x, key.y, lod)
		built += 1


func _apply_chunk(cx: int, cz: int, lod: int) -> void:
	var key := Vector2i(cx, cz)
	if _chunks.has(key):
		var old: Node = _chunks[key]["node"]
		if is_instance_valid(old):
			old.queue_free()
		_chunks.erase(key)

	if lod == Lod.UNLOAD:
		return

	var node := _build_chunk(cx, cz, lod)
	_chunks[key] = {"node": node, "lod": lod}


# --- terrain -------------------------------------------------------------

func _build_chunk(cx: int, cz: int, lod: int) -> Node3D:
	var res := high_res if lod == Lod.HIGH else low_res
	res = maxi(res, 2)
	var step := chunk_size / float(res)
	var center := _chunk_center(cx, cz)
	var min_x := center.x - chunk_size * 0.5
	var min_z := center.z - chunk_size * 0.5
	var row := res + 1

	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	var indices := PackedInt32Array()
	var collision_heights := PackedFloat32Array()

	verts.resize(row * row)
	normals.resize(row * row)
	uvs.resize(row * row)
	collision_heights.resize(row * row)

	for iz in range(row):
		for ix in range(row):
			var wx := min_x + float(ix) * step
			var wz := min_z + float(iz) * step
			var h := _sample_height(wx, wz)
			var idx := iz * row + ix

			verts[idx] = Vector3(
				float(ix) * step - chunk_size * 0.5,
				h,
				float(iz) * step - chunk_size * 0.5
			)

			# Sample normals in world space so normals match across chunk seams.
			var hl := _sample_height(wx - step, wz)
			var hr := _sample_height(wx + step, wz)
			var hd := _sample_height(wx, wz - step)
			var hu := _sample_height(wx, wz + step)
			normals[idx] = Vector3(
				(hl - hr) / (2.0 * step),
				1.0,
				(hd - hu) / (2.0 * step)
			).normalized()

			uvs[idx] = Vector2(wx / terrain_texture_scale, wz / terrain_texture_scale)
			# HeightMapShape3D grid points are 1 unit apart. Scale the shape
			# uniformly by `step`, so store heights divided by `step`; after
			# scaling they land on the same world Y as the mesh vertices.
			collision_heights[idx] = h / step

	for iz in range(res):
		for ix in range(res):
			var i0 := iz * row + ix
			var i1 := i0 + 1
			var i2 := i0 + row
			var i3 := i2 + 1
			# Counter-clockwise winding when viewed from above (+Y).
			indices.append(i0)
			indices.append(i1)
			indices.append(i2)
			indices.append(i1)
			indices.append(i3)
			indices.append(i2)

	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = verts
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_TEX_UV] = uvs
	arrays[Mesh.ARRAY_INDEX] = indices

	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	mesh.surface_set_material(0, _terrain_material)

	var node := Node3D.new()
	node.name = "Chunk_%d_%d_%s" % [cx, cz, "H" if lod == Lod.HIGH else "L"]
	node.position = Vector3(center.x, 0.0, center.z)

	var mi := MeshInstance3D.new()
	mi.name = "Terrain"
	mi.mesh = mesh
	mi.material_override = _terrain_material
	mi.cast_shadow = (
		GeometryInstance3D.SHADOW_CASTING_SETTING_ON
		if lod == Lod.HIGH
		else GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	)
	mi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
	mi.visibility_range_end = 0.0 if (not streaming_enabled or Engine.is_editor_hint()) else 150.0
	node.add_child(mi)

	if lod == Lod.HIGH:
		var body := StaticBody3D.new()
		body.name = "Collision"
		body.collision_layer = 1
		body.collision_mask = 1

		var cs := CollisionShape3D.new()
		var shape := HeightMapShape3D.new()
		shape.map_width = row
		shape.map_depth = row
		shape.map_data = collision_heights
		cs.shape = shape
		# Uniform scale works on both Jolt and GodotPhysics3D.
		cs.scale = Vector3(step, step, step)
		body.add_child(cs)
		node.add_child(body)

		if generate_props:
			_add_props(node, cx, cz, min_x, min_z)

	add_child(node)
	return node


func _sample_height(x: float, z: float) -> float:
	var hills := _hill_noise.get_noise_2d(x, z) * hill_height
	var detail := _detail_noise.get_noise_2d(x, z) * detail_height
	var h := base_height + hills + detail

	var flat := _flat_factor(x, z)
	h = lerp(base_height, h, flat)

	var edge_start := minf(_half_x, _half_z) * edge_start_fraction
	var dist := Vector2(x, z).length()
	var edge := smoothstep(edge_start, minf(_half_x, _half_z), dist)
	h += edge * edge_height

	return h


func _flat_factor(x: float, z: float) -> float:
	var p := Vector2(x, z)
	var flat := smoothstep(center_flat_radius, center_flat_radius + flat_blend, p.length())
	for c in _poi_centers:
		flat = minf(
			flat,
			smoothstep(poi_flat_radius, poi_flat_radius + flat_blend, p.distance_to(c))
		)
	return flat


# --- props ---------------------------------------------------------------

func _add_props(
	parent: Node3D,
	cx: int,
	cz: int,
	min_x: float,
	min_z: float
) -> void:
	var rng := RandomNumberGenerator.new()
	rng.seed = noise_seed + cx * 73856093 + cz * 19349663

	var grass_count := grass_per_chunk
	var rock_count := rocks_per_chunk
	if OS.has_feature("web") or OS.has_feature("mobile"):
		grass_count = int(float(grass_count) * grass_web_density)
		rock_count = int(float(rock_count) * rock_web_density)

	if grass_count > 0:
		var grass_transforms: Array[Transform3D] = []
		for _i in range(grass_count):
			var px := min_x + rng.randf() * chunk_size
			var pz := min_z + rng.randf() * chunk_size
			if _inside_poi_flat(px, pz):
				continue
			var py := _sample_height(px, pz)
			var basis := Basis(Vector3.UP, rng.randf() * TAU)
			var s := rng.randf_range(0.7, 1.25)
			basis = basis.scaled(Vector3(s, s, s))
			grass_transforms.append(Transform3D(
				basis,
				Vector3(px - parent.position.x, py, pz - parent.position.z)
			))

		if not grass_transforms.is_empty():
			var grass_mm := MultiMesh.new()
			grass_mm.transform_format = MultiMesh.TRANSFORM_3D
			grass_mm.mesh = _grass_mesh
			grass_mm.instance_count = grass_transforms.size()
			for i in range(grass_transforms.size()):
				grass_mm.set_instance_transform(i, grass_transforms[i])

			var grass_mmi := MultiMeshInstance3D.new()
			grass_mmi.name = "Grass"
			grass_mmi.multimesh = grass_mm
			grass_mmi.material_override = _grass_material
			grass_mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			grass_mmi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
			grass_mmi.visibility_range_end = 0.0 if (not streaming_enabled or Engine.is_editor_hint()) else 65.0
			parent.add_child(grass_mmi)

	if rock_count > 0:
		var rock_transforms: Array[Transform3D] = []
		for _i in range(rock_count):
			var px := min_x + rng.randf() * chunk_size
			var pz := min_z + rng.randf() * chunk_size
			if _inside_poi_flat(px, pz):
				continue
			var py := _sample_height(px, pz)
			var basis := Basis(Vector3.UP, rng.randf() * TAU)
			var s := rng.randf_range(0.6, 1.4)
			basis = basis.scaled(Vector3(s, s * rng.randf_range(0.7, 1.2), s))
			rock_transforms.append(Transform3D(
				basis,
				Vector3(px - parent.position.x, py + 0.15, pz - parent.position.z)
			))

		if not rock_transforms.is_empty():
			var rock_mm := MultiMesh.new()
			rock_mm.transform_format = MultiMesh.TRANSFORM_3D
			rock_mm.mesh = _rock_mesh
			rock_mm.instance_count = rock_transforms.size()
			for i in range(rock_transforms.size()):
				rock_mm.set_instance_transform(i, rock_transforms[i])

			var rock_mmi := MultiMeshInstance3D.new()
			rock_mmi.name = "Rocks"
			rock_mmi.multimesh = rock_mm
			rock_mmi.material_override = _rock_material
			rock_mmi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			rock_mmi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
			rock_mmi.visibility_range_end = 0.0 if (not streaming_enabled or Engine.is_editor_hint()) else 65.0
			parent.add_child(rock_mmi)


func _inside_poi_flat(x: float, z: float) -> bool:
	var p := Vector2(x, z)
	var r := poi_flat_radius * 0.8
	var r2 := r * r
	for c in _poi_centers:
		if p.distance_squared_to(c) < r2:
			return true
	return false

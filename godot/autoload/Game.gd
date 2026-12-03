extends Node

const DASHBOARD_SCENE := "res://scenes/dshbord.tscn"
## The in-engine dashboard only exists in the native build. The web build is
## embedded in the React site at `/play.html`, so leaving a match there should
## return the browser to the site home instead of showing a second dashboard.
const WEB_HOME_URL := "/"

# --- Owned nodes (children Game creates itself, not separate autoloads) ---
var transition_layer: SceneTransition

# --- Former GameManager state ---
var minimap_texture: ImageTexture
var minimap_world_size: Vector2
var minimap_origin: Vector2

func _ready() -> void:
	transition_layer = SceneTransition.new()
	add_child(transition_layer)


func return_to_dashboard(scene_path: String = DASHBOARD_SCENE) -> void:
	if OS.has_feature("web"):
		JavaScriptBridge.eval("window.location.href = '%s';" % WEB_HOME_URL)
		return
	if transition_layer != null:
		transition_layer.change_scene(scene_path)
	else:
		get_tree().change_scene_to_file(scene_path)

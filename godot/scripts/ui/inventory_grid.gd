extends Control

signal slot_selected(slot_index: int)

const SLOT_COUNT := 4
const SLOT_RANGED := 0
const SLOT_MELEE := 1
const SLOT_HAND := 2
const SLOT_POWERUP := 3

@export var slot_size: Vector2 = Vector2(44, 44)
@export var slot_gap: float = 4.0

var _slots: Array[PanelContainer] = []
var _icons: Array[TextureRect] = []
var _labels: Array[Label] = []
var _selected: int = SLOT_HAND

var _slot_data: Array[Dictionary] = [
	{"name": "Ranged", "icon": "", "empty": true, "count": ""},
	{"name": "Melee", "icon": "", "empty": true, "count": ""},
	{"name": "Hand", "icon": "", "empty": true, "count": ""},
	{"name": "Power", "icon": "", "empty": true, "count": ""},
]

func _ready() -> void:
	add_to_group("hud_inventory")
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	_build_slots()
	_refresh()
	_position_bottom_center()
	get_viewport().size_changed.connect(_position_bottom_center)


func _position_bottom_center() -> void:
	var vp := get_viewport_rect().size
	var grid := get_node_or_null("Grid") as Control
	var size := grid.get_combined_minimum_size() if grid else custom_minimum_size
	if size.x <= 0 or size.y <= 0:
		size = Vector2(slot_size.x * SLOT_COUNT + slot_gap * (SLOT_COUNT - 1), slot_size.y)
	position = Vector2((vp.x - size.x) * 0.5, vp.y - size.y - 20.0)
	size = size

func _build_slots() -> void:
	_slots.clear()
	_icons.clear()
	_labels.clear()

	# The slots are authored in hud.tscn so the design is editable in the editor.
	# Fall back to runtime creation only if the scene nodes are missing.
	var grid := get_node_or_null("Grid") as GridContainer
	if grid == null:
		grid = GridContainer.new()
		grid.name = "Grid"
		grid.columns = SLOT_COUNT
		grid.add_theme_constant_override("h_separation", int(slot_gap))
		grid.add_theme_constant_override("v_separation", int(slot_gap))
		grid.mouse_filter = Control.MOUSE_FILTER_IGNORE
		add_child(grid)

	for i in range(SLOT_COUNT):
		var panel := grid.get_node_or_null("Slot%d" % i) as PanelContainer
		if panel == null:
			panel = PanelContainer.new()
			panel.name = "Slot%d" % i
			panel.custom_minimum_size = slot_size
			panel.mouse_filter = Control.MOUSE_FILTER_STOP
			panel.focus_mode = Control.FOCUS_NONE
			var sb := StyleBoxFlat.new()
			sb.bg_color = Color(0, 0, 0, 0.35)
			sb.border_color = Color(1, 1, 1, 0.35)
			sb.set_border_width_all(2)
			sb.set_corner_radius_all(6)
			panel.add_theme_stylebox_override("panel", sb)
			grid.add_child(panel)

		var icon := panel.get_node_or_null("Icon") as TextureRect
		if icon == null:
			icon = TextureRect.new()
			icon.name = "Icon"
			icon.set_anchors_preset(Control.PRESET_FULL_RECT)
			icon.offset_left = 4
			icon.offset_top = 4
			icon.offset_right = -4
			icon.offset_bottom = -4
			icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
			panel.add_child(icon)
		icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED

		var lbl := panel.get_node_or_null("Count") as Label
		if lbl == null:
			lbl = Label.new()
			lbl.name = "Count"
			lbl.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
			lbl.offset_left = -28
			lbl.offset_top = -16
			lbl.offset_right = -3
			lbl.offset_bottom = -1
			lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
			lbl.vertical_alignment = VERTICAL_ALIGNMENT_BOTTOM
			lbl.add_theme_font_size_override("font_size", 10)
			lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
			panel.add_child(lbl)

		var name_lbl := panel.get_node_or_null("Name") as Label
		if name_lbl == null:
			name_lbl = Label.new()
			name_lbl.name = "Name"
			name_lbl.set_anchors_preset(Control.PRESET_FULL_RECT)
			name_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
			name_lbl.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
			name_lbl.add_theme_font_size_override("font_size", 8)
			name_lbl.mouse_filter = Control.MOUSE_FILTER_IGNORE
			panel.add_child(name_lbl)

		var cb := Callable(self, "_on_slot_gui_input").bind(i)
		if not panel.gui_input.is_connected(cb):
			panel.gui_input.connect(cb)
		_slots.append(panel)
		_icons.append(icon)
		_labels.append(lbl)

func _on_slot_gui_input(event: InputEvent, idx: int) -> void:
	var pressed := false
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		pressed = mb.pressed and mb.button_index == MOUSE_BUTTON_LEFT
	elif event is InputEventScreenTouch:
		var t := event as InputEventScreenTouch
		pressed = t.pressed
	if pressed:
		set_selected(idx)
		slot_selected.emit(idx)

func set_selected(idx: int) -> void:
	_selected = clampi(idx, 0, SLOT_COUNT - 1)
	_refresh()

func get_selected() -> int:
	return _selected

func set_slot(slot_index: int, icon: Texture2D, label_text: String = "", empty: bool = false, title: String = "") -> void:
	if slot_index < 0 or slot_index >= SLOT_COUNT:
		return
	_slot_data[slot_index] = {"icon_tex": icon, "count": label_text, "empty": empty, "title": title}
	_refresh()

func _refresh() -> void:
	for i in range(SLOT_COUNT):
		if i >= _slots.size():
			continue
		var panel := _slots[i]
		var sb: StyleBoxFlat = panel.get_theme_stylebox("panel").duplicate()
		var selected := i == _selected
		sb.border_color = Color(1, 1, 1, 1) if selected else Color(1, 1, 1, 0.35)
		sb.bg_color = Color(1, 1, 1, 0.12) if selected else Color(0, 0, 0, 0.35)
		sb.set_border_width_all(3 if selected else 2)
		panel.add_theme_stylebox_override("panel", sb)

		var data: Dictionary = _slot_data[i]
		var icon: TextureRect = _icons[i]
		var count_lbl: Label = _labels[i]
		var name_lbl := panel.get_node_or_null("Name") as Label
		var tex = data.get("icon_tex", null)
		var empty := bool(data.get("empty", true))
		if tex is Texture2D and not empty:
			icon.texture = tex
			icon.modulate = Color(1, 1, 1, 1)
			if name_lbl:
				name_lbl.text = ""
		else:
			icon.texture = null
			if name_lbl:
				name_lbl.text = str(data.get("title", ""))
				name_lbl.modulate = Color(1, 1, 1, 0.45)
		count_lbl.text = str(data.get("count", ""))

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		var k := (event as InputEventKey).keycode
		var idx := -1
		if k == KEY_1: idx = SLOT_RANGED
		elif k == KEY_2: idx = SLOT_MELEE
		elif k == KEY_3: idx = SLOT_HAND
		elif k == KEY_4: idx = SLOT_POWERUP
		if idx >= 0:
			set_selected(idx)
			slot_selected.emit(idx)

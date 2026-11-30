extends Label

@export var pulse_min_scale: float = 1.0
@export var pulse_max_scale: float = 1.06
@export var pulse_duration: float = 1.2

var _tween: Tween

func _ready() -> void:
	pivot_offset = size * 0.5
	resized.connect(_on_resized)
	_start_pulse()

func _on_resized() -> void:
	pivot_offset = size * 0.5

func _start_pulse() -> void:
	if _tween != null:
		_tween.kill()
	scale = Vector2.ONE * pulse_min_scale
	_tween = create_tween()
	_tween.set_loops()
	_tween.set_trans(Tween.TRANS_SINE)
	_tween.set_ease(Tween.EASE_IN_OUT)
	_tween.tween_property(self, "scale", Vector2.ONE * pulse_max_scale, pulse_duration)
	_tween.tween_property(self, "scale", Vector2.ONE * pulse_min_scale, pulse_duration)

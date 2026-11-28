shader_type canvas_item;

uniform float threshold : hint_range(0.0, 1.0) = 0.08;

void fragment() {
	vec4 key_color = texture(TEXTURE, vec2(0.0, 0.0));
	vec4 tex = texture(TEXTURE, UV);
	float d = distance(tex.rgb, key_color.rgb);
	if (d <= threshold) {
		tex.a = 0.0;
	}
	COLOR = tex;
}

shader_type canvas_item;

// Carves the square minimap snapshot into an organic island silhouette with a
// rough, noisy coastline instead of hard square edges.

uniform vec2 center = vec2(0.5, 0.5);
// Half-extent of the island along the axes, in UV space.
uniform float base_radius : hint_range(0.2, 0.75) = 0.5;
// Higher values keep the silhouette closer to a square, lower ones round it.
uniform float corner_roundness : hint_range(2.0, 12.0) = 3.0;
// How far the coastline noise can push the edge in/out.
uniform float coast_amplitude : hint_range(0.0, 0.25) = 0.08;
uniform float coast_frequency : hint_range(1.0, 24.0) = 6.0;
// Width of the antialiased edge.
uniform float edge_softness : hint_range(0.0005, 0.08) = 0.012;
// Fine grain that makes the shoreline look ragged rather than smooth.
uniform float edge_roughness : hint_range(0.0, 0.06) = 0.02;

float hash21(vec2 p) {
	return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453123);
}

float value_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(hash21(i), hash21(i + vec2(1.0, 0.0)), u.x),
		mix(hash21(i + vec2(0.0, 1.0)), hash21(i + vec2(1.0, 1.0)), u.x),
		u.y
	);
}

float fbm(vec2 p) {
	float total = 0.0;
	float amp = 0.5;
	for (int i = 0; i < 4; i++) {
		total += value_noise(p) * amp;
		p *= 2.03;
		amp *= 0.5;
	}
	return total;
}

// Returns 1.0 inside the island, 0.0 outside, with a soft noisy shoreline.
float island_mask(vec2 uv) {
	vec2 p = (uv - center) * 2.0;
	float d = pow(
		pow(abs(p.x), corner_roundness) + pow(abs(p.y), corner_roundness),
		1.0 / corner_roundness
	);
	float n = fbm(uv * coast_frequency) * 2.0 - 1.0;
	float radius = base_radius * 2.0 * (1.0 + n * coast_amplitude);
	float grain = value_noise(uv * coast_frequency * 26.0) * 2.0 - 1.0;
	d += grain * edge_roughness;
	return 1.0 - smoothstep(radius - edge_softness, radius + edge_softness, d);
}

void fragment() {
	vec4 tex = texture(TEXTURE, UV);
	tex.a *= island_mask(UV);
	COLOR = tex;
}

shader_type canvas_item;

// Storm tint for the minimap, clipped to the island silhouette so the tint does
// not paint the cut-away corners of the square snapshot.

uniform vec2 storm_center = vec2(0.5);
uniform float storm_radius = 0.25;
// Where the square map sits inside this overlay, in UV space. Identity when the
// overlay is exactly the map; in fullscreen the overlay covers the whole screen
// and the storm circle is mapped onto the centred map square.
uniform vec4 map_rect = vec4(0.0, 0.0, 1.0, 1.0);

// Island silhouette, kept in sync with minimap_island_mask.gdshader.
uniform float island_base_radius = 0.5;
uniform float island_corner_roundness = 3.0;
uniform float island_coast_amplitude = 0.08;
uniform float island_coast_frequency = 6.0;
uniform float island_edge_softness = 0.012;
uniform float island_edge_roughness = 0.02;

float island_hash21(vec2 p) {
	return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453123);
}

float island_value_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(
		mix(island_hash21(i), island_hash21(i + vec2(1.0, 0.0)), u.x),
		mix(island_hash21(i + vec2(0.0, 1.0)), island_hash21(i + vec2(1.0, 1.0)), u.x),
		u.y
	);
}

float island_fbm(vec2 p) {
	float total = 0.0;
	float amp = 0.5;
	for (int i = 0; i < 4; i++) {
		total += island_value_noise(p) * amp;
		p *= 2.03;
		amp *= 0.5;
	}
	return total;
}

float island_mask(vec2 uv) {
	vec2 p = (uv - vec2(0.5)) * 2.0;
	float d = pow(
		pow(abs(p.x), island_corner_roundness) + pow(abs(p.y), island_corner_roundness),
		1.0 / island_corner_roundness
	);
	float n = island_fbm(uv * island_coast_frequency) * 2.0 - 1.0;
	float radius = island_base_radius * 2.0 * (1.0 + n * island_coast_amplitude);
	float grain = island_value_noise(uv * island_coast_frequency * 26.0) * 2.0 - 1.0;
	d += grain * island_edge_roughness;
	return 1.0 - smoothstep(radius - island_edge_softness, radius + island_edge_softness, d);
}

void fragment() {
	vec2 map_uv = (UV - map_rect.xy) / map_rect.zw;
	float dist = distance(map_uv, storm_center);
	if (dist < storm_radius) {
		COLOR = vec4(0.0);
	} else {
		COLOR = vec4(0.0, 0.0, 1.0, 0.5 * island_mask(map_uv));
	}
}

shader_type spatial;
render_mode unshaded, cull_disabled;

// Zero-copy GPU-instanced selection ring shader (Phase 22):
// Displays a golden ring under every selected living soldier without any CPU loop.
uniform sampler2D u_state_tex : filter_nearest, repeat_disable;

void vertex() {
	int slot = int(round(INSTANCE_CUSTOM.x));
	float scale_r = max(INSTANCE_CUSTOM.y, 0.8);
	int row = slot >> 8;
	int col2 = (slot & 255) << 1;
	vec4 t0 = texelFetch(u_state_tex, ivec2(col2, row), 0);
	vec4 t1 = texelFetch(u_state_tex, ivec2(col2 + 1, row), 0);

	int vis_flags = int(round(t1.y));
	bool show = ((vis_flags & 4) != 0) && ((vis_flags & 1) == 0) && ((vis_flags & 2) == 0);
	if (!show) {
		VERTEX = vec3(0.0);
	} else {
		vec3 v = VERTEX;
		v.x *= scale_r;
		v.z *= scale_r;
		VERTEX = v + vec3(t0.x, t0.y + 0.08, t0.z);
	}
}

void fragment() {
	ALBEDO = vec3(1.0, 0.9, 0.2);
}

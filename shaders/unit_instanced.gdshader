shader_type spatial;
render_mode cull_back;

// Zero-copy GPU-instanced unit renderer (Phase 22):
// Reads per-unit position, yaw, team, HP ratio, selection, rout tint, and
// attack lunge directly from MegaArmySim's RGBAF state texture — 0 CPU loops!
uniform sampler2D u_state_tex : filter_nearest, repeat_disable;
uniform vec3 u_base_color = vec3(0.4, 0.6, 0.9);
uniform float u_body_height = 1.4;

varying vec3 v_col;

void vertex() {
	int slot = int(round(INSTANCE_CUSTOM.x));
	int row = slot >> 8;
	int col2 = (slot & 255) << 1;
	vec4 t0 = texelFetch(u_state_tex, ivec2(col2, row), 0);
	vec4 t1 = texelFetch(u_state_tex, ivec2(col2 + 1, row), 0);

	int vis_flags = int(round(t1.y));
	bool is_dead = (vis_flags & 1) != 0;
	if (is_dead) {
		VERTEX = vec3(0.0);
		v_col = vec3(0.0);
	} else {
		float yaw = t0.w;
		float c = cos(yaw);
		float s = sin(yaw);
		float anim = t1.w;
		vec3 v = VERTEX;
		v.z += anim * 0.28;
		vec3 rot_v = vec3(v.x * c + v.z * s, v.y, -v.x * s + v.z * c);
		VERTEX = rot_v + vec3(t0.x, t0.y + u_body_height * 0.5, t0.z);
		NORMAL = vec3(NORMAL.x * c + NORMAL.z * s, NORMAL.y, -NORMAL.x * s + NORMAL.z * c);

		int team = int(round(t1.x));
		vec3 base_c = (team == 0) ? u_base_color : (u_base_color * 0.65);
		bool is_routed = (vis_flags & 2) != 0;
		bool is_sel = (vis_flags & 4) != 0;
		if (is_routed) {
			base_c = mix(base_c, vec3(0.88, 0.26, 0.22), 0.52);
		}
		if (is_sel) {
			base_c = mix(base_c, vec3(1.0, 0.94, 0.35), 0.30);
		}
		if (anim > 0.1) {
			base_c = mix(base_c, vec3(1.0, 0.98, 0.85), 0.24 * anim);
		}
		v_col = base_c;
	}
}

void fragment() {
	ALBEDO = v_col;
}

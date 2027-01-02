shader_type spatial;
render_mode cull_back;

// ---------------------------------------------------------------------------
// Unified GPU-Instanced LOD 2 (Bone-Matrix Skinning) & LOD 3 (Far Silhouette)
// Unit Shader (Milestone 2).
//
// u_render_mode:
//   0 = Standard LOD 2 Modular Bucket
//       INSTANCE_CUSTOM = (start_frame, end_frame, anim_phase, scale_pack)
//       INSTANCE_COLOR  = per-instance faction / skin / wear tint
//       UV2 = (bone0_idx + bone1_idx * 256.0, weight0) -> samples u_bone_tex
//   1 = Mega-Sim Zero-Copy LOD 2 Modular Bucket
//       INSTANCE_CUSTOM = (slot_id, scale_pack, 0.0, 0.0)
//       INSTANCE_COLOR  = per-instance faction / skin / wear tint
//       Reads transform, vis_flags, & packed (anim_state, phase) from u_state_tex
//   2 = LOD 3 Far Silhouette (no bone texture fetches, cheap march bobbing)
//       Supports both Standard (`u_use_state_tex == false`) and Mega-Sim (`true`)
// ---------------------------------------------------------------------------

uniform int u_render_mode = 0;
uniform bool u_use_state_tex = false;
uniform sampler2D u_state_tex : filter_nearest, repeat_disable;
uniform sampler2D u_bone_tex : filter_nearest, repeat_disable;
uniform vec4 u_anim_clips[16]; // (start_frame, end_frame, fps, loop)
uniform vec3 u_base_color = vec3(0.4, 0.6, 0.9);
uniform float u_body_height = 1.4;
uniform float u_roughness = 0.72;
uniform float u_metallic = 0.12;
uniform bool u_fast_1bone_skin = false;

// GPU-driven distance LOD 2 <-> LOD 3 switching & padded frustum culling for Mega-Sim
uniform vec3 u_cam_pos = vec3(0.0, 50.0, 50.0);
uniform float u_lod2_dist_sq = 25600.0;
uniform vec4 u_frustum_planes[6];
uniform bool u_use_gpu_cull = false;

varying vec3 v_col;

bool gpu_in_frustum(vec3 wp, float pad) {
	for (int i = 0; i < 6; i++) {
		vec4 pl = u_frustum_planes[i];
		if (dot(pl.xyz, wp) - pl.w > pad) {
			return false;
		}
	}
	return true;
}

void unpack_scale(float packed, out float h_scale, out float b_scale) {
	int iv = int(round(packed));
	if (iv <= 0) {
		h_scale = 1.0;
		b_scale = 1.0;
		return;
	}
	int h8 = iv & 255;
	int b8 = (iv >> 8) & 255;
	h_scale = 0.5 + float(h8) / 255.0;
	b_scale = 0.5 + float(b8) / 255.0;
}

void skin_vertex(inout vec3 pos, inout vec3 norm, vec2 bone_uv2, int frame_row) {
	int b_pack = int(round(bone_uv2.x));
	int b0 = clamp(b_pack & 255, 0, 63);
	if (u_fast_1bone_skin) {
		int bx = b0 * 3;
		vec4 r0 = texelFetch(u_bone_tex, ivec2(bx + 0, frame_row), 0);
		vec4 r1 = texelFetch(u_bone_tex, ivec2(bx + 1, frame_row), 0);
		vec4 r2 = texelFetch(u_bone_tex, ivec2(bx + 2, frame_row), 0);
		pos = vec3(dot(r0.xyz, pos) + r0.w, dot(r1.xyz, pos) + r1.w, dot(r2.xyz, pos) + r2.w);
		norm = normalize(vec3(dot(r0.xyz, norm), dot(r1.xyz, norm), dot(r2.xyz, norm)) + vec3(0.0001));
		return;
	}
	int b1 = clamp((b_pack >> 8) & 255, 0, 63);
	float w0 = clamp(bone_uv2.y, 0.0, 1.0);
	float w1 = 1.0 - w0;

	vec3 acc_p = vec3(0.0);
	vec3 acc_n = vec3(0.0);

	if (w0 > 0.001) {
		int bx = b0 * 3;
		vec4 r0 = texelFetch(u_bone_tex, ivec2(bx + 0, frame_row), 0);
		vec4 r1 = texelFetch(u_bone_tex, ivec2(bx + 1, frame_row), 0);
		vec4 r2 = texelFetch(u_bone_tex, ivec2(bx + 2, frame_row), 0);
		vec3 sp = vec3(dot(r0.xyz, pos) + r0.w, dot(r1.xyz, pos) + r1.w, dot(r2.xyz, pos) + r2.w);
		vec3 sn = vec3(dot(r0.xyz, norm), dot(r1.xyz, norm), dot(r2.xyz, norm));
		acc_p += sp * w0;
		acc_n += sn * w0;
	}
	if (w1 > 0.001) {
		int bx = b1 * 3;
		vec4 r0 = texelFetch(u_bone_tex, ivec2(bx + 0, frame_row), 0);
		vec4 r1 = texelFetch(u_bone_tex, ivec2(bx + 1, frame_row), 0);
		vec4 r2 = texelFetch(u_bone_tex, ivec2(bx + 2, frame_row), 0);
		vec3 sp = vec3(dot(r0.xyz, pos) + r0.w, dot(r1.xyz, pos) + r1.w, dot(r2.xyz, pos) + r2.w);
		vec3 sn = vec3(dot(r0.xyz, norm), dot(r1.xyz, norm), dot(r2.xyz, norm));
		acc_p += sp * w1;
		acc_n += sn * w1;
	}
	pos = acc_p;
	norm = normalize(acc_n + vec3(0.0001));
}

void vertex() {
	if (u_render_mode == 0) {
		// ---- Standard LOD 2 Modular Bucket ----
		float sf = INSTANCE_CUSTOM.x;
		float ef = INSTANCE_CUSTOM.y;
		float phase = clamp(INSTANCE_CUSTOM.z, 0.0, 0.999);
		int frame_row = int(round(mix(sf, ef, phase)));

		float hs, bs;
		unpack_scale(INSTANCE_CUSTOM.w, hs, bs);
		vec3 p = VERTEX;
		vec3 n = NORMAL;
		skin_vertex(p, n, UV2, max(frame_row, 0));
		VERTEX = vec3(p.x * bs, p.y * hs, p.z * bs);
		NORMAL = normalize(vec3(n.x / max(bs, 0.2), n.y / max(hs, 0.2), n.z / max(bs, 0.2)));
		v_col = COLOR.rgb;
	} else if (u_render_mode == 1) {
		// ---- Mega-Sim Zero-Copy LOD 2 Modular Bucket ----
		int slot = int(round(INSTANCE_CUSTOM.x));
		int row = slot >> 8;
		int col2 = (slot & 255) << 1;
		vec4 t0 = texelFetch(u_state_tex, ivec2(col2, row), 0);
		vec4 t1 = texelFetch(u_state_tex, ivec2(col2 + 1, row), 0);

		int vis_flags = int(round(t1.y));
		bool hide = ((vis_flags & 1) != 0) || ((vis_flags & 64) != 0); // VIS_DEAD | VIS_PROMOTED
		vec3 wp = vec3(t0.x, t0.y, t0.z);
		if (!hide && u_use_gpu_cull) {
			vec3 dv = wp - u_cam_pos;
			float dist2 = dot(dv, dv);
			if (dist2 > u_lod2_dist_sq || !gpu_in_frustum(wp, 18.0)) {
				hide = true;
			}
		}
		if (hide) {
			VERTEX = vec3(0.0);
			v_col = vec3(0.0);
		} else {
			float anim_pack = max(t1.w, 0.0);
			int st_id = clamp(int(floor(anim_pack)), 0, 15);
			float phase = fract(anim_pack);
			vec4 clip = u_anim_clips[st_id];
			int frame_row = int(round(mix(clip.x, clip.y, phase)));

			float hs, bs;
			unpack_scale(INSTANCE_CUSTOM.y, hs, bs);
			vec3 p = VERTEX;
			vec3 n = NORMAL;
			skin_vertex(p, n, UV2, max(frame_row, 0));
			p = vec3(p.x * bs, p.y * hs, p.z * bs);

			float yaw = t0.w;
			float c = cos(yaw);
			float s = sin(yaw);
			VERTEX = vec3(p.x * c + p.z * s, p.y, -p.x * s + p.z * c) + vec3(t0.x, t0.y, t0.z);
			NORMAL = normalize(vec3(n.x * c + n.z * s, n.y, -n.x * s + n.z * c));

			vec3 base_c = COLOR.rgb;
			bool is_routed = (vis_flags & 2) != 0;
			bool is_sel = (vis_flags & 4) != 0;
			bool is_atk = (vis_flags & 8) != 0;
			if (is_routed) {
				base_c = mix(base_c, vec3(0.88, 0.26, 0.22), 0.50);
			}
			if (is_sel) {
				base_c = mix(base_c, vec3(1.0, 0.94, 0.35), 0.28);
			}
			if (is_atk) {
				base_c = mix(base_c, vec3(1.0, 0.98, 0.85), 0.18);
			}
			v_col = base_c;
		}
	} else {
		// ---- LOD 3 Far Silhouette (Zero Bone-Texture Lookups!) ----
		if (u_use_state_tex) {
			int slot = int(round(INSTANCE_CUSTOM.x));
			int row = slot >> 8;
			int col2 = (slot & 255) << 1;
			vec4 t0 = texelFetch(u_state_tex, ivec2(col2, row), 0);
			vec4 t1 = texelFetch(u_state_tex, ivec2(col2 + 1, row), 0);
			int vis_flags = int(round(t1.y));
			bool hide3 = ((vis_flags & 1) != 0) || ((vis_flags & 64) != 0);
			vec3 wp3 = vec3(t0.x, t0.y, t0.z);
			if (!hide3 && u_use_gpu_cull) {
				vec3 dv3 = wp3 - u_cam_pos;
				float dist2_3 = dot(dv3, dv3);
				// Render LOD 3 silhouette ONLY beyond exact LOD 2 cutoff (zero overlap Z-fighting!)
				if (dist2_3 <= u_lod2_dist_sq || !gpu_in_frustum(wp3, 8.0)) {
					hide3 = true;
				}
			}
			if (hide3) {
				VERTEX = vec3(0.0);
				v_col = vec3(0.0);
			} else {
				float phase = fract(max(t1.w, 0.0));
				float bob = sin(phase * 6.2831853) * 0.06;
				float yaw = t0.w;
				float c = cos(yaw);
				float s = sin(yaw);
				vec3 p = VERTEX + vec3(0.0, bob, 0.0);
				VERTEX = vec3(p.x * c + p.z * s, p.y, -p.x * s + p.z * c) + vec3(t0.x, t0.y, t0.z);
				NORMAL = vec3(NORMAL.x * c + NORMAL.z * s, NORMAL.y, -NORMAL.x * s + NORMAL.z * c);
				vec3 base_c = COLOR.rgb;
				if ((vis_flags & 2) != 0) base_c = mix(base_c, vec3(0.88, 0.26, 0.22), 0.50);
				if ((vis_flags & 4) != 0) base_c = mix(base_c, vec3(1.0, 0.94, 0.35), 0.28);
				v_col = base_c;
			}
		} else {
			float phase = INSTANCE_CUSTOM.z;
			float bob = sin(phase * 6.2831853) * 0.06;
			VERTEX.y += bob;
			v_col = COLOR.rgb;
		}
	}
}

void fragment() {
	ALBEDO = v_col;
	ROUGHNESS = u_roughness;
	METALLIC = u_metallic;
}

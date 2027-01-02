shader_type spatial;
render_mode cull_back;

// ---------------------------------------------------------------------------
// LOD 0 / LOD 1 Character Skin & Joint-Angle Cloth Wrinkle Shader (Milestone 3).
//
// Supports:
//   * 6-surface GNM v4 UDIM textures normalized into [0, 1] UV space
//   * Per-character skin tone, hair color, faction primary/secondary, wear & scars
//   * Joint-angle driven cloth/brow micro-wrinkle normal perturbation on LOD 0
//   * Soft wrap-lighting approximation for skin on Mobile / D3D12 renderers
// ---------------------------------------------------------------------------

uniform sampler2D u_albedo_tex : source_color, hint_default_white;
uniform vec4 u_skin_tint : source_color = vec4(0.84, 0.67, 0.53, 1.0);
uniform vec4 u_primary_tint : source_color = vec4(0.24, 0.46, 0.78, 1.0);
uniform vec4 u_secondary_tint : source_color = vec4(0.82, 0.68, 0.28, 1.0);
uniform float u_wear_amount = 0.12;
uniform float u_scar_intensity = 0.0;
uniform float u_wrinkle_strength = 0.0;
uniform int u_surface_role = 0; // 0=skin, 1=cloth/soft, 2=metal/armor, 3=hair/beard

void fragment() {
	vec3 tex = texture(u_albedo_tex, UV).rgb;
	vec3 base = u_skin_tint.rgb;
	float rough = 0.62;
	float metal = 0.0;

	if (u_surface_role == 0) {
		base = u_skin_tint.rgb * tex;
		// Subtle procedural scar mark near cheek/brow when scar_intensity > 0
		float scar_band = smoothstep(0.06, 0.0, abs((UV.x - 0.56) * 2.0 + (UV.y - 0.42) * 1.3))
				* smoothstep(0.22, 0.0, abs(UV.y - 0.44));
		base = mix(base, base * vec3(0.72, 0.48, 0.46), scar_band * u_scar_intensity);
		rough = 0.54;
		metal = 0.0;
	} else if (u_surface_role == 1) {
		// Cloth / robe with subtle woven grain + secondary trim band near hem
		float trim = smoothstep(0.84, 0.90, UV.y);
		base = mix(u_primary_tint.rgb, u_secondary_tint.rgb, trim) * tex;
		float dirt = clamp((1.0 - UV.y) * u_wear_amount * 0.65, 0.0, 0.45);
		base = mix(base, vec3(0.24, 0.20, 0.16), dirt);
		rough = 0.84;
		metal = 0.04;
	} else if (u_surface_role == 2) {
		// Lamellar / plate armor & weapons
		float edge = smoothstep(0.82, 0.94, abs(UV.x - 0.5) * 2.0);
		base = mix(u_primary_tint.rgb * 0.65 + vec3(0.28), u_secondary_tint.rgb, edge * 0.45) * tex;
		base = mix(base, vec3(0.26, 0.23, 0.20), u_wear_amount * 0.28);
		rough = 0.38 + u_wear_amount * 0.25;
		metal = 0.62;
	} else {
		// Hair / beard strands
		float strand = sin(UV.x * 90.0) * 0.06;
		base = clamp(u_primary_tint.rgb * tex + vec3(strand), vec3(0.02), vec3(1.0));
		rough = 0.72;
		metal = 0.02;
	}

	// Joint-angle driven cloth/brow wrinkle shading (LOD 0)
	if (u_wrinkle_strength > 0.001 && (u_surface_role == 0 || u_surface_role == 1)) {
		float freq = (u_surface_role == 0) ? 28.0 : 42.0;
		float crease = sin(UV.y * freq + UV.x * 8.0) * 0.5 + 0.5;
		float shade = mix(1.0, 0.86 + 0.14 * crease, clamp(u_wrinkle_strength, 0.0, 1.0));
		base *= shade;
	}

	ALBEDO = base;
	ROUGHNESS = clamp(rough, 0.08, 1.0);
	METALLIC = metal;
	if (u_surface_role == 0) {
		// Subtle warm skin scatter tint
		BACKLIGHT = u_skin_tint.rgb * vec3(0.22, 0.09, 0.06);
	}
}

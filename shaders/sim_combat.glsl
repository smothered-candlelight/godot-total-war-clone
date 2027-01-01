#[compute]
#version 450

// ---------------------------------------------------------------------------
// GPU Compute Shader Combat Kernel (Phase 21 — 5,000+ Unit Battles)
//
// Executes the Brawlhalla-inspired single-action frame state machine +
// 16-personality weighted action selection + damage/defense/morale resolution
// in parallel across thousands of units on Godot's RenderingDevice (D3D12/Vulkan).
//
// Action IDs (match scripts/combat_actions.gd):
//   0 = IDLE, 1 = LIGHT_ATTACK, 2 = HEAVY_ATTACK, 3 = RANGED_SHOT,
//   4 = DODGE, 5 = BLOCK, 6 = PARRY, 7 = STAGGERED
// Phase IDs:
//   0 = NONE, 1 = STARTUP, 2 = ACTIVE, 3 = RECOVERY
// ---------------------------------------------------------------------------

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

struct UnitState {
	vec4 pos_vel;       // xy = pos (x,z), zw = vel (vx,vz)
	vec4 combat_stats;  // x = hp, y = max_hp, z = morale, w = atk
	vec4 def_rates;     // x = armor, y = armor_piercing, z = atk_rate, w = atk_range
	uvec4 meta;         // x = team | (flags << 8), y = pers_idx | (action << 8) | (phase << 16), z = target_slot (0xFFFFFFFF = none), w = rng_seed
	vec4 timers;        // x = phase_timer, y = block_red, z = charge_mult, w = pending_dmg
};

struct PersonalityLUT {
	vec4 weights_a;     // x = light, y = heavy, z = dodge, w = block
	vec4 weights_b;     // x = parry, y = morale_resilience, z = duel_challenge, w = duel_accept
};

layout(set = 0, binding = 0, std430) restrict buffer UnitBuffer {
	UnitState units[];
};

layout(set = 0, binding = 1, std430) restrict readonly buffer PersonalityBuffer {
	PersonalityLUT personalities[];
};

layout(set = 0, binding = 2, std430) restrict buffer DamageAccumBuffer {
	// Fixed-point accumulated damage (scaled by 1000) and stagger flags per unit.
	// Layout: [0..count-1] = dmg_fixed, [count..2*count-1] = stagger_flag
	int accum[];
};

layout(set = 0, binding = 3, std140) uniform SimParams {
	uint unit_count;
	uint pass_mode;     // 0 = step actions & emit hits, 1 = resolve hits & morale
	float dt;
	uint step_id;
};

const uint FLAG_DEAD     = 1u;
const uint FLAG_ROUTED   = 2u;
const uint FLAG_RANGED   = 4u;
const uint FLAG_BUILDING = 8u;

float rand_next(inout uint state) {
	state ^= state << 13u;
	state ^= state >> 17u;
	state ^= state << 5u;
	return float(state & 0x00FFFFFFu) / 16777216.0;
}

vec4 action_timings(uint act, float atk_rate) {
	float rate = clamp(atk_rate, 0.35, 3.0);
	float dex = inversesqrt(rate);
	if (act == 1u) { // LIGHT_ATTACK
		return vec4(0.12 * clamp(dex, 0.7, 1.3), 0.08, 0.28 * clamp(dex, 0.6, 1.5), 0.90);
	} else if (act == 2u) { // HEAVY_ATTACK
		return vec4(0.28 * clamp(dex, 0.7, 1.3), 0.12, 0.50 * clamp(dex, 0.6, 1.5), 1.48);
	} else if (act == 3u) { // RANGED_SHOT
		float total = 1.0 / max(atk_rate, 0.1);
		float su = min(0.10, total * 0.2);
		float ac = min(0.06, total * 0.15);
		return vec4(su, ac, max(total - su - ac, 0.12), 1.0);
	} else if (act == 4u) { // DODGE
		return vec4(0.03, 0.22, 0.13 * clamp(dex, 0.75, 1.25), 0.0);
	} else if (act == 5u) { // BLOCK
		return vec4(0.05 * clamp(dex, 0.7, 1.3), 0.34, 0.20 * clamp(dex, 0.6, 1.5), 0.0);
	} else if (act == 6u) { // PARRY
		return vec4(0.04 * clamp(dex, 0.7, 1.3), 0.16, 0.24 * clamp(dex, 0.6, 1.5), 0.0);
	} else if (act == 7u) { // STAGGERED
		return vec4(0.0, 0.0, 0.45 * clamp(dex, 0.75, 1.25), 0.0);
	}
	return vec4(0.0);
}

uint choose_action(uint pers_idx, bool is_ranged, bool enemy_windup, bool enemy_vuln, inout uint seed) {
	if (is_ranged) {
		return 3u;
	}
	PersonalityLUT p = personalities[pers_idx & 15u];
	float wl = max(p.weights_a.x, 0.1);
	float wh = max(p.weights_a.y, 0.1);
	float wd = max(p.weights_a.z, 0.05);
	float wb = max(p.weights_a.w, 0.05);
	float wp = max(p.weights_b.x, 0.05);

	if (enemy_vuln) {
		return (rand_next(seed) < (wh * 1.15) / (wl + wh * 1.15)) ? 2u : 1u;
	}

	float def_boost = enemy_windup ? 2.4 : 0.45;
	float pl = wl * 1.1;
	float ph = wh * 0.55;
	float pd = wd * 0.16 * def_boost;
	float pb = wb * 0.15 * def_boost;
	float pp = wp * 0.12 * def_boost;
	float r = rand_next(seed) * (pl + ph + pd + pb + pp);
	if (r < pl) return 1u;
	r -= pl;
	if (r < ph) return 2u;
	r -= ph;
	if (r < pd) return 4u;
	r -= pd;
	if (r < pb) return 5u;
	return 6u;
}

void main() {
	uint idx = gl_GlobalInvocationID.x;
	if (idx >= unit_count) {
		return;
	}

	UnitState u = units[idx];
	uint flags = (u.meta.x >> 8u) & 0xFFu;
	if ((flags & FLAG_DEAD) != 0u) {
		return;
	}

	uint pers_idx = u.meta.y & 0xFFu;
	uint act = (u.meta.y >> 8u) & 0xFFu;
	uint ph = (u.meta.y >> 16u) & 0xFFu;
	uint seed = u.meta.w ^ (step_id * 747796405u + idx * 2891336453u);

	if (pass_mode == 0u) {
		// Clear accumulator slots for this tick before emitting new hits.
		accum[idx] = 0;
		accum[unit_count + idx] = 0;

		bool is_ranged = (flags & FLAG_RANGED) != 0u;
		bool is_routed = (flags & FLAG_ROUTED) != 0u;
		uint tgt = u.meta.z;
		bool has_tgt = (tgt < unit_count) && (((units[tgt].meta.x >> 8u) & FLAG_DEAD) == 0u);
		bool in_range = false;
		if (has_tgt) {
			float dist = length(units[tgt].pos_vel.xy - u.pos_vel.xy);
			in_range = dist <= (u.def_rates.w + 0.5);
		}

		// Commit to a new action when IDLE and in combat range.
		if (act == 0u && has_tgt && in_range && !is_routed) {
			uint e_act = (units[tgt].meta.y >> 8u) & 0xFFu;
			uint e_ph = (units[tgt].meta.y >> 16u) & 0xFFu;
			bool e_windup = ((e_act == 1u || e_act == 2u) && e_ph == 1u);
			bool e_vuln = (e_act == 7u || e_ph == 3u);
			act = choose_action(pers_idx, is_ranged, e_windup, e_vuln, seed);
			vec4 tm = action_timings(act, u.def_rates.z);
			if (tm.x > 0.0) {
				ph = 1u;
				u.timers.x = tm.x;
			} else if (tm.y > 0.0) {
				ph = 2u;
				u.timers.x = tm.y;
			} else {
				ph = 3u;
				u.timers.x = tm.z;
			}
		}

		// Advance phase timer.
		if (act != 0u) {
			u.timers.x -= dt;
			if (u.timers.x <= 0.0) {
				vec4 tm = action_timings(act, u.def_rates.z);
				if (ph == 1u) {
					ph = 2u;
					u.timers.x = tm.y;
					// Emit hit at STARTUP -> ACTIVE transition for attack actions.
					if ((act == 1u || act == 2u || act == 3u) && has_tgt && in_range && !is_routed) {
						UnitState foe = units[tgt];
						uint f_act = (foe.meta.y >> 8u) & 0xFFu;
						uint f_ph = (foe.meta.y >> 16u) & 0xFFu;
						bool dodged = (f_act == 4u && f_ph == 2u);
						bool parried = (!is_ranged && f_act == 6u && f_ph == 2u);
						if (parried) {
							atomicMax(accum[unit_count + idx], 1);
						} else if (!dodged) {
							float mor_fac = 0.55 + 0.45 * clamp(u.combat_stats.z, 0.0, 100.0) / 100.0;
							float variance = 0.9 + 0.2 * rand_next(seed);
							float raw = u.combat_stats.w * tm.w * variance * mor_fac * max(u.timers.z, 1.0);
							if (!is_ranged && f_act == 5u && f_ph == 2u) {
								raw *= (1.0 - clamp(foe.timers.y, 0.0, 1.0));
							}
							float net_armor = clamp(foe.def_rates.x, 0.0, 0.9) * (1.0 - clamp(u.def_rates.y, 0.0, 1.0));
							float final_dmg = raw * (1.0 - net_armor);
							atomicAdd(accum[tgt], int(round(final_dmg * 1000.0)));
						}
					}
				} else if (ph == 2u) {
					ph = 3u;
					u.timers.x = tm.z;
				} else {
					act = 0u;
					ph = 0u;
					u.timers.x = 0.0;
				}
			}
		}

		u.meta.y = (pers_idx & 0xFFu) | ((act & 0xFFu) << 8u) | ((ph & 0xFFu) << 16u);
		u.meta.w = seed;
		units[idx] = u;
	} else {
		// Pass 1: apply accumulated damage, stagger hitstun, and morale erosion.
		if (accum[unit_count + idx] > 0) {
			vec4 tm = action_timings(7u, u.def_rates.z);
			act = 7u;
			ph = 3u;
			u.timers.x = tm.z;
			u.meta.y = (pers_idx & 0xFFu) | ((act & 0xFFu) << 8u) | ((ph & 0xFFu) << 16u);
		}
		int dmg_fixed = accum[idx];
		if (dmg_fixed > 0) {
			float dmg = float(dmg_fixed) * 0.001;
			u.combat_stats.x = max(u.combat_stats.x - dmg, 0.0);
			u.timers.w = dmg;
			if ((flags & FLAG_BUILDING) == 0u) {
				float res = clamp(personalities[pers_idx & 15u].weights_b.y, 0.5, 1.6);
				float mor_loss = (dmg / max(u.combat_stats.y, 1.0)) * 80.0 * res;
				u.combat_stats.z = clamp(u.combat_stats.z - mor_loss, 0.0, 100.0);
				if (u.combat_stats.z <= 25.0) {
					flags |= FLAG_ROUTED;
				}
			}
			if (u.combat_stats.x <= 0.0) {
				flags |= FLAG_DEAD;
			}
			u.meta.x = (u.meta.x & 0xFFu) | (flags << 8u);
		} else {
			u.timers.w = 0.0;
		}
		units[idx] = u;
	}
}

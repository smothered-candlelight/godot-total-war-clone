#[compute]
#version 450

// ---------------------------------------------------------------------------
// GPU-Resident Mega-Army Simulation Kernel (Phase 22 — 10,000 to 50,000+ units)
//
// Runs the entire battlefield simulation on Godot's RenderingDevice in 4 passes:
//   Pass 0: Clear uniform spatial hash grid & frame stats
//   Pass 1: Bin all living units into the 128x128 spatial grid + clear accumulators
//   Pass 2: Spatial targeting, RVO2-style avoidance + separation, baked 2D
//           terrain height/speed sampling, Brawlhalla action-frame combat with
//           16 MBTI personalities, and atomic hit emission
//   Pass 3: Resolve damage/stagger/morale/contagion/rout/escape, accumulate
//           O(1) army counts & centroids, and pack 32-byte RGBAF render texels
// ---------------------------------------------------------------------------

layout(local_size_x = 64, local_size_y = 1, local_size_z = 1) in;

const uint MAX_PER_CELL = 32u;

const uint FLAG_DEAD     = 1u;
const uint FLAG_ROUTED   = 2u;
const uint FLAG_RANGED   = 4u;
const uint FLAG_BUILDING = 8u;
const uint FLAG_ESCAPED  = 16u;

const uint VIS_DEAD      = 1u;
const uint VIS_ROUTED    = 2u;
const uint VIS_SELECTED  = 4u;
const uint VIS_ATTACKING = 8u;
const uint VIS_BUILDING  = 16u;
const uint VIS_ESCAPED   = 32u;
const uint VIS_PROMOTED  = 64u;

const uint ORDER_AUTO    = 0u;
const uint ORDER_MOVE    = 1u;
const uint ORDER_ATTACK  = 2u;
const uint ORDER_HALT    = 3u;
const uint ORDER_RETREAT = 4u;

struct UnitState {
	vec4 pos_vel;       // xy = pos(x,z), zw = vel(vx,vz)
	vec4 move_props;    // x = sep_radius, y = max_speed, z = height_y, w = yaw
	vec4 combat_a;      // x = hp, y = max_hp, z = morale, w = atk
	vec4 combat_b;      // x = armor, y = armor_piercing, z = atk_rate, w = atk_range
	vec4 combat_c;      // x = phase_timer, y = block_red, z = charge_mult, w = last_dmg
	uvec4 meta_a;       // x = team | (flags << 8) | (type_idx << 16), y = pers_idx | (action << 8) | (phase << 16), z = target_slot, w = rng_seed
	uvec4 meta_b;       // x = squad_id_u32, y = applied_snap_gen, z = pad, w = pad
	vec4 pad_extra;     // x = melee_standoff, y = sep_push, z = body_h, w = ammo_f
};

struct OrderState {
	vec4 goal_flags;    // x = goal_x, y = goal_z, z = order_mode_f, w = flags_f (bit0=sel, bit1=volley, bit2=snipe)
	uvec4 order_meta;   // x = order_target_slot, y = snap_gen, z = pad, w = pad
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

layout(set = 0, binding = 2, std430) restrict buffer GridCountsBuffer {
	uint grid_counts[];
};

layout(set = 0, binding = 3, std430) restrict buffer GridSlotsBuffer {
	uint grid_slots[];
};

layout(set = 0, binding = 4, std430) restrict readonly buffer TerrainBuffer {
	// Packed [res * res] vec2(height, speed_mult)
	vec2 terrain_lut[];
};

layout(set = 0, binding = 5, std430) restrict buffer AccumBuffer {
	// [0..N-1] = dmg_fixed (*1000), [N..2N-1] = stagger_flag, [2N..3N-1] = morale_delta_fixed (*1000)
	int accum[];
};

layout(set = 0, binding = 6, std430) restrict buffer RenderBuffer {
	// 2 vec4s per unit (directly maps to 512-wide RGBAF ImageTexture!)
	vec4 render_out[];
};

layout(set = 0, binding = 7, std430) restrict buffer StatsBuffer {
	// [0]=alive0, [1]=alive1, [2]=dead0, [3]=dead1, [4]=routed0, [5]=routed1,
	// [6]=escaped0, [7]=escaped1, [8]=sum_x0, [9]=sum_z0, [10]=sum_x1, [11]=sum_z1,
	// [12]=alive_bldg, [13]=priority_nearby_count, [14]=outer_nearby_count, [15]=pad,
	// [16..527]=priority_nearby_slots[512] (already promoted OR within 28m inner ring),
	// [528..1039]=outer_nearby_slots[512] (28m..cam_query_r outer ring)
	uint stats[];
};

layout(push_constant, std430) uniform PushParams {
	uint pass_mode;
	uint pad_pc0;
	uint pad_pc1;
	uint pad_pc2;
};

layout(set = 0, binding = 8, std140) uniform SimParams {
	uint unit_count;
	uint pad_u0;
	float dt;
	uint step_id;

	float map_half;
	uint terrain_res;
	uint grid_dim;
	uint sim_active;

	float army_shock_0;
	float army_shock_1;
	float centroid_x0;
	float centroid_z0;

	float centroid_x1;
	float centroid_z1;
	float sep_push_scale;
	float pad0;

	float cam_x;
	float cam_z;
	float cam_query_r2;
	float pad1;
};

layout(set = 0, binding = 9, std430) restrict readonly buffer OrderBuffer {
	OrderState orders[];
};

float rand_next(inout uint state) {
	state ^= state << 13u;
	state ^= state >> 17u;
	state ^= state << 5u;
	return float(state & 0x00FFFFFFu) / 16777216.0;
}

vec2 sample_terrain(vec2 xz) {
	float res_f = float(terrain_res - 1u);
	float inv_span = res_f / max(map_half * 2.0, 1.0);
	float fx = clamp((xz.x + map_half) * inv_span, 0.0, res_f);
	float fz = clamp((xz.y + map_half) * inv_span, 0.0, res_f);
	uint x0 = uint(fx);
	uint z0 = uint(fz);
	uint x1 = min(x0 + 1u, terrain_res - 1u);
	uint z1 = min(z0 + 1u, terrain_res - 1u);
	float tx = fx - float(x0);
	float tz = fz - float(z0);
	uint r0 = z0 * terrain_res;
	uint r1 = z1 * terrain_res;
	vec2 v00 = terrain_lut[r0 + x0];
	vec2 v10 = terrain_lut[r0 + x1];
	vec2 v01 = terrain_lut[r1 + x0];
	vec2 v11 = terrain_lut[r1 + x1];
	float h = mix(mix(v00.x, v10.x, tx), mix(v01.x, v11.x, tx), tz);
	float spd = v00.y;
	return vec2(h, max(spd, 0.25));
}

ivec2 world_to_cell(vec2 xz) {
	float inv_span = float(grid_dim) / max(map_half * 2.2, 1.0);
	int cx = int(floor((xz.x + map_half * 1.1) * inv_span));
	int cz = int(floor((xz.y + map_half * 1.1) * inv_span));
	return clamp(ivec2(cx, cz), ivec2(0), ivec2(int(grid_dim) - 1));
}

vec4 action_timings(uint act, float atk_rate) {
	float rate = clamp(atk_rate, 0.35, 3.0);
	float dex = inversesqrt(rate);
	if (act == 1u) {
		return vec4(0.12 * clamp(dex, 0.7, 1.3), 0.08, 0.28 * clamp(dex, 0.6, 1.5), 0.90);
	} else if (act == 2u) {
		return vec4(0.28 * clamp(dex, 0.7, 1.3), 0.12, 0.50 * clamp(dex, 0.6, 1.5), 1.48);
	} else if (act == 3u) {
		float total = 1.0 / max(atk_rate, 0.1);
		float su = min(0.10, total * 0.2);
		float ac = min(0.06, total * 0.15);
		return vec4(su, ac, max(total - su - ac, 0.12), 1.0);
	} else if (act == 4u) {
		return vec4(0.03, 0.22, 0.13 * clamp(dex, 0.75, 1.25), 0.0);
	} else if (act == 5u) {
		return vec4(0.05 * clamp(dex, 0.7, 1.3), 0.34, 0.20 * clamp(dex, 0.6, 1.5), 0.0);
	} else if (act == 6u) {
		return vec4(0.04 * clamp(dex, 0.7, 1.3), 0.16, 0.24 * clamp(dex, 0.6, 1.5), 0.0);
	} else if (act == 7u) {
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

	// ---- PASS 0: Clear spatial grid & frame stats -------------------------
	if (pass_mode == 0u) {
		uint total_cells = grid_dim * grid_dim;
		if (idx < total_cells) {
			grid_counts[idx] = 0u;
		}
		if (idx < 16u) {
			stats[idx] = 0u;
		}
		return;
	}

	if (idx >= unit_count) {
		return;
	}

	UnitState u = units[idx];
	OrderState ord = orders[idx];
	uint team = u.meta_a.x & 0xFFu;
	uint flags = (u.meta_a.x >> 8u) & 0xFFu;
	uint type_idx = (u.meta_a.x >> 16u) & 0xFFFFu;
	bool is_dead = (flags & FLAG_DEAD) != 0u;
	bool is_bldg = (flags & FLAG_BUILDING) != 0u;

	// Apply any pending Deployment teleport/snap idempotently before binning.
	if (!is_dead && !is_bldg && ord.order_meta.y != u.meta_b.y && ord.order_meta.y != 0u) {
		u.pos_vel.xy = ord.goal_flags.xy;
		u.pos_vel.zw = vec2(0.0);
		u.move_props.z = sample_terrain(u.pos_vel.xy).x;
		u.meta_b.y = ord.order_meta.y;
		units[idx] = u;
	}

	// ---- PASS 1: Bin living units into uniform spatial grid ---------------
	if (pass_mode == 1u) {
		accum[idx] = 0;
		accum[unit_count + idx] = 0;
		accum[2u * unit_count + idx] = 0;
		if (!is_dead) {
			ivec2 c = world_to_cell(u.pos_vel.xy);
			uint cell_id = uint(c.y) * grid_dim + uint(c.x);
			uint slot_k = atomicAdd(grid_counts[cell_id], 1u);
			if (slot_k < MAX_PER_CELL) {
				grid_slots[cell_id * MAX_PER_CELL + slot_k] = idx;
			}
		}
		return;
	}

	// ---- PASS 2: Targeting, RVO2 Avoidance + Movement, Combat Actions -----
	if (pass_mode == 2u) {
		if (is_dead || sim_active == 0u) {
			return;
		}
		bool is_ranged = (flags & FLAG_RANGED) != 0u;
		bool is_routed = (flags & FLAG_ROUTED) != 0u;
		uint order_mode = uint(round(ord.goal_flags.z));
		uint order_flags = uint(round(ord.goal_flags.w));
		bool volley_mode = (order_flags & 2u) != 0u;
		bool snipe_mode = (order_flags & 4u) != 0u;

		uint pers_idx = u.meta_a.y & 0xFFu;
		uint act = (u.meta_a.y >> 8u) & 0xFFu;
		uint ph = (u.meta_a.y >> 16u) & 0xFFu;
		uint seed = u.meta_a.w ^ (step_id * 747796405u + idx * 2891336453u);

		vec2 pos = u.pos_vel.xy;
		vec2 vel = u.pos_vel.zw;
		float rad = u.move_props.x;
		float max_spd = u.move_props.y;
		float atk_range = u.combat_b.w;

		// 1) Local 3x3 (or 5x5 for ranged) spatial scan: find nearest enemy + avoidance neighbors
		ivec2 my_cell = world_to_cell(pos);
		int scan_r = is_ranged ? 2 : 1;
		uint best_foe = 0xFFFFFFFFu;
		float best_foe_d2 = is_ranged ? ((atk_range + 10.0) * (atk_range + 10.0)) : 484.0; // 22m melee scan
		// Keep explicit attack target if valid and alive
		uint ord_tgt = ord.order_meta.x;
		if (order_mode == ORDER_ATTACK && ord_tgt < unit_count) {
			uint tf = (units[ord_tgt].meta_a.x >> 8u) & 0xFFu;
			if ((tf & FLAG_DEAD) == 0u) {
				best_foe = ord_tgt;
				vec2 td = units[ord_tgt].pos_vel.xy - pos;
				best_foe_d2 = dot(td, td);
			}
		}

		// Accumulate RVO2/ORCA-style steering + anti-clump spacing + swing-room crowding
		vec2 sep_vec = vec2(0.0);
		vec2 avoid_vec = vec2(0.0);
		vec2 flank_vec = vec2(0.0);
		int local_allies = 0;
		int local_foes = 0;
		int tight_crowd = 0;
		int avoid_samples = 0;
		float swing_r2 = (rad * 2.35) * (rad * 2.35);

		for (int dz = -scan_r; dz <= scan_r; dz++) {
			int cz = my_cell.y + dz;
			if (cz < 0 || cz >= int(grid_dim)) continue;
			for (int dx = -scan_r; dx <= scan_r; dx++) {
				int cx = my_cell.x + dx;
				if (cx < 0 || cx >= int(grid_dim)) continue;
				uint cid = uint(cz) * grid_dim + uint(cx);
				uint cnt = min(grid_counts[cid], MAX_PER_CELL);
				uint base = cid * MAX_PER_CELL;
				for (uint k = 0u; k < cnt; k++) {
					uint j = grid_slots[base + k];
					if (j == idx) continue;
					UnitState o = units[j];
					uint oflags = (o.meta_a.x >> 8u) & 0xFFu;
					if ((oflags & FLAG_DEAD) != 0u) continue;
					uint oteam = o.meta_a.x & 0xFFu;
					bool o_bldg = (oflags & FLAG_BUILDING) != 0u;

					vec2 rel = o.pos_vel.xy - pos;
					float d2 = dot(rel, rel);

					// Nearest hostile non-building target (unless explicitly ordered to attack a building)
					if (!o_bldg && oteam != team && !(snipe_mode && order_mode != ORDER_ATTACK)) {
						if (d2 < best_foe_d2) {
							best_foe_d2 = d2;
							best_foe = j;
						}
					}

					// Close neighbors within 7m affect separation, elbow room, avoidance, and swing room
					if (d2 < 49.0 && abs(dx) <= 1 && abs(dz) <= 1) {
						if (!o_bldg && d2 < 25.0) {
							if (oteam == team) local_allies++;
							else local_foes++;
						}
						if (d2 < swing_r2) {
							tight_crowd++;
						}
						float dist = sqrt(max(d2, 0.0001));
						float comb_r = rad + o.move_props.x;
						// Anti-clump personal space: allies keep comfortable elbow room (1.42x)
						// so lines spread out and routing troops have corridors to flee through.
						float min_sep = comb_r * ((oteam == team) ? 1.42 : 1.05);
						if (dist < min_sep) {
							vec2 push_dir = (dist > 0.01) ? (-rel / dist) : vec2(cos(float(idx)), sin(float(idx)));
							float overlap = (min_sep - dist) / max(min_sep, 0.5);
							float ally_scale = (oteam == team && is_routed) ? 0.35 : ((oteam == team) ? 1.35 : 1.9);
							sep_vec += push_dir * overlap * (o_bldg ? 3.5 : ally_scale);
						}
						// Velocity obstacle predictive sidestepping + flank spreading
						if (avoid_samples < 12 && dist < comb_r + 3.8) {
							avoid_samples++;
							vec2 rel_v = vel - o.pos_vel.zw;
							float approach = dot(rel_v, rel) / max(dist, 0.1);
							if (approach > 0.0) {
								float ttc = max(dist - comb_r, 0.15) / max(approach, 0.2);
								if (ttc < 1.9) {
									vec2 away = -rel / max(dist, 0.05);
									vec2 tang = vec2(-away.y, away.x);
									float w_avoid = (1.0 - ttc / 1.9) * (o_bldg ? 2.5 : 1.15);
									avoid_vec += (away * 0.55 + tang * 0.85) * w_avoid;
								}
							}
							if (oteam == team && !is_routed && dist < comb_r * 1.9) {
								// Lateral spreading away from clustered allies to fan into wider battle lines
								vec2 away = -rel / max(dist, 0.05);
								float sign_side = ((idx & 1u) == 0u) ? 1.0 : -1.0;
								flank_vec += (away * 0.65 + vec2(-away.y, away.x) * 0.35 * sign_side) * 0.32;
							}
						}
					}
				}
			}
		}

		// Weapon swing-room efficiency: units packed shoulder-to-shoulder (3+ bodies
		// inside their weapon swing arc) lose attack power, swing slower, and cannot
		// dodge cleanly — making encirclement and crowd-crush tactically devastating!
		float swing_eff = clamp(1.0 - max(float(tight_crowd - 2), 0.0) * 0.18, 0.30, 1.0);
		u.pad_extra.w = swing_eff;

		// Local outnumbered morale erosion (identical concept to MoraleSystem.tick)
		if (!is_bldg && !is_routed && best_foe != 0xFFFFFFFFu && best_foe_d2 < (atk_range + 2.5) * (atk_range + 2.5)) {
			if (local_foes > local_allies + 1) {
				float drain = float(local_foes - local_allies) * 2.2 * dt;
				atomicAdd(accum[2u * unit_count + idx], int(round(drain * 1000.0)));
			}
		}

		// 2) Desired movement velocity
		vec2 pref_vel = vec2(0.0);
		bool has_tgt = (best_foe != 0xFFFFFFFFu);
		float foe_dist = has_tgt ? sqrt(best_foe_d2) : 9999.0;
		bool in_range = has_tgt && (foe_dist <= atk_range + 0.5);

		if (!is_bldg) {
			if (is_routed || order_mode == ORDER_RETREAT) {
				// Flee straight toward the nearest map boundary (biased toward friendly side)
				float d_negx = abs(pos.x + map_half) * ((team == 0u) ? 0.72 : 1.0);
				float d_posx = abs(map_half - pos.x) * ((team == 1u) ? 0.72 : 1.0);
				float d_negz = abs(pos.y + map_half);
				float d_posz = abs(map_half - pos.y);
				vec2 flee_dir = vec2(-1.0, 0.0);
				float best_edge = d_negx;
				if (d_posx < best_edge) { best_edge = d_posx; flee_dir = vec2(1.0, 0.0); }
				if (d_negz < best_edge) { best_edge = d_negz; flee_dir = vec2(0.0, -1.0); }
				if (d_posz < best_edge) { flee_dir = vec2(0.0, 1.0); }
				pref_vel = flee_dir * (max_spd * 1.2);
			} else if (order_mode == ORDER_MOVE) {
				vec2 to_goal = ord.goal_flags.xy - pos;
				float gd = length(to_goal);
				if (gd > 0.65) {
					float slow = clamp(gd / 2.0, 0.25, 1.0);
					pref_vel = (to_goal / gd) * (max_spd * slow);
				}
			} else if (order_mode == ORDER_HALT) {
				pref_vel = vec2(0.0);
			} else if (has_tgt) {
				if (!in_range && !(is_ranged && volley_mode && foe_dist <= atk_range + 2.0)) {
					vec2 to_foe = units[best_foe].pos_vel.xy - pos;
					float fl = max(length(to_foe), 0.01);
					pref_vel = (to_foe / fl) * max_spd + flank_vec * (max_spd * 0.45);
				}
			} else if (order_mode == ORDER_AUTO && !snipe_mode) {
				// Macro advance toward opposing army centroid with gentle lateral spread
				vec2 enemy_c = (team == 0u) ? vec2(centroid_x1, centroid_z1) : vec2(centroid_x0, centroid_z0);
				vec2 to_c = enemy_c - pos;
				float cl = length(to_c);
				if (cl > 4.0) {
					pref_vel = (to_c / cl) * (max_spd * 0.92) + flank_vec * (max_spd * 0.3);
				}
			}

			// Combine preferred velocity + RVO2 avoidance + separation + terrain speed
			vec2 terr = sample_terrain(pos);
			float spd_cap = max_spd * terr.y * ((is_routed || order_mode == ORDER_RETREAT) ? 1.2 : 1.0);
			vec2 desired = pref_vel + avoid_vec * (max_spd * 0.65) + sep_vec * (max_spd * 0.72 * sep_push_scale);
			float dlen = length(desired);
			if (dlen > spd_cap) {
				desired = desired * (spd_cap / dlen);
			}
			// Smooth velocity blend to prevent frame-to-frame jitter
			vel = mix(vel, desired, clamp(dt * 12.0, 0.2, 1.0));
			pos += vel * dt;

			// Off-map escape check: routed/retreating units are NEVER clamped inside
			// the border wall so they flee cleanly off the battlefield and count as survivors!
			if (is_routed || order_mode == ORDER_RETREAT) {
				if (abs(pos.x) >= map_half - 1.0 || abs(pos.y) >= map_half - 1.0) {
					flags |= (FLAG_ESCAPED | FLAG_DEAD);
				}
			} else {
				float bound = map_half - 2.0;
				pos = clamp(pos, vec2(-bound), vec2(bound));
			}

			u.pos_vel.xy = pos;
			u.pos_vel.zw = vel;
			u.move_props.z = sample_terrain(pos).x;

			// Facing yaw
			if (in_range && has_tgt && !is_routed) {
				vec2 fd = units[best_foe].pos_vel.xy - pos;
				if (dot(fd, fd) > 0.001) {
					u.move_props.w = atan(fd.x, fd.y);
				}
			} else if (dot(vel, vel) > 0.09) {
				u.move_props.w = atan(vel.x, vel.y);
			}
		}

		// 3) Brawlhalla single-action combat state machine + hit emission
		u.meta_a.z = best_foe;
		bool can_fight = has_tgt && in_range && !is_routed && order_mode != ORDER_RETREAT;
		if (act == 0u && can_fight) {
			uint e_act = (units[best_foe].meta_a.y >> 8u) & 0xFFu;
			uint e_ph = (units[best_foe].meta_a.y >> 16u) & 0xFFu;
			bool e_windup = ((e_act == 1u || e_act == 2u) && e_ph == 1u);
			bool e_vuln = (e_act == 7u || e_ph == 3u);
			act = choose_action(pers_idx, is_ranged || is_bldg, e_windup, e_vuln, seed);
			// No room to dodge when crushed shoulder-to-shoulder
			if (act == 4u && swing_eff < 0.55) {
				act = 5u; // forced to block instead of dodging
			}
			vec4 tm = action_timings(act, u.combat_b.z);
			if (tm.x > 0.0) { ph = 1u; u.combat_c.x = tm.x; }
			else if (tm.y > 0.0) { ph = 2u; u.combat_c.x = tm.y; }
			else { ph = 3u; u.combat_c.x = tm.z; }
		}

		if (act != 0u) {
			float action_dt = dt * (0.45 + 0.55 * swing_eff);
			u.combat_c.x -= action_dt;
			if (u.combat_c.x <= 0.0) {
				vec4 tm = action_timings(act, u.combat_b.z);
				if (ph == 1u) {
					ph = 2u;
					u.combat_c.x = tm.y;
					if ((act == 1u || act == 2u || act == 3u) && can_fight) {
						UnitState foe = units[best_foe];
						uint f_act = (foe.meta_a.y >> 8u) & 0xFFu;
						uint f_ph = (foe.meta_a.y >> 16u) & 0xFFu;
						bool dodged = (f_act == 4u && f_ph == 2u);
						bool parried = (!is_ranged && !is_bldg && f_act == 6u && f_ph == 2u);
						if (parried) {
							atomicMax(accum[unit_count + idx], 1);
						} else if (!dodged) {
							float mor_fac = 0.55 + 0.45 * clamp(u.combat_a.z, 0.0, 100.0) / 100.0;
							float variance = 0.9 + 0.2 * rand_next(seed);
							float room_fac = is_ranged ? mix(0.65, 1.0, swing_eff) : swing_eff;
							float raw = u.combat_a.w * tm.w * variance * mor_fac * room_fac * max(u.combat_c.z, 1.0);
							if (!is_ranged && !is_bldg && f_act == 5u && f_ph == 2u) {
								raw *= (1.0 - clamp(foe.combat_c.y, 0.0, 1.0));
							}
							float net_armor = clamp(foe.combat_b.x, 0.0, 0.9) * (1.0 - clamp(u.combat_b.y, 0.0, 1.0));
							float final_dmg = raw * (1.0 - net_armor);
							atomicAdd(accum[best_foe], int(round(final_dmg * 1000.0)));
						}
					}
				} else if (ph == 2u) {
					ph = 3u;
					u.combat_c.x = tm.z;
				} else {
					act = 0u;
					ph = 0u;
					u.combat_c.x = 0.0;
				}
			}
		}

		u.meta_a.x = (team & 0xFFu) | ((flags & 0xFFu) << 8u) | (type_idx << 16u);
		u.meta_a.y = (pers_idx & 0xFFu) | ((act & 0xFFu) << 8u) | ((ph & 0xFFu) << 16u);
		u.meta_a.w = seed;
		units[idx] = u;
		return;
	}

	// ---- PASS 3: Resolve damage/morale/contagion, accumulate stats, pack RenderBuf
	if (pass_mode == 3u) {
		uint pers_idx = u.meta_a.y & 0xFFu;
		uint act = (u.meta_a.y >> 8u) & 0xFFu;
		uint ph = (u.meta_a.y >> 16u) & 0xFFu;
		bool was_dead = is_dead;
		bool was_routed = (flags & FLAG_ROUTED) != 0u;

		if (!is_dead && sim_active != 0u) {
			if (accum[unit_count + idx] > 0) {
				vec4 tm = action_timings(7u, u.combat_b.z);
				act = 7u;
				ph = 3u;
				u.combat_c.x = tm.z;
			}
			float res = clamp(personalities[pers_idx & 15u].weights_b.y, 0.5, 1.6);
			int dmg_fixed = accum[idx];
			if (dmg_fixed > 0) {
				float dmg = float(dmg_fixed) * 0.001;
				u.combat_a.x = max(u.combat_a.x - dmg, 0.0);
				u.combat_c.w = dmg;
				if (!is_bldg) {
					float mor_loss = (dmg / max(u.combat_a.y, 1.0)) * 80.0 * res;
					u.combat_a.z = clamp(u.combat_a.z - mor_loss, 0.0, 100.0);
				}
				if (u.combat_a.x <= 0.0) {
					flags |= FLAG_DEAD;
					is_dead = true;
				}
			} else {
				u.combat_c.w = 0.0;
			}

			// Apply local outnumbered/contagion morale drain + army-wide casualty shock wave
			if (!is_bldg && !is_dead) {
				float extra_drain = float(accum[2u * unit_count + idx]) * 0.001;
				float wave = (team == 0u) ? army_shock_0 : ((team == 1u) ? army_shock_1 : 0.0);
				float total_mor_loss = (extra_drain + wave) * res;
				if (total_mor_loss > 0.0) {
					u.combat_a.z = clamp(u.combat_a.z - total_mor_loss, 0.0, 100.0);
				}
				// Slow morale recovery when not routing and out of active combat
				if (!was_routed && dmg_fixed == 0 && act == 0u) {
					u.combat_a.z = min(u.combat_a.z + 1.5 * dt, 100.0);
				}
				if (u.combat_a.z <= 25.0) {
					flags |= FLAG_ROUTED;
				}
			}

			// Local AoE morale contagion on death or rout (O(k) via spatial cell)
			bool just_died = (!was_dead && is_dead && (flags & FLAG_ESCAPED) == 0u);
			bool just_routed = (!was_routed && ((flags & FLAG_ROUTED) != 0u) && !is_dead);
			if (!is_bldg && (just_died || just_routed)) {
				float shock = just_died ? 12.0 : 8.5;
				ivec2 mc = world_to_cell(u.pos_vel.xy);
				uint cid = uint(mc.y) * grid_dim + uint(mc.x);
				uint cnt = min(grid_counts[cid], MAX_PER_CELL);
				uint base = cid * MAX_PER_CELL;
				for (uint k = 0u; k < cnt; k++) {
					uint ally = grid_slots[base + k];
					if (ally == idx) continue;
					if ((units[ally].meta_a.x & 0xFFu) == team) {
						vec2 d = units[ally].pos_vel.xy - u.pos_vel.xy;
						if (dot(d, d) <= 196.0) { // 14m radius
							atomicAdd(accum[2u * unit_count + ally], int(round(shock * 1000.0)));
						}
					}
				}
			}

			u.meta_a.x = (team & 0xFFu) | ((flags & 0xFFu) << 8u) | (type_idx << 16u);
			u.meta_a.y = (pers_idx & 0xFFu) | ((act & 0xFFu) << 8u) | ((ph & 0xFFu) << 16u);
			units[idx] = u;
		}

		// Accumulate live army stats & centroids in StatsBuf
		bool is_escaped = (flags & FLAG_ESCAPED) != 0u;
		bool is_routed_now = (flags & FLAG_ROUTED) != 0u;
		if (is_bldg) {
			if (!is_dead) atomicAdd(stats[12], 1u);
		} else if (team == 0u) {
			if (is_escaped) {
				atomicAdd(stats[6], 1u);
			} else if (is_dead) {
				atomicAdd(stats[2], 1u);
			} else {
				atomicAdd(stats[0], 1u);
				if (is_routed_now) atomicAdd(stats[4], 1u);
				uint qx = uint(clamp(u.pos_vel.x + 2000.0, 0.0, 4000.0));
				uint qz = uint(clamp(u.pos_vel.y + 2000.0, 0.0, 4000.0));
				atomicAdd(stats[8], qx);
				atomicAdd(stats[9], qz);
			}
		} else if (team == 1u) {
			if (is_escaped) {
				atomicAdd(stats[7], 1u);
			} else if (is_dead) {
				atomicAdd(stats[3], 1u);
			} else {
				atomicAdd(stats[1], 1u);
				if (is_routed_now) atomicAdd(stats[5], 1u);
				uint qx = uint(clamp(u.pos_vel.x + 2000.0, 0.0, 4000.0));
				uint qz = uint(clamp(u.pos_vel.y + 2000.0, 0.0, 4000.0));
				atomicAdd(stats[10], qx);
				atomicAdd(stats[11], qz);
			}
		}

		// GPU-side 2-band O(k) camera proximity list for HeroRigPool (zero stalls, zero drops!):
		//   Band A [16..527]:  ALL currently promoted units + inner 28m ring (never crowded out!)
		//   Band B [528..1039]: outer ring (28m..cam_query_r)
		uint ord_fl = uint(round(ord.goal_flags.w));
		bool was_promoted = (ord_fl & 8u) != 0u;
		if (!is_dead && !is_bldg && cam_query_r2 > 0.0) {
			vec2 dc = u.pos_vel.xy - vec2(cam_x, cam_z);
			float d2c = dot(dc, dc);
			if (was_promoted || d2c <= 784.0) {
				uint pidx = atomicAdd(stats[13], 1u);
				if (pidx < 512u) {
					stats[16u + pidx] = idx;
				}
			} else if (d2c <= cam_query_r2) {
				uint oidx = atomicAdd(stats[14], 1u);
				if (oidx < 512u) {
					stats[528u + oidx] = idx;
				}
			}
		}

		// Pack 2 RGBAF texels for zero-copy GPU vertex shader rendering
		uint order_flags = ord_fl;
		bool is_sel = ((order_flags & 1u) != 0u) && !is_dead && !is_routed_now;
		bool is_promoted = ((order_flags & 8u) != 0u) && !is_dead;
		uint vis_flags = 0u;
		if (is_dead) vis_flags |= VIS_DEAD;
		if (is_routed_now) vis_flags |= VIS_ROUTED;
		if (is_sel) vis_flags |= VIS_SELECTED;
		if ((act == 1u || act == 2u || act == 3u) && ph == 2u) vis_flags |= VIS_ATTACKING;
		if (is_bldg) vis_flags |= VIS_BUILDING;
		if (is_escaped) vis_flags |= VIS_ESCAPED;
		if (is_promoted) vis_flags |= VIS_PROMOTED;

		float hp_ratio = clamp(u.combat_a.x / max(u.combat_a.y, 1.0), 0.0, 1.0);
		// Encode unified (anim_state, anim_phase) matching data/animations.json:
		// 0=idle, 1=walk, 2=run, 3..9=combat_actions, 10=rout_flee, 11=death
		uint anim_state = 0u;
		float spd2 = dot(u.pos_vel.zw, u.pos_vel.zw);
		if (is_dead) {
			anim_state = 11u;
		} else if (is_routed_now) {
			anim_state = 10u;
		} else if (act >= 1u && act <= 7u) {
			anim_state = act + 2u;
		} else if (spd2 > 56.0) {
			anim_state = 2u;
		} else if (spd2 > 0.25) {
			anim_state = 1u;
		}
		float anim_phase = 0.0;
		if (act >= 1u && act <= 7u) {
			vec4 tm = action_timings(act, u.combat_b.z);
			float tot = max(tm.x + tm.y + tm.z, 0.05);
			float el = (ph == 1u) ? max(tm.x - u.combat_c.x, 0.0)
					: ((ph == 2u) ? (tm.x + max(tm.y - u.combat_c.x, 0.0))
					: (tm.x + tm.y + max(tm.z - u.combat_c.x, 0.0)));
			anim_phase = clamp(el / tot, 0.0, 0.99);
		} else {
			float freq = is_routed_now ? 0.06 : ((spd2 > 0.25) ? 0.045 : 0.018);
			anim_phase = fract(float(step_id) * freq + float(idx) * 0.173);
		}
		float anim_packed = float(anim_state) + anim_phase;
		render_out[idx * 2u] = vec4(u.pos_vel.x, u.move_props.z, u.pos_vel.y, u.move_props.w);
		render_out[idx * 2u + 1u] = vec4(float(team), float(vis_flags), hp_ratio, anim_packed);
	}
}

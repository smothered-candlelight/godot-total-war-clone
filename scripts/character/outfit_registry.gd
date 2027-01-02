class_name OutfitRegistry
extends RefCounted

# ---------------------------------------------------------------------------
# Modular Outfit & Equipment Registry (Milestone 1 + Milestone 2 mesh cache).
#
# Loads `data/outfits.json` merged with all active mod overlays via ModLoader.
# Assigns each outfit a compact per-slot numeric ID (`1..255`, `0` = empty) so
# all 8 soldier equipment slots pack cleanly into a single 64-bit integer
# (`outfit_slots: PackedInt64Array`) with up to 255 items per slot (2,040 total).
#
# Also converts `hidden_body_mask` vertex-group names into a 32-bit bitmask
# used by `CharacterAssembler` for LOD 0/1 body-triangle culling and caches
# loaded/placeholder LOD 0/1/2 meshes per `outfit_id`.
# ---------------------------------------------------------------------------

const SLOTS: Array[String] = [
	"hair",           # byte 0
	"beard",          # byte 1
	"helmet",         # byte 2
	"torso",          # byte 3
	"legs",           # byte 4
	"cloak",          # byte 5
	"main_weapon",    # byte 6
	"offhand_shield", # byte 7
]

const SLOT_INDEX := {
	"hair": 0,
	"beard": 1,
	"helmet": 2,
	"torso": 3,
	"legs": 4,
	"cloak": 5,
	"main_weapon": 6,
	"offhand_shield": 7,
}

# Bitmask regions over GNM v4 body vertex groups for under-armor triangle culling.
const BODY_REGION_BITS := {
	"Head":       1 << 0,
	"Neck":       1 << 1,
	"UpperTorso": 1 << 2,
	"LowerTorso": 1 << 3,
	"Pelvis":     1 << 4,
	"UpperArms":  1 << 5,
	"Forearms":   1 << 6,
	"Hands":      1 << 7,
	"Thighs":     1 << 8,
	"Calves":     1 << 9,
	"Feet":       1 << 10,
	"Back":       1 << 11,
}

static var OUTFITS := {}                  # outfit_id -> normalized Dictionary
static var _slot_id_to_byte := {}         # outfit_id -> int (1..255)
static var _slot_byte_to_id: Array = []   # [slot_idx] -> Array[String] (index 0 == "")
static var _mesh_cache := {}              # "outfit_id:lod" -> Mesh
static var _loaded := false


static func _mod_loader():
	var ml := Engine.get_main_loop()
	if ml is SceneTree and (ml as SceneTree).root != null:
		return (ml as SceneTree).root.get_node_or_null("ModLoader")
	return null


static func ensure_loaded() -> void:
	if _loaded:
		return
	_loaded = true
	OUTFITS.clear()
	_slot_id_to_byte.clear()
	_slot_byte_to_id.clear()
	_mesh_cache.clear()
	for _i in SLOTS.size():
		_slot_byte_to_id.append([""])

	var paths: Array = ["res://data/outfits.json", "res://mods/outfits.json"]
	var ml = _mod_loader()
	if ml != null and ml.has_method("json_paths"):
		paths = ml.json_paths("outfits.json")
	for path in paths:
		var f := FileAccess.open(str(path), FileAccess.READ)
		if f == null:
			continue
		var parsed = JSON.parse_string(f.get_as_text())
		f.close()
		if not (parsed is Dictionary):
			print("[OutfitRegistry] WARNING: %s is not a valid JSON object; skipped" % path)
			continue
		var keys := (parsed as Dictionary).keys()
		keys.sort()
		for k in keys:
			if parsed[k] is Dictionary:
				_merge_outfit(str(k), parsed[k] as Dictionary)


static func reload_overlays() -> void:
	_loaded = false
	ensure_loaded()


static func register_outfit(outfit_id: String, definition: Dictionary) -> void:
	ensure_loaded()
	_merge_outfit(outfit_id, definition)


static func _merge_outfit(outfit_id: String, raw: Dictionary) -> void:
	var oid := outfit_id.strip_edges()
	if oid.is_empty():
		return
	var base: Dictionary = OUTFITS.get(oid, {}).duplicate(true)
	for k in raw:
		base[str(k)] = raw[k]
	var slot_name := str(base.get("slot", "torso")).strip_edges().to_lower()
	if not SLOT_INDEX.has(slot_name):
		slot_name = "torso"
	var s_idx := int(SLOT_INDEX[slot_name])
	base["id"] = oid
	base["slot"] = slot_name
	base["slot_index"] = s_idx
	if not base.has("display") or str(base["display"]).is_empty():
		base["display"] = oid.replace("_", " ").capitalize()
	base["armor_value"] = maxf(float(base.get("armor_value", 0.0)), 0.0)
	base["attachment_bone"] = str(base.get("attachment_bone", "")).strip_edges()
	base["weapon_class"] = str(base.get("weapon_class", "")).strip_edges().to_lower()
	base["hidden_body_bitmask"] = region_list_to_mask(base.get("hidden_body_mask", []))
	OUTFITS[oid] = base

	# Assign or preserve compact 1-byte per-slot ID (1..255).
	if not _slot_id_to_byte.has(oid):
		var slot_arr: Array = _slot_byte_to_id[s_idx]
		if slot_arr.size() < 256:
			var byte_id := slot_arr.size()
			slot_arr.append(oid)
			_slot_id_to_byte[oid] = byte_id
		else:
			print("[OutfitRegistry] WARNING: slot '%s' exceeded 255 outfits; '%s' not packable" % [slot_name, oid])
			_slot_id_to_byte[oid] = 0


static func region_list_to_mask(regions) -> int:
	var mask := 0
	if regions is int:
		return int(regions)
	if not (regions is Array):
		return 0
	for r in regions:
		var name := str(r).strip_edges()
		if BODY_REGION_BITS.has(name):
			mask |= int(BODY_REGION_BITS[name])
	return mask


static func slot_index_of(slot_key: Variant) -> int:
	if slot_key is int:
		var idx := int(slot_key)
		return idx if (idx >= 0 and idx < SLOTS.size()) else -1
	var s := str(slot_key).strip_edges().to_lower()
	return int(SLOT_INDEX.get(s, -1))


static func get_outfit(outfit_id: String) -> Dictionary:
	ensure_loaded()
	return OUTFITS.get(outfit_id, {}) as Dictionary


static func has_outfit(outfit_id: String) -> bool:
	ensure_loaded()
	return OUTFITS.has(outfit_id)


static func outfits_for_slot(slot_key: Variant) -> Array[String]:
	ensure_loaded()
	var s_idx := slot_index_of(slot_key)
	var out: Array[String] = []
	if s_idx < 0:
		return out
	var arr: Array = _slot_byte_to_id[s_idx]
	for i in range(1, arr.size()):
		out.append(str(arr[i]))
	return out


static func slot_byte_for_outfit(outfit_id: String) -> int:
	ensure_loaded()
	if outfit_id.is_empty():
		return 0
	return int(_slot_id_to_byte.get(outfit_id, 0))


static func outfit_id_for_slot_byte(slot_idx: int, byte_val: int) -> String:
	ensure_loaded()
	if slot_idx < 0 or slot_idx >= SLOTS.size() or byte_val <= 0:
		return ""
	var arr: Array = _slot_byte_to_id[slot_idx]
	if byte_val >= arr.size():
		return ""
	return str(arr[byte_val])


# Bit-packing helpers for `outfit_slots: int` (64-bit signed int = 8 unsigned bytes).
static func get_slot_byte(packed: int, slot_idx: int) -> int:
	if slot_idx < 0 or slot_idx >= SLOTS.size():
		return 0
	return (packed >> (slot_idx * 8)) & 0xFF


static func set_slot_byte(packed: int, slot_idx: int, byte_val: int) -> int:
	if slot_idx < 0 or slot_idx >= SLOTS.size():
		return packed
	var shift := slot_idx * 8
	var clear_mask := ~(0xFF << shift)
	return (packed & clear_mask) | ((byte_val & 0xFF) << shift)


static func pack_slots(slot_dict: Dictionary) -> int:
	ensure_loaded()
	var packed := 0
	for i in SLOTS.size():
		var sname := SLOTS[i]
		var oid := str(slot_dict.get(sname, "")).strip_edges()
		if oid.is_empty():
			continue
		var def := get_outfit(oid)
		if def.is_empty() or int(def.get("slot_index", -1)) != i:
			continue
		var b := slot_byte_for_outfit(oid)
		packed = set_slot_byte(packed, i, b)
	return packed


static func unpack_slots(packed: int) -> Dictionary:
	ensure_loaded()
	var out := {}
	for i in SLOTS.size():
		var b := get_slot_byte(packed, i)
		out[SLOTS[i]] = outfit_id_for_slot_byte(i, b)
	return out


static func compute_hidden_body_mask(packed: int) -> int:
	ensure_loaded()
	var mask := 0
	for i in SLOTS.size():
		var b := get_slot_byte(packed, i)
		if b <= 0:
			continue
		var oid := outfit_id_for_slot_byte(i, b)
		if OUTFITS.has(oid):
			mask |= int(OUTFITS[oid].get("hidden_body_bitmask", 0))
	return mask


static func compute_total_armor(packed: int) -> float:
	ensure_loaded()
	var total := 0.0
	for i in SLOTS.size():
		var b := get_slot_byte(packed, i)
		if b <= 0:
			continue
		var oid := outfit_id_for_slot_byte(i, b)
		if OUTFITS.has(oid):
			total += float(OUTFITS[oid].get("armor_value", 0.0))
	return total


static func weapon_class_for(packed: int, fallback_type: String = "sword") -> String:
	ensure_loaded()
	var wb := get_slot_byte(packed, 6) # main_weapon
	if wb > 0:
		var oid := outfit_id_for_slot_byte(6, wb)
		if OUTFITS.has(oid):
			var wc := str(OUTFITS[oid].get("weapon_class", ""))
			if not wc.is_empty():
				return wc
	match fallback_type:
		"archer": return "bow"
		"spear": return "spear"
		"pike": return "pike"
		"cavalry": return "cavalry"
		"javelin": return "javelin"
		"axemen": return "axe"
		_: return "sword"


# Cached mesh lookup per (outfit_id, lod_tier). Loads real `.glb` / `.tres`
# assets if present on disk, otherwise delegates to `GNMPlaceholderFactory`
# once Milestone 2 is installed (or returns null safely in Milestone 1 tests).
static func get_mesh(outfit_id: String, lod_tier: int) -> Mesh:
	ensure_loaded()
	if outfit_id.is_empty() or not OUTFITS.has(outfit_id):
		return null
	var tier := clampi(lod_tier, 0, 2)
	var key := "%s:%d" % [outfit_id, tier]
	if _mesh_cache.has(key):
		return _mesh_cache[key] as Mesh
	var def: Dictionary = OUTFITS[outfit_id]
	var path_key := "lod%d_mesh" % tier
	var path := str(def.get(path_key, "")).strip_edges()
	var mesh: Mesh = null
	if not path.is_empty() and ResourceLoader.exists(path):
		var res = load(path)
		var bone_remap := PackedInt32Array()
		if res is Mesh:
			mesh = res as Mesh
		elif res is PackedScene:
			var ext := _extract_mesh_and_remap_from_scene(res as PackedScene)
			mesh = ext["mesh"] as Mesh
			bone_remap = ext["remap"] as PackedInt32Array
		if mesh != null:
			mesh = _prepare_external_mesh(mesh, def, tier, bone_remap)
	if mesh == null and ResourceLoader.exists("res://scripts/character/gnm_placeholder_factory.gd"):
		var factory = load("res://scripts/character/gnm_placeholder_factory.gd")
		if factory != null and factory.has_method("build_outfit_mesh"):
			mesh = factory.build_outfit_mesh(outfit_id, def, tier)
	if mesh != null:
		_mesh_cache[key] = mesh
	return mesh


# Automatically adapts any imported `.glb`/`.res` outfit mesh to our unified
# 3-tier GNM pipeline:
#   * LOD 0/1 rigid attachments (`attachment_bone != ""`): kept clean for BoneAttachment3D
#   * LOD 0/1 skinned soft outfits with a GNM Skeleton3D: remaps `ARRAY_BONES`
#     into the 64-joint runtime skeleton order while preserving embedded PBR textures!
#   * LOD 0/1 unrigged soft torso armor: auto-skinned to `spine_01..03 / upperarm_l/r`
#   * LOD 2 (GPU Bone-Matrix MultiMesh): merged into 1 single draw-call surface,
#     offset to bone rest position if rigid, and packed with remapped `UV2` bone weights!
static func _prepare_external_mesh(src: Mesh, def: Dictionary, tier: int,
		bone_remap: PackedInt32Array = PackedInt32Array()) -> Mesh:
	var att_bone := str(def.get("attachment_bone", ""))
	if tier < 2 and not att_bone.is_empty():
		return src

	var factory = load("res://scripts/character/gnm_placeholder_factory.gd")
	if factory == null:
		return src

	var is_rigid := not att_bone.is_empty()
	var att_idx: int = int(factory.bone_index(att_bone)) if is_rigid else int(factory.bone_index("spine_02"))
	var att_offset: Vector3 = factory._bone_global_rest_pos(att_bone) if (is_rigid and tier == 2) else Vector3.ZERO

	# LOD 0/1 soft mesh that ALREADY has skinning weights: remap GNM bones -> runtime 64-joint indices
	# while preserving all embedded materials/textures!
	if tier < 2 and not is_rigid and src.get_surface_count() > 0:
		var a0 := src.surface_get_arrays(0)
		if a0[Mesh.ARRAY_BONES] != null and (a0[Mesh.ARRAY_BONES] as PackedInt32Array).size() > 0:
			if bone_remap.is_empty():
				return src
			var remapped := ArrayMesh.new()
			for s in src.get_surface_count():
				var arrs := src.surface_get_arrays(s)
				var sv: PackedVector3Array = arrs[Mesh.ARRAY_VERTEX]
				var vn := sv.size()
				var sb: PackedInt32Array = arrs[Mesh.ARRAY_BONES]
				var sw: PackedFloat32Array = arrs[Mesh.ARRAY_WEIGHTS]
				var nb := PackedInt32Array(); nb.resize(vn * 4)
				var nw := PackedFloat32Array(); nw.resize(vn * 4)
				var st_b := sb.size() / maxi(vn, 1)
				for vi in vn:
					var w_sum := 0.0
					for k in 4:
						var br := int(sb[vi * st_b + k]) if k < st_b else 0
						var bw := float(sw[vi * st_b + k]) if k < st_b else 0.0
						nb[vi * 4 + k] = bone_remap[br] if (br >= 0 and br < bone_remap.size()) else 1
						nw[vi * 4 + k] = bw
						w_sum += bw
					if w_sum > 0.0001 and absf(w_sum - 1.0) > 0.001:
						var inv := 1.0 / w_sum
						for k in 4: nw[vi * 4 + k] *= inv
					elif w_sum <= 0.0001:
						nb[vi * 4] = 1; nw[vi * 4] = 1.0
				var clean_s := []
				clean_s.resize(Mesh.ARRAY_MAX)
				clean_s[Mesh.ARRAY_VERTEX] = sv
				clean_s[Mesh.ARRAY_NORMAL] = arrs[Mesh.ARRAY_NORMAL]
				clean_s[Mesh.ARRAY_TEX_UV] = arrs[Mesh.ARRAY_TEX_UV]
				clean_s[Mesh.ARRAY_BONES] = nb
				clean_s[Mesh.ARRAY_WEIGHTS] = nw
				clean_s[Mesh.ARRAY_INDEX] = arrs[Mesh.ARRAY_INDEX]
				remapped.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, clean_s)
				var smat := src.surface_get_material(s)
				if smat != null:
					remapped.surface_set_material(s, smat)
			return remapped

	var idx_sp1: int = int(factory.bone_index("spine_01"))
	var idx_sp2: int = int(factory.bone_index("spine_02"))
	var idx_sp3: int = int(factory.bone_index("spine_03"))
	var idx_al: int = int(factory.bone_index("upperarm_l"))
	var idx_ar: int = int(factory.bone_index("upperarm_r"))

	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	var uvs := PackedVector2Array()
	var uv2s := PackedVector2Array()
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	var indices := PackedInt32Array()

	for s in src.get_surface_count():
		var arrs := src.surface_get_arrays(s)
		var sv: PackedVector3Array = arrs[Mesh.ARRAY_VERTEX]
		if sv.is_empty():
			continue
		var sn = arrs[Mesh.ARRAY_NORMAL]
		var suv = arrs[Mesh.ARRAY_TEX_UV]
		var sidx = arrs[Mesh.ARRAY_INDEX]
		var sb_raw = arrs[Mesh.ARRAY_BONES]
		var sw_raw = arrs[Mesh.ARRAY_WEIGHTS]
		var has_skin := (not is_rigid) and sb_raw != null and sw_raw != null and (sb_raw as PackedInt32Array).size() >= sv.size() * 4
		var st_b := ((sb_raw as PackedInt32Array).size() / maxi(sv.size(), 1)) if has_skin else 4
		var base_v := verts.size()
		var vn := sv.size()
		for i in vn:
			var p := sv[i] + att_offset
			verts.append(p)
			norms.append((sn as PackedVector3Array)[i] if (sn != null and (sn as PackedVector3Array).size() == vn) else Vector3.UP)
			uvs.append((suv as PackedVector2Array)[i] if (suv != null and (suv as PackedVector2Array).size() == vn) else Vector2.ZERO)

			var b0 := att_idx
			var b1 := 0
			var w0 := 1.0
			var w1 := 0.0
			if has_skin:
				# Pick top-2 remapped bone weights for GPU LOD 2 skinning!
				var best_w0 := -1.0; var best_w1 := -1.0
				var best_b0 := 1; var best_b1 := 1
				var sb_a := sb_raw as PackedInt32Array
				var sw_a := sw_raw as PackedFloat32Array
				for k in mini(4, st_b):
					var br := int(sb_a[i * st_b + k])
					var bk := bone_remap[br] if (not bone_remap.is_empty() and br >= 0 and br < bone_remap.size()) else clampi(br, 0, 63)
					var wk := float(sw_a[i * st_b + k])
					if wk > best_w0:
						best_w1 = best_w0; best_b1 = best_b0
						best_w0 = wk; best_b0 = bk
					elif wk > best_w1:
						best_w1 = wk; best_b1 = bk
				b0 = clampi(best_b0, 0, 63)
				b1 = clampi(best_b1, 0, 63)
				w0 = clampf(maxf(best_w0, 0.0) / maxf(maxf(best_w0, 0.0) + maxf(best_w1, 0.0), 0.0001), 0.0, 1.0)
				w1 = 1.0 - w0
			elif not is_rigid:
				# Smooth auto-skinning for unrigged torso cuirass meshes
				if p.x > 0.21 and p.y > 1.24:
					b0 = idx_al; b1 = idx_sp3; w0 = 0.65; w1 = 0.35
				elif p.x < -0.21 and p.y > 1.24:
					b0 = idx_ar; b1 = idx_sp3; w0 = 0.65; w1 = 0.35
				elif p.y >= 1.22:
					b0 = idx_sp3; b1 = idx_sp2; w0 = 0.75; w1 = 0.25
				elif p.y >= 1.06:
					b0 = idx_sp2; b1 = idx_sp1; w0 = 0.65; w1 = 0.35
				else:
					b0 = idx_sp1; b1 = idx_sp2; w0 = 0.80; w1 = 0.20
			if tier == 2:
				uv2s.append(Vector2(float(clampi(b0, 0, 63) + clampi(b1, 0, 63) * 256), w0))
			else:
				bones.append(b0); bones.append(b1); bones.append(0); bones.append(0)
				weights.append(w0); weights.append(w1); weights.append(0.0); weights.append(0.0)
		if sidx != null and (sidx as PackedInt32Array).size() > 0:
			for ii in (sidx as PackedInt32Array):
				indices.append(base_v + ii)
		else:
			for i in vn:
				indices.append(base_v + i)

	if verts.is_empty():
		return src
	var clean := []
	clean.resize(Mesh.ARRAY_MAX)
	clean[Mesh.ARRAY_VERTEX] = verts
	clean[Mesh.ARRAY_NORMAL] = norms
	clean[Mesh.ARRAY_TEX_UV] = uvs
	clean[Mesh.ARRAY_INDEX] = indices
	if tier == 2:
		clean[Mesh.ARRAY_TEX_UV2] = uv2s
	else:
		clean[Mesh.ARRAY_BONES] = bones
		clean[Mesh.ARRAY_WEIGHTS] = weights
	var out := ArrayMesh.new()
	out.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, clean)
	if tier < 2 and src.get_surface_count() > 0 and src.surface_get_material(0) != null:
		out.surface_set_material(0, src.surface_get_material(0))
	return out


static func clear_mesh_cache() -> void:
	_mesh_cache.clear()


static func _extract_mesh_and_remap_from_scene(packed: PackedScene) -> Dictionary:
	var inst := packed.instantiate()
	if inst == null:
		return {"mesh": null, "remap": PackedInt32Array()}
	var found_mesh: Mesh = null
	var found_mi: MeshInstance3D = null
	var found_skel: Skeleton3D = null
	var stack: Array = [inst]
	while not stack.is_empty():
		var n = stack.pop_back()
		if n is Skeleton3D and found_skel == null:
			found_skel = n as Skeleton3D
		if n is MeshInstance3D and (n as MeshInstance3D).mesh != null and found_mesh == null:
			found_mi = n as MeshInstance3D
			found_mesh = found_mi.mesh
		for c in n.get_children():
			stack.append(c)
	var remap := PackedInt32Array()
	if ResourceLoader.exists("res://scripts/character/gnm_asset_loader.gd"):
		var loader = load("res://scripts/character/gnm_asset_loader.gd")
		if loader != null and loader.has_method("_map_gnm_bone_to_runtime"):
			if found_mi != null and found_mi.skin != null and found_mi.skin.get_bind_count() > 0:
				var sk := found_mi.skin
				var bc := sk.get_bind_count()
				remap.resize(bc)
				for k in bc:
					var bname := String(sk.get_bind_name(k))
					if bname.is_empty() and found_skel != null:
						var sb := sk.get_bind_bone(k)
						if sb >= 0 and sb < found_skel.get_bone_count():
							bname = found_skel.get_bone_name(sb)
					remap[k] = int(loader._map_gnm_bone_to_runtime(bname))
			elif found_skel != null:
				var bc := found_skel.get_bone_count()
				remap.resize(bc)
				for b in bc:
					remap[b] = int(loader._map_gnm_bone_to_runtime(found_skel.get_bone_name(b)))
	inst.free()
	return {"mesh": found_mesh, "remap": remap}


static func _extract_first_mesh_from_scene(packed: PackedScene) -> Mesh:
	return _extract_mesh_and_remap_from_scene(packed)["mesh"] as Mesh

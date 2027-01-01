extends Node

# Autoload singleton (registered in project.godot as "GameWorld").
#
# Owns the world/terrain configuration and answers movement queries.
# Everything tunable lives in data/terrain.json; an optional
# res://mods/terrain.json overlay is merged on top, so modders can
# reshape the battlefield without touching any code (see MODDING.md).

var map_half := 80.0 # battlefield extends +/- this many meters
var cell_size := 4.0 # terrain grid resolution in meters
var spawn_x := 45.0 # distance of each army from the map center

var terrain_types := {} # type_id -> { "color": Color, "speed_mult": float }
var _river := {}
var _road := {}
var _patches := [] # [{center: Vector2, radius: float, type: String}]
# Hills: [{center: Vector2, radius: float, height: float}] — the terrain is a
# real heightfield; units sample height_at() to sit on slopes (Phase 11).
var _hills := []
# Buildings from the terrain file: [{pos: Vector3, hp: float}]. BattleManager
# spawns them as destructible Building nodes at battle start.
var buildings := []
var _ready_done := false

# Roads as authored polylines (Phase 12): [{"points": [[x,z],...],
# "half_width": f}]. The legacy centred "road" band stays supported for old
# files; new maps author roads here instead.
var _roads_poly := []

# Cell-override grid (Phase 12): the map can be authored cell-by-cell as a
# database: "grid": [["GGGFF...", ...], ...] with "grid_chars"
# {"G": "grass", "F": "forest", ...}. Grid rows run along +z, columns along +x.
var _grid := [] # [row_of_strings]
var _grid_chars := {}

# Emitted after reload_map() so live scenes can rebuild their terrain mesh.
signal terrain_changed

var map_path := "res://data/terrain.json" # the map file currently loaded
var map_scale := 1.0 # runtime map-size scale from GameSetup (Phase 18)
var victory_rule := "" # optional custom victory rule id from map JSON (Phase 15)

# Baked 2D O(1) terrain lookup grid (Phase 22): eliminates per-unit hill/road/patch
# loops in height_at() / speed_mult_at() and uploads directly to GPU compute shaders.
const BAKED_LUT_RES := 256
var _baked_ready := false
var _baked_heights := PackedFloat32Array()
var _baked_speeds := PackedFloat32Array()


func _ready() -> void:
	reload_map(map_path)


# (Re)load any map database file: data/terrain.json is the default, but the
# pre-battle menu can point the battle at any other file under data/maps/ or
# a mod pack. Everything (types, patches, hills, roads, grid, buildings) is
# read from the file — there is no hard-coded terrain in code anymore; the
# seeded "count" patch syntax only remains as an optional legacy shortcut.
func reload_map(path: String, size_scale: float = 1.0) -> void:
	map_scale = clampf(size_scale, 0.5, 16.0)
	var cfg := _load_json(path)
	if cfg.is_empty():
		print("[GameWorld] WARNING: could not load map '%s'" % path)
		return
	# Apply multi-mod terrain.json overlays (skipping base res://data/terrain.json
	# when loading an alternate map so we don't clobber the chosen map).
	var ml := get_node_or_null("/root/ModLoader")
	if ml != null and ml.has_method("json_paths"):
		for ov_path in ml.json_paths("terrain.json"):
			if str(ov_path) == "res://data/terrain.json" or str(ov_path) == path:
				continue
			var ov := _load_json(str(ov_path))
			if not ov.is_empty():
				_deep_merge(cfg, ov)
	else:
		var overlay := _load_json("res://mods/terrain.json")
		_deep_merge(cfg, overlay)
	map_path = path
	victory_rule = str(cfg.get("victory_rule", ""))

	map_half = float(cfg.get("map_half", 80.0)) * map_scale
	cell_size = maxf(float(cfg.get("cell_size", 4.0)), 1.0) * (map_scale if map_scale > 1.5 else 1.0)
	spawn_x = float(cfg.get("spawn_x", 45.0)) * map_scale
	var seed_val := int(cfg.get("seed", 12345))

	terrain_types.clear()
	var types: Dictionary = cfg.get("types", {})
	for key in types:
		terrain_types[str(key)] = _parse_type(types[key])
	if ml != null and ml.has_method("get_registered_terrain_types"):
		var extra_types: Dictionary = ml.get_registered_terrain_types()
		for ek in extra_types:
			terrain_types[str(ek)] = _parse_type(extra_types[ek])
	if terrain_types.is_empty():
		terrain_types["grass"] = {"color": Color(0.6, 0.65, 0.55), "speed_mult": 1.0}

	_river = cfg.get("river", {}) if cfg.get("river") is Dictionary else {}
	_road = cfg.get("road", {}) if cfg.get("road") is Dictionary else {}
	_roads_poly.clear()
	for r in cfg.get("roads", []):
		if not (r is Dictionary):
			continue
		var pts: Array = []
		for p in r.get("points", []):
			if p is Array and p.size() == 2:
				pts.append(Vector2(float(p[0]) * map_scale, float(p[1]) * map_scale))
		if pts.size() >= 2:
			_roads_poly.append({"points": pts,
					"half_width": maxf(float(r.get("half_width", 2.5)), 0.5)})

	_grid.clear()
	_grid_chars.clear()
	var gc: Dictionary = cfg.get("grid_chars", {})
	for k in gc:
		_grid_chars[str(k)] = str(gc[k])
	var grid = cfg.get("grid", null)
	if grid is Array:
		for row in grid:
			if row is String:
				_grid.append(str(row))
			elif row is Array:
				var s := ""
				for c in row:
					s += str(c)
				_grid.append(s)

	_generate_patches(cfg, seed_val)
	_generate_hills(cfg)
	_load_buildings(cfg)
	_ready_done = true
	_bake_terrain_lut()
	terrain_changed.emit()


func _bake_terrain_lut() -> void:
	var res := BAKED_LUT_RES
	var total := res * res
	_baked_heights.resize(total)
	_baked_speeds.resize(total)
	var span := map_half * 2.0
	var inv_n := 1.0 / float(res - 1)
	_baked_ready = false
	for iz in res:
		var wz := -map_half + (float(iz) * inv_n) * span
		var row_off := iz * res
		for ix in res:
			var wx := -map_half + (float(ix) * inv_n) * span
			_baked_heights[row_off + ix] = _raw_height_at(wx, wz)
			var t := cell_type_at(wx, wz)
			_baked_speeds[row_off + ix] = float(terrain_types[t]["speed_mult"]) if terrain_types.has(t) else 1.0
	_baked_ready = true


func get_baked_terrain_lut() -> Dictionary:
	if not _baked_ready:
		_bake_terrain_lut()
	return {
		"res": BAKED_LUT_RES,
		"map_half": map_half,
		"heights": _baked_heights,
		"speeds": _baked_speeds,
	}


func register_terrain_type(type_id: String, def: Dictionary) -> void:
	terrain_types[type_id] = _parse_type(def)


func _parse_type(t: Dictionary) -> Dictionary:
	var c := Color(0.6, 0.65, 0.55)
	if t.has("color") and (t["color"] is Array) and t["color"].size() == 3:
		c = Color(float(t["color"][0]), float(t["color"][1]), float(t["color"][2]))
	return {"color": c, "speed_mult": float(t.get("speed_mult", 1.0))}


func _generate_patches(cfg: Dictionary, seed_val: int) -> void:
	_patches.clear()
	var rng := RandomNumberGenerator.new()
	rng.seed = seed_val
	for p in cfg.get("patches", []):
		if not (p is Dictionary):
			continue
		var count := int(p.get("count", 0))
		if count <= 0 and (p.has("x") or p.has("center")):
			# Explicit single patch: {"x": .., "z": .., "radius": .., "type": ..}
			# — terrain can be authored cell-by-cell in the file instead of
			# being auto-generated from a seed (MODDING.md).
			var ex := float(p.get("x", 0.0))
			var ez := float(p.get("z", 0.0))
			var cc = p.get("center", null)
			if cc is Array and cc.size() == 2:
				ex = float(cc[0])
				ez = float(cc[1])
			_patches.append({"center": Vector2(ex * map_scale, ez * map_scale),
					"radius": float(p.get("radius", 8.0)) * map_scale,
					"type": str(p.get("type", "rough"))})
			continue
		var rmin := float(p.get("radius_min", 8.0))
		var rmax := maxf(float(p.get("radius_max", 16.0)), rmin)
		var ptype := str(p.get("type", "rough"))
		for i in count:
			var cx := rng.randf_range(-map_half + 4.0, map_half - 4.0)
			var cz := rng.randf_range(-map_half + 4.0, map_half - 4.0)
			if absf(absf(cx) - spawn_x) < 8.0:
				continue # keep the spawn columns clean
			_patches.append({"center": Vector2(cx, cz), "radius": rng.randf_range(rmin, rmax), "type": ptype})


func _generate_hills(cfg: Dictionary) -> void:
	_hills.clear()
	for h in cfg.get("hills", []):
		if not (h is Dictionary):
			continue
		var radius := maxf(float(h.get("radius", 12.0)), 1.0)
		_hills.append({"center": Vector2(float(h.get("x", 0.0)) * map_scale, float(h.get("z", 0.0)) * map_scale),
				"radius": radius * map_scale, "height": float(h.get("height", 2.0))})


func _load_buildings(cfg: Dictionary) -> void:
	buildings.clear()
	for b in cfg.get("buildings", []):
		if not (b is Dictionary):
			continue
		var bx := clampf(float(b.get("x", 0.0)) * map_scale, -map_half + 4.0, map_half - 4.0)
		var bz := clampf(float(b.get("z", 0.0)) * map_scale, -map_half + 4.0, map_half - 4.0)
		buildings.append({"pos": Vector3(bx, 0.0, bz), "hp": float(b.get("hp", 150.0))})


# Ground elevation at a world XZ position (metres). O(1) bilinear lookup into
# the baked 256×256 heightfield grid (exact smoothstep hills; GPU-shareable).
func height_at(x: float, z: float) -> float:
	if _hills.is_empty():
		return 0.0
	if not _baked_ready:
		return _raw_height_at(x, z)
	var res := BAKED_LUT_RES
	var inv_span := float(res - 1) / maxf(map_half * 2.0, 1.0)
	var fx := clampf((x + map_half) * inv_span, 0.0, float(res - 1))
	var fz := clampf((z + map_half) * inv_span, 0.0, float(res - 1))
	var x0 := int(fx)
	var z0 := int(fz)
	var x1 := mini(x0 + 1, res - 1)
	var z1 := mini(z0 + 1, res - 1)
	var tx := fx - float(x0)
	var tz := fz - float(z0)
	var r0 := z0 * res
	var r1 := z1 * res
	var h00 := _baked_heights[r0 + x0]
	var h10 := _baked_heights[r0 + x1]
	var h01 := _baked_heights[r1 + x0]
	var h11 := _baked_heights[r1 + x1]
	return lerpf(lerpf(h00, h10, tx), lerpf(h01, h11, tx), tz)


func _raw_height_at(x: float, z: float) -> float:
	var h := 0.0
	for hill in _hills:
		var d := Vector2(x, z).distance_to(hill["center"]) # float distance
		var r := float(hill["radius"])
		if d < r:
			var t := 1.0 - (d / r) # 1 at the centre, 0 at the rim
			h += float(hill["height"]) * (t * t * (3.0 - 2.0 * t)) # smoothstep
	return h


# Terrain type at a world position. Priority: road (bridges the river),
# then river band, then random rough/forest patches, else grass.
func cell_type_at(x: float, z: float) -> String:
	if not _ready_done:
		return "grass"
	var hw := float(_road.get("half_width", 0.0))
	if hw > 0.0 and absf(z) < hw:
		return "road"
	for rp in _roads_poly:
		var pts: Array = rp["points"]
		for i in range(pts.size() - 1):
			var a: Vector2 = pts[i]
			var b: Vector2 = pts[i + 1]
			if _point_segment_dist(Vector2(x, z), a, b) <= float(rp["half_width"]):
				return "road"
	if not _grid.is_empty():
		var gx := int(floor((x + map_half) / cell_size))
		var gz := int(floor((z + map_half) / cell_size))
		if gz >= 0 and gz < _grid.size() and gx >= 0 \
				and gx < (_grid[gz] as String).length():
			var ch := (_grid[gz] as String)[gx]
			if _grid_chars.has(ch) and terrain_types.has(_grid_chars[ch]):
				return _grid_chars[ch]
	if not _river.is_empty():
		var wavelength := maxf(float(_river.get("wavelength", 45.0)), 1.0)
		var rx := float(_river.get("center_x", 0.0)) \
			+ sin(z / wavelength * TAU) * float(_river.get("meander", 9.0))
		if absf(x - rx) < float(_river.get("width", 6.0)) * 0.5:
			return "river"
	var p2 := Vector2(x, z)
	for patch in _patches:
		if p2.distance_to(patch["center"]) < float(patch["radius"]):
			return str(patch["type"])
	return "grass"


# Distance from point p to segment a-b (XZ plane). Used for road polylines.
static func _point_segment_dist(p: Vector2, a: Vector2, b: Vector2) -> float:
	var ab := b - a
	var len2 := ab.length_squared()
	if len2 < 0.0001:
		return p.distance_to(a)
	var t := clampf((p - a).dot(ab) / len2, 0.0, 1.0)
	return (a + ab * t - p).length()

func speed_mult_at(pos: Vector3) -> float:
	if _baked_ready:
		var res := BAKED_LUT_RES
		var inv_span := float(res - 1) / maxf(map_half * 2.0, 1.0)
		var ix := clampi(int(roundf((pos.x + map_half) * inv_span)), 0, res - 1)
		var iz := clampi(int(roundf((pos.z + map_half) * inv_span)), 0, res - 1)
		return _baked_speeds[iz * res + ix]
	var t := cell_type_at(pos.x, pos.z)
	if terrain_types.has(t):
		return float(terrain_types[t]["speed_mult"])
	return 1.0


# Builds a vertex-colored terrain mesh covering the whole map and adds it
# under `parent`. Called once by BattleManager during setup.
func build_terrain_mesh(parent: Node) -> void:
	if not _ready_done:
		return
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var colors := PackedColorArray()
	var indices := PackedInt32Array()
	var rng := RandomNumberGenerator.new()
	rng.seed = 999
	var start := -int(map_half / cell_size)
	var count_cells := int(ceilf(map_half * 2.0 / cell_size))
	for cx in range(start, start + count_cells):
		for cz in range(start, start + count_cells):
			var x0 := float(cx) * cell_size
			var z0 := float(cz) * cell_size
			var t := cell_type_at(x0 + cell_size * 0.5, z0 + cell_size * 0.5)
			var col: Color = Color(1, 0, 1)
			if terrain_types.has(t):
				col = terrain_types[t]["color"]
			var j := rng.randf_range(0.90, 1.10)
			col = Color(clampf(col.r * j, 0.0, 1.0), clampf(col.g * j, 0.0, 1.0), clampf(col.b * j, 0.0, 1.0), 1.0)
			var base := verts.size()
			# Per-corner heights make the mesh a real 3D heightfield; shared
			# corners are re-sampled per cell (cheap) instead of being stitched.
			for v in [
				Vector3(x0, height_at(x0, z0), z0),
				Vector3(x0 + cell_size, height_at(x0 + cell_size, z0), z0),
				Vector3(x0 + cell_size, height_at(x0 + cell_size, z0 + cell_size), z0 + cell_size),
				Vector3(x0, height_at(x0, z0 + cell_size), z0 + cell_size)]:
				verts.append(v)
				normals.append(_slope_normal(v.x, v.z))
				colors.append(col)
			indices.append_array([base, base + 1, base + 2, base, base + 2, base + 3])
	var am := ArrayMesh.new()
	var mesh_data: Array = []
	mesh_data.resize(Mesh.ARRAY_MAX)
	mesh_data[Mesh.ARRAY_VERTEX] = verts
	mesh_data[Mesh.ARRAY_NORMAL] = normals
	mesh_data[Mesh.ARRAY_COLOR] = colors
	mesh_data[Mesh.ARRAY_INDEX] = indices
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, mesh_data)
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED # visible from any side
	var mi := MeshInstance3D.new()
	mi.name = "TerrainMesh"
	mi.mesh = am
	mi.material_override = mat
	parent.add_child(mi)
	_build_decorations(parent)


# Finite-difference surface normal of the heightfield at (x, z): sampling
# height_at on two axes gives the slope, so hills actually shade like slopes
# instead of lighting as flat ground (Phase 12: "make the terrain 3D").
func _slope_normal(x: float, z: float) -> Vector3:
	var e := maxf(cell_size * 0.5, 0.5)
	var hx := height_at(x + e, z) - height_at(x - e, z)
	var hz := height_at(x, z + e) - height_at(x, z - e)
	var n := Vector3(-hx / (2.0 * e), 1.0, -hz / (2.0 * e))
	return n.normalized()


# 3D decorations (Phase 12): forest patches grow low-poly trees and rough
# ground gets rocks, both deterministic from the map so every load looks the
# same. Decorations are visual only — movement speeds come from cell types.
func _build_decorations(parent: Node) -> void:
	if _ready_done == false:
		return
	var tree_mesh := _make_tree_mesh()
	var rock_mesh := _make_rock_mesh()
	var rng := RandomNumberGenerator.new()
	rng.seed = 424242
	var tree_xforms := PackedFloat32Array()
	var rock_xforms := PackedFloat32Array()
	for patch in _patches:
		var ptype := str(patch["type"])
		var center: Vector2 = patch["center"]
		var radius := float(patch["radius"])
		var count := clampi(int(radius * 4.0), 8, 140)
		for i in count:
			# Uniform point inside the circle (sqrt of a uniform radius).
			var ang := rng.randf() * TAU
			var rad := sqrt(rng.randf()) * radius * 0.92
			var px := center.x + cos(ang) * rad
			var pz := center.y + sin(ang) * rad
			var yaw := rng.randf() * TAU
			var origin := Vector3(px, height_at(px, pz), pz)
			if ptype == "forest" and terrain_types.has("forest"):
				_append_xform(tree_xforms, origin, yaw, rng.randf_range(0.8, 1.4))
			elif ptype == "rough":
				_append_xform(rock_xforms, origin, yaw, rng.randf_range(0.5, 1.3))
	_variants_add_tree(parent, "DecorTrees", tree_mesh, tree_xforms)
	_variants_add_tree(parent, "DecorRocks", rock_mesh, rock_xforms)


# Packs origin + rotation + uniform scale as 12 floats (origin, then the 3x3
# basis row-major) for later unpacking into Transform3D instances.
func _append_xform(arr: PackedFloat32Array,
		origin: Vector3, yaw: float, s: float) -> void:
	arr.append(origin.x); arr.append(origin.y); arr.append(origin.z)
	var b := Basis(Vector3.UP, yaw) * s
	for r in 3:
		for c in 3:
			arr.append(float(b[r][c]))

func _variants_add_tree(parent: Node, name: String, mesh: Mesh,
		xforms: PackedFloat32Array) -> void:
	var n := xforms.size() / 12
	if n <= 0:
		return
	var mm := MultiMesh.new()
	mm.mesh = mesh
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.instance_count = n
	for i in n:
		var t := Transform3D()
		t.origin = Vector3(xforms[i * 12 + 0], xforms[i * 12 + 1], xforms[i * 12 + 2])
		for r in 3:
			for c in 3:
				t.basis[r][c] = xforms[i * 12 + 3 + r * 3 + c]
		mm.set_instance_transform(i, t)
	var inst := MultiMeshInstance3D.new()
	inst.name = name
	inst.multimesh = mm
	parent.add_child(inst)

# One low-poly tree: brown trunk cylinder + green cone crown, baked into a
# single vertex-coloured mesh so the whole forest is ONE draw call.
func _make_tree_mesh() -> Mesh:
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var colors := PackedColorArray()
	var indices := PackedInt32Array()
	var trunk_c := Color(0.45, 0.32, 0.2)
	var leaf_c := Color(0.20, 0.42, 0.20)
	_add_box_verts(verts, normals, colors, indices,
			Vector3(0, 0.8, 0), Vector3(0.3, 1.6, 0.3), trunk_c)
	# Crown: a 4-sided pyramid (prism-ish cone) above the trunk.
	var apex := Vector3(0.0, 4.2, 0.0)
	var ring := [Vector3(-1.1, 1.4, -1.1), Vector3(1.1, 1.4, -1.1),
			Vector3(1.1, 1.4, 1.1), Vector3(-1.1, 1.4, 1.1)]
	var base_n := verts.size()
	for v in ring:
		verts.append(v)
		normals.append(Vector3.UP)
		colors.append(leaf_c)
	verts.append(apex)
	normals.append(Vector3.UP)
	colors.append(leaf_c * 1.15)
	for i in 4:
		var a := base_n + i
		var b := base_n + (i + 1) % 4
		indices.append_array([a, b, verts.size() - 1])
	var am := ArrayMesh.new()
	var md: Array = []
	md.resize(Mesh.ARRAY_MAX)
	md[Mesh.ARRAY_VERTEX] = verts
	md[Mesh.ARRAY_NORMAL] = normals
	md[Mesh.ARRAY_COLOR] = colors
	md[Mesh.ARRAY_INDEX] = indices
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, md)
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	am.surface_set_material(0, mat)
	return am

func _make_rock_mesh() -> Mesh:
	var verts := PackedVector3Array()
	var normals := PackedVector3Array()
	var colors := PackedColorArray()
	var indices := PackedInt32Array()
	_add_box_verts(verts, normals, colors, indices,
			Vector3(0.0, 0.45, 0.0), Vector3(1.0, 0.9, 1.0),
			Color(0.52, 0.50, 0.48))
	var am := ArrayMesh.new()
	var md: Array = []
	md.resize(Mesh.ARRAY_MAX)
	md[Mesh.ARRAY_VERTEX] = verts
	md[Mesh.ARRAY_NORMAL] = normals
	md[Mesh.ARRAY_COLOR] = colors
	md[Mesh.ARRAY_INDEX] = indices
	am.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, md)
	var mat := StandardMaterial3D.new()
	mat.vertex_color_use_as_albedo = true
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	am.surface_set_material(0, mat)
	return am

# Axis-aligned box (centred at `center`, half-extents `half`) appended into
# the shared arrays with a single albedo colour.
static func _add_box_verts(verts: PackedVector3Array, normals: PackedVector3Array,
		colors: PackedColorArray, indices: PackedInt32Array,
		center: Vector3, half: Vector3, col: Color) -> void:
	var corners := [
			center + Vector3(-half.x, -half.y, -half.z),
			center + Vector3(half.x, -half.y, -half.z),
			center + Vector3(half.x, half.y, -half.z),
			center + Vector3(-half.x, half.y, -half.z),
			center + Vector3(-half.x, -half.y, half.z),
			center + Vector3(half.x, -half.y, half.z),
			center + Vector3(half.x, half.y, half.z),
			center + Vector3(-half.x, half.y, half.z)]
	var base := verts.size()
	for v in corners:
		verts.append(v)
		normals.append(Vector3.UP)
		colors.append(col)
	for face in [
			[0, 3, 2, 1], [4, 5, 6, 7], [0, 1, 5, 4],
			[2, 3, 7, 6], [1, 2, 6, 5], [0, 4, 7, 3]]:
		indices.append_array([
				base + face[0], base + face[1], base + face[2],
				base + face[0], base + face[2], base + face[3]])


static func _load_json(path: String) -> Dictionary:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {}
	var text := f.get_as_text()
	f.close()
	var parsed = JSON.parse_string(text)
	if parsed is Dictionary:
		return parsed
	return {}


static func _deep_merge(base: Dictionary, overlay: Dictionary) -> void:
	for key in overlay:
		var ov = overlay[key]
		if (base.get(key) is Dictionary) and (ov is Dictionary):
			_deep_merge(base[key], ov)
		else:
			base[key] = ov
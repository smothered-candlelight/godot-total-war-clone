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


func _ready() -> void:
	var cfg := _load_json("res://data/terrain.json")
	var overlay := _load_json("res://mods/terrain.json")
	_deep_merge(cfg, overlay)

	map_half = float(cfg.get("map_half", map_half))
	cell_size = maxf(float(cfg.get("cell_size", cell_size)), 1.0)
	spawn_x = float(cfg.get("spawn_x", spawn_x))
	var seed_val := int(cfg.get("seed", 12345))

	terrain_types.clear()
	var types: Dictionary = cfg.get("types", {})
	for key in types:
		terrain_types[str(key)] = _parse_type(types[key])
	if terrain_types.is_empty():
		terrain_types["grass"] = {"color": Color(0.6, 0.65, 0.55), "speed_mult": 1.0}

	_river = cfg.get("river", {}) if cfg.get("river") is Dictionary else {}
	_road = cfg.get("road", {}) if cfg.get("road") is Dictionary else {}

	_generate_patches(cfg, seed_val)
	_generate_hills(cfg)
	_load_buildings(cfg)
	_ready_done = true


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
			_patches.append({"center": Vector2(ex, ez),
					"radius": float(p.get("radius", 8.0)),
					"type": str(p.get("type", "rough"))})
			continue
		var rmin := float(p.get("radius_min", 8.0))
		var rmax := maxf(float(p.get("radius_max", 16.0)), rmin)
		var ptype := str(p.get("type", "rough"))
		for i in count:
			var cx := rng.randf_range(-map_half + 4.0, map_half - 4.0)
			var cz := rng.randf_range(-map_half + 4.0, map_half - 4.0)
			if absf(cx) < spawn_x - 8.0:
				continue # keep the spawn columns clean
			_patches.append({"center": Vector2(cx, cz), "radius": rng.randf_range(rmin, rmax), "type": ptype})


func _generate_hills(cfg: Dictionary) -> void:
	_hills.clear()
	for h in cfg.get("hills", []):
		if not (h is Dictionary):
			continue
		var radius := maxf(float(h.get("radius", 12.0)), 1.0)
		_hills.append({"center": Vector2(float(h.get("x", 0.0)), float(h.get("z", 0.0))),
				"radius": radius, "height": float(h.get("height", 2.0))})


func _load_buildings(cfg: Dictionary) -> void:
	buildings.clear()
	for b in cfg.get("buildings", []):
		if not (b is Dictionary):
			continue
		var bx := clampf(float(b.get("x", 0.0)), -map_half + 4.0, map_half - 4.0)
		var bz := clampf(float(b.get("z", 0.0)), -map_half + 4.0, map_half - 4.0)
		buildings.append({"pos": Vector3(bx, 0.0, bz), "hp": float(b.get("hp", 150.0))})


# Ground elevation at a world XZ position (metres). Smooth cosine-ish bumps;
# flat ground returns 0. Units and buildings sample this to sit on the 3D
# terrain instead of floating over / sinking into slopes.
func height_at(x: float, z: float) -> float:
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


func speed_mult_at(pos: Vector3) -> float:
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
				normals.append(Vector3.UP)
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
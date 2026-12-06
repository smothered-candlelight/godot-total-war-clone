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
		var rmin := float(p.get("radius_min", 8.0))
		var rmax := maxf(float(p.get("radius_max", 16.0)), rmin)
		var ptype := str(p.get("type", "rough"))
		for i in count:
			var cx := rng.randf_range(-map_half + 4.0, map_half - 4.0)
			var cz := rng.randf_range(-map_half + 4.0, map_half - 4.0)
			if absf(cx) < spawn_x - 8.0:
				continue # keep the spawn columns clean
			_patches.append({"center": Vector2(cx, cz), "radius": rng.randf_range(rmin, rmax), "type": ptype})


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
			for v in [
				Vector3(x0, 0.0, z0),
				Vector3(x0 + cell_size, 0.0, z0),
				Vector3(x0 + cell_size, 0.0, z0 + cell_size),
				Vector3(x0, 0.0, z0 + cell_size)]:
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
extends SceneTree

# Standalone combat sanity test: two adjacent units should fight and one should die.
const UnitData := preload("res://scripts/unit_data.gd")

var a
var b
var frames := 0

func _initialize() -> void:
	print("[test] damage spear->cavalry = ", UnitData.damage_multiplier("spear", "cavalry"))
	print("[test] damage pike->cavalry = ", UnitData.damage_multiplier("pike", "cavalry"))
	print("[test] damage cavalry->archer = ", UnitData.damage_multiplier("cavalry", "archer"))
	a = load("res://scripts/unit.gd").new()
	a.setup("spear", 0)
	b = load("res://scripts/unit.gd").new()
	b.setup("cavalry", 1)
	root.add_child(a)
	root.add_child(b)
	a.add_to_group("units")
	b.add_to_group("units")


func _process(_delta: float) -> bool:
	frames += 1
	if frames == 1:
		a.global_position = Vector3(0, 0, 0)
		b.global_position = Vector3(2.5, 0, 0)
	if frames % 120 == 0:
		print("[test] frame %d: spear hp=%.0f dead=%s | cavalry hp=%.0f dead=%s" % [
			frames,
			a.hp if is_instance_valid(a) else -1.0,
			is_instance_valid(a) and a.dead,
			b.hp if is_instance_valid(b) else -1.0,
			is_instance_valid(b) and b.dead,
		])
	if (is_instance_valid(a) and a.dead) or (is_instance_valid(b) and b.dead) or frames > 2400:
		print("[test] result after %d frames" % frames)
		return true
	return false
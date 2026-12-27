extends Node
# Temporary diagnostic (TW_SQDIAG=1): open the squad manager and dump the
# on-screen geometry of every control, to find why rows are invisible.

var mgr = null

func _ready() -> void:
	mgr = get_parent()
	await get_tree().process_frame
	await get_tree().process_frame
	var su: Array = []
	for u in mgr.player_units:
		if su.size() < 4:
			su.append(u)
	mgr._create_squad(su)
	mgr._open_squad_manager()
	await get_tree().process_frame
	await get_tree().process_frame
	await get_tree().process_frame
	var sm = mgr._squad_manager
	print("SM null? ", sm == null)
	if sm != null:
		dump(sm, 0)
	mgr._capture_screenshot("sqdiag")
	get_tree().quit()

func dump(n: Node, depth: int) -> void:
	var pad := "  ".repeat(depth)
	if n is Control:
		var c := n as Control
		print("%s%-22s vis=%s pos=%s size=%s min=%s anchors=%s/%s/%s/%s" % [
			pad, String(c.name), str(c.visible), str(c.position), str(c.size),
			str(c.custom_minimum_size),
			str(c.anchor_left), str(c.anchor_top), str(c.anchor_right), str(c.anchor_bottom)])
	else:
		print("%s%s (Node %s)" % [pad, String(n.name), n.get_class()])
	for ch in n.get_children():
		dump(ch, depth + 1)
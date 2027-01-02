class_name UnitStatsPanel
extends Control

# ---------------------------------------------------------------------------
# Unit Stats Inspector overlay (Phase 17, split-pane scrollable redesign).
#
# Opened via right-click -> "Unit Stats" on any unit row or squad row in the
# battle right-hand pane. Uses a clean two-column side-by-side split layout:
#   * LEFT column (scrollable): Squad Roster list (handles huge squads of 100+
#     units smoothly with a vertical scrollbar, never overflowing!)
#   * RIGHT column (scrollable): Detailed live stats for the selected unit
#     (HP/Morale bars, Personality, Action State, Active Duel, attribute grid,
#     matchup bonuses, abilities, active buffs)
# Inset by the battle right-pane width so the unit list stays visible.
# ---------------------------------------------------------------------------

const Loc := preload("res://scripts/loc.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const Settings := preload("res://scripts/settings.gd")
const Personalities := preload("res://scripts/personalities.gd")
const CombatActions := preload("res://scripts/combat_actions.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")
const CharacterAssembler := preload("res://scripts/character/character_assembler.gd")

const REFRESH_INTERVAL := 0.25

var mgr = null
var unit = null # currently inspected Unit

signal closed

var _panel: PanelContainer
var _squad_col: PanelContainer
var _squad_title: Label
var _squad_scroll: ScrollContainer
var _squad_list: VBoxContainer
var _unassigned_lbl: Label
var _title_lbl: Label
var _status_lbl: Label
var _hp_bar: ProgressBar
var _hp_lbl: Label
var _morale_bar: ProgressBar
var _morale_lbl: Label
var _stats_grid: GridContainer
var _extras_lbl: Label
var _gear_lbl: Label
var _cow_btn: Button
var _portrait_box: SubViewportContainer = null
var _portrait_skel: Skeleton3D = null
var _portrait_body: MeshInstance3D = null
var _portrait_soft: Node3D = null
var _portrait_sockets := {}
var _portrait_turntable: Node3D = null
var _portrait_last_key := ""
var _refresh_timer := 0.0
var _last_squad_key := ""


func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_STOP
	_apply_full_rect()
	if get_viewport() != null:
		get_viewport().size_changed.connect(_apply_full_rect)
	_build()
	refresh(true)


func _apply_full_rect() -> void:
	var vp := get_viewport()
	if vp == null:
		return
	var r: Rect2 = vp.get_visible_rect()
	anchor_left = 0.0
	anchor_top = 0.0
	anchor_right = 0.0
	anchor_bottom = 0.0
	position = Vector2.ZERO
	size = r.size
	_layout_panel()


func _pane_reserve() -> int:
	return 40 + int(Settings.getf("ui.pane_width", 236))


func _layout_panel() -> void:
	if _panel == null:
		return
	var avail_w := maxf(size.x - float(_pane_reserve()) - 32.0, 480.0)
	var avail_h := maxf(size.y - 48.0, 340.0)
	var pw := minf(960.0, avail_w)
	var ph := minf(640.0, avail_h)
	_panel.size = Vector2(pw, ph)
	_panel.position = Vector2(
		16.0 + maxf((avail_w - pw) * 0.5, 0.0),
		24.0 + maxf((avail_h - ph) * 0.5, 0.0)
	)


func _build() -> void:
	var dim := ColorRect.new()
	dim.name = "Dimmer"
	dim.color = Color(0.02, 0.04, 0.07, 0.65)
	dim.set_anchors_preset(Control.PRESET_FULL_RECT)
	dim.gui_input.connect(_on_dimmer_input)
	add_child(dim)

	_panel = PanelContainer.new()
	_panel.name = "StatsCard"
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.06, 0.08, 0.13, 0.97)
	sb.border_color = Color(0.45, 0.65, 0.92, 0.95)
	sb.set_border_width_all(2)
	sb.set_content_margin_all(12.0)
	_panel.add_theme_stylebox_override("panel", sb)
	add_child(_panel)

	var outer := VBoxContainer.new()
	outer.add_theme_constant_override("separation", 8)
	_panel.add_child(outer)

	# --- Side-by-side split: Squad Roster (Left) | Unit Stats (Right) -------
	var split := HBoxContainer.new()
	split.name = "StatsSplit"
	split.size_flags_vertical = Control.SIZE_EXPAND_FILL
	split.add_theme_constant_override("separation", 12)
	outer.add_child(split)

	# Left column: scrollable Squad Roster panel
	_squad_col = PanelContainer.new()
	_squad_col.name = "SquadRosterBox"
	_squad_col.custom_minimum_size = Vector2(245, 0)
	_squad_col.size_flags_vertical = Control.SIZE_EXPAND_FILL
	var sq_sb := StyleBoxFlat.new()
	sq_sb.bg_color = Color(0.08, 0.11, 0.18, 0.92)
	sq_sb.border_color = Color(0.95, 0.8, 0.4, 0.8)
	sq_sb.set_border_width_all(1)
	sq_sb.set_content_margin_all(8.0)
	_squad_col.add_theme_stylebox_override("panel", sq_sb)
	split.add_child(_squad_col)

	var sq_vbox := VBoxContainer.new()
	sq_vbox.size_flags_vertical = Control.SIZE_EXPAND_FILL
	sq_vbox.add_theme_constant_override("separation", 6)
	_squad_col.add_child(sq_vbox)

	_squad_title = Label.new()
	_squad_title.name = "SquadRosterTitle"
	_squad_title.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_squad_title.add_theme_font_size_override("font_size", 13)
	_squad_title.add_theme_color_override("font_color", Color(0.96, 0.85, 0.5))
	sq_vbox.add_child(_squad_title)

	_unassigned_lbl = Label.new()
	_unassigned_lbl.name = "UnassignedBadge"
	_unassigned_lbl.text = Loc.t("stats_unassigned")
	_unassigned_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_unassigned_lbl.add_theme_font_size_override("font_size", 12)
	_unassigned_lbl.add_theme_color_override("font_color", Color(0.65, 0.70, 0.78))
	sq_vbox.add_child(_unassigned_lbl)

	_squad_scroll = ScrollContainer.new()
	_squad_scroll.name = "SquadRosterScroll"
	_squad_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_squad_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	var sq_vsb := _squad_scroll.get_v_scroll_bar()
	if sq_vsb != null:
		sq_vsb.custom_minimum_size = Vector2(12.0, 0.0)
	sq_vbox.add_child(_squad_scroll)

	_squad_list = VBoxContainer.new()
	_squad_list.name = "SquadRosterList"
	_squad_list.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_squad_list.add_theme_constant_override("separation", 3)
	_squad_scroll.add_child(_squad_list)

	# Right column: Unit Stats details
	var right_col := VBoxContainer.new()
	right_col.name = "UnitStatsColumn"
	right_col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	right_col.size_flags_vertical = Control.SIZE_EXPAND_FILL
	right_col.add_theme_constant_override("separation", 8)
	split.add_child(right_col)

	var hdr := HBoxContainer.new()
	hdr.add_theme_constant_override("separation", 8)
	right_col.add_child(hdr)

	_title_lbl = Label.new()
	_title_lbl.name = "UnitTitle"
	_title_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_title_lbl.add_theme_font_size_override("font_size", 20)
	_title_lbl.add_theme_color_override("font_color", Color(0.95, 0.96, 1.0))
	hdr.add_child(_title_lbl)

	_status_lbl = Label.new()
	_status_lbl.name = "StatusBadge"
	_status_lbl.add_theme_font_size_override("font_size", 14)
	hdr.add_child(_status_lbl)

	var sm_btn := Button.new()
	sm_btn.name = "OpenSquadManagerButton"
	sm_btn.text = Loc.t("stats_open_squad_mgr")
	sm_btn.focus_mode = Control.FOCUS_NONE
	sm_btn.pressed.connect(_on_open_squad_manager)
	hdr.add_child(sm_btn)

	# Optional LOD 0 3D Portrait + Equipment summary row
	var top_info := HBoxContainer.new()
	top_info.add_theme_constant_override("separation", 10)
	right_col.add_child(top_info)

	var is_hl := DisplayServer.get_name().to_lower().contains("headless") or DisplayServer.get_name() == ""
	if Settings.getb("character.portrait_3d_enabled", true) and not is_hl:
		_portrait_box = _build_3d_portrait()
		top_info.add_child(_portrait_box)

	var bars_col := VBoxContainer.new()
	bars_col.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	bars_col.add_theme_constant_override("separation", 4)
	top_info.add_child(bars_col)

	# HP & Morale bars
	var bars := GridContainer.new()
	bars.columns = 3
	bars.add_theme_constant_override("h_separation", 8)
	bars.add_theme_constant_override("v_separation", 4)
	bars_col.add_child(bars)

	var hp_tag := Label.new()
	hp_tag.text = "HP"
	hp_tag.add_theme_font_size_override("font_size", 13)
	bars.add_child(hp_tag)

	_hp_bar = ProgressBar.new()
	_hp_bar.name = "HpBar"
	_hp_bar.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_hp_bar.show_percentage = false
	_hp_bar.custom_minimum_size = Vector2(180, 16)
	bars.add_child(_hp_bar)

	_hp_lbl = Label.new()
	_hp_lbl.name = "HpLabel"
	_hp_lbl.custom_minimum_size = Vector2(115, 0)
	_hp_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_hp_lbl.add_theme_font_size_override("font_size", 13)
	bars.add_child(_hp_lbl)

	var mor_tag := Label.new()
	mor_tag.text = "Morale"
	mor_tag.add_theme_font_size_override("font_size", 13)
	bars.add_child(mor_tag)

	_morale_bar = ProgressBar.new()
	_morale_bar.name = "MoraleBar"
	_morale_bar.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_morale_bar.show_percentage = false
	_morale_bar.custom_minimum_size = Vector2(180, 16)
	bars.add_child(_morale_bar)

	_morale_lbl = Label.new()
	_morale_lbl.name = "MoraleLabel"
	_morale_lbl.custom_minimum_size = Vector2(115, 0)
	_morale_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_morale_lbl.add_theme_font_size_override("font_size", 13)
	bars.add_child(_morale_lbl)

	# Scrollable stat grid & extras
	var scroll := ScrollContainer.new()
	scroll.name = "StatsBodyScroll"
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	right_col.add_child(scroll)

	var body := VBoxContainer.new()
	body.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	body.add_theme_constant_override("separation", 8)
	scroll.add_child(body)

	_stats_grid = GridContainer.new()
	_stats_grid.name = "StatsGrid"
	_stats_grid.columns = 4
	_stats_grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_stats_grid.add_theme_constant_override("h_separation", 12)
	_stats_grid.add_theme_constant_override("v_separation", 4)
	body.add_child(_stats_grid)

	_extras_lbl = Label.new()
	_extras_lbl.name = "ExtrasLabel"
	_extras_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_extras_lbl.add_theme_font_size_override("font_size", 13)
	_extras_lbl.add_theme_color_override("font_color", Color(0.84, 0.88, 0.94))
	body.add_child(_extras_lbl)

	_gear_lbl = Label.new()
	_gear_lbl.name = "EquipmentLabel"
	_gear_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_gear_lbl.add_theme_font_size_override("font_size", 12)
	_gear_lbl.add_theme_color_override("font_color", Color(0.76, 0.88, 0.96))
	body.add_child(_gear_lbl)

	# Footer
	var footer := HBoxContainer.new()
	footer.alignment = BoxContainer.ALIGNMENT_END
	footer.add_theme_constant_override("separation", 8)
	outer.add_child(footer)

	_cow_btn = Button.new()
	_cow_btn.name = "SaveCustomPresetButton"
	_cow_btn.text = "Save Soldier as Custom Preset"
	_cow_btn.focus_mode = Control.FOCUS_NONE
	_cow_btn.pressed.connect(_on_save_soldier_cow)
	footer.add_child(_cow_btn)

	var close_btn := Button.new()
	close_btn.name = "CloseButton"
	close_btn.text = Loc.t("stats_close")
	close_btn.focus_mode = Control.FOCUS_NONE
	close_btn.pressed.connect(close_self)
	footer.add_child(close_btn)

	_layout_panel()


func _on_dimmer_input(event: InputEvent) -> void:
	var mb := event as InputEventMouseButton
	if mb != null and mb.pressed and mb.button_index == MOUSE_BUTTON_LEFT:
		accept_event()
		close_self()


func _on_open_squad_manager() -> void:
	var m = mgr
	close_self()
	if m != null and is_instance_valid(m) and m.has_method("_open_squad_manager"):
		m._open_squad_manager()


func inspect(u) -> void:
	unit = u
	_last_squad_key = ""
	refresh(true)


func _process(delta: float) -> void:
	if _portrait_turntable != null and is_instance_valid(_portrait_turntable):
		_portrait_turntable.rotation.y += delta * 0.45
	_refresh_timer -= delta
	if _refresh_timer <= 0.0:
		_refresh_timer = REFRESH_INTERVAL
		refresh(false)


func _build_3d_portrait() -> SubViewportContainer:
	var svc := SubViewportContainer.new()
	svc.name = "Portrait3D"
	svc.stretch = true
	svc.custom_minimum_size = Vector2(96, 96)
	var vp := SubViewport.new()
	vp.own_world_3d = true
	vp.transparent_bg = false
	vp.size = Vector2i(128, 128)
	vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	svc.add_child(vp)

	var env := WorldEnvironment.new()
	var er := Environment.new()
	er.background_mode = Environment.BG_COLOR
	er.background_color = Color(0.10, 0.13, 0.19)
	er.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	er.ambient_light_color = Color(0.65, 0.68, 0.75)
	env.environment = er
	vp.add_child(env)

	var l := DirectionalLight3D.new()
	l.rotation_degrees = Vector3(-35.0, 28.0, 0.0)
	l.light_energy = 1.35
	vp.add_child(l)

	var cam := Camera3D.new()
	cam.position = Vector3(0.0, 1.56, 1.15)
	cam.look_at(Vector3(0.0, 1.52, 0.0), Vector3.UP)
	vp.add_child(cam)

	_portrait_turntable = Node3D.new()
	vp.add_child(_portrait_turntable)
	_portrait_skel = GNMPlaceholderFactory.create_skeleton()
	_portrait_turntable.add_child(_portrait_skel)
	_portrait_body = MeshInstance3D.new()
	_portrait_skel.add_child(_portrait_body)
	_portrait_soft = Node3D.new()
	_portrait_skel.add_child(_portrait_soft)
	return svc


func _refresh_appearance_ui() -> void:
	if _gear_lbl == null:
		return
	var store = mgr.appearance_store if (mgr != null and is_instance_valid(mgr) and "appearance_store" in mgr) else null
	var uid := int(unit.sim_index)
	if store == null or not store.has_unit(uid) or unit.is_building:
		_gear_lbl.text = ""
		if _cow_btn != null:
			_cow_btn.visible = false
		return
	if _cow_btn != null:
		_cow_btn.visible = true
	var pname := Loc.t(store.get_display_name(uid, ""))
	var eq: Dictionary = store.get_equipped_outfits(uid)
	var parts: Array = []
	for sname in OutfitRegistry.SLOTS:
		var oid := str(eq.get(sname, ""))
		if not oid.is_empty():
			var disp := str(OutfitRegistry.get_outfit(oid).get("display", oid))
			parts.append("%s: %s" % [sname.replace("_", " ").capitalize(), disp])
	var hdr_txt := ("Identity: %s  |  " % pname) if not pname.is_empty() else ("DNA #%d  |  " % int(store.dna_seed[uid]))
	_gear_lbl.text = "%sGear Armor: %.0f\nEquipped: %s" % [
		hdr_txt, float(store.current_gear_armor[uid]), ", ".join(parts) if not parts.is_empty() else "None"
	]
	if _portrait_skel != null and _portrait_body != null:
		var pkey := "%d:%d" % [uid, int(store.appearance_version[uid])]
		if pkey != _portrait_last_key:
			_portrait_last_key = pkey
			var bake := CharacterAssembler.bake_character(
				store.dna_seed[uid],
				store.preset_id[uid],
				store.outfit_slots[uid],
				store.get_colors(uid),
				0
			)
			CharacterAssembler.apply_bake_to_rig(bake, _portrait_skel, _portrait_body, _portrait_soft, _portrait_sockets)


func _on_save_soldier_cow() -> void:
	if unit == null or not is_instance_valid(unit) or mgr == null or not ("appearance_store" in mgr):
		return
	var uid := int(unit.sim_index)
	var preset: Dictionary = mgr.appearance_store.promote_to_custom_preset(uid, str(unit.type_id), "", true)
	if not preset.is_empty() and _cow_btn != null:
		var cname := Loc.t(str(preset.get("display_name", "")))
		if not cname.is_empty() and "custom_display_name" in unit:
			unit.custom_display_name = cname
			if unit.has_method("_refresh_label"):
				unit._refresh_label()
		_cow_btn.text = "Saved as Preset #%d" % int(preset["preset_id"])
		refresh(true)


func refresh(force_squad_row: bool = false) -> void:
	if _title_lbl == null:
		return
	if unit == null or not is_instance_valid(unit):
		_title_lbl.text = Loc.t("stats_title")
		_status_lbl.text = Loc.t("stats_status_dead")
		_status_lbl.add_theme_color_override("font_color", Color(0.9, 0.35, 0.35))
		return

	var data: Dictionary = UnitData.get_data(str(unit.type_id))
	var team_txt := "Player" if int(unit.team) == 0 else ("Enemy" if int(unit.team) == 1 else "Building")
	var unit_name := str(unit.get_display_name()) if unit.has_method("get_display_name") else str(data.get("display", unit.type_id))
	_title_lbl.text = "%s  (%s)" % [unit_name, team_txt]

	if unit.dead:
		_status_lbl.text = Loc.t("stats_status_dead")
		_status_lbl.add_theme_color_override("font_color", Color(0.9, 0.35, 0.35))
	elif unit.routed:
		_status_lbl.text = Loc.t("stats_status_routed")
		_status_lbl.add_theme_color_override("font_color", Color(1.0, 0.5, 0.35))
	elif bool(unit._fighting):
		_status_lbl.text = Loc.t("stats_status_fighting")
		_status_lbl.add_theme_color_override("font_color", Color(1.0, 0.85, 0.35))
	else:
		_status_lbl.text = Loc.t("stats_status_healthy")
		_status_lbl.add_theme_color_override("font_color", Color(0.5, 0.92, 0.6))

	var max_hp := maxf(float(unit.max_hp), 1.0)
	var hp := clampf(float(unit.hp), 0.0, max_hp)
	_hp_bar.max_value = max_hp
	_hp_bar.value = hp
	_hp_lbl.text = "%d / %d (%d%%)" % [int(roundf(hp)), int(roundf(max_hp)), int(roundf(hp / max_hp * 100.0))]

	var mor := clampf(float(unit.morale), 0.0, 100.0)
	_morale_bar.max_value = 100.0
	_morale_bar.value = mor
	_morale_lbl.text = "%d / 100" % int(roundf(mor))

	_refresh_squad_row(force_squad_row)
	_refresh_stats_grid(data)
	_refresh_extras(data)
	_refresh_appearance_ui()


func _refresh_squad_row(force: bool) -> void:
	var sid := int(unit.squad_id)
	var members: Array = []
	if sid >= 0 and mgr != null and is_instance_valid(mgr) and mgr.has_method("_squad_alive"):
		members = mgr._squad_alive(sid)
		members.sort_custom(func(a, b): return int(a.sim_index) < int(b.sim_index))

	var max_roster := mini(members.size(), 80)
	var key_parts: Array = [str(sid), str(unit.sim_index), str(members.size())]
	for i in max_roster:
		var m = members[i]
		var pct := int(roundf(clampf(float(m.hp) / maxf(float(m.max_hp), 1.0), 0.0, 1.0) * 100.0))
		key_parts.append("%d:%d" % [int(m.sim_index), pct])
	var key := "|".join(key_parts)
	if not force and key == _last_squad_key:
		return
	_last_squad_key = key

	var prev_scroll := _squad_scroll.scroll_vertical if _squad_scroll != null else 0
	for c in _squad_list.get_children():
		_squad_list.remove_child(c)
		c.queue_free()

	if sid < 0 or members.is_empty():
		_squad_title.text = "Squad Roster"
		_unassigned_lbl.visible = true
		_squad_scroll.visible = false
		return

	_unassigned_lbl.visible = false
	_squad_scroll.visible = true
	_squad_title.text = "%s (%d)" % [Loc.t("stats_squad_row_title", [sid]), members.size()]

	for i in max_roster:
		var m = members[i]
		var md: Dictionary = UnitData.get_data(str(m.type_id))
		var mpct := int(roundf(clampf(float(m.hp) / maxf(float(m.max_hp), 1.0), 0.0, 1.0) * 100.0))
		var pers_s := Personalities.display_label(str(m.personality_id))
		var b := Button.new()
		b.name = "StatsSquadBtn_%d" % m.get_instance_id()
		b.focus_mode = Control.FOCUS_NONE
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.add_theme_font_size_override("font_size", 12)
		var is_cur: bool = (int(m.sim_index) == int(unit.sim_index))
		var m_name := str(m.get_display_name()) if m.has_method("get_display_name") else str(md.get("display", m.type_id))
		b.text = "%s%s  %d%%  [%s]" % [
			"\u25b6 " if is_cur else "", m_name, mpct, pers_s
		]
		b.set_meta("member_unit", m)
		var bsb := StyleBoxFlat.new()
		bsb.bg_color = Color(0.24, 0.42, 0.68, 0.95) if is_cur else Color(0.14, 0.17, 0.24, 0.9)
		bsb.border_color = Color(1.0, 0.9, 0.4) if is_cur else Color(0.35, 0.42, 0.55)
		bsb.set_border_width_all(2 if is_cur else 1)
		bsb.set_content_margin_all(5.0)
		b.add_theme_stylebox_override("normal", bsb)
		b.add_theme_color_override("font_color", Color.WHITE if is_cur else Color(0.85, 0.88, 0.94))
		var target_m = m
		b.pressed.connect(func(): inspect(target_m))
		_squad_list.add_child(b)
	if members.size() > max_roster:
		var more_lbl := Label.new()
		more_lbl.text = "\u2026 +%d more squad members" % (members.size() - max_roster)
		more_lbl.add_theme_font_size_override("font_size", 11)
		more_lbl.add_theme_color_override("font_color", Color(0.68, 0.76, 0.88))
		_squad_list.add_child(more_lbl)
	_squad_scroll.scroll_vertical = prev_scroll


func _refresh_stats_grid(data: Dictionary) -> void:
	for c in _stats_grid.get_children():
		_stats_grid.remove_child(c)
		c.queue_free()

	var is_ranged := bool(data.get("ranged", false))
	var atk := float(data.get("atk", 0.0))
	if unit.buffs.has("atk_mult"):
		atk *= float(unit.buffs["atk_mult"].get("mult", 1.0))
	var atk_rate := float(data.get("atk_rate", 1.0))
	var atk_range := float(data.get("atk_range", 0.0))
	var armor_pct := int(roundf(float(unit.effective_armor()) * 100.0))
	var ap_pct := int(roundf(float(data.get("armor_piercing", 0.0)) * 100.0))
	var dodge_pct := int(roundf(float(data.get("dodge", 0.0)) * 100.0))
	var parry_pct := int(roundf(float(data.get("parry", 0.0)) * 100.0))
	var block_pct := int(roundf(float(data.get("block", 0.0)) * 100.0))
	var block_red := int(roundf(float(data.get("block_reduction", 0.4)) * 100.0))
	var charge := float(data.get("charge_bonus", 1.0))
	var bldg_dmg := float(data.get("building_damage", 1.0))
	var ammo_txt := "Unlimited" if int(unit.ammo_left) < 0 else str(int(unit.ammo_left))
	var bs: Vector3 = unit.body_size
	var pers_txt := Personalities.display_label(str(unit.personality_id))
	var act_nm := CombatActions.action_name(int(unit.combat_action))
	var ph_nm := CombatActions.phase_name(int(unit.combat_phase))
	var act_txt := "%s (%s)" % [act_nm, ph_nm] if not ph_nm.is_empty() else act_nm
	var duel_txt := "None"
	if unit.duel_partner != null and is_instance_valid(unit.duel_partner) and not unit.duel_partner.dead:
		var dp = unit.duel_partner
		var dp_name := str(dp.get_display_name()) if dp.has_method("get_display_name") else str(UnitData.get_data(str(dp.type_id)).get("display", dp.type_id))
		duel_txt = "vs %s" % dp_name

	var rows := [
		["Personality", pers_txt],
		["Action State", act_txt],
		["Swing Room", "%d%%" % int(roundf(float(unit.swing_efficiency()) * 100.0)) if unit.has_method("swing_efficiency") else "100%"],
		["Active Duel", duel_txt],
		["Attack", "%.1f" % atk],
		["Attack Rate", "%.2f /s" % atk_rate],
		["Range", "%.1f m (%s)" % [atk_range, "Ranged" if is_ranged else "Melee"]],
		["Speed", "%.1f m/s" % float(unit.move_speed_now())],
		["Armor", "%d%%" % armor_pct],
		["Armor Piercing", "%d%%" % ap_pct],
		["Dodge", "%d%%" % dodge_pct],
		["Parry", "%d%%" % parry_pct],
		["Block", "%d%% (-%d%% dmg)" % [block_pct, block_red]],
		["Charge Bonus", "\u00d7%.2f" % charge],
		["Siege / Building", "\u00d7%.2f" % bldg_dmg],
		["Ammunition", ammo_txt],
		["Body Size", "%.1f \u00d7 %.1f \u00d7 %.1f m" % [bs.x, bs.y, bs.z]],
	]
	if is_ranged:
		rows.append(["Fire Discipline", "%s / %s" % [
			"Volley" if bool(unit.volley_mode) else "Charge",
			"Snipe" if bool(unit.snipe_mode) else "At Will"
		]])

	for pair in rows:
		var k_lbl := Label.new()
		k_lbl.text = str(pair[0]) + ":"
		k_lbl.add_theme_font_size_override("font_size", 13)
		k_lbl.add_theme_color_override("font_color", Color(0.65, 0.74, 0.88))
		_stats_grid.add_child(k_lbl)

		var v_lbl := Label.new()
		v_lbl.text = str(pair[1])
		v_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		v_lbl.add_theme_font_size_override("font_size", 13)
		v_lbl.add_theme_color_override("font_color", Color(0.95, 0.96, 0.98))
		_stats_grid.add_child(v_lbl)


func _refresh_extras(data: Dictionary) -> void:
	var lines: Array = []
	var bonus: Dictionary = data.get("bonus", {})
	if not bonus.is_empty():
		var parts: Array = []
		for k in bonus:
			var disp := str(UnitData.get_data(str(k)).get("display", str(k)))
			parts.append("vs %s \u00d7%.2f" % [disp, float(bonus[k])])
		lines.append("Matchup Bonuses: " + ", ".join(parts))

	var abs_: Array = unit.abilities()
	if not abs_.is_empty():
		var ap: Array = []
		for ab in abs_:
			if not (ab is Dictionary):
				continue
			var nm := str(ab.get("name", ab.get("id", "")))
			var cd := float(unit.ability_cooldown_left(ab))
			ap.append("%s (%s)" % [nm, "Ready" if cd <= 0.05 else "%ds" % int(ceilf(cd))])
		lines.append("Abilities: " + ", ".join(ap))

	if not unit.buffs.is_empty():
		var bp: Array = []
		for k in unit.buffs:
			var rem := maxf(float(unit.buffs[k].get("until", 0.0)) - float(unit._clock), 0.0)
			bp.append("%s (%.1fs)" % [str(k), rem])
		lines.append("Active Buffs: " + ", ".join(bp))

	_extras_lbl.text = "\n".join(lines)


func close_self() -> void:
	closed.emit()
	queue_free()

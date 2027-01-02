extends Control

# ---------------------------------------------------------------------------
# Character Creator & Procedural Soldier Studio (Milestone 4).
#
# Launched from `menu/main_menu.gd`. Supports:
#   * Browsing & editing Historical presets (`data/characters.json` + mods)
#     and player-saved custom characters (`user://custom_characters.json`)
#   * Copy-on-Write duplication of any preset or procedurally rolled soldier
#   * Live testing of `units.json` `"appearance_profile"` pools by `dna_seed`
#   * Interactive LOD 0 3D turntable preview (with `SkeletonModifier3D` stack
#     and animation state playback; gracefully skipped in `--headless` mode)
#   * Curated GNM morph sliders, skin/hair/faction color pickers, all 8 modular
#     outfit slots, and optional bespoke 64-joint mesh override paths.
# ---------------------------------------------------------------------------

const Loc := preload("res://scripts/loc.gd")
const Settings := preload("res://scripts/settings.gd")
const UnitData := preload("res://scripts/unit_data.gd")
const CharacterDNA := preload("res://scripts/character/character_dna.gd")
const OutfitRegistry := preload("res://scripts/character/outfit_registry.gd")
const CharacterRegistry := preload("res://scripts/character/character_registry.gd")
const AnimationRegistry := preload("res://scripts/character/animation_registry.gd")
const AppearanceStore := preload("res://scripts/character/appearance_store.gd")
const GNMPlaceholderFactory := preload("res://scripts/character/gnm_placeholder_factory.gd")
const GNMFullBackend := preload("res://scripts/character/gnm_full_backend.gd")
const CharacterAssembler := preload("res://scripts/character/character_assembler.gd")
const SkeletonModifierAdapter := preload("res://scripts/character/skeleton_modifier_adapter.gd")

const FACE_SUBGROUPS := [
	{"title": "Head & Brow", "keys": ["head_scale", "forehead_slope", "brow_ridge", "brow_height"]},
	{"title": "Eyes & Cheeks", "keys": ["eye_size", "eye_spacing", "eye_tilt", "cheekbone_width", "cheekbone_height"]},
	{"title": "Nose", "keys": ["nose_length", "nose_width", "nose_bridge"]},
	{"title": "Jaw, Mouth & Ears", "keys": ["jaw_width", "jaw_height", "chin_length", "chin_prominence", "mouth_width", "lip_fullness", "ear_size"]},
]

var _working_preset: Dictionary = {}
var _preset_list: ItemList
var _preset_ids: Array[int] = []
var _name_edit: LineEdit
var _unit_type_opt: OptionButton
var _gender_opt: OptionButton
var _backend_opt: OptionButton
var _editor_tabs: TabContainer
var _gnm352_cat_opt: OptionButton
var _gnm352_search_edit: LineEdit
var _gnm352_active_only: CheckButton
var _gnm352_symmetry_toggle: CheckButton
var _gnm352_list_vb: VBoxContainer
var _gnm352_info_lbl: Label
var _gnm352_sliders := {}   # mode_name -> HSlider
var _gnm352_val_lbls := {}  # mode_name -> Label
var _roll_type_opt: OptionButton
var _roll_seed_spin: SpinBox
var _morph_sliders := {}   # key -> HSlider
var _morph_val_lbls := {}  # key -> Label
var _slot_options := {}    # slot_name -> OptionButton
var _skin_pick: ColorPickerButton
var _hair_pick: ColorPickerButton
var _prim_pick: ColorPickerButton
var _sec_pick: ColorPickerButton
var _scar_slider: HSlider
var _override_lod0_edit: LineEdit
var _override_lod2_edit: LineEdit
var _anim_opt: OptionButton
var _stats_lbl: Label
var _status_lbl: Label
var _syncing_ui := false

# 3D Turntable SubViewport nodes (skipped in headless mode)
var _viewport_ctrl: SubViewportContainer = null
var _sub_vp: SubViewport = null
var _turntable: Node3D = null
var _rig_skel: Skeleton3D = null
var _rig_body: MeshInstance3D = null
var _rig_soft: Node3D = null
var _rig_sockets := {}
var _rig_ap: AnimationPlayer = null
var _rig_cam: Camera3D = null
var _rig_mod_handles := {}
var _orbit_dragging := false
var _pan_dragging := false
var _auto_spin := false
var _anim_paused := false
var _orbit_yaw := 0.25
var _orbit_pitch := -0.10
var _focus_offset := Vector2(0.0, 1.05) # (x_pan, y_height)
var _cam_dist := 3.1
var _spin_btn: Button = null
var _play_btn: Button = null


func _ready() -> void:
	UnitData.ensure_overlays()
	OutfitRegistry.ensure_loaded()
	CharacterRegistry.ensure_loaded()
	AnimationRegistry.ensure_loaded()
	_build_ui()
	_refresh_preset_list()
	var gs := get_node_or_null("/root/GameSetup")
	var init_pid := int(gs.creator_initial_preset_id) if (gs != null and "creator_initial_preset_id" in gs) else -1
	if gs != null and "creator_initial_preset_id" in gs:
		gs.creator_initial_preset_id = -1
	if init_pid == -2:
		_on_new_custom()
	elif init_pid >= 0 and _preset_ids.has(init_pid):
		_refresh_preset_list(init_pid)
		_load_preset_into_editor(init_pid)
	elif not _preset_ids.is_empty():
		_load_preset_into_editor(_preset_ids[0])
	else:
		_on_new_custom()


func _process(delta: float) -> void:
	if _auto_spin and not _orbit_dragging and _turntable != null:
		_orbit_yaw = wrapf(_orbit_yaw + delta * 0.55, -PI, PI)
		_update_preview_camera()


func _unhandled_input(event: InputEvent) -> void:
	var k := event as InputEventKey
	if k != null and k.pressed and not k.echo and k.keycode == KEY_ESCAPE:
		_on_back()


func _is_headless() -> bool:
	var dn := DisplayServer.get_name().to_lower()
	return dn.contains("headless") or dn == ""


# ---------------------------------------------------------------------------
# UI Construction
# ---------------------------------------------------------------------------

func _build_ui() -> void:
	var bg := ColorRect.new()
	bg.color = Color(0.05, 0.07, 0.11)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)

	var margin := MarginContainer.new()
	margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 12)
	margin.add_theme_constant_override("margin_right", 12)
	margin.add_theme_constant_override("margin_top", 10)
	margin.add_theme_constant_override("margin_bottom", 10)
	add_child(margin)

	var root := VBoxContainer.new()
	root.add_theme_constant_override("separation", 10)
	margin.add_child(root)

	# --- Top Bar ---
	var top := HBoxContainer.new()
	top.add_theme_constant_override("separation", 10)
	root.add_child(top)

	var back_btn := Button.new()
	back_btn.name = "BackButton"
	var gs_ret := get_node_or_null("/root/GameSetup")
	var ret_path := str(gs_ret.creator_return_scene) if (gs_ret != null and "creator_return_scene" in gs_ret) else "res://menu/main_menu.tscn"
	back_btn.text = Loc.t("creator_back_launcher") if ret_path.contains("launcher") else Loc.t("creator_back")
	back_btn.pressed.connect(_on_back)
	top.add_child(back_btn)

	var title := Label.new()
	title.text = "Character Creator"
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	title.clip_text = true
	title.add_theme_font_size_override("font_size", 17)
	top.add_child(title)

	var b_lbl := Label.new()
	b_lbl.text = "Backend:"
	b_lbl.add_theme_font_size_override("font_size", 12)
	b_lbl.add_theme_color_override("font_color", Color(0.76, 0.86, 0.98))
	top.add_child(b_lbl)

	_backend_opt = OptionButton.new()
	_backend_opt.name = "MorphBackendOption"
	_backend_opt.add_item("Fast Curated (35)", 0)
	_backend_opt.set_item_metadata(0, "fast_curated")
	_backend_opt.add_item("Full GNM (352 Godot LBS)", 1)
	_backend_opt.set_item_metadata(1, "full_gnm_godot")
	_backend_opt.tooltip_text = "Switch between GPU curated 35 morphs and Pure-Godot Full GNM v4 (all 352 modes + 64-joint rest + LBS)."
	_backend_opt.item_selected.connect(_on_backend_changed)
	top.add_child(_backend_opt)

	var save_btn := Button.new()
	save_btn.name = "SavePresetButton"
	save_btn.text = "Save Preset"
	save_btn.custom_minimum_size = Vector2(92, 30)
	save_btn.pressed.connect(_on_save_preset)
	top.add_child(save_btn)

	var deploy_btn := Button.new()
	deploy_btn.name = "DeployCommanderButton"
	deploy_btn.text = "Set Commander"
	deploy_btn.custom_minimum_size = Vector2(110, 30)
	deploy_btn.pressed.connect(_on_set_as_commander)
	top.add_child(deploy_btn)

	# --- Main 3-Column Body (responsive stretch ratios so preview never pushes menus off-screen!) ---
	var cols := HBoxContainer.new()
	cols.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	cols.size_flags_vertical = Control.SIZE_EXPAND_FILL
	cols.add_theme_constant_override("separation", 10)
	root.add_child(cols)

	cols.add_child(_build_left_preset_column())
	cols.add_child(_build_center_preview_column())
	cols.add_child(_build_right_editor_column())

	# --- Status Footer ---
	_status_lbl = Label.new()
	_status_lbl.name = "CreatorStatusLabel"
	_status_lbl.add_theme_font_size_override("font_size", 13)
	_status_lbl.add_theme_color_override("font_color", Color(0.68, 0.92, 0.74))
	root.add_child(_status_lbl)


func _build_left_preset_column() -> PanelContainer:
	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(165, 0)
	panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	panel.size_flags_stretch_ratio = 0.80
	panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	panel.clip_contents = true
	var vb := VBoxContainer.new()
	vb.add_theme_constant_override("separation", 6)
	panel.add_child(vb)

	var hdr := Label.new()
	hdr.text = Loc.t("creator_presets_hdr")
	hdr.clip_text = true
	hdr.add_theme_font_size_override("font_size", 14)
	vb.add_child(hdr)

	_preset_list = ItemList.new()
	_preset_list.name = "PresetList"
	_preset_list.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_preset_list.item_selected.connect(_on_preset_selected)
	vb.add_child(_preset_list)

	var btn_row := HBoxContainer.new()
	btn_row.add_theme_constant_override("separation", 4)
	vb.add_child(btn_row)

	var new_btn := Button.new()
	new_btn.name = "NewPresetButton"
	new_btn.text = "+ New"
	new_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	new_btn.pressed.connect(_on_new_custom)
	btn_row.add_child(new_btn)

	var dup_btn := Button.new()
	dup_btn.name = "DuplicatePresetButton"
	dup_btn.text = "Copy"
	dup_btn.tooltip_text = "Duplicate via Copy-on-Write"
	dup_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	dup_btn.pressed.connect(_on_duplicate_cow)
	btn_row.add_child(dup_btn)

	var del_btn := Button.new()
	del_btn.name = "DeletePresetButton"
	del_btn.text = "Del"
	del_btn.tooltip_text = "Delete Custom Character"
	del_btn.pressed.connect(_on_delete_custom)
	btn_row.add_child(del_btn)

	# --- Procedural Soldier Pool Tester ---
	var sep := HSeparator.new()
	vb.add_child(sep)

	var roll_hdr := Label.new()
	roll_hdr.text = Loc.t("creator_test_profile")
	roll_hdr.clip_text = true
	roll_hdr.add_theme_font_size_override("font_size", 13)
	vb.add_child(roll_hdr)

	_roll_type_opt = OptionButton.new()
	_roll_type_opt.name = "RollUnitTypeOption"
	for tid in UnitData.TYPES.keys():
		if str(tid) != "building":
			_roll_type_opt.add_item(str(UnitData.get_data(str(tid)).get("display", tid)))
			_roll_type_opt.set_item_metadata(_roll_type_opt.item_count - 1, str(tid))
	vb.add_child(_roll_type_opt)

	var seed_row := HBoxContainer.new()
	seed_row.add_theme_constant_override("separation", 6)
	vb.add_child(seed_row)

	var seed_lbl := Label.new()
	seed_lbl.text = "DNA Seed:"
	seed_row.add_child(seed_lbl)

	_roll_seed_spin = SpinBox.new()
	_roll_seed_spin.name = "RollSeedSpin"
	_roll_seed_spin.min_value = 1
	_roll_seed_spin.max_value = 9999999
	_roll_seed_spin.value = 1042
	_roll_seed_spin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	seed_row.add_child(_roll_seed_spin)

	var roll_btn := Button.new()
	roll_btn.name = "RollSoldierButton"
	roll_btn.text = "Roll Procedural Soldier"
	roll_btn.pressed.connect(_on_roll_procedural)
	vb.add_child(roll_btn)

	return panel


func _build_center_preview_column() -> VBoxContainer:
	var vb := VBoxContainer.new()
	vb.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vb.size_flags_stretch_ratio = 1.45
	vb.size_flags_vertical = Control.SIZE_EXPAND_FILL
	vb.custom_minimum_size = Vector2(180, 180)
	vb.add_theme_constant_override("separation", 6)

	var preview_panel := PanelContainer.new()
	preview_panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	preview_panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	preview_panel.custom_minimum_size = Vector2(160, 160)
	preview_panel.clip_contents = true
	vb.add_child(preview_panel)

	if not _is_headless():
		_viewport_ctrl = SubViewportContainer.new()
		_viewport_ctrl.name = "PreviewViewportContainer"
		_viewport_ctrl.stretch = true
		_viewport_ctrl.clip_contents = true
		_viewport_ctrl.custom_minimum_size = Vector2(120, 120)
		_viewport_ctrl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		_viewport_ctrl.size_flags_vertical = Control.SIZE_EXPAND_FILL
		_viewport_ctrl.gui_input.connect(_on_preview_gui_input)
		preview_panel.add_child(_viewport_ctrl)

		_sub_vp = SubViewport.new()
		_sub_vp.own_world_3d = true
		_sub_vp.transparent_bg = false
		_sub_vp.size = Vector2i(384, 384)
		_sub_vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		_viewport_ctrl.add_child(_sub_vp)

		var env := WorldEnvironment.new()
		var e_res := Environment.new()
		e_res.background_mode = Environment.BG_COLOR
		e_res.background_color = Color(0.09, 0.12, 0.17)
		e_res.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
		e_res.ambient_light_color = Color(0.55, 0.60, 0.68)
		e_res.ambient_light_energy = 0.85
		env.environment = e_res
		_sub_vp.add_child(env)

		var light := DirectionalLight3D.new()
		light.rotation_degrees = Vector3(-42.0, 32.0, 0.0)
		light.light_energy = 1.4
		_sub_vp.add_child(light)

		_rig_cam = Camera3D.new()
		_rig_cam.near = 0.03
		_rig_cam.far = 40.0
		_sub_vp.add_child(_rig_cam)

		_turntable = Node3D.new()
		_turntable.name = "Turntable"
		_sub_vp.add_child(_turntable)

		_rig_skel = GNMPlaceholderFactory.create_skeleton()
		_turntable.add_child(_rig_skel)
		_rig_body = MeshInstance3D.new()
		_rig_body.name = "BodyMesh"
		_rig_skel.add_child(_rig_body)
		_rig_soft = Node3D.new()
		_rig_soft.name = "SoftOutfits"
		_rig_skel.add_child(_rig_soft)
		_rig_ap = AnimationPlayer.new()
		_rig_ap.name = "AnimPlayer"
		_turntable.add_child(_rig_ap)
		_rig_ap.add_animation_library(&"", GNMPlaceholderFactory.get_animation_library())
		_rig_mod_handles = SkeletonModifierAdapter.install_lod0_stack(_rig_skel, _turntable)
		_update_preview_camera()
	else:
		var hl := Label.new()
		hl.text = "[3D Preview Disabled in Headless Mode]"
		hl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		hl.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		preview_panel.add_child(hl)

	# Viewport Camera Toolbar (wraps cleanly on narrow windows via HFlowContainer!)
	var cam_row := HFlowContainer.new()
	cam_row.add_theme_constant_override("h_separation", 4)
	cam_row.add_theme_constant_override("v_separation", 4)
	vb.add_child(cam_row)

	var full_btn := Button.new()
	full_btn.name = "ViewFullBodyButton"
	full_btn.text = "Full Body"
	full_btn.pressed.connect(func(): _set_camera_preset(3.1, 1.02, -0.08))
	cam_row.add_child(full_btn)

	var face_btn := Button.new()
	face_btn.name = "ViewFaceButton"
	face_btn.text = "Face Zoom"
	face_btn.pressed.connect(func():
		var hs := float(_working_preset.get("height_scale", 1.0))
		_focus_offset.x = 0.0
		_set_camera_preset(0.55, 1.56 * hs, -0.02))
	cam_row.add_child(face_btn)

	var apose_btn := Button.new()
	apose_btn.name = "ViewAPoseButton"
	apose_btn.text = "A-Pose"
	apose_btn.pressed.connect(func(): _select_anim_by_key("a_pose"))
	cam_row.add_child(apose_btn)

	var tpose_btn := Button.new()
	tpose_btn.name = "ViewTPoseButton"
	tpose_btn.text = "T-Pose"
	tpose_btn.pressed.connect(func(): _select_anim_by_key("t_pose"))
	cam_row.add_child(tpose_btn)

	var rst_btn := Button.new()
	rst_btn.name = "ViewResetButton"
	rst_btn.text = "↺ Reset"
	rst_btn.pressed.connect(func():
		_orbit_yaw = 0.25
		_focus_offset.x = 0.0
		_set_camera_preset(3.1, 1.05, -0.10))
	cam_row.add_child(rst_btn)

	_spin_btn = Button.new()
	_spin_btn.name = "AutoSpinButton"
	_spin_btn.text = "⟳ Spin"
	_spin_btn.toggle_mode = true
	_spin_btn.toggled.connect(func(on: bool): _auto_spin = on)
	cam_row.add_child(_spin_btn)

	_play_btn = Button.new()
	_play_btn.name = "ToggleAnimPlayButton"
	_play_btn.text = "⏸ Pause"
	_play_btn.pressed.connect(_on_toggle_anim_play)
	cam_row.add_child(_play_btn)

	var hint_lbl := Label.new()
	hint_lbl.text = "LMB: Orbit (Yaw/Pitch)  •  RMB/MMB: Pan  •  Wheel: Zoom"
	hint_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	hint_lbl.clip_text = true
	hint_lbl.add_theme_font_size_override("font_size", 11)
	hint_lbl.add_theme_color_override("font_color", Color(0.65, 0.74, 0.85))
	vb.add_child(hint_lbl)

	var ctrl_row := HBoxContainer.new()
	ctrl_row.add_theme_constant_override("separation", 8)
	vb.add_child(ctrl_row)

	var anim_lbl := Label.new()
	anim_lbl.text = "Animation:"
	ctrl_row.add_child(anim_lbl)

	_anim_opt = OptionButton.new()
	_anim_opt.name = "AnimPreviewOption"
	_anim_opt.add_item("A-Pose (Reference)")
	_anim_opt.set_item_metadata(_anim_opt.item_count - 1, "a_pose")
	_anim_opt.add_item("T-Pose (Reference)")
	_anim_opt.set_item_metadata(_anim_opt.item_count - 1, "t_pose")
	for st_name in AnimationRegistry.STATE_KEYS:
		_anim_opt.add_item(st_name.replace("_", " ").capitalize())
		_anim_opt.set_item_metadata(_anim_opt.item_count - 1, st_name)
	_anim_opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_anim_opt.selected = 2 # default to Idle
	_anim_opt.item_selected.connect(_on_anim_changed)
	ctrl_row.add_child(_anim_opt)

	_stats_lbl = Label.new()
	_stats_lbl.name = "PreviewStatsLabel"
	_stats_lbl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_stats_lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_stats_lbl.clip_text = true
	_stats_lbl.add_theme_font_size_override("font_size", 11)
	_stats_lbl.add_theme_color_override("font_color", Color(0.80, 0.88, 0.98))
	vb.add_child(_stats_lbl)

	return vb


func _make_editor_tab(tabs: TabContainer, tab_name: String) -> VBoxContainer:
	var scroll := ScrollContainer.new()
	scroll.name = tab_name
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	tabs.add_child(scroll)

	var margin := MarginContainer.new()
	margin.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	margin.add_theme_constant_override("margin_left", 6)
	margin.add_theme_constant_override("margin_right", 6)
	margin.add_theme_constant_override("margin_top", 6)
	margin.add_theme_constant_override("margin_bottom", 6)
	scroll.add_child(margin)

	var vb := VBoxContainer.new()
	vb.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	vb.add_theme_constant_override("separation", 6)
	margin.add_child(vb)
	return vb


func _add_morph_slider_row(parent: VBoxContainer, mk: String) -> void:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 6)
	parent.add_child(row)
	var ml := Label.new()
	ml.text = mk.replace("_", " ").capitalize()
	ml.custom_minimum_size = Vector2(120, 0)
	ml.clip_text = true
	ml.add_theme_font_size_override("font_size", 12)
	row.add_child(ml)
	var sl := HSlider.new()
	sl.name = "Morph_%s" % mk
	sl.min_value = 0.0; sl.max_value = 1.0; sl.step = 0.01; sl.value = 0.5
	sl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	var key_copy := mk
	sl.value_changed.connect(func(v): _on_morph_changed(key_copy, float(v)))
	row.add_child(sl)
	var vl := Label.new()
	vl.text = "0.50"
	vl.custom_minimum_size = Vector2(34, 0)
	vl.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	vl.add_theme_font_size_override("font_size", 11)
	vl.add_theme_color_override("font_color", Color(0.74, 0.84, 0.96))
	row.add_child(vl)
	_morph_sliders[mk] = sl
	_morph_val_lbls[mk] = vl


func _add_section_header(parent: VBoxContainer, text: String) -> void:
	var hdr := Label.new()
	hdr.text = text
	hdr.add_theme_font_size_override("font_size", 13)
	hdr.add_theme_color_override("font_color", Color(0.72, 0.86, 1.0))
	parent.add_child(hdr)
	var sep := HSeparator.new()
	parent.add_child(sep)


func _reset_morph_keys(keys: Array) -> void:
	var gw: Dictionary = _working_preset.get("gnm_weights", {})
	_syncing_ui = true
	for mk_v in keys:
		var mk := str(mk_v)
		gw[mk] = 0.5
		if _morph_sliders.has(mk):
			(_morph_sliders[mk] as HSlider).value = 0.5
		if _morph_val_lbls.has(mk):
			(_morph_val_lbls[mk] as Label).text = "0.50"
		if mk == "height":
			_working_preset["height_scale"] = 1.02
		elif mk == "build":
			_working_preset["build_scale"] = 1.02
	_working_preset["gnm_weights"] = gw
	_syncing_ui = false
	_rebuild_preview()


func _build_right_editor_column() -> TabContainer:
	var tabs := TabContainer.new()
	_editor_tabs = tabs
	tabs.name = "EditorTabs"
	tabs.custom_minimum_size = Vector2(270, 0)
	tabs.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	tabs.size_flags_stretch_ratio = 1.18
	tabs.size_flags_vertical = Control.SIZE_EXPAND_FILL
	tabs.clip_contents = true

	# --- Tab 1: General (Identity, Colors, Height/Build) ---
	var bvb := _make_editor_tab(tabs, "General")

	var nm_row := HBoxContainer.new()
	bvb.add_child(nm_row)
	var nm_lbl := Label.new(); nm_lbl.text = "Name:"; nm_lbl.custom_minimum_size = Vector2(88, 0)
	nm_row.add_child(nm_lbl)
	_name_edit = LineEdit.new()
	_name_edit.name = "PresetNameEdit"
	_name_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_name_edit.text_changed.connect(func(t):
		if not _syncing_ui:
			_working_preset["display_name"] = t)
	nm_row.add_child(_name_edit)

	var ut_row := HBoxContainer.new()
	bvb.add_child(ut_row)
	var ut_lbl := Label.new(); ut_lbl.text = "Archetype:"; ut_lbl.custom_minimum_size = Vector2(88, 0)
	ut_row.add_child(ut_lbl)
	_unit_type_opt = OptionButton.new()
	_unit_type_opt.name = "UnitTypeOption"
	_unit_type_opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for tid in UnitData.TYPES.keys():
		if str(tid) != "building":
			_unit_type_opt.add_item(str(UnitData.get_data(str(tid)).get("display", tid)))
			_unit_type_opt.set_item_metadata(_unit_type_opt.item_count - 1, str(tid))
	_unit_type_opt.item_selected.connect(func(idx):
		if not _syncing_ui:
			_working_preset["unit_type"] = str(_unit_type_opt.get_item_metadata(idx)))
	ut_row.add_child(_unit_type_opt)

	var gen_row := HBoxContainer.new()
	bvb.add_child(gen_row)
	var gen_lbl := Label.new(); gen_lbl.text = "Gender:"; gen_lbl.custom_minimum_size = Vector2(88, 0)
	gen_row.add_child(gen_lbl)
	_gender_opt = OptionButton.new()
	_gender_opt.name = "GenderOption"
	_gender_opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_gender_opt.add_item("Masculine", 0); _gender_opt.set_item_metadata(0, "male")
	_gender_opt.add_item("Androgynous", 1); _gender_opt.set_item_metadata(1, "neutral")
	_gender_opt.add_item("Feminine", 2); _gender_opt.set_item_metadata(2, "female")
	_gender_opt.item_selected.connect(func(idx):
		if not _syncing_ui:
			_working_preset["gender"] = str(_gender_opt.get_item_metadata(idx))
			_rebuild_preview())
	gen_row.add_child(_gender_opt)

	# Color pickers
	var col_grid := GridContainer.new()
	col_grid.columns = 4
	col_grid.add_theme_constant_override("h_separation", 8)
	bvb.add_child(col_grid)
	_skin_pick = _add_color_picker(col_grid, "Skin", "skin_tint")
	_hair_pick = _add_color_picker(col_grid, "Hair", "hair_tint")
	_prim_pick = _add_color_picker(col_grid, "Primary", "faction_primary")
	_sec_pick = _add_color_picker(col_grid, "Trim", "faction_secondary")

	# Scar slider
	var sc_row := HBoxContainer.new()
	bvb.add_child(sc_row)
	var sc_lbl := Label.new(); sc_lbl.text = "Scars"; sc_lbl.custom_minimum_size = Vector2(120, 0)
	sc_lbl.add_theme_font_size_override("font_size", 12)
	sc_row.add_child(sc_lbl)
	_scar_slider = HSlider.new()
	_scar_slider.min_value = 0.0; _scar_slider.max_value = 1.0; _scar_slider.step = 0.02
	_scar_slider.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_scar_slider.value_changed.connect(func(v):
		if not _syncing_ui:
			_working_preset["scar_intensity"] = float(v)
			_rebuild_preview())
	sc_row.add_child(_scar_slider)

	_add_section_header(bvb, "Overall Scale")
	for mk in CharacterDNA.MORPH_TABS["General"]:
		_add_morph_slider_row(bvb, str(mk))

	var rst_all_btn := Button.new()
	rst_all_btn.name = "ResetAllMorphsButton"
	rst_all_btn.text = "Reset All Morphs to Neutral (0.50)"
	rst_all_btn.pressed.connect(func(): _reset_morph_keys(CharacterDNA.MORPH_KEYS))
	bvb.add_child(rst_all_btn)

	# --- Tab 2: Face (19 Semantic Facial Sculpt Sliders) ---
	var fvb := _make_editor_tab(tabs, "Face")
	var face_bar := HBoxContainer.new()
	face_bar.add_theme_constant_override("separation", 6)
	fvb.add_child(face_bar)
	var fz_btn := Button.new()
	fz_btn.text = "Zoom to Face"
	fz_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	fz_btn.pressed.connect(func():
		var hs := float(_working_preset.get("height_scale", 1.0))
		_focus_offset.x = 0.0
		_set_camera_preset(0.55, 1.56 * hs, -0.02))
	face_bar.add_child(fz_btn)
	var fr_btn := Button.new()
	fr_btn.text = "Reset Face"
	fr_btn.pressed.connect(func(): _reset_morph_keys(CharacterDNA.MORPH_TABS["Face"]))
	face_bar.add_child(fr_btn)

	for grp in FACE_SUBGROUPS:
		_add_section_header(fvb, str(grp["title"]))
		for mk in grp["keys"]:
			_add_morph_slider_row(fvb, str(mk))

	# --- Tab 3: Torso (6 Torso Sliders) ---
	var tvb := _make_editor_tab(tabs, "Torso")
	_add_section_header(tvb, "Torso & Upper Frame")
	for mk in CharacterDNA.MORPH_TABS["Torso"]:
		_add_morph_slider_row(tvb, str(mk))
	var tr_btn := Button.new()
	tr_btn.text = "Reset Torso"
	tr_btn.pressed.connect(func(): _reset_morph_keys(CharacterDNA.MORPH_TABS["Torso"]))
	tvb.add_child(tr_btn)

	# --- Tab 4: Arms (4 Arm Sliders) ---
	var avb := _make_editor_tab(tabs, "Arms")
	_add_section_header(avb, "Arms & Hands")
	for mk in CharacterDNA.MORPH_TABS["Arms"]:
		_add_morph_slider_row(avb, str(mk))
	var ar_btn := Button.new()
	ar_btn.text = "Reset Arms"
	ar_btn.pressed.connect(func(): _reset_morph_keys(CharacterDNA.MORPH_TABS["Arms"]))
	avb.add_child(ar_btn)

	# --- Tab 5: Legs (4 Leg Sliders) ---
	var lvb := _make_editor_tab(tabs, "Legs")
	_add_section_header(lvb, "Legs & Feet")
	for mk in CharacterDNA.MORPH_TABS["Legs"]:
		_add_morph_slider_row(lvb, str(mk))
	var lr_btn := Button.new()
	lr_btn.text = "Reset Legs"
	lr_btn.pressed.connect(func(): _reset_morph_keys(CharacterDNA.MORPH_TABS["Legs"]))
	lvb.add_child(lr_btn)

	# --- Tab 6: Modular Outfits (8 Slots) ---
	var ovb := _make_editor_tab(tabs, "Outfits")

	for sname in OutfitRegistry.SLOTS:
		var row := HBoxContainer.new()
		ovb.add_child(row)
		var lbl := Label.new()
		lbl.text = sname.replace("_", " ").capitalize()
		lbl.custom_minimum_size = Vector2(110, 0)
		row.add_child(lbl)
		var opt := OptionButton.new()
		opt.name = "Slot_%s" % sname
		opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		opt.add_item("(None)")
		opt.set_item_metadata(0, "")
		for oid in OutfitRegistry.outfits_for_slot(sname):
			var def := OutfitRegistry.get_outfit(oid)
			var arm := int(roundf(float(def.get("armor_value", 0.0))))
			var label := str(def.get("display", oid)) + (" (+%d arm)" % arm if arm > 0 else "")
			opt.add_item(label)
			opt.set_item_metadata(opt.item_count - 1, oid)
		var slot_copy := sname
		opt.item_selected.connect(func(idx): _on_slot_changed(slot_copy, str(opt.get_item_metadata(idx))))
		row.add_child(opt)
		_slot_options[sname] = opt

	# --- Tab 7: Full GNM 352 (Pure-Godot Parametric Morphs & LBS) ---
	var g352_vb := _make_editor_tab(tabs, "GNM 352")
	GNMFullBackend.ensure_loaded()
	_gnm352_info_lbl = Label.new()
	_gnm352_info_lbl.name = "GNM352InfoLabel"
	_gnm352_info_lbl.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_gnm352_info_lbl.add_theme_font_size_override("font_size", 11)
	_gnm352_info_lbl.add_theme_color_override("font_color", Color(0.75, 0.90, 1.0))
	if GNMFullBackend.is_available():
		_gnm352_info_lbl.text = "Pure-Godot Full GNM v4 (%d modes + 64-joint rest + LBS). Adjusting any slider activates Full GNM mode." % GNMFullBackend.get_mode_count()
	else:
		_gnm352_info_lbl.text = "Full GNM basis pack (res://assets/gnm/gnm_full_basis.bin) not found."
	g352_vb.add_child(_gnm352_info_lbl)

	var cat_row := HBoxContainer.new()
	cat_row.add_theme_constant_override("separation", 6)
	g352_vb.add_child(cat_row)

	_gnm352_cat_opt = OptionButton.new()
	_gnm352_cat_opt.name = "GNM352CategoryOption"
	_gnm352_cat_opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for cat in GNMFullBackend.CATEGORY_ORDER:
		var cnt: int = GNMFullBackend.get_modes_for_category(cat).size()
		_gnm352_cat_opt.add_item("%s (%d)" % [cat, cnt])
		_gnm352_cat_opt.set_item_metadata(_gnm352_cat_opt.item_count - 1, cat)
	_gnm352_cat_opt.add_item("All (%d)" % GNMFullBackend.get_mode_count())
	_gnm352_cat_opt.set_item_metadata(_gnm352_cat_opt.item_count - 1, "ALL")
	_gnm352_cat_opt.item_selected.connect(func(_i): _rebuild_gnm352_slider_list())
	cat_row.add_child(_gnm352_cat_opt)

	_gnm352_active_only = CheckButton.new()
	_gnm352_active_only.name = "GNM352ActiveOnlyToggle"
	_gnm352_active_only.text = "Active"
	_gnm352_active_only.tooltip_text = "Show only non-zero 352 modes"
	_gnm352_active_only.toggled.connect(func(_on): _rebuild_gnm352_slider_list())
	cat_row.add_child(_gnm352_active_only)

	var search_row := HBoxContainer.new()
	search_row.add_theme_constant_override("separation", 6)
	g352_vb.add_child(search_row)

	_gnm352_search_edit = LineEdit.new()
	_gnm352_search_edit.name = "GNM352SearchEdit"
	_gnm352_search_edit.placeholder_text = "Filter name or anatomy (e.g. nose, jaw, chest, arm)..."
	_gnm352_search_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_gnm352_search_edit.text_changed.connect(func(_t): _rebuild_gnm352_slider_list())
	search_row.add_child(_gnm352_search_edit)

	var sym_row := HBoxContainer.new()
	sym_row.add_theme_constant_override("separation", 6)
	g352_vb.add_child(sym_row)

	_gnm352_symmetry_toggle = CheckButton.new()
	_gnm352_symmetry_toggle.name = "GNM352SymmetryToggle"
	_gnm352_symmetry_toggle.text = "L↔R Symmetry"
	_gnm352_symmetry_toggle.button_pressed = true
	_gnm352_symmetry_toggle.tooltip_text = "When enabled, newly changed sliders with a Left/Right counterpart automatically mirror to both sides."
	sym_row.add_child(_gnm352_symmetry_toggle)

	var rst_cat_btn := Button.new()
	rst_cat_btn.name = "GNM352ResetCategoryButton"
	rst_cat_btn.text = "Reset Cat"
	rst_cat_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	rst_cat_btn.pressed.connect(_on_reset_gnm352_category)
	sym_row.add_child(rst_cat_btn)

	var zero_all_btn := Button.new()
	zero_all_btn.name = "GNM352ZeroAllButton"
	zero_all_btn.text = "Zero 352"
	zero_all_btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	zero_all_btn.pressed.connect(_on_zero_all_gnm352)
	sym_row.add_child(zero_all_btn)

	_gnm352_list_vb = VBoxContainer.new()
	_gnm352_list_vb.name = "GNM352SliderList"
	_gnm352_list_vb.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_gnm352_list_vb.add_theme_constant_override("separation", 4)
	g352_vb.add_child(_gnm352_list_vb)
	_rebuild_gnm352_slider_list()

	# --- Tab 8: Bespoke Mesh Overrides ---
	var adv_vb := _make_editor_tab(tabs, "Overrides")

	var hint := Label.new()
	hint.text = "Optional bespoke sculpted meshes skinned to the 64-joint GNM skeleton (leave blank for parametric GNM morphs):"
	hint.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	adv_vb.add_child(hint)

	var l0_lbl := Label.new(); l0_lbl.text = "LOD 0/1 Custom Mesh Override (.glb / .tscn):"
	adv_vb.add_child(l0_lbl)
	_override_lod0_edit = LineEdit.new()
	_override_lod0_edit.placeholder_text = "res://assets/characters/custom_hero_lod0.glb"
	_override_lod0_edit.text_changed.connect(func(t):
		if not _syncing_ui:
			_working_preset["custom_mesh_override"] = t.strip_edges()
			_rebuild_preview())
	adv_vb.add_child(_override_lod0_edit)

	var l2_lbl := Label.new(); l2_lbl.text = "LOD 2 Custom Mesh Override (.glb / .res):"
	adv_vb.add_child(l2_lbl)
	_override_lod2_edit = LineEdit.new()
	_override_lod2_edit.placeholder_text = "res://assets/characters/custom_hero_lod2.glb"
	_override_lod2_edit.text_changed.connect(func(t):
		if not _syncing_ui:
			_working_preset["lod2_mesh_override"] = t.strip_edges())
	adv_vb.add_child(_override_lod2_edit)

	return tabs


func _add_color_picker(grid: GridContainer, label: String, field: String) -> ColorPickerButton:
	var lbl := Label.new()
	lbl.text = label
	grid.add_child(lbl)
	var cp := ColorPickerButton.new()
	cp.custom_minimum_size = Vector2(46, 26)
	cp.color_changed.connect(func(c: Color):
		if not _syncing_ui:
			_working_preset[field] = "#" + c.to_html(false)
			_rebuild_preview())
	grid.add_child(cp)
	return cp


# ---------------------------------------------------------------------------
# Preset List, Editing, Copy-on-Write & Preview Baking
# ---------------------------------------------------------------------------

func _refresh_preset_list(select_pid: int = -1) -> void:
	_preset_list.clear()
	_preset_ids.clear()
	var sel_idx := 0
	for p in CharacterRegistry.list_presets(true):
		var pid := int(p["preset_id"])
		var disp := Loc.t(str(p.get("display_name", p.get("key", ""))))
		var tag := " [Custom]" if bool(p.get("is_custom", false)) else ""
		_preset_list.add_item("%s%s" % [disp, tag])
		_preset_ids.append(pid)
		if pid == select_pid:
			sel_idx = _preset_ids.size() - 1
	if not _preset_ids.is_empty():
		_preset_list.select(sel_idx)


func _on_preset_selected(idx: int) -> void:
	if idx >= 0 and idx < _preset_ids.size():
		_load_preset_into_editor(_preset_ids[idx])


func _load_preset_into_editor(pid: int) -> void:
	var p := CharacterRegistry.get_by_id(pid)
	if p.is_empty():
		return
	_working_preset = p.duplicate(true)
	_sync_ui_from_working()
	_rebuild_preview()


func _sync_ui_from_working() -> void:
	_syncing_ui = true
	_name_edit.text = Loc.t(str(_working_preset.get("display_name", "")))
	var ut := str(_working_preset.get("unit_type", "sword"))
	for i in _unit_type_opt.item_count:
		if str(_unit_type_opt.get_item_metadata(i)) == ut:
			_unit_type_opt.selected = i
			break

	if _gender_opt != null:
		var g := str(_working_preset.get("gender", "neutral")).to_lower()
		var g_sel := 1
		for i in _gender_opt.item_count:
			if str(_gender_opt.get_item_metadata(i)) == g:
				g_sel = i
				break
		_gender_opt.selected = g_sel

	_skin_pick.color = CharacterDNA.parse_hex_color(str(_working_preset.get("skin_tint", "#D2A684")), Color(0.82, 0.65, 0.52))
	_hair_pick.color = CharacterDNA.parse_hex_color(str(_working_preset.get("hair_tint", "#1C1A18")), Color(0.11, 0.10, 0.09))
	_prim_pick.color = CharacterDNA.parse_hex_color(str(_working_preset.get("faction_primary", "#2B5E9E")), Color(0.18, 0.37, 0.62))
	_sec_pick.color = CharacterDNA.parse_hex_color(str(_working_preset.get("faction_secondary", "#D4AF37")), Color(0.83, 0.69, 0.22))
	_scar_slider.value = float(_working_preset.get("scar_intensity", 0.0))

	var gw: Dictionary = _working_preset.get("gnm_weights", {}) as Dictionary
	for mk in _morph_sliders.keys():
		var v := float(gw.get(mk, 0.5))
		(_morph_sliders[mk] as HSlider).value = v
		if _morph_val_lbls.has(mk):
			(_morph_val_lbls[mk] as Label).text = "%.2f" % v

	var slots: Dictionary = _working_preset.get("outfit_slots", {}) as Dictionary
	for sname in _slot_options.keys():
		var opt := _slot_options[sname] as OptionButton
		var want := str(slots.get(sname, ""))
		var found := 0
		for i in opt.item_count:
			if str(opt.get_item_metadata(i)) == want:
				found = i
				break
		opt.selected = found

	_override_lod0_edit.text = str(_working_preset.get("custom_mesh_override", ""))
	_override_lod2_edit.text = str(_working_preset.get("lod2_mesh_override", ""))
	if _backend_opt != null:
		var pb := str(_working_preset.get("morph_backend", "")).strip_edges().to_lower()
		var fw: Dictionary = _working_preset.get("gnm_full_weights", {}) if _working_preset.get("gnm_full_weights") is Dictionary else {}
		var eff := pb
		if eff.is_empty():
			eff = "full_gnm_godot" if (not fw.is_empty() or Settings.gets("character.morph_backend", "fast_curated") == "full_gnm_godot") else "fast_curated"
		_backend_opt.selected = 1 if eff == "full_gnm_godot" else 0
	_syncing_ui = false
	_rebuild_gnm352_slider_list()


func _on_backend_changed(idx: int) -> void:
	if _syncing_ui or _backend_opt == null:
		return
	var bk := str(_backend_opt.get_item_metadata(idx))
	_working_preset["morph_backend"] = bk
	_rebuild_preview()
	if _status_lbl != null:
		if bk == "full_gnm_godot":
			_status_lbl.text = "Switched to Full GNM v4 Backend (352 modes + 64-joint rest + Pure-Godot LBS)."
		else:
			_status_lbl.text = "Switched to Fast Curated Backend (35 semantic GPU morphs)."


func _rebuild_gnm352_slider_list() -> void:
	if _gnm352_list_vb == null:
		return
	for c in _gnm352_list_vb.get_children():
		_gnm352_list_vb.remove_child(c)
		c.queue_free()
	_gnm352_sliders.clear()
	_gnm352_val_lbls.clear()
	if not GNMFullBackend.is_available():
		return

	var cat := "Skeleton"
	if _gnm352_cat_opt != null and _gnm352_cat_opt.selected >= 0:
		cat = str(_gnm352_cat_opt.get_item_metadata(_gnm352_cat_opt.selected))
	var modes: Array = GNMFullBackend.get_all_mode_names() if cat == "ALL" else GNMFullBackend.get_modes_for_category(cat)
	var query := _gnm352_search_edit.text.strip_edges().to_lower() if _gnm352_search_edit != null else ""
	var active_only := _gnm352_active_only.button_pressed if _gnm352_active_only != null else false
	var fw: Dictionary = _working_preset.get("gnm_full_weights", {}) if _working_preset.get("gnm_full_weights") is Dictionary else {}

	var shown := 0
	for mn_v in modes:
		var mn := str(mn_v)
		var desc := GNMFullBackend.get_mode_description(mn)
		var cur := float(fw.get(mn, 0.0))
		if active_only and absf(cur) < 0.001:
			continue
		if not query.is_empty() and not mn.to_lower().contains(query) and not desc.to_lower().contains(query):
			continue
		var has_mirror := not GNMFullBackend.get_mirror_mode(mn).is_empty()

		var item_vb := VBoxContainer.new()
		item_vb.add_theme_constant_override("separation", 1)
		_gnm352_list_vb.add_child(item_vb)

		var hdr_row := HBoxContainer.new()
		hdr_row.add_theme_constant_override("separation", 4)
		item_vb.add_child(hdr_row)

		var ml := Label.new()
		ml.text = ("%s ↔" % desc) if has_mirror else desc
		ml.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		ml.clip_text = true
		ml.tooltip_text = "%s (%s)" % [desc, mn]
		ml.add_theme_font_size_override("font_size", 11)
		hdr_row.add_child(ml)

		var code_lbl := Label.new()
		code_lbl.text = mn
		code_lbl.add_theme_font_size_override("font_size", 10)
		code_lbl.add_theme_color_override("font_color", Color(0.54, 0.62, 0.74))
		hdr_row.add_child(code_lbl)

		var vl := Label.new()
		vl.text = "%+.2f" % cur
		vl.custom_minimum_size = Vector2(38, 0)
		vl.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		vl.add_theme_font_size_override("font_size", 11)
		vl.add_theme_color_override("font_color", Color(0.95, 0.86, 0.55) if absf(cur) >= 0.001 else Color(0.68, 0.78, 0.90))
		hdr_row.add_child(vl)

		var sl := HSlider.new()
		sl.name = "GNM352_%s" % mn
		sl.min_value = -3.0
		sl.max_value = 3.0
		sl.step = 0.05
		sl.value = cur
		sl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		var mn_copy := mn
		sl.value_changed.connect(func(v): _on_gnm352_changed(mn_copy, float(v)))
		item_vb.add_child(sl)

		_gnm352_sliders[mn] = sl
		_gnm352_val_lbls[mn] = vl
		shown += 1

	if shown == 0:
		var empty_lbl := Label.new()
		empty_lbl.text = "(No matching modes in this view)"
		empty_lbl.add_theme_font_size_override("font_size", 12)
		empty_lbl.add_theme_color_override("font_color", Color(0.65, 0.72, 0.82))
		_gnm352_list_vb.add_child(empty_lbl)


func _on_gnm352_changed(mode_name: String, val: float) -> void:
	if _syncing_ui:
		return
	var fw: Dictionary = _working_preset.get("gnm_full_weights", {}) if _working_preset.get("gnm_full_weights") is Dictionary else {}
	if absf(val) < 0.001:
		fw.erase(mode_name)
	else:
		fw[mode_name] = val

	# Mirror newly changed Left/Right sliders when Symmetry is active!
	var mirrored_name := ""
	if _gnm352_symmetry_toggle != null and _gnm352_symmetry_toggle.button_pressed:
		mirrored_name = GNMFullBackend.get_mirror_mode(mode_name)
		if not mirrored_name.is_empty():
			if absf(val) < 0.001:
				fw.erase(mirrored_name)
			else:
				fw[mirrored_name] = val

	_working_preset["gnm_full_weights"] = fw
	if str(_working_preset.get("morph_backend", "")) != "full_gnm_godot":
		_working_preset["morph_backend"] = "full_gnm_godot"
		if _backend_opt != null:
			_syncing_ui = true
			_backend_opt.selected = 1
			_syncing_ui = false

	if _gnm352_val_lbls.has(mode_name):
		var vl := _gnm352_val_lbls[mode_name] as Label
		vl.text = "%+.2f" % val
		vl.add_theme_color_override("font_color", Color(0.95, 0.86, 0.55) if absf(val) >= 0.001 else Color(0.68, 0.78, 0.90))
	if not mirrored_name.is_empty():
		_syncing_ui = true
		if _gnm352_sliders.has(mirrored_name):
			(_gnm352_sliders[mirrored_name] as HSlider).value = val
		if _gnm352_val_lbls.has(mirrored_name):
			var mvl := _gnm352_val_lbls[mirrored_name] as Label
			mvl.text = "%+.2f" % val
			mvl.add_theme_color_override("font_color", Color(0.95, 0.86, 0.55) if absf(val) >= 0.001 else Color(0.68, 0.78, 0.90))
		_syncing_ui = false
	_rebuild_preview()


func _on_reset_gnm352_category() -> void:
	if _gnm352_cat_opt == null:
		return
	var cat := str(_gnm352_cat_opt.get_item_metadata(_gnm352_cat_opt.selected))
	if cat == "ALL":
		_on_zero_all_gnm352()
		return
	var fw: Dictionary = _working_preset.get("gnm_full_weights", {}) if _working_preset.get("gnm_full_weights") is Dictionary else {}
	for mn_v in GNMFullBackend.get_modes_for_category(cat):
		fw.erase(str(mn_v))
	_working_preset["gnm_full_weights"] = fw
	_rebuild_gnm352_slider_list()
	_rebuild_preview()


func _on_zero_all_gnm352() -> void:
	_working_preset["gnm_full_weights"] = {}
	_rebuild_gnm352_slider_list()
	_rebuild_preview()


func _on_morph_changed(key: String, val: float) -> void:
	if _syncing_ui:
		return
	if _morph_val_lbls.has(key):
		(_morph_val_lbls[key] as Label).text = "%.2f" % val
	var gw: Dictionary = _working_preset.get("gnm_weights", {})
	gw[key] = val
	_working_preset["gnm_weights"] = gw
	if key == "height":
		_working_preset["height_scale"] = lerpf(0.84, 1.20, val)
	elif key == "build":
		_working_preset["build_scale"] = lerpf(0.80, 1.24, val)
	_rebuild_preview()


func _on_slot_changed(slot_name: String, outfit_id: String) -> void:
	if _syncing_ui:
		return
	var slots: Dictionary = _working_preset.get("outfit_slots", {})
	slots[slot_name] = outfit_id
	_working_preset["outfit_slots"] = slots
	_working_preset["packed_outfits"] = OutfitRegistry.pack_slots(slots)
	_rebuild_preview()


func _on_new_custom() -> void:
	var seed_v := int(Time.get_ticks_usec() & 0x7FFFFFFF) | 1
	var store := AppearanceStore.new()
	store.init_unit(0, "sword", 0, seed_v, -1)
	var preset := store.promote_to_custom_preset(0, "sword", "New Hero", false)
	_refresh_preset_list(int(preset["preset_id"]))
	_load_preset_into_editor(int(preset["preset_id"]))
	_status_lbl.text = "Created new custom character preset #%d." % int(preset["preset_id"])


func _on_duplicate_cow() -> void:
	if _working_preset.is_empty():
		return
	var dup := _working_preset.duplicate(true)
	dup.erase("key")
	dup["preset_id"] = -1
	dup["display_name"] = Loc.t(str(dup.get("display_name", "Hero"))) + " (Copy)"
	var saved := CharacterRegistry.save_custom_preset(dup, false)
	_refresh_preset_list(int(saved["preset_id"]))
	_load_preset_into_editor(int(saved["preset_id"]))
	_status_lbl.text = "Duplicated via Copy-on-Write as preset #%d." % int(saved["preset_id"])


func _on_delete_custom() -> void:
	var pid := int(_working_preset.get("preset_id", -1))
	if pid < 0 or not bool(_working_preset.get("is_custom", false)):
		_status_lbl.text = "Base/historical presets cannot be deleted (use Copy CoW to customize)."
		return
	if CharacterRegistry.delete_custom_preset(pid, true):
		_refresh_preset_list()
		if not _preset_ids.is_empty():
			_load_preset_into_editor(_preset_ids[0])
		_status_lbl.text = "Deleted custom preset #%d." % pid


func _on_roll_procedural() -> void:
	var ut := str(_roll_type_opt.get_item_metadata(_roll_type_opt.selected)) if _roll_type_opt.item_count > 0 else "sword"
	var seed_v := int(_roll_seed_spin.value)
	var store := AppearanceStore.new()
	store.init_unit(0, ut, 0, seed_v, -1)
	var dna := CharacterDNA.generate(seed_v)
	var c := store.get_colors(0)
	_working_preset = {
		"preset_id": -1,
		"key": "",
		"display_name": "%s #%d" % [str(UnitData.get_data(ut).get("display", ut)), seed_v],
		"unit_type": ut,
		"dna_seed": seed_v,
		"gnm_weights": dna["gnm_weights"],
		"height_scale": dna["height_scale"],
		"build_scale": dna["build_scale"],
		"skin_tint": "#" + (c["skin"] as Color).to_html(false),
		"hair_tint": "#" + (c["hair"] as Color).to_html(false),
		"faction_primary": "#" + (c["primary"] as Color).to_html(false),
		"faction_secondary": "#" + (c["secondary"] as Color).to_html(false),
		"scar_intensity": 0.0,
		"outfit_slots": store.get_equipped_outfits(0),
		"packed_outfits": store.outfit_slots[0],
		"custom_mesh_override": "",
		"lod2_mesh_override": "",
		"is_custom": true,
	}
	_sync_ui_from_working()
	_rebuild_preview()
	_status_lbl.text = "Rolled procedural %s (DNA seed %d). Click Save to persist via Copy-on-Write." % [ut, seed_v]


func _on_save_preset() -> Dictionary:
	var to_save := _working_preset.duplicate(true)
	# Copy-on-Write: editing a built-in historical preset saves as a new custom entry.
	if not bool(to_save.get("is_custom", false)):
		to_save.erase("key")
		to_save["preset_id"] = -1
	var saved := CharacterRegistry.save_custom_preset(to_save, true)
	_working_preset = saved.duplicate(true)
	_refresh_preset_list(int(saved["preset_id"]))
	_status_lbl.text = "Saved '%s' (preset #%d) to user://custom_characters.json" % [
		str(saved["display_name"]), int(saved["preset_id"])
	]
	return saved


func _on_set_as_commander() -> void:
	var pid := int(_working_preset.get("preset_id", -1))
	if pid < 0:
		var saved := _on_save_preset()
		pid = int(saved.get("preset_id", -1))
	var setup_node := get_node_or_null("/root/GameSetup")
	if setup_node != null and "team_commanders" in setup_node:
		setup_node.team_commanders[0] = pid
		_status_lbl.text = "Assigned '%s' (#%d) as Player Commander for next battle!" % [
			Loc.t(str(_working_preset.get("display_name", ""))), pid
		]


func _rebuild_preview() -> Dictionary:
	if _working_preset.is_empty():
		return {}
	var slots: Dictionary = _working_preset.get("outfit_slots", {}) as Dictionary
	var packed := OutfitRegistry.pack_slots(slots)
	var colors := {
		"skin": CharacterDNA.parse_hex_color(str(_working_preset.get("skin_tint", "#D2A684")), Color(0.82, 0.65, 0.52)),
		"hair": CharacterDNA.parse_hex_color(str(_working_preset.get("hair_tint", "#1C1A18")), Color(0.11, 0.10, 0.09)),
		"primary": CharacterDNA.parse_hex_color(str(_working_preset.get("faction_primary", "#2B5E9E")), Color(0.18, 0.37, 0.62)),
		"secondary": CharacterDNA.parse_hex_color(str(_working_preset.get("faction_secondary", "#D4AF37")), Color(0.83, 0.69, 0.22)),
		"wear": 0.10,
	}
	# Register transient preview override if editing unsaved weights
	var temp_pid := int(_working_preset.get("preset_id", -1))
	var seed_v := int(_working_preset.get("dna_seed", 42))
	var bake := CharacterAssembler.bake_character(seed_v, temp_pid, packed, colors, 0, _working_preset)

	if _rig_skel != null and _rig_body != null:
		CharacterAssembler.apply_bake_to_rig(bake, _rig_skel, _rig_body, _rig_soft, _rig_sockets)
		_on_anim_changed(_anim_opt.selected if _anim_opt != null else 0)

	var gear_arm := OutfitRegistry.compute_total_armor(packed)
	if _stats_lbl != null:
		var fw_cnt: int = (_working_preset.get("gnm_full_weights", {}) as Dictionary).size() if _working_preset.get("gnm_full_weights") is Dictionary else 0
		var bk_tag := "[Full GNM 352 LBS: %d active]" % fw_cnt if bool(bake.get("used_full_gnm", false)) else "[Curated 35]"
		_stats_lbl.text = "%s  |  Armor: %.0f  |  Tris: %d / %d culled" % [
			bk_tag, gear_arm, int(bake["kept_triangles"]), int(bake["culled_triangles"])
		]
	return bake


func _set_camera_preset(dist: float, focus_y: float, pitch: float) -> void:
	_cam_dist = clampf(dist, 0.28, 7.5)
	_focus_offset.y = clampf(focus_y, 0.15, 1.85)
	_orbit_pitch = clampf(pitch, -0.85, 0.85)
	_update_preview_camera()


func _select_anim_by_key(key: String) -> void:
	if _anim_opt == null:
		return
	for i in _anim_opt.item_count:
		if str(_anim_opt.get_item_metadata(i)) == key:
			_anim_opt.selected = i
			_on_anim_changed(i)
			return


func _update_preview_camera() -> void:
	if _rig_cam == null:
		return
	if _turntable != null:
		_turntable.rotation.y = _orbit_yaw
	var target := Vector3(_focus_offset.x, _focus_offset.y, 0.0)
	var cp := cos(_orbit_pitch)
	var sp := sin(_orbit_pitch)
	var cam_pos := target + Vector3(0.0, -sp * _cam_dist, cp * _cam_dist)
	_rig_cam.look_at_from_position(cam_pos, target, Vector3.UP)


func _on_toggle_anim_play() -> void:
	_anim_paused = not _anim_paused
	if _rig_ap != null:
		_rig_ap.speed_scale = 0.0 if _anim_paused else 1.0
	if _play_btn != null:
		_play_btn.text = "▶ Play" if _anim_paused else "⏸ Pause"


func _on_anim_changed(idx: int) -> void:
	if _rig_ap == null or _anim_opt == null or idx < 0 or idx >= _anim_opt.item_count:
		return
	var st_name := str(_anim_opt.get_item_metadata(idx))
	# Keep reference A-Pose / T-Pose pure by pausing procedural SkeletonModifier3D overlays.
	var is_ref_pose := (st_name == "a_pose" or st_name == "t_pose")
	if not _rig_mod_handles.is_empty():
		SkeletonModifierAdapter.set_modifiers_active(_rig_mod_handles, not is_ref_pose)
	if _rig_ap.has_animation(StringName(st_name)):
		_rig_ap.play(StringName(st_name))
		_rig_ap.speed_scale = 0.0 if _anim_paused else 1.0


func _on_preview_gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_LEFT:
			_orbit_dragging = mb.pressed
		elif mb.button_index == MOUSE_BUTTON_RIGHT or mb.button_index == MOUSE_BUTTON_MIDDLE:
			_pan_dragging = mb.pressed
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_UP:
			_cam_dist = clampf(_cam_dist * 0.84, 0.28, 7.5)
			_update_preview_camera()
		elif mb.pressed and mb.button_index == MOUSE_BUTTON_WHEEL_DOWN:
			_cam_dist = clampf(_cam_dist / 0.84, 0.28, 7.5)
			_update_preview_camera()
	elif event is InputEventMouseMotion:
		var rel := (event as InputEventMouseMotion).relative
		if _orbit_dragging:
			_orbit_yaw = wrapf(_orbit_yaw + rel.x * 0.01, -PI, PI)
			_orbit_pitch = clampf(_orbit_pitch - rel.y * 0.008, -0.85, 0.85)
			_update_preview_camera()
		elif _pan_dragging:
			var pan_s := maxf(_cam_dist * 0.0022, 0.0008)
			_focus_offset.x = clampf(_focus_offset.x - rel.x * pan_s, -0.85, 0.85)
			_focus_offset.y = clampf(_focus_offset.y + rel.y * pan_s, 0.12, 1.92)
			_update_preview_camera()


func _on_back() -> void:
	var gs := get_node_or_null("/root/GameSetup")
	var target := str(gs.creator_return_scene) if (gs != null and "creator_return_scene" in gs and not str(gs.creator_return_scene).is_empty()) else "res://menu/main_menu.tscn"
	get_tree().change_scene_to_file(target)

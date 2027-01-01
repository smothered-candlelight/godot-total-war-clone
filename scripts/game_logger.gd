extends Node

# ---------------------------------------------------------------------------
# Persistent Session & Error Logger (Autoload: GameLogger).
#
# Writes timestamped diagnostic, lifecycle, error, and performance telemetry
# logs to `user://logs/latest.log` and `user://logs/session_<timestamp>.log`,
# flushing after every entry so crash diagnostics survive sudden process exits.
# Rotates old session logs automatically (keeps the latest MAX_SESSION_LOGS).
# ---------------------------------------------------------------------------

const LOG_DIR := "user://logs"
const LATEST_LOG := "user://logs/latest.log"
const MAX_SESSION_LOGS := 10

var session_log_path := ""
var _file: FileAccess = null
var _latest_file: FileAccess = null
var _enabled := true
var _error_count := 0
var _warn_count := 0


func _ready() -> void:
	# Keep headless CI runs tidy (still writes latest.log for verification).
	var abs_dir := ProjectSettings.globalize_path(LOG_DIR)
	DirAccess.make_dir_recursive_absolute(abs_dir)
	_prune_old_logs(abs_dir)
	var dt := Time.get_datetime_dict_from_system()
	var stamp := "%04d%02d%02d_%02d%02d%02d" % [
		int(dt["year"]), int(dt["month"]), int(dt["day"]),
		int(dt["hour"]), int(dt["minute"]), int(dt["second"])
	]
	session_log_path = "%s/session_%s.log" % [LOG_DIR, stamp]
	_file = FileAccess.open(session_log_path, FileAccess.WRITE)
	_latest_file = FileAccess.open(LATEST_LOG, FileAccess.WRITE)
	info("GameLogger", "Session started | OS=%s | Engine=%s | Display=%s | Cores=%d | Dir=%s" % [
		OS.get_name(), Engine.get_version_info().get("string", "?"),
		DisplayServer.get_name(), OS.get_processor_count(), abs_dir
	])
	print("[GameLogger] log file: ", ProjectSettings.globalize_path(LATEST_LOG))


func _exit_tree() -> void:
	info("GameLogger", "Session ended cleanly (warnings=%d, errors=%d, peak_mem=%.1f MB)" % [
		_warn_count, _error_count,
		float(OS.get_static_memory_peak_usage()) / (1024.0 * 1024.0)
	])
	_close_files()


func _close_files() -> void:
	if _file != null:
		_file.close()
		_file = null
	if _latest_file != null:
		_latest_file.close()
		_latest_file = null


func info(tag: String, msg: String) -> void:
	_write("INFO", tag, msg)


func warn(tag: String, msg: String) -> void:
	_warn_count += 1
	_write("WARN", tag, msg)


func error(tag: String, msg: String) -> void:
	_error_count += 1
	_write("ERROR", tag, msg)
	push_error("[%s] %s" % [tag, msg])


func perf(tag: String, stats: Dictionary) -> void:
	var parts: Array = []
	for k in stats.keys():
		parts.append("%s=%s" % [str(k), str(stats[k])])
	parts.append("mem_mb=%.1f" % (float(OS.get_static_memory_usage()) / (1024.0 * 1024.0)))
	parts.append("fps=%d" % int(Engine.get_frames_per_second()))
	_write("PERF", tag, " ".join(parts))


func _write(level: String, tag: String, msg: String) -> void:
	if not _enabled:
		return
	var ts := Time.get_time_string_from_system()
	var line := "[%s] [%s] [%s] %s\n" % [ts, level, tag, msg]
	if _file != null:
		_file.store_string(line)
		_file.flush()
	if _latest_file != null:
		_latest_file.store_string(line)
		_latest_file.flush()


func _prune_old_logs(abs_dir: String) -> void:
	var dir := DirAccess.open(abs_dir)
	if dir == null:
		return
	var files: Array[String] = []
	dir.list_dir_begin()
	var fn := dir.get_next()
	while fn != "":
		if not dir.current_is_dir() and fn.begins_with("session_") and fn.ends_with(".log"):
			files.append(fn)
		fn = dir.get_next()
	dir.list_dir_end()
	files.sort()
	while files.size() >= MAX_SESSION_LOGS:
		var oldest: String = files.pop_front()
		dir.remove(oldest)


func get_error_count() -> int:
	return _error_count


func get_warn_count() -> int:
	return _warn_count

extends Node2D

const TEXTURE_MIRAI_IDLE: Texture2D = preload("res://assets/mirai_frames/idle_0.png")
const HIT_FRAMES: Array[Texture2D] = [
	preload("res://assets/mirai_frames/hit_0.png"),
	preload("res://assets/mirai_frames/hit_1.png"),
	preload("res://assets/mirai_frames/hit_2.png"),
	preload("res://assets/mirai_frames/hit_3.png"),
	preload("res://assets/mirai_frames/hit_4.png"),
	preload("res://assets/mirai_frames/hit_5.png")
]
const TEXTURE_BALL: Texture2D = preload("res://assets/bola.png")

const HIT_POINT := Vector2(490.0, 410.0)
const LAUNCH_POINT := Vector2(1140.0, 340.0)
const REBOUND_POINT := Vector2(1260.0, 110.0)

const APPROACH_NORMAL := 1.15
const APPROACH_FAST := 0.75

const WINDOW_PERFECT := 0.065
const WINDOW_GOOD := 0.125
const WINDOW_OK := 0.185

@onready var mirai_sprite: Sprite2D = $Stage/MiraiSprite
@onready var hit_zone: Node2D = $Stage/HitZone
@onready var balls_layer: Node2D = $Stage/BallsLayer
@onready var fx_layer: Node2D = $Stage/FXLayer
@onready var music_player: AudioStreamPlayer = $MusicPlayer
@onready var sfx_player: AudioStreamPlayer = $SFXPlayer

@onready var score_label: Label = $HUD/TopBar/ScoreLabel
@onready var combo_label: Label = $HUD/TopBar/ComboLabel
@onready var accuracy_label: Label = $HUD/TopBar/AccuracyLabel
@onready var song_title_label: Label = $HUD/TopBar/SongTitleLabel
@onready var progress_bar: ProgressBar = $HUD/ProgressBar
@onready var countdown_label: Label = $HUD/CountdownLabel
@onready var results_panel: PanelContainer = $HUD/ResultsPanel
@onready var results_summary: Label = $HUD/ResultsPanel/Margin/VBox/SummaryLabel
@onready var rank_label: Label = $HUD/ResultsPanel/Margin/VBox/RankLabel

var song_data: Dictionary = {}
var notes: Array[Dictionary] = []
var active_balls: Array[Dictionary] = []
var rebounding_balls: Array[Dictionary] = []

var song_time: float = -1.5
var music_started: bool = false
var song_finished: bool = false
var song_duration: float = 20.0
var bpm: float = 120.0

var next_spawn_idx: int = 0
var score: int = 0
var combo: int = 0
var max_combo: int = 0
var count_perfect: int = 0
var count_good: int = 0
var count_ok: int = 0
var count_miss: int = 0

const HIT_ANIM_DURATION := 0.26
var mirai_hit_timer: float = 0.0
var mirai_base_scale := Vector2(0.45, 0.45)
var hit_sfx_stream: AudioStreamWAV

var _last_trigger_time_ms: int = 0
var _last_trigger_pos: Vector2 = Vector2.ZERO
var _last_trigger_is_touch: bool = false


func _ready() -> void:
	results_panel.visible = false
	hit_sfx_stream = _build_hit_sfx()
	sfx_player.stream = hit_sfx_stream
	_apply_mobile_screen_settings()

	song_data = SongManager.selected_song
	if song_data.is_empty():
		get_tree().change_scene_to_file("res://scenes/MainMenu.tscn")
		return

	_setup_song()


func _setup_song() -> void:
	bpm = float(song_data.get("bpm", 120.0))
	song_title_label.text = "%s — %s" % [song_data.get("title", "Música"), song_data.get("artist", "")]

	notes.clear()
	for n in song_data.get("notes", []):
		notes.append({
			"time": float(n["time"]),
			"type": str(n.get("type", "normal")),
			"judged": false
		})

	var stream := SongManager.load_audio_stream(str(song_data.get("audio_path", "")))
	if stream == null:
		countdown_label.text = "Erro ao carregar áudio!"
		return

	music_player.stream = stream
	song_duration = maxf(stream.get_length(), notes[-1]["time"] + 1.5 if not notes.is_empty() else 10.0)
	progress_bar.max_value = song_duration
	progress_bar.value = 0.0

	song_time = -1.5
	music_started = false
	song_finished = false
	next_spawn_idx = 0
	score = 0
	combo = 0
	max_combo = 0
	count_perfect = 0
	count_good = 0
	count_ok = 0
	count_miss = 0
	_update_hud()


func _process(delta: float) -> void:
	if song_finished:
		return

	if not music_started:
		song_time += delta
		if song_time < -0.9:
			countdown_label.text = "3"
		elif song_time < -0.4:
			countdown_label.text = "2"
		elif song_time < 0.0:
			countdown_label.text = "1"
		else:
			countdown_label.text = ""
			music_started = true
			music_player.play()
	else:
		if music_player.playing:
			var raw_pos := music_player.get_playback_position() + AudioServer.get_time_since_last_mix() - AudioServer.get_output_latency()
			song_time = maxf(song_time, raw_pos)
		else:
			song_time += delta
			if next_spawn_idx >= notes.size() and active_balls.is_empty():
				_finish_song()
				return

	progress_bar.value = clampf(song_time, 0.0, song_duration)

	_update_mirai_visual(delta)
	_spawn_upcoming_balls()
	_update_active_balls()
	_update_rebounding_balls(delta)
	_check_misses()

	if music_started and next_spawn_idx >= notes.size() and active_balls.is_empty() and not music_player.playing:
		_finish_song()


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel"):
		get_tree().change_scene_to_file("res://scenes/MainMenu.tscn")
		return

	if song_finished:
		return

	var did_trigger := false
	var trigger_pos := Vector2.ZERO
	var is_touch_event := false

	if event is InputEventScreenTouch and event.pressed:
		did_trigger = true
		is_touch_event = true
		trigger_pos = event.position
	elif event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
		did_trigger = true
		trigger_pos = event.position
	elif event.is_action_pressed("hit"):
		did_trigger = true
		trigger_pos = get_viewport().get_mouse_position()

	if did_trigger:
		_process_trigger(trigger_pos, is_touch_event)


func _process_trigger(pos: Vector2, is_touch: bool) -> void:
	var now_ms := Time.get_ticks_msec()
	var duplicated := (now_ms - _last_trigger_time_ms) < 50 \
		and pos.distance_squared_to(_last_trigger_pos) < 16.0 \
		and _last_trigger_is_touch != is_touch
	_last_trigger_time_ms = now_ms
	_last_trigger_pos = pos
	_last_trigger_is_touch = is_touch
	if duplicated:
		return
	_perform_hit()


func _apply_mobile_screen_settings() -> void:
	if OS.has_feature("mobile") or OS.has_feature("android") or OS.has_feature("iphone"):
		DisplayServer.screen_set_orientation(DisplayServer.SCREEN_SENSOR_LANDSCAPE_POSITION)


func _perform_hit() -> void:
	mirai_sprite.texture = HIT_FRAMES[1]
	mirai_hit_timer = HIT_ANIM_DURATION
	mirai_sprite.scale = mirai_base_scale * Vector2(1.06, 0.96)

	var best_idx := -1
	var best_diff := 999.0
	for i in active_balls.size():
		var note: Dictionary = active_balls[i]["note"]
		if note["judged"]:
			continue
		var diff := absf(song_time - float(note["time"]))
		if diff < best_diff:
			best_diff = diff
			best_idx = i

	if best_idx == -1 or best_diff > WINDOW_OK:
		_spawn_hit_ring(Color(0.7, 0.7, 0.85, 0.5))
		return

	var entry: Dictionary = active_balls[best_idx]
	var note: Dictionary = entry["note"]
	note["judged"] = true

	var judgment := "OK"
	var points := 50
	var color := Color(0.35, 0.75, 1.0)

	if best_diff <= WINDOW_PERFECT:
		judgment = "PERFEITO!"
		points = 300
		color = Color(1.0, 0.88, 0.25)
		count_perfect += 1
	elif best_diff <= WINDOW_GOOD:
		judgment = "BOM!"
		points = 150
		color = Color(0.35, 1.0, 0.55)
		count_good += 1
	else:
		count_ok += 1

	combo += 1
	max_combo = maxi(max_combo, combo)
	score += points + mini(combo, 50) * 5

	sfx_player.play()
	_spawn_hit_ring(color)
	_spawn_judgment_text(judgment, color)
	_launch_rebound(entry["sprite"])
	active_balls.remove_at(best_idx)
	_update_hud()


func _spawn_upcoming_balls() -> void:
	while next_spawn_idx < notes.size():
		var note: Dictionary = notes[next_spawn_idx]
		var approach := APPROACH_FAST if note["type"] == "fast" else APPROACH_NORMAL
		if float(note["time"]) - song_time <= approach:
			var sprite := Sprite2D.new()
			sprite.texture = TEXTURE_BALL
			sprite.scale = Vector2(0.24, 0.24)
			sprite.position = LAUNCH_POINT
			if note["type"] == "fast":
				sprite.modulate = Color(1.0, 0.65, 0.85)
			balls_layer.add_child(sprite)

			var ring := _create_approach_ring(note["type"] == "fast")
			hit_zone.add_child(ring)

			active_balls.append({
				"note": note,
				"sprite": sprite,
				"ring": ring,
				"approach": approach
			})
			next_spawn_idx += 1
		else:
			break


func _update_active_balls() -> void:
	for entry in active_balls:
		var note: Dictionary = entry["note"]
		var approach: float = entry["approach"]
		var progress := 1.0 - ((float(note["time"]) - song_time) / approach)
		var p_clamped := clampf(progress, 0.0, 1.35)

		var pos := LAUNCH_POINT.lerp(HIT_POINT, p_clamped)
		var arc_height := 150.0 if note["type"] != "fast" else 110.0
		pos.y -= sin(clampf(p_clamped, 0.0, 1.0) * PI) * arc_height

		var sprite: Sprite2D = entry["sprite"]
		sprite.position = pos
		sprite.rotation = p_clamped * TAU * 1.2

		var ring: Line2D = entry["ring"]
		var ring_scale := lerpf(2.8, 1.0, clampf(progress, 0.0, 1.0))
		ring.scale = Vector2(ring_scale, ring_scale)
		ring.modulate.a = clampf(progress * 1.4, 0.15, 0.95)


func _check_misses() -> void:
	var i := active_balls.size() - 1
	while i >= 0:
		var entry: Dictionary = active_balls[i]
		var note: Dictionary = entry["note"]
		if song_time > float(note["time"]) + WINDOW_OK:
			note["judged"] = true
			combo = 0
			count_miss += 1
			_spawn_judgment_text("ERROU!", Color(1.0, 0.35, 0.35))
			entry["sprite"].queue_free()
			entry["ring"].queue_free()
			active_balls.remove_at(i)
			_update_hud()
		i -= 1


func _launch_rebound(sprite: Sprite2D) -> void:
	for entry in active_balls:
		if entry["sprite"] == sprite:
			entry["ring"].queue_free()
			break
	rebounding_balls.append({
		"sprite": sprite,
		"start": sprite.position,
		"t": 0.0
	})


func _update_rebounding_balls(delta: float) -> void:
	var i := rebounding_balls.size() - 1
	while i >= 0:
		var rb: Dictionary = rebounding_balls[i]
		rb["t"] += delta * 2.4
		var t: float = rb["t"]
		var sprite: Sprite2D = rb["sprite"]
		if t >= 1.0:
			sprite.queue_free()
			rebounding_balls.remove_at(i)
		else:
			var pos: Vector2 = rb["start"].lerp(REBOUND_POINT, t)
			pos.y -= sin(t * PI) * 90.0
			sprite.position = pos
			sprite.rotation -= delta * 14.0
			sprite.modulate.a = 1.0 - t
		i -= 1


func _update_mirai_visual(delta: float) -> void:
	if mirai_hit_timer > 0.0:
		mirai_hit_timer -= delta
		if mirai_hit_timer <= 0.0:
			mirai_sprite.texture = TEXTURE_MIRAI_IDLE
		else:
			var elapsed := HIT_ANIM_DURATION - mirai_hit_timer
			var progress := clampf(elapsed / HIT_ANIM_DURATION, 0.0, 0.999)
			var frame_idx := clampi(1 + int(progress * float(HIT_FRAMES.size() - 1)), 0, HIT_FRAMES.size() - 1)
			mirai_sprite.texture = HIT_FRAMES[frame_idx]
			mirai_sprite.scale = mirai_sprite.scale.lerp(mirai_base_scale, delta * 16.0)
	else:
		var beat_phase := fmod(maxf(0.0, song_time), 60.0 / bpm) / (60.0 / bpm)
		var pulse := 1.0 + sin(beat_phase * PI) * 0.025
		mirai_sprite.scale = mirai_sprite.scale.lerp(mirai_base_scale * Vector2(1.0, pulse), delta * 14.0)


func _create_approach_ring(is_fast: bool) -> Line2D:
	var ring := Line2D.new()
	ring.width = 4.0
	ring.default_color = Color(1.0, 0.55, 0.85, 0.9) if is_fast else Color(0.45, 0.9, 1.0, 0.9)
	ring.closed = true
	var pts := PackedVector2Array()
	var radius := 44.0
	for s in 32:
		var ang := (float(s) / 32.0) * TAU
		pts.append(Vector2(cos(ang), sin(ang)) * radius)
	ring.points = pts
	return ring


func _spawn_hit_ring(color: Color) -> void:
	var ring := Line2D.new()
	ring.width = 6.0
	ring.default_color = color
	ring.closed = true
	var pts := PackedVector2Array()
	for s in 28:
		var ang := (float(s) / 28.0) * TAU
		pts.append(Vector2(cos(ang), sin(ang)) * 46.0)
	ring.points = pts
	ring.position = HIT_POINT
	fx_layer.add_child(ring)

	var tw := create_tween()
	tw.set_parallel(true)
	tw.tween_property(ring, "scale", Vector2(2.2, 2.2), 0.25)
	tw.tween_property(ring, "modulate:a", 0.0, 0.25)
	tw.chain().tween_callback(ring.queue_free)


func _spawn_judgment_text(text: String, color: Color) -> void:
	var lbl := Label.new()
	lbl.text = text
	lbl.add_theme_font_size_override("font_size", 32)
	lbl.add_theme_color_override("font_color", color)
	lbl.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.85))
	lbl.add_theme_constant_override("outline_size", 6)
	lbl.position = HIT_POINT + Vector2(-70.0, -90.0)
	fx_layer.add_child(lbl)

	var tw := create_tween()
	tw.set_parallel(true)
	tw.tween_property(lbl, "position:y", lbl.position.y - 45.0, 0.45)
	tw.tween_property(lbl, "modulate:a", 0.0, 0.45)
	tw.chain().tween_callback(lbl.queue_free)


func _update_hud() -> void:
	score_label.text = "Pontos: %d" % score
	combo_label.text = "Combo: %dx" % combo
	accuracy_label.text = "Precisão: %.1f%%" % _calculate_accuracy()


func _calculate_accuracy() -> float:
	var total := count_perfect + count_good + count_ok + count_miss
	if total == 0:
		return 100.0
	var weighted := float(count_perfect) * 1.0 + float(count_good) * 0.7 + float(count_ok) * 0.4
	return (weighted / float(total)) * 100.0


func _finish_song() -> void:
	song_finished = true
	var acc := _calculate_accuracy()
	var rank := "D"
	if acc >= 95.0 and count_miss == 0:
		rank = "S"
	elif acc >= 88.0:
		rank = "A"
	elif acc >= 75.0:
		rank = "B"
	elif acc >= 60.0:
		rank = "C"

	rank_label.text = "Rank: %s" % rank
	results_summary.text = (
		"Pontuação: %d\n"
		+ "Combo Máximo: %dx\n"
		+ "Precisão: %.1f%%\n\n"
		+ "Perfeito: %d  |  Bom: %d  |  OK: %d  |  Erros: %d"
	) % [score, max_combo, acc, count_perfect, count_good, count_ok, count_miss]
	results_panel.visible = true


func _build_hit_sfx() -> AudioStreamWAV:
	var sample_rate := 22050
	var count := int(sample_rate * 0.08)
	var data := PackedByteArray()
	data.resize(count * 2)
	for i in count:
		var t := float(i) / float(sample_rate)
		var env := exp(-t * 45.0)
		var freq := 680.0 + 420.0 * exp(-t * 60.0)
		var s := sin(TAU * freq * t) * env * 0.55
		data.encode_s16(i * 2, int(clampf(s, -1.0, 1.0) * 32767.0))
	var wav := AudioStreamWAV.new()
	wav.data = data
	wav.mix_rate = sample_rate
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	return wav


func _on_retry_button_pressed() -> void:
	get_tree().reload_current_scene()


func _on_menu_button_pressed() -> void:
	get_tree().change_scene_to_file("res://scenes/MainMenu.tscn")

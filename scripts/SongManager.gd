extends Node

signal songs_updated

const BUILTIN_SONGS_DIR := "res://songs"
const USER_SONGS_DIR := "user://songs"

var songs: Array[Dictionary] = []
var selected_song: Dictionary = {}


func _ready() -> void:
	_ensure_user_songs_dir()
	refresh_songs()


func _ensure_user_songs_dir() -> void:
	if not DirAccess.dir_exists_absolute(USER_SONGS_DIR):
		DirAccess.make_dir_recursive_absolute(USER_SONGS_DIR)


func refresh_songs() -> void:
	songs.clear()
	_scan_songs_dir(BUILTIN_SONGS_DIR, true)
	_scan_songs_dir(USER_SONGS_DIR, false)

	if selected_song.is_empty() and not songs.is_empty():
		selected_song = songs[0]
	elif not selected_song.is_empty():
		var found := false
		for s in songs:
			if s["source_path"] == selected_song.get("source_path", ""):
				selected_song = s
				found = true
				break
		if not found and not songs.is_empty():
			selected_song = songs[0]

	songs_updated.emit()


func _scan_songs_dir(dir_path: String, is_builtin: bool) -> void:
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return
	dir.list_dir_begin()
	var file_name := dir.get_next()
	while file_name != "":
		if not dir.current_is_dir() and file_name.to_lower().ends_with(".json"):
			var full_path := dir_path.path_join(file_name)
			var parsed := load_song_from_json_path(full_path, is_builtin)
			if parsed.get("ok", false):
				songs.append(parsed["song"])
		file_name = dir.get_next()
	dir.list_dir_end()


func load_song_from_json_path(json_path: String, is_builtin: bool = false) -> Dictionary:
	var file := FileAccess.open(json_path, FileAccess.READ)
	if file == null:
		return {"ok": false, "error": "Não foi possível abrir o arquivo: " + json_path}
	var text := file.get_as_text()
	file.close()
	return parse_song_json(text, json_path.get_base_dir(), json_path, is_builtin)


func parse_song_json(json_text: String, base_dir: String, source_path: String, is_builtin: bool = false) -> Dictionary:
	var json := JSON.new()
	var err := json.parse(json_text)
	if err != OK:
		return {
			"ok": false,
			"error": "JSON inválido na linha %d: %s" % [json.get_error_line(), json.get_error_message()]
		}

	if typeof(json.data) != TYPE_DICTIONARY:
		return {"ok": false, "error": "O JSON precisa ser um objeto ({ ... })."}

	var data: Dictionary = json.data
	var title: String = str(data.get("title", data.get("name", "Música Sem Título")))
	var artist: String = str(data.get("artist", "Artista Desconhecido"))
	var bpm: float = maxf(20.0, float(data.get("bpm", 120.0)))
	var offset: float = float(data.get("offset", 0.0))
	var audio_raw: String = str(data.get("audio_path", data.get("audio", data.get("music", ""))))

	var notes: Array[Dictionary] = []
	var beat_duration: float = 60.0 / bpm

	if data.has("notes") and typeof(data["notes"]) == TYPE_ARRAY:
		for item in data["notes"]:
			if typeof(item) == TYPE_DICTIONARY:
				var note_time: float = 0.0
				if item.has("time"):
					note_time = float(item["time"]) + offset
				elif item.has("beat"):
					note_time = offset + float(item["beat"]) * beat_duration
				else:
					continue
				if note_time >= 0.0:
					notes.append({
						"time": note_time,
						"type": str(item.get("type", "normal"))
					})
			elif typeof(item) == TYPE_FLOAT or typeof(item) == TYPE_INT:
				var t: float = float(item) + offset
				if t >= 0.0:
					notes.append({"time": t, "type": "normal"})
	elif data.has("beats") and typeof(data["beats"]) == TYPE_ARRAY:
		for b in data["beats"]:
			if typeof(b) == TYPE_FLOAT or typeof(b) == TYPE_INT:
				var t: float = offset + float(b) * beat_duration
				if t >= 0.0:
					notes.append({"time": t, "type": "normal"})
	elif data.has("duration"):
		var dur: float = float(data["duration"])
		var t: float = offset + beat_duration
		while t < dur - 0.5:
			notes.append({"time": t, "type": "normal"})
			t += beat_duration

	if notes.is_empty():
		return {"ok": false, "error": "O JSON não possui notas válidas em 'notes' ou 'beats'."}

	notes.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return a["time"] < b["time"]
	)

	var resolved_audio := _resolve_audio_path(audio_raw, base_dir)
	var song_id := source_path.get_file().get_basename()

	return {
		"ok": true,
		"song": {
			"id": song_id,
			"title": title,
			"artist": artist,
			"bpm": bpm,
			"offset": offset,
			"audio_path": resolved_audio,
			"raw_audio_path": audio_raw,
			"notes": notes,
			"source_path": source_path,
			"is_builtin": is_builtin
		}
	}


func _resolve_audio_path(audio_raw: String, base_dir: String) -> String:
	if audio_raw.is_empty():
		return ""
	if audio_raw.begins_with("res://") or audio_raw.begins_with("user://"):
		return audio_raw
	if audio_raw.is_absolute_path():
		return audio_raw
	return base_dir.path_join(audio_raw)


func import_json_file(json_abs_path: String, override_audio_path: String = "") -> Dictionary:
	var file := FileAccess.open(json_abs_path, FileAccess.READ)
	if file == null:
		return {"ok": false, "error": "Não foi possível ler o arquivo JSON."}
	var text := file.get_as_text()
	file.close()

	var parsed := parse_song_json(text, json_abs_path.get_base_dir(), json_abs_path, false)
	if not parsed.get("ok", false):
		return parsed

	var song: Dictionary = parsed["song"]
	var audio_src: String = override_audio_path if not override_audio_path.is_empty() else str(song["audio_path"])

	if audio_src.is_empty() or not _audio_file_exists(audio_src):
		return {
			"ok": false,
			"needs_audio": true,
			"json_path": json_abs_path,
			"song_title": song["title"],
			"error": "Arquivo de áudio não encontrado. Selecione o arquivo (.ogg, .mp3 ou .wav) da música."
		}

	_ensure_user_songs_dir()
	var safe_id := _make_safe_id(song["title"])
	var dest_audio_path := audio_src

	if not audio_src.begins_with("res://"):
		var ext := audio_src.get_extension().to_lower()
		if ext not in ["ogg", "mp3", "wav"]:
			return {"ok": false, "error": "Formato de áudio não suportado (.%s). Use .ogg, .mp3 ou .wav." % ext}
		dest_audio_path = USER_SONGS_DIR.path_join("%s.%s" % [safe_id, ext])
		var copy_err := _copy_file(audio_src, dest_audio_path)
		if copy_err != OK:
			return {"ok": false, "error": "Erro ao copiar o áudio para a pasta do jogo."}

	var normalized_json := {
		"title": song["title"],
		"artist": song["artist"],
		"bpm": song["bpm"],
		"offset": 0.0,
		"audio_path": dest_audio_path,
		"notes": song["notes"]
	}

	var dest_json_path := USER_SONGS_DIR.path_join("%s.json" % safe_id)
	var out_file := FileAccess.open(dest_json_path, FileAccess.WRITE)
	if out_file == null:
		return {"ok": false, "error": "Não foi possível salvar o JSON importado."}
	out_file.store_string(JSON.stringify(normalized_json, "  "))
	out_file.close()

	refresh_songs()
	for s in songs:
		if s["source_path"] == dest_json_path:
			selected_song = s
			break

	return {"ok": true, "song": selected_song}


func delete_imported_song(song: Dictionary) -> bool:
	if song.get("is_builtin", true):
		return false
	var json_path: String = song.get("source_path", "")
	var audio_path: String = song.get("audio_path", "")
	if not json_path.is_empty() and FileAccess.file_exists(json_path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(json_path))
	if audio_path.begins_with(USER_SONGS_DIR) and FileAccess.file_exists(audio_path):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(audio_path))
	refresh_songs()
	return true


func _audio_file_exists(path: String) -> bool:
	if path.begins_with("res://"):
		return ResourceLoader.exists(path) or FileAccess.file_exists(path)
	return FileAccess.file_exists(path)


func _copy_file(src_path: String, dst_path: String) -> Error:
	var src := FileAccess.open(src_path, FileAccess.READ)
	if src == null:
		return FileAccess.get_open_error()
	var bytes := src.get_buffer(src.get_length())
	src.close()

	var dst := FileAccess.open(dst_path, FileAccess.WRITE)
	if dst == null:
		return FileAccess.get_open_error()
	dst.store_buffer(bytes)
	dst.close()
	return OK


func _make_safe_id(raw_title: String) -> String:
	var cleaned := raw_title.to_lower().strip_edges()
	var result := ""
	for i in cleaned.length():
		var c := cleaned[i]
		if (c >= "a" and c <= "z") or (c >= "0" and c <= "9"):
			result += c
		elif c == " " or c == "-" or c == "_":
			result += "_"
	if result.is_empty():
		result = "musica"
	return "%s_%d" % [result, Time.get_unix_time_from_system()]


func load_audio_stream(path: String) -> AudioStream:
	if path.is_empty():
		return null
	if path.begins_with("res://") and ResourceLoader.exists(path):
		var res := ResourceLoader.load(path)
		if res is AudioStream:
			return res

	var ext := path.get_extension().to_lower()
	match ext:
		"ogg":
			return AudioStreamOggVorbis.load_from_file(path)
		"mp3":
			return AudioStreamMP3.load_from_file(path)
		"wav":
			return _load_wav_file(path)
		_:
			return null


func _load_wav_file(path: String) -> AudioStreamWAV:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return null
	var bytes := file.get_buffer(file.get_length())
	file.close()

	if bytes.size() < 44:
		return null
	if bytes.slice(0, 4).get_string_from_ascii() != "RIFF" or bytes.slice(8, 12).get_string_from_ascii() != "WAVE":
		return null

	var offset := 12
	var channels := 1
	var sample_rate := 44100
	var bits_per_sample := 16
	var data_bytes := PackedByteArray()

	while offset + 8 <= bytes.size():
		var chunk_id := bytes.slice(offset, offset + 4).get_string_from_ascii()
		var chunk_size := bytes.decode_u32(offset + 4)
		offset += 8
		if chunk_id == "fmt " and offset + 16 <= bytes.size():
			channels = bytes.decode_u16(offset + 2)
			sample_rate = bytes.decode_u32(offset + 4)
			bits_per_sample = bytes.decode_u16(offset + 14)
		elif chunk_id == "data":
			var end_idx := mini(offset + chunk_size, bytes.size())
			data_bytes = bytes.slice(offset, end_idx)
			break
		offset += chunk_size + (chunk_size % 2)

	if data_bytes.is_empty():
		return null

	var stream := AudioStreamWAV.new()
	stream.data = data_bytes
	stream.mix_rate = sample_rate
	stream.stereo = (channels >= 2)
	stream.format = AudioStreamWAV.FORMAT_8_BITS if bits_per_sample == 8 else AudioStreamWAV.FORMAT_16_BITS
	return stream


func run_auto_sync(source: String, density: String = "normal", title_override: String = "") -> Dictionary:
	_ensure_user_songs_dir()
	var script_path := ProjectSettings.globalize_path("res://tools/auto_sync.py")
	var out_dir := ProjectSettings.globalize_path(USER_SONGS_DIR)

	var args := PackedStringArray([
		script_path,
		"--source", source,
		"--out-dir", out_dir,
		"--density", density,
		"--audio-prefix", USER_SONGS_DIR
	])
	if not title_override.strip_edges().is_empty():
		args.append("--title")
		args.append(title_override.strip_edges())

	var output := []
	var exit_code := OS.execute("python", args, output, true)
	var raw_out := ""
	if not output.is_empty():
		raw_out = str(output[0]).strip_edges()

	var lines := raw_out.split("\n", false)
	var last_line := lines[lines.size() - 1] if not lines.is_empty() else ""
	var parsed = JSON.parse_string(last_line)
	if typeof(parsed) == TYPE_DICTIONARY:
		return parsed

	if exit_code != 0:
		return {"ok": false, "error": "Erro ao executar auto_sync.py (código %d): %s" % [exit_code, raw_out]}
	return {"ok": false, "error": "Resposta inesperada do auto_sync.py: " + raw_out}

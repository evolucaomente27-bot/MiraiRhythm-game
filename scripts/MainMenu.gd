extends Control

@onready var song_list: ItemList = $MainPanel/Margin/VBox/SongList
@onready var song_info_label: Label = $MainPanel/Margin/VBox/SongInfoLabel
@onready var status_label: Label = $MainPanel/Margin/VBox/StatusLabel
@onready var play_button: Button = $MainPanel/Margin/VBox/ActionRow/PlayButton
@onready var import_button: Button = $MainPanel/Margin/VBox/ActionRow/ImportButton
@onready var auto_sync_button: Button = $MainPanel/Margin/VBox/ActionRow/AutoSyncButton
@onready var delete_button: Button = $MainPanel/Margin/VBox/ActionRow/DeleteButton
@onready var help_button: Button = $MainPanel/Margin/VBox/ActionRow/HelpButton
@onready var json_dialog: FileDialog = $JsonFileDialog
@onready var audio_dialog: FileDialog = $AudioFileDialog
@onready var sync_audio_dialog: FileDialog = $SyncAudioFileDialog
@onready var auto_sync_dialog: ConfirmationDialog = $AutoSyncDialog
@onready var sync_source_input: LineEdit = $AutoSyncDialog/VBox/SourceRow/SourceInput
@onready var sync_title_input: LineEdit = $AutoSyncDialog/VBox/TitleInput
@onready var sync_density_option: OptionButton = $AutoSyncDialog/VBox/DensityRow/DensityOption
@onready var format_popup: AcceptDialog = $FormatHelpDialog

var pending_json_path: String = ""
var sync_thread: Thread = null


func _ready() -> void:
	SongManager.songs_updated.connect(_populate_song_list)
	_populate_song_list()
	status_label.text = "Selecione uma música ou importe um arquivo .json."
	_configure_for_platform()


func _configure_for_platform() -> void:
	if OS.has_feature("web"):
		import_button.visible = false
		auto_sync_button.visible = false
		help_button.visible = false
		play_button.grab_focus()


func _populate_song_list() -> void:
	song_list.clear()
	var selected_idx := 0
	for i in SongManager.songs.size():
		var s: Dictionary = SongManager.songs[i]
		var tag := "" if s.get("is_builtin", false) else " [Importada]"
		var label_text := "%s — %s (%.0f BPM • %d notas)%s" % [
			s.get("title", "Sem Título"),
			s.get("artist", ""),
			float(s.get("bpm", 120.0)),
			s.get("notes", []).size(),
			tag
		]
		song_list.add_item(label_text)
		if not SongManager.selected_song.is_empty() and s["source_path"] == SongManager.selected_song.get("source_path", ""):
			selected_idx = i

	if not SongManager.songs.is_empty():
		song_list.select(selected_idx)
		_on_song_list_item_selected(selected_idx)
		play_button.disabled = false
	else:
		song_info_label.text = "Nenhuma música encontrada."
		play_button.disabled = true
		delete_button.disabled = true


func _on_song_list_item_selected(index: int) -> void:
	if index < 0 or index >= SongManager.songs.size():
		return
	var s: Dictionary = SongManager.songs[index]
	SongManager.selected_song = s
	song_info_label.text = "Selecionada: %s | BPM: %.0f | Batidas: %d" % [
		s.get("title", ""),
		float(s.get("bpm", 120.0)),
		s.get("notes", []).size()
	]
	delete_button.disabled = bool(s.get("is_builtin", true))


func _on_play_button_pressed() -> void:
	if SongManager.selected_song.is_empty():
		return
	get_tree().change_scene_to_file("res://scenes/Game.tscn")


func _on_import_button_pressed() -> void:
	pending_json_path = ""
	json_dialog.popup_centered_ratio(0.65)


func _on_json_file_dialog_file_selected(path: String) -> void:
	var result := SongManager.import_json_file(path)
	if result.get("ok", false):
		var song: Dictionary = result["song"]
		_set_status("Música '%s' importada com sucesso! (%d batidas)" % [
			song.get("title", ""),
			song.get("notes", []).size()
		], Color(0.4, 1.0, 0.55))
	elif result.get("needs_audio", false):
		pending_json_path = path
		_set_status("JSON lido! Agora selecione o arquivo de áudio (.ogg, .mp3 ou .wav) para '%s'." % result.get("song_title", ""), Color(1.0, 0.85, 0.35))
		audio_dialog.popup_centered_ratio(0.65)
	else:
		_set_status(str(result.get("error", "Erro ao importar JSON.")), Color(1.0, 0.4, 0.4))


func _on_audio_file_dialog_file_selected(audio_path: String) -> void:
	if pending_json_path.is_empty():
		return
	var result := SongManager.import_json_file(pending_json_path, audio_path)
	pending_json_path = ""
	if result.get("ok", false):
		var song: Dictionary = result["song"]
		_set_status("Música '%s' importada com sucesso! (%d batidas)" % [
			song.get("title", ""),
			song.get("notes", []).size()
		], Color(0.4, 1.0, 0.55))
	else:
		_set_status(str(result.get("error", "Erro ao importar áudio.")), Color(1.0, 0.4, 0.4))


func _on_delete_button_pressed() -> void:
	if SongManager.selected_song.is_empty():
		return
	var title: String = SongManager.selected_song.get("title", "")
	if SongManager.delete_imported_song(SongManager.selected_song):
		_set_status("Música '%s' removida." % title, Color(0.85, 0.85, 1.0))


func _on_help_button_pressed() -> void:
	format_popup.popup_centered()


func _set_status(msg: String, color: Color) -> void:
	status_label.text = msg
	status_label.add_theme_color_override("font_color", color)


func _on_auto_sync_button_pressed() -> void:
	if sync_thread != null and sync_thread.is_alive():
		return
	auto_sync_dialog.popup_centered()


func _on_browse_mp3_pressed() -> void:
	sync_audio_dialog.popup_centered_ratio(0.65)


func _on_sync_audio_file_dialog_file_selected(path: String) -> void:
	sync_source_input.text = path


func _on_auto_sync_dialog_confirmed() -> void:
	var source := sync_source_input.text.strip_edges()
	if source.is_empty():
		_set_status("Informe um link do YouTube ou selecione um arquivo MP3.", Color(1.0, 0.4, 0.4))
		return

	var density_idx := sync_density_option.selected
	var density := "normal"
	if density_idx == 0:
		density = "easy"
	elif density_idx == 2:
		density = "hard"

	var title_override := sync_title_input.text.strip_edges()
	auto_sync_button.disabled = true
	play_button.disabled = true
	_set_status("Sincronizando áudio e detectando batidas... aguarde...", Color(1.0, 0.85, 0.35))

	if sync_thread != null and sync_thread.is_started():
		sync_thread.wait_to_finish()
	sync_thread = Thread.new()
	sync_thread.start(_thread_auto_sync.bind(source, density, title_override))


func _thread_auto_sync(source: String, density: String, title_override: String) -> void:
	var result := SongManager.run_auto_sync(source, density, title_override)
	call_deferred("_on_auto_sync_finished", result)


func _on_auto_sync_finished(result: Dictionary) -> void:
	if sync_thread != null and sync_thread.is_started():
		sync_thread.wait_to_finish()
		sync_thread = null

	auto_sync_button.disabled = false
	if result.get("ok", false):
		SongManager.refresh_songs()
		var target_title: String = str(result.get("title", ""))
		for i in SongManager.songs.size():
			if SongManager.songs[i].get("title", "") == target_title:
				song_list.select(i)
				_on_song_list_item_selected(i)
				break
		play_button.disabled = SongManager.songs.is_empty()
		_set_status("Sincronizado! '%s' (%.1f BPM • %d rebatidas)" % [
			target_title,
			float(result.get("bpm", 120.0)),
			int(result.get("note_count", 0))
		], Color(0.4, 1.0, 0.55))
	else:
		play_button.disabled = SongManager.songs.is_empty()
		_set_status(str(result.get("error", "Falha no Auto-Sync.")), Color(1.0, 0.4, 0.4))


func _exit_tree() -> void:
	if sync_thread != null and sync_thread.is_started():
		sync_thread.wait_to_finish()

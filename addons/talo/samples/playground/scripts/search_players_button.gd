extends Button

@onready var line_edit: LineEdit = %SearchLineEdit


func _on_pressed() -> void:
	var query := line_edit.text.strip_edges()
	if query.is_empty():
		%ResponseLabel.text = (
			"Please enter a query e.g. a player ID, alias identifier or prop value"
		)
		return

	%ResponseLabel.text = "Searching for: %s..." % [query]
	var search_page := await Talo.players.search(query)
	if search_page == null:
		%ResponseLabel.text = "Search failed for: %s" % [query]
		return

	if search_page.players.is_empty():
		%ResponseLabel.text = "No players found"
		return

	var identifiers: Array[String] = []
	for player in search_page.players:
		var alias := player.get_alias()
		identifiers.append(alias.identifier if alias != null else player.id)

	var summary := "Showing %s players: %s" % [search_page.players.size(), ", ".join(identifiers)]
	if not search_page.is_last_page:
		summary += " (more matches exist)"

	%ResponseLabel.text = summary

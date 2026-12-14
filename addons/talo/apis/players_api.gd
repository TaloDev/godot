class_name PlayersAPI extends TaloDebouncedAPI
## An interface for communicating with the Talo Players API.
##
## This API is used to identify players and update player data.
##
## @tutorial: https://docs.trytalo.com/docs/godot/identifying

## Emitted when a player has been identified.
signal identified(player_alias: TaloPlayerAlias)

## Emitted when identification starts.
signal identification_started()

## Emitted when identification fails with a [TaloIdentifyError].
signal identification_failed(error: TaloIdentifyError)

## Emitted after calling clear_identity().
signal identity_cleared()

## Emitted when a debounced player update settles.
signal player_updated(success: bool)


func _init(base_path: String) -> void:
	super(base_path)
	update_settled.connect(_on_update_settled)


func _ready() -> void:
	Talo.connection_restored.connect(_on_connection_restored)


func _handle_identify_success(alias: TaloPlayerAlias, socket_token: String = "") -> TaloPlayerAlias:
	if not await Talo.is_offline() and Talo.socket.is_identified():
		Talo.socket.reset_connection()

	Talo.current_alias = alias

	if not socket_token.is_empty():
		Talo.socket.set_socket_token(socket_token)

	identified.emit(Talo.current_alias)
	return Talo.current_alias


## Identify a player using a service (e.g. "username") and identifier (e.g. "bob").
func identify(service: String, identifier: String, claim_key: String = "") -> TaloPlayerAlias:
	identification_started.emit()

	if await Talo.is_offline():
		return await identify_offline(service, identifier)

	#	use the current player's key if one isn't supplied
	if claim_key.is_empty():
		claim_key = Talo.claim_key_manager.get_identify_key(service, identifier)

	var res := await client.make_request(
		HTTPClient.METHOD_POST,
		"/identify",
		{ service = service, identifier = identifier },
		TaloClaimKeyManager.build_headers(claim_key),
		false,
		null, # no identity yet
	)

	match res.status:
		200:
			var alias = TaloPlayerAlias.new(res.body.alias)
			Talo.claim_key_manager.save_key(
				alias.player.id,
				claim_key,
				alias.service,
				alias.identifier,
			)
			alias.write_offline_alias()
			return await _handle_identify_success(alias, res.body.socketToken)
		_:
			var error := TaloIdentifyError.from_response(res.body)
			if error.code != TaloIdentifyError.ErrorCode.INVALID_CLAIM_KEY:
				Talo.player_auth.session_manager.clear_session()
			identification_failed.emit(error)
			return null


## Identify a player using a Steam ticket.
func identify_steam(
	ticket: String,
	identity: String = "",
	claim_key: String = "",
) -> TaloPlayerAlias:
	if identity.is_empty():
		return await identify("steam", ticket, claim_key)

	return await identify("steam", "%s:%s" % [identity, ticket], claim_key)


## Identify a player using a Google Play Games auth code.
func identify_google_play_games(auth_code: String, claim_key: String = "") -> TaloPlayerAlias:
	return await identify("google_play_games", auth_code, claim_key)


## Identify a player using an Apple Game Center identity verification signature. Signature and salt
## must be base64 encoded.
func identify_game_center(
	public_key_url: String,
	signature: String,
	salt: String,
	timestamp: int,
	player_id: String,
	bundle_id: String,
	claim_key: String = "",
) -> TaloPlayerAlias:
	var identifier := JSON.stringify(
		{
			"publicKeyUrl": public_key_url,
			"signature": signature,
			"salt": salt,
			"timestamp": timestamp,
			"playerId": player_id,
			"bundleId": bundle_id,
		}
	)
	return await identify("game_center", identifier.uri_encode(), claim_key)


func _run_debounced_update() -> Variant:
	if Talo.identity_check() != OK:
		return null

	var res := await client.make_request(
		HTTPClient.METHOD_PATCH,
		"/%s" % Talo.current_player.id,
		{ props = Talo.current_player.get_serialized_props() },
	)

	match res.status:
		200:
			if is_instance_valid(Talo.current_alias.player):
				Talo.current_alias.player.update_from_raw_data(res.body.player)
			else:
				Talo.current_alias.player = TaloPlayer.new(res.body.player)

			Talo.current_alias.write_offline_alias()

			var rejected_props := TaloRejectedProp.from_response(res.body)
			return rejected_props
		_:
			return null


func _on_update_settled(success: bool, _operation_data: Variant) -> void:
	player_updated.emit(success)


func _build_update_result(success: bool, operation_data: Variant) -> Variant:
	if not success:
		return PlayerUpdateResult.new(false)
	return PlayerUpdateResult.new(true, operation_data)


## Flush and sync the player's current data with Talo.
func update() -> TaloPlayer:
	var data := await _run_debounced_update()
	if data == null:
		return null
	return Talo.current_player


## Queue a debounced update. The returned signal resolves with a PlayerUpdateResult.
func debounce_update() -> Signal:
	return _queue_update().settled


## Merge all of the data from player_id2 into player_id1 and delete player_id2.
func merge(player_id1: String, player_id2: String, options := MergeOptions.new()) -> TaloPlayer:
	var body := { playerId1 = player_id1, playerId2 = player_id2 }

	# if the second player has a claim key, it must be supplied
	var player2_claim_key := options.player2_claim_key
	if player2_claim_key.is_empty():
		player2_claim_key = Talo.claim_key_manager.get_player_key(player_id2)

	if not player2_claim_key.is_empty():
		body.player2ClaimKey = player2_claim_key

	var res := await client.make_request(HTTPClient.METHOD_POST, "/merge", body)

	match res.status:
		200:
			var player := TaloPlayer.new(res.body.player)
			_handle_merged_claim_key(player, player_id2, player2_claim_key)
			if options.post_merge_identity_service != "":
				var alias := player.get_alias(options.post_merge_identity_service)
				if alias != null:
					await identify(alias.service, alias.identifier)
			return player
		_:
			return null


## If the surviving player didn't have a key, it gets the merged one's key.
func _handle_merged_claim_key(
	player: TaloPlayer,
	merged_player_id: String,
	merged_key: String,
) -> void:
	if not merged_key.is_empty() and Talo.claim_key_manager.get_player_key(player.id).is_empty():
		Talo.claim_key_manager.save_key(player.id, merged_key)

	# the merged player's aliases belong to the surviving player now, so their keys follow
	var key_for_player := Talo.claim_key_manager.get_player_key(player.id)
	for alias in player.aliases:
		Talo.claim_key_manager.save_key(player.id, key_for_player, alias.service, alias.identifier)

	Talo.claim_key_manager.forget_player(merged_player_id)


## Get a player by their ID.
func find(player_id: String) -> TaloPlayer:
	var res := await client.make_request(HTTPClient.METHOD_GET, "/%s" % player_id)
	match res.status:
		200:
			return TaloPlayer.new(res.body.player)
		_:
			return null


## Generate a mostly-unique identifier.
func generate_identifier() -> String:
	# 12 lowercase hex chars
	return Crypto.new().generate_random_bytes(6).hex_encode()


## Attempt to identify a player when they're offline.
func identify_offline(service: String, identifier: String) -> TaloPlayerAlias:
	var offline_alias := TaloPlayerAlias.get_offline_alias()
	if offline_alias != null and offline_alias.matches_identify_request(service, identifier):
		return await _handle_identify_success(offline_alias)

	identification_failed.emit(TaloIdentifyError.from_response(null))
	return null


## Search for players by IDs, prop values and alias identifiers.
##
## A search returns at most 25 players, the most recently seen first.
## Returns null when the search fails.
func search(query: String) -> SearchPage:
	var encoded_query := query.strip_edges().uri_encode()
	var res := await client.make_request(HTTPClient.METHOD_GET, "/search?query=%s" % encoded_query)
	match res.status:
		200:
			var players: Array[TaloPlayer] = []
			players.assign(
				res.body.players.map(
					func(player: Dictionary):
						return TaloPlayer.new(player),
				)
			)
			return SearchPage.new(
				players,
				res.body.count,
				res.body.itemsPerPage,
				res.body.isLastPage,
			)
		_:
			return null


## Clears the current player identity. Pending events and continuity requests will also be cleared.
func clear_identity() -> void:
	if Talo.player_auth.session_manager.clear_session() == OK:
		identity_cleared.emit()


## Create a new socket token. The Talo socket will use this token to identify the player.
func create_socket_token() -> String:
	if Talo.identity_check() != OK:
		return ""

	var res := await client.make_request(HTTPClient.METHOD_POST, "/socket-token")
	match res.status:
		200:
			return res.body.socketToken
		_:
			return ""


func _on_connection_restored():
	await Talo.socket.reset_connection()
	if Talo.identity_check(false) == OK:
		var socket_token := await create_socket_token()
		Talo.socket.set_socket_token(socket_token)


class SearchPage:
	var players: Array[TaloPlayer]
	## The number of players the server counted for this search.
	var count: int
	var items_per_page: int
	var is_last_page: bool


	func _init(
		players: Array[TaloPlayer],
		count: int,
		items_per_page: int,
		is_last_page: bool,
	) -> void:
		self.players = players
		self.count = count
		self.items_per_page = items_per_page
		self.is_last_page = is_last_page


class MergeOptions:
	var post_merge_identity_service: String = ""
	var player2_claim_key: String = ""


class PlayerUpdateResult:
	var success: bool
	var rejected_props: Array[TaloRejectedProp]


	func _init(success: bool, rejected_props: Array[TaloRejectedProp] = []) -> void:
		self.success = success
		self.rejected_props = rejected_props

class_name NetSync
extends Node
## Network side of a race (server architecture, SPEC.md section 4).
## Host: drives remote players' cars with the inputs they send, and sends
## everyone car snapshots, race state and race events.
## Client: sends its own input every tick, shows the cars from the host's
## snapshots slightly in the past (so it can interpolate smoothly; cars near
## its own one are carried forward to the own car's time) and mirrors
## the host's race state into its own RaceManager.
## The node must have the same path on every machine.

## Host: a remote player left the race; their car needs a new driver.
signal remote_player_left(slot: int)

## Pos (3), rotation (4), velocity (3), throttle, steer.
const FLOATS_PER_CAR: int = 12

## Physics ticks between car snapshots (1 = 60 per second at 60 Hz).
@export var snapshot_interval_ticks: int = 1
## Seconds between race state updates (positions, lap times).
@export var race_state_interval: float = 0.1
## How far in the past clients show the other cars (s). Covers network jitter.
@export var interpolation_delay: float = 0.06

@export_group("Own car prediction")
## Client: drive this machine's own car locally so steering answers at once;
## the host's view of it then pulls it back gently.
@export var predict_own_car: bool = true
## Further than this from the host's (extrapolated) position, the car jumps there (m).
@export var correction_snap_distance: float = 5.0
## Position differences this small are left alone; extrapolating the host's
## position along a straight line is never exact in a bend (m).
@export var correction_dead_zone: float = 0.6
## Share of the remaining position difference removed per second.
@export var correction_position_rate: float = 4.0
## Share of the velocity difference removed per second.
@export var correction_velocity_rate: float = 1.5
## Heading differences smaller than this are left to the driver (degrees).
@export var correction_rotation_dead_zone: float = 12.0
## Share of the remaining heading difference removed per second.
@export var correction_rotation_rate: float = 2.0
## The host's state is carried forward at most this far to meet the prediction (s).
## A snapshot older than this is not applied to the own car: snapping to it
## is the lag teleport.
@export var max_prediction_lead: float = 0.4
## A position difference over stuck_distance that lasts this long (e.g. the
## two copies wedged on different sides of a post) also jumps (s, m).
@export var correction_stuck_seconds: float = 1.0
@export var correction_stuck_distance: float = 2.5

@export_group("Car contact")
## Client: the own car runs ahead of the host's newest state, while the other
## cars are shown slightly behind it. Other cars nearer than this to the own
## car are moved to the own car's time, so the two do not overlap or miss
## each other; over the blend distance they ease back into the past (m).
@export var time_match_distance: float = 10.0
@export var time_match_blend: float = 8.0
## Client: the own car does not collide with the other cars itself; the host
## decides every collision. While the host has the own car this close to
## another car, the corrections below take over from the gentle ones (m).
@export var contact_distance: float = 5.0
@export var contact_blend: float = 2.0
## Shares of the remaining position, velocity and heading difference removed
## per second during contact.
@export var contact_position_rate: float = 20.0
@export var contact_velocity_rate: float = 12.0
@export var contact_rotation_rate: float = 12.0
## Host: start without players who have not loaded the race by then (s).
@export var start_wait_timeout: float = 10.0
## Client: how quickly the clock estimate follows the host (0..1 per snapshot).
@export_range(0.01, 1.0, 0.01) var clock_smoothing: float = 0.1
@export var max_snapshots: int = 30

var _manager: RaceManager
var _cars: Array[Car] = []
var _slots: Array[int] = []
var _is_host: bool = false
## Seconds since this node started, on this machine.
var _clock: float = 0.0

# Host
var _remote_inputs: Dictionary = {}
var _expected_peers: Array[int] = []
var _ready_peers: Array[int] = []
var _started: bool = false
var _tick: int = 0
var _state_timer: float = 0.0

# Client
## [host_time, PackedFloat32Array] pairs, oldest first.
var _snapshots: Array = []
var _clock_offset: float = 0.0
var _has_clock: bool = false
var _puppet_inputs: Array[PlayerInput] = []
## True once anything has arrived from the host's race scene.
var _host_heard: bool = false
## Index into _cars of this machine's own, locally driven car (-1 = none).
var _predicted_index: int = -1
## Newest snapshot and the host clock it was taken at.
var _latest_snapshot: PackedFloat32Array = PackedFloat32Array()
var _latest_host_time: float = 0.0
## Metres of own-car disagreement a lag gap can explain. While this is left,
## the car is eased back instead of snapped.
var _correction_slack: float = 0.0
## Debug lag (Network.debug_lag): inputs and snapshots waiting to be delivered.
## Each entry has "due" (local clock, s) plus the packet fields.
var _held_inputs: Array[Dictionary] = []
var _held_snapshots: Array[Dictionary] = []
## Times the own car had to jump to the host's position (for tuning).
var correction_jumps: int = 0
var _stuck_time: float = 0.0
## Distance to the host's extrapolated position on the last tick (for tuning).
var last_correction_error: float = 0.0


## cars and slots are in the same order on every machine (grid order).
func setup(manager: RaceManager, cars: Array[Car], slots: Array[int]) -> void:
	_manager = manager
	_cars = cars
	_slots = slots
	_is_host = Network.is_host()
	Network.race_sync = self
	if _is_host:
		_setup_host()
	else:
		_setup_client()


# --- Host ----------------------------------------------------------------

func _setup_host() -> void:
	for i: int in _slots.size():
		var setup: PlayerSetup = GameState.players[_slots[i]]
		if setup.is_ai or setup.peer_id == Network.HOST_PEER_ID:
			continue
		var input: PlayerInput = PlayerInput.new()
		_remote_inputs[_slots[i]] = input
		_cars[i].input_source = input
		_expected_peers.append(setup.peer_id)
	for i: int in _cars.size():
		_cars[i].damage.changed.connect(_send_damage.bind(i))
	_manager.state_changed.connect(func(state: RaceManager.State) -> void: _send("_rx_state", [state]))
	_manager.countdown_tick.connect(func(left: int) -> void: _send("_rx_countdown", [left]))
	_manager.lap_completed.connect(_on_lap_completed)
	_manager.split_recorded.connect(func(racer: RacerState, delta: float) -> void:
		_send("_rx_split", [racer.player_index, delta]))
	_manager.racer_finished.connect(func(racer: RacerState) -> void:
		_send("_rx_finished", [racer.player_index, racer.finish_time, racer.did_not_finish]))
	_manager.overtake.connect(func(a: RacerState, b: RacerState) -> void:
		_send("_rx_overtake", [a.player_index, b.player_index]))
	multiplayer.peer_disconnected.connect(_on_peer_disconnected)
	# Clients faster than this machine have already reported in.
	for peer: int in Network.get_loaded_peers():
		_on_peer_loaded(peer)
	Network.race_loaded.connect(_on_peer_loaded)
	_check_start()


## Starts the countdown once every client has loaded the race.
func _check_start() -> void:
	if _started:
		return
	for peer: int in _expected_peers:
		if not _ready_peers.has(peer) and _clock < start_wait_timeout:
			return
	_started = true
	_manager.start_countdown()


func _physics_process(delta: float) -> void:
	_clock += delta
	if _is_host:
		_host_tick(delta)
	else:
		_client_tick()


func _host_tick(delta: float) -> void:
	_check_start()
	_release_held_inputs()
	_tick += 1
	if _tick % snapshot_interval_ticks == 0:
		var snapshot: Dictionary = {"host_time": _clock, "data": _build_snapshot()}
		if not _hold(_held_snapshots, snapshot):
			_send("_rx_snapshot", [snapshot["host_time"], snapshot["data"]])
	_release_held_snapshots()
	_state_timer -= delta
	if _state_timer <= 0.0:
		_state_timer = race_state_interval
		_send("_rx_race_state", [_manager.race_time, _manager.get_racer_data()])


func _build_snapshot() -> PackedFloat32Array:
	var data: PackedFloat32Array = PackedFloat32Array()
	for car: Car in _cars:
		var origin: Vector3 = car.global_position
		var rotation_quat: Quaternion = car.global_basis.get_rotation_quaternion()
		var velocity: Vector3 = car.get_velocity()
		data.append_array([
			origin.x, origin.y, origin.z, rotation_quat.x, rotation_quat.y, rotation_quat.z, rotation_quat.w,
			velocity.x, velocity.y, velocity.z, car.get_throttle(), car.get_steer(),
		])
	return data


## Sends an RPC to every client that has the race loaded. Reliability comes
## from the receiving method's @rpc annotation.
func _send(method: StringName, args: Array) -> void:
	# A client that just vanished stays listed until ENet notices; skip it.
	var connected: PackedInt32Array = multiplayer.get_peers()
	for peer: int in _ready_peers:
		if connected.has(peer):
			callv("rpc_id", [peer, method] + args)


func _send_damage(index: int) -> void:
	_send("_rx_damage", [index, _cars[index].damage.get_zones()])


func _on_lap_completed(racer: RacerState, lap_time: float, is_best: bool) -> void:
	_send("_rx_lap", [
		racer.player_index, lap_time, is_best, racer.laps_completed, racer.best_lap_time, racer.lap_start_time,
	])


func _on_peer_disconnected(peer_id: int) -> void:
	_drop_peer(peer_id)


func _drop_peer(peer_id: int) -> void:
	_ready_peers.erase(peer_id)
	_expected_peers.erase(peer_id)
	for i: int in _slots.size():
		var setup: PlayerSetup = GameState.players[_slots[i]]
		if _remote_inputs.has(_slots[i]) and setup.peer_id in [peer_id, 0]:
			_remote_inputs.erase(_slots[i])
			remote_player_left.emit(_slots[i])


## A client has the race loaded (reported through Network, which exists even
## while this machine is still loading). From now on it gets race updates.
func _on_peer_loaded(peer: int) -> void:
	if _ready_peers.has(peer):
		return
	_ready_peers.append(peer)
	# A late joiner still needs the current state and damage.
	callv("rpc_id", [peer, "_rx_state", _manager.state])
	for i: int in _cars.size():
		callv("rpc_id", [peer, "_rx_damage", i, _cars[i].damage.get_zones()])


## Host: a client went back to the lobby; the computer takes over its car.
## Called by Network, which receives the message.
## The player keeps their lobby slot: only this race's car changes driver.
func receive_left(peer: int) -> void:
	_drop_peer(peer)


## Host: one tick of a client's driving input, passed on by Network.
## A missing packet is not a released control: the last input stays until the
## next one arrives or the peer leaves.
## shortcut: a client that stops sending but stays connected keeps that input until ENet drops it, clear it sooner only if that car should stop first.
func receive_input(peer: int, throttle: float, brake: float, steer: float, handbrake: bool, reset_held: bool) -> void:
	var item: Dictionary = {
		"peer": peer, "throttle": throttle, "brake": brake, "steer": steer,
		"handbrake": handbrake, "reset": reset_held,
	}
	if not _hold(_held_inputs, item):
		_apply_remote_input(peer, throttle, brake, steer, handbrake, reset_held)


func _apply_remote_input(peer: int, throttle: float, brake: float, steer: float, handbrake: bool, reset_held: bool) -> void:
	var slot: int = Network.get_slot_of_peer(peer)
	if not _remote_inputs.has(slot):
		return
	var input: PlayerInput = _remote_inputs[slot]
	input.throttle = clampf(throttle, 0.0, 1.0)
	input.brake = clampf(brake, 0.0, 1.0)
	input.steer = clampf(steer, -1.0, 1.0)
	input.handbrake = handbrake
	input.update_reset(reset_held)


# --- Client --------------------------------------------------------------

func _setup_client() -> void:
	if predict_own_car:
		_predicted_index = _slots.find(Network.local_slot)
	for i: int in _cars.size():
		var input: PlayerInput = PlayerInput.new()
		_puppet_inputs.append(input)
		if i == _predicted_index:
			# Keeps its physics and this machine's input (set up by Race).
			_cars[i].apply_local_damage = false
		else:
			_cars[i].make_puppet(input)
	if _predicted_index >= 0:
		# Hitting the frozen copies of the other cars would bounce the own car
		# off immovable bodies in the wrong place and fight the host's result.
		for i: int in _cars.size():
			if i != _predicted_index:
				_cars[_predicted_index].ignore_car(_cars[i])
	Network.report_race_loaded()


## Client: leave the race while it goes on; the host hands the car to the computer.
func leave_race() -> void:
	if not _is_host and Network.is_online():
		Network.send_left_race()


func _client_tick() -> void:
	_release_held_snapshots()
	# Until the host has spoken, its race scene may not exist yet to receive inputs.
	if not Network.is_online() or not _host_heard:
		return
	_send_or_hold_input()
	_apply_snapshots()
	_correct_predicted_car(get_physics_process_delta_time())


func _send_or_hold_input() -> void:
	var input: PlayerInput = InputManager.get_input(0)
	var item: Dictionary = {
		"throttle": input.throttle, "brake": input.brake, "steer": input.steer,
		"handbrake": input.handbrake, "reset": input.is_reset_held(),
	}
	if not _hold(_held_inputs, item):
		Network.send_race_input(input)
	for held: Dictionary in _take_due(_held_inputs):
		var delayed: PlayerInput = PlayerInput.new()
		delayed.throttle = float(held["throttle"])
		delayed.brake = float(held["brake"])
		delayed.steer = float(held["steer"])
		delayed.handbrake = bool(held["handbrake"])
		delayed.update_reset(bool(held["reset"]))
		Network.send_race_input(delayed)


func _apply_snapshots() -> void:
	if _snapshots.is_empty():
		return
	var render_time: float = _clock + _clock_offset - interpolation_delay
	# Newest snapshot not after render_time, and the one after it.
	var older: Array = _snapshots[0]
	var newer: Array = _snapshots[0]
	for snapshot: Array in _snapshots:
		newer = snapshot
		if snapshot[0] > render_time:
			break
		older = snapshot
	var span: float = newer[0] - older[0]
	var weight: float = clampf((render_time - older[0]) / span, 0.0, 1.0) if span > 0.0 else 1.0
	var a: PackedFloat32Array = older[1]
	var b: PackedFloat32Array = newer[1]
	var car_count: int = mini(_cars.size(), mini(a.size(), b.size()) / FLOATS_PER_CAR)
	var own_car: Car = _cars[_predicted_index] if _predicted_index >= 0 else null
	var lead: float = _get_prediction_lead()
	for i: int in car_count:
		if i == _predicted_index:
			continue
		var base: int = i * FLOATS_PER_CAR
		var origin: Vector3 = _vec3(a, base).lerp(_vec3(b, base), weight)
		var rotation_quat: Quaternion = _quat(a, base + 3).slerp(_quat(b, base + 3), weight)
		if own_car != null and _latest_snapshot.size() >= base + FLOATS_PER_CAR:
			var ahead: Vector3 = _vec3(_latest_snapshot, base) + _vec3(_latest_snapshot, base + 7) * lead
			var distance: float = own_car.global_position.distance_to(ahead)
			var share: float = _get_nearness(distance, time_match_distance, time_match_blend)
			origin = origin.lerp(ahead, share)
			rotation_quat = rotation_quat.slerp(_quat(_latest_snapshot, base + 3), share)
		var car: Car = _cars[i]
		car.global_transform = Transform3D(Basis(rotation_quat), origin)
		car.puppet_velocity = _vec3(a, base + 7).lerp(_vec3(b, base + 7), weight)
		_puppet_inputs[i].throttle = lerpf(a[base + 10], b[base + 10], weight)
		_puppet_inputs[i].steer = lerpf(a[base + 11], b[base + 11], weight)
	# Snapshots older than the one in use are no longer needed.
	while _snapshots.size() > 2 and _snapshots[1][0] < render_time:
		_snapshots.pop_front()


## Client: keeps the locally driven car close to where the host has it.
## The host's newest state is a round trip behind this machine's inputs, so
## it is carried forward along its velocity before comparing.
func _correct_predicted_car(delta: float) -> void:
	if _predicted_index < 0 or _latest_snapshot.size() < (_predicted_index + 1) * FLOATS_PER_CAR:
		return
	var car: Car = _cars[_predicted_index]
	var racer: RacerState = _manager.find_racer_by_slot(_slots[_predicted_index])
	car.controls_enabled = _manager.state == RaceManager.State.RACING and (racer == null or not racer.finished)

	var base: int = _predicted_index * FLOATS_PER_CAR
	var host_velocity: Vector3 = _vec3(_latest_snapshot, base + 7)
	var host_rotation: Quaternion = _quat(_latest_snapshot, base + 3)
	var speed: float = maxf(host_velocity.length(), car.linear_velocity.length())
	var raw_lead: float = _get_snapshot_lead()
	# The capped lead cannot reach a snapshot this old. Pulling the car there
	# drops the player's control, so the local prediction stands.
	if raw_lead > max_prediction_lead:
		_correction_slack = maxf(_correction_slack, speed * (raw_lead - max_prediction_lead))
		_stuck_time = 0.0
		return
	_correction_slack = maxf(0.0, _correction_slack - maxf(speed, correction_snap_distance) * delta)
	var target: Vector3 = _vec3(_latest_snapshot, base) + host_velocity * raw_lead
	var error: Vector3 = target - car.global_position
	var current_rotation: Quaternion = car.global_basis.get_rotation_quaternion()
	var angle_error: float = rad_to_deg(current_rotation.angle_to(host_rotation))

	last_correction_error = error.length()
	var snap_distance: float = correction_snap_distance + _correction_slack
	var stuck_distance: float = correction_stuck_distance + _correction_slack
	_stuck_time = _stuck_time + delta if error.length() > stuck_distance else 0.0
	if error.length() > snap_distance or _stuck_time > correction_stuck_seconds:
		_stuck_time = 0.0
		car.global_transform = Transform3D(Basis(host_rotation), target)
		car.linear_velocity = host_velocity
		car.angular_velocity = Vector3.ZERO
		car.reset_physics_interpolation()
		correction_jumps += 1
		return
	var contact: float = _get_host_contact()
	var dead_zone: float = lerpf(correction_dead_zone, 0.0, contact)
	var position_rate: float = lerpf(correction_position_rate, contact_position_rate, contact)
	var velocity_rate: float = lerpf(correction_velocity_rate, contact_velocity_rate, contact)
	var rotation_dead_zone: float = lerpf(correction_rotation_dead_zone, 0.0, contact)
	var rotation_rate: float = lerpf(correction_rotation_rate, contact_rotation_rate, contact)
	var excess: float = error.length() - dead_zone
	if excess > 0.0:
		car.global_position += error.normalized() * excess * minf(1.0, position_rate * delta)
	# The snapshot's velocity and heading are from before the inputs still in
	# flight. Copying them while driving alone kicks the car sideways.
	if contact > 0.0:
		car.linear_velocity = car.linear_velocity.lerp(host_velocity, minf(1.0, velocity_rate * delta))
		if angle_error > rotation_dead_zone:
			var share: float = (angle_error - rotation_dead_zone) / angle_error
			var turn: float = minf(1.0, rotation_rate * delta) * share
			car.global_basis = Basis(current_rotation.slerp(host_rotation, turn))


## Debug lag: keep the packet until Network.debug_lag has passed. False means
## the caller delivers it now. Turning the lag off releases what is waiting.
func _hold(queue: Array[Dictionary], item: Dictionary) -> bool:
	var lag: float = maxf(Network.debug_lag, 0.0)
	if lag <= 0.0:
		return false
	item["due"] = _clock + lag
	queue.append(item)
	return true


func _take_due(queue: Array[Dictionary]) -> Array[Dictionary]:
	var ready: Array[Dictionary] = []
	var release_all: bool = Network.debug_lag <= 0.0
	var i: int = 0
	while i < queue.size():
		if release_all or float(queue[i]["due"]) <= _clock:
			ready.append(queue[i])
			queue.remove_at(i)
		else:
			i += 1
	return ready


func _release_held_inputs() -> void:
	for held: Dictionary in _take_due(_held_inputs):
		_apply_remote_input(
			int(held["peer"]), float(held["throttle"]), float(held["brake"]), float(held["steer"]),
			bool(held["handbrake"]), bool(held["reset"])
		)


func _release_held_snapshots() -> void:
	for held: Dictionary in _take_due(_held_snapshots):
		if _is_host:
			_send("_rx_snapshot", [held["host_time"], held["data"]])
		else:
			_accept_snapshot(float(held["host_time"]), held["data"] as PackedFloat32Array)


## Client: how far the host's newest state is carried forward to reach this
## machine's time (s). Capped; other cars use this.
func _get_prediction_lead() -> float:
	return minf(_get_snapshot_lead(), max_prediction_lead)


## Client: same distance with no cap. Above max_prediction_lead the newest
## snapshot is too old to correct the own car against (s).
func _get_snapshot_lead() -> float:
	var age: float = (_clock + _clock_offset) - _latest_host_time
	# Debug lag holds the input before it is sent and the snapshot before it
	# is shown. Neither wait is in the snapshot age or in ENet's round trip.
	return maxf(age, 0.0) + _get_round_trip() + maxf(Network.debug_lag, 0.0) * 2.0


## Client: 1 while the host has the own car touching another car, easing to 0
## over contact_blend.
func _get_host_contact() -> float:
	var own: Vector3 = _vec3(_latest_snapshot, _predicted_index * FLOATS_PER_CAR)
	var nearest: float = INF
	for i: int in _latest_snapshot.size() / FLOATS_PER_CAR:
		if i != _predicted_index:
			nearest = minf(nearest, own.distance_to(_vec3(_latest_snapshot, i * FLOATS_PER_CAR)))
	return _get_nearness(nearest, contact_distance, contact_blend)


## 1 up to near, falling to 0 over blend beyond it.
func _get_nearness(distance: float, near: float, blend: float) -> float:
	return 1.0 - clampf((distance - near) / maxf(blend, 0.001), 0.0, 1.0)


## Client: round trip time to the host in seconds (0 if unknown).
func _get_round_trip() -> float:
	var enet: ENetMultiplayerPeer = multiplayer.multiplayer_peer as ENetMultiplayerPeer
	if enet == null:
		return 0.0
	var host: ENetPacketPeer = enet.get_peer(Network.HOST_PEER_ID)
	if host == null:
		return 0.0
	return host.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME) / 1000.0


func _vec3(data: PackedFloat32Array, index: int) -> Vector3:
	return Vector3(data[index], data[index + 1], data[index + 2])


func _quat(data: PackedFloat32Array, index: int) -> Quaternion:
	return Quaternion(data[index], data[index + 1], data[index + 2], data[index + 3]).normalized()


@rpc("authority", "call_remote", "unreliable_ordered")
func _rx_snapshot(host_time: float, data: PackedFloat32Array) -> void:
	var item: Dictionary = {"host_time": host_time, "data": data}
	if not _hold(_held_snapshots, item):
		_accept_snapshot(host_time, data)


func _accept_snapshot(host_time: float, data: PackedFloat32Array) -> void:
	_host_heard = true
	var offset: float = host_time - _clock
	_clock_offset = lerpf(_clock_offset, offset, clock_smoothing) if _has_clock else offset
	_has_clock = true
	_snapshots.append([host_time, data])
	if _snapshots.size() > max_snapshots:
		_snapshots.pop_front()
	_latest_snapshot = data
	_latest_host_time = host_time


@rpc("authority", "call_remote", "unreliable_ordered")
func _rx_race_state(race_time: float, data: PackedFloat32Array) -> void:
	_manager.apply_remote_racers(race_time, data)


@rpc("authority", "call_remote", "reliable")
func _rx_state(state: int) -> void:
	# The host sends its state first thing after hearing we have loaded.
	_host_heard = true
	_manager.apply_remote_state(state as RaceManager.State)


@rpc("authority", "call_remote", "reliable")
func _rx_countdown(seconds_left: int) -> void:
	_manager.countdown_tick.emit(seconds_left)


@rpc("authority", "call_remote", "reliable")
func _rx_lap(slot: int, lap_time: float, is_best: bool, laps: int, best: float, lap_start: float) -> void:
	var racer: RacerState = _manager.find_racer_by_slot(slot)
	if racer == null:
		return
	racer.laps_completed = laps
	racer.best_lap_time = best
	racer.last_lap_time = lap_time
	racer.lap_start_time = lap_start
	_manager.lap_completed.emit(racer, lap_time, is_best)


@rpc("authority", "call_remote", "reliable")
func _rx_split(slot: int, delta: float) -> void:
	var racer: RacerState = _manager.find_racer_by_slot(slot)
	if racer != null:
		_manager.split_recorded.emit(racer, delta)


@rpc("authority", "call_remote", "reliable")
func _rx_finished(slot: int, finish_time: float, did_not_finish: bool) -> void:
	var racer: RacerState = _manager.find_racer_by_slot(slot)
	if racer == null:
		return
	racer.finished = true
	racer.finish_time = finish_time
	racer.did_not_finish = did_not_finish
	_manager.racer_finished.emit(racer)


@rpc("authority", "call_remote", "reliable")
func _rx_overtake(overtaker_slot: int, overtaken_slot: int) -> void:
	var overtaker: RacerState = _manager.find_racer_by_slot(overtaker_slot)
	var overtaken: RacerState = _manager.find_racer_by_slot(overtaken_slot)
	if overtaker != null and overtaken != null:
		_manager.overtake.emit(overtaker, overtaken)


@rpc("authority", "call_remote", "reliable")
func _rx_damage(index: int, zones: PackedFloat32Array) -> void:
	if index < _cars.size():
		_cars[index].damage.set_zones(zones)

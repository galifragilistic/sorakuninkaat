class_name AiDriver
extends Node
## Computer driver: steers its car along the track's centre line
## (SPEC.md section 4), slows down for corners, goes around objects placed
## on the road and recovers when stuck.
## Add it as a child of a Car and call setup().

@export_group("Steering")
## Distance ahead on the track that the car aims at, plus seconds of travel.
@export var look_ahead_distance: float = 7.0
@export var look_ahead_time: float = 0.45
## Angle to the aim point (degrees) that gives full steering lock.
@export var full_steer_angle: float = 22.0

@export_group("Speed")
## How far ahead corners are judged, in seconds of travel plus a base distance.
@export var corner_look_time: float = 1.1
@export var corner_look_distance: float = 12.0
## Change of road direction (degrees) over that distance that counts as a hairpin.
@export var sharp_corner_angle: float = 70.0
## Speed through a hairpin on a surface with grip 1.0 (m/s).
@export var hairpin_speed: float = 11.0
## Brake when this much faster than the target speed (m/s).
@export var brake_margin: float = 3.0
## 1.0 = drives at the limit; lower values lift earlier everywhere.
@export_range(0.5, 1.0, 0.01) var skill: float = 0.9

@export_group("Avoidance")
## Seconds of travel past the steering look-ahead that obstacles are planned for.
@export var avoid_look_time: float = 0.9
## Space kept between the car's body and an obstacle (m).
@export var avoid_clearance: float = 0.45
## Sideways shift per metre of travel that slows the car to hairpin speed.
@export_range(0.15, 1.5, 0.01) var avoid_weave: float = 0.4

@export_group("Recovery")
@export var stuck_speed: float = 1.5
@export var stuck_time: float = 1.2
@export var reverse_time: float = 1.1
## Put the car back on the road after this many failed reversing attempts,
## or when it is further than this from the centre line (in road widths).
@export var max_reverse_attempts: int = 2
@export var lost_distance_road_widths: float = 3.5
@export var respawn_height: float = 0.6
## A car on the ground this far above or below its road has fallen off it (m).
@export var lost_height: float = 5.0
## Counts as stuck when it has not got this far along the road (m)...
@export var min_progress: float = 4.0
## ...in this many seconds.
@export var progress_check_time: float = 2.5

var input: PlayerInput = PlayerInput.new()

## A prop this far above or below the road is not standing on it (bridges).
const ROAD_HEIGHT_MATCH: float = 2.5
## Added to half the wheel track so the body, not only the tyres, clears.
const BODY_OVERHANG: float = 0.25
## A free strip of road narrower than this is not a way past (m).
const MIN_GAP: float = 0.35

var _car: Car
var _track: Track
## Objects on the road: x = lap offset, y = lateral (right positive),
## z = half length along the road, w = half width across it.
var _blocks: PackedVector4Array = PackedVector4Array()
var _offset: float = 0.0
var _stuck_timer: float = 0.0
var _reverse_timer: float = 0.0
var _reverse_attempts: int = 0
var _progress_timer: float = 0.0
var _progress_from: float = 0.0


func setup(car: Car, track: Track) -> void:
	_car = car
	_track = track
	_offset = track.get_offset_at(car.global_position)
	_progress_from = _offset
	car.input_source = input
	_collect_blocks()


func _physics_process(delta: float) -> void:
	if _car == null or not _car.controls_enabled:
		return
	_offset = _track.get_offset_near(_car.global_position, _offset)
	var velocity: Vector3 = _car.get_velocity()
	var speed: float = velocity.length()

	if _reverse_timer > 0.0:
		_reverse_timer -= delta
		_drive_reverse()
		return
	if _update_stuck(speed, delta):
		return

	# Steering: aim further down the road, moved sideways to pass obstacles.
	var avoid: Vector3 = _avoidance(speed)
	var aim: Vector3 = _track.get_position_at(_offset + avoid.z)
	aim += _track.get_right_at(_offset + avoid.z) * avoid.x
	var to_aim: Vector3 = aim - _car.global_position
	to_aim.y = 0.0
	var forward: Vector3 = -_car.global_basis.z
	forward.y = 0.0
	var angle: float = rad_to_deg(forward.normalized().signed_angle_to(to_aim.normalized(), Vector3.UP))
	# A positive angle means the aim point is to the left.
	input.steer = clampf(-angle / full_steer_angle, -1.0, 1.0)

	# Speed: the sharper the road bends ahead, the lower the target.
	var here: Vector3 = _track.get_direction_at(_offset + look_ahead_distance)
	var ahead: Vector3 = _track.get_direction_at(_offset + corner_look_distance + speed * corner_look_time)
	var bend: float = clampf(rad_to_deg(here.angle_to(ahead)) / sharp_corner_angle, 0.0, 1.0)
	var surface: SurfaceData = _car.get_current_surface()
	var grip: float = sqrt(surface.grip) if surface != null else 1.0
	var target: float = lerpf(_car.get_top_speed(), hairpin_speed * grip, bend) * skill
	if avoid.y > 0.0:
		target = minf(target, lerpf(_car.get_top_speed(), hairpin_speed * grip, avoid.y) * skill)

	input.throttle = 1.0 if speed < target else 0.0
	input.brake = 1.0 if speed > target + brake_margin and speed > stuck_speed * 3.0 else 0.0
	input.handbrake = false


## Objects placed on the road, in the road's own frame. Off-road scenery is left out.
func _collect_blocks() -> void:
	_blocks = PackedVector4Array()
	for child: Node in _track.get_children():
		var scenery: TrackScenery = child as TrackScenery
		if scenery == null:
			continue
		for prop: Vector4 in scenery.props:
			var kind: int = roundi(prop.x)
			var round_shape: bool = (
				kind == TrackDesign.Prop.TREE
				or kind == TrackDesign.Prop.ROCK
				or kind == TrackDesign.Prop.TIRES
			)
			_add_block(scenery, Vector3(prop.y, 0.0, prop.z), prop.w, TrackDesign.PROP_SIZES[kind], round_shape)
		var container_size: Vector3 = scenery.long_container_size
		for stack: Vector4 in scenery.long_containers:
			_add_block(scenery, Vector3(stack.x, 0.0, stack.y), stack.z, container_size, false)


func _add_block(scenery: TrackScenery, local_pos: Vector3, yaw: float, size: Vector3, round_shape: bool) -> void:
	var origin: Vector3 = scenery.to_global(local_pos)
	# shortcut: closest centre line wins when two roads run close, upgrade if a prop stores its lap offset.
	var offset: float = _track.get_offset_at(origin)
	var road: Vector3 = _track.get_position_at(offset)
	if absf(road.y - _track.get_ground_height(origin)) > ROAD_HEIGHT_MATCH:
		return
	var right: Vector3 = _track.get_right_at(offset)
	var forward: Vector3 = _track.get_direction_at(offset)
	var delta: Vector3 = origin - road
	delta.y = 0.0
	var lateral: float = delta.dot(right)
	var across: float
	var along: float
	if round_shape:
		across = size.x * 0.5
		along = across
	else:
		var basis: Basis = scenery.global_basis * Basis(Vector3.UP, yaw)
		across = absf(right.dot(basis.x)) * size.x * 0.5 + absf(right.dot(basis.z)) * size.z * 0.5
		along = absf(forward.dot(basis.x)) * size.x * 0.5 + absf(forward.dot(basis.z)) * size.z * 0.5
	if absf(lateral) - across > _track.road_width * 0.5:
		return
	_blocks.append(Vector4(offset, lateral, along, across))


## x = lateral aim (m), y = how hard to slow (0..1), z = aim distance (m).
func _avoidance(speed: float) -> Vector3:
	var aim_distance: float = look_ahead_distance + speed * look_ahead_time
	if _blocks.is_empty():
		return Vector3(0.0, 0.0, aim_distance)
	var preview: float = aim_distance + speed * avoid_look_time
	var behind: float = _car.wheel_base
	var road_limit: float = _track.road_width * 0.5 - (_car.track_width * 0.5 + BODY_OVERHANG)
	if road_limit < MIN_GAP:
		return Vector3(0.0, 0.0, aim_distance)
	var length: float = _track.get_length()
	var gaps: Array[Vector2] = [Vector2(-road_limit, road_limit)]
	var nearest_front: float = INF
	for block: Vector4 in _blocks:
		var ahead: float = fposmod(block.x - _offset + length * 0.5, length) - length * 0.5
		var front: float = ahead - block.z
		var back: float = ahead + block.z
		if back < -behind or front > preview:
			continue
		var lo: float = block.y - block.w - avoid_clearance
		var hi: float = block.y + block.w + avoid_clearance
		if hi < -road_limit or lo > road_limit:
			continue
		gaps = _cut_gaps(gaps, lo, hi)
		if front > -1.0:
			nearest_front = minf(nearest_front, maxf(front, 0.0))
	if nearest_front == INF:
		return Vector3(0.0, 0.0, aim_distance)
	if gaps.is_empty():
		var blocked_aim: float = aim_distance
		if nearest_front < aim_distance:
			blocked_aim = maxf(nearest_front - behind, look_ahead_distance * 0.5)
		return Vector3(0.0, 1.0, blocked_aim)
	var center: Vector3 = _track.get_position_at(_offset)
	var car_lateral: float = (_car.global_position - center).dot(_track.get_right_at(_offset))
	var chosen: float = _pick_lateral(gaps, car_lateral)
	# Braking only for the extra move past simply returning to the centre line.
	var extra: float = maxf(absf(chosen - car_lateral) - absf(car_lateral), 0.0)
	var aim_at: float = aim_distance
	if extra > MIN_GAP and nearest_front < aim_distance:
		aim_at = maxf(nearest_front - behind, look_ahead_distance * 0.5)
	var weave: float = extra / maxf(nearest_front, 4.0)
	return Vector3(chosen, clampf(weave / avoid_weave, 0.0, 1.0), aim_at)


func _cut_gaps(gaps: Array[Vector2], lo: float, hi: float) -> Array[Vector2]:
	var result: Array[Vector2] = []
	for gap: Vector2 in gaps:
		if hi <= gap.x or lo >= gap.y:
			result.append(gap)
		else:
			if lo - gap.x >= MIN_GAP:
				result.append(Vector2(gap.x, lo))
			if gap.y - hi >= MIN_GAP:
				result.append(Vector2(hi, gap.y))
	return result


## The free gap the car is already in, else the nearest one, aiming back toward the centre.
func _pick_lateral(gaps: Array[Vector2], prefer: float) -> float:
	var best_gap: Vector2 = gaps[0]
	var best_score: float = INF
	for gap: Vector2 in gaps:
		var outside: float = (
			0.0 if prefer >= gap.x and prefer <= gap.y else minf(absf(prefer - gap.x), absf(prefer - gap.y))
		)
		var score: float = outside * 8.0 + absf(clampf(0.0, gap.x, gap.y))
		if score < best_score:
			best_score = score
			best_gap = gap
	return clampf(0.0, best_gap.x, best_gap.y)


## Returns true while a recovery action has taken over the controls.
func _update_stuck(speed: float, delta: float) -> bool:
	var lost_distance: float = _track.road_width * lost_distance_road_widths
	if _track.get_distance_to_centerline(_car.global_position) > lost_distance:
		_respawn()
		return true
	# Fell off a bridge onto a road below, or similar.
	var road_height: float = _track.get_position_at(_offset).y
	if _car.is_grounded() and absf(_car.global_position.y - road_height) > lost_height:
		_respawn()
		return true
	var stalled: bool = false
	# Standing still against something...
	if speed > stuck_speed:
		_stuck_timer = 0.0
	else:
		_stuck_timer += delta
		if _stuck_timer >= stuck_time:
			_stuck_timer = 0.0
			stalled = true
	# ...or rocking back and forth without getting anywhere.
	_progress_timer += delta
	if _progress_timer >= progress_check_time:
		var length: float = _track.get_length()
		var advanced: float = fposmod(_offset - _progress_from + length * 0.5, length) - length * 0.5
		_progress_timer = 0.0
		_progress_from = _offset
		if advanced < min_progress:
			stalled = true
		elif advanced > min_progress * 3.0:
			_reverse_attempts = 0
	if not stalled:
		return false
	if _reverse_attempts >= max_reverse_attempts:
		_respawn()
	else:
		_reverse_attempts += 1
		_reverse_timer = reverse_time
	return true


func _drive_reverse() -> void:
	input.throttle = 0.0
	# Below walking pace the brake input is reverse gear.
	input.brake = 1.0
	input.steer = -input.steer if absf(input.steer) > 0.1 else 0.0
	input.handbrake = false


func _respawn() -> void:
	_reverse_attempts = 0
	_stuck_timer = 0.0
	_progress_timer = 0.0
	_progress_from = _offset
	var origin: Vector3 = _track.get_position_at(_offset) + Vector3.UP * respawn_height
	_car.global_transform = Transform3D(Basis.looking_at(_track.get_direction_at(_offset), Vector3.UP), origin)
	_car.linear_velocity = Vector3.ZERO
	_car.angular_velocity = Vector3.ZERO
	_car.reset_physics_interpolation()

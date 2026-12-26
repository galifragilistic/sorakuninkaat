class_name NetLagPanel
extends TuningPanel
## Debug panel for a network race (F1): adds delay on this machine to the
## race inputs and car snapshots, each way. Closing the panel keeps the delay.

const LAG: String = "lag"


func _get_title() -> String:
	return tr("VIIVE · F1")


func _get_rows() -> Array:
	return [[LAG, "Viive suuntaansa (ms)", 0.0, 1000.0, 10.0]]


func _read(_key: String) -> float:
	return Network.debug_lag * 1000.0


func _write(_key: String, value: float) -> void:
	Network.debug_lag = value / 1000.0


func _get_default(_key: String) -> Variant:
	return 0.0


func _get_telemetry() -> String:
	var sync: NetSync = Network.race_sync
	if sync == null or not is_instance_valid(sync):
		return ""
	return tr("Korjausvirhe %s m, hyppyjä %s") % [snappedf(sync.last_correction_error, 0.1), sync.correction_jumps]

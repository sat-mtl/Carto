extends MarginContainer

const send_timeout_ms := 2000
const reconnect_interval_ms := 500
const send_chunk_size := 262144

var is_active = false:
	set(val):
		is_active = val
		# if we were inactive for a long time we may need to reconnect.
		needs_reconnection = true
		%ActiveToggle.set_pressed_no_signal(val)
var undo_manager
var tcp_sender: StreamPeerTCP = StreamPeerTCP.new()
var needs_reconnection = true
var send_thread : Thread
var tcp_status: int = StreamPeerTCP.STATUS_NONE
# number of ms elapsed since the last connection attempt
var last_connection_attempt := 0
var sender_semaphore := Semaphore.new()
var frame_queue := []
var frame_queue_mutex := Mutex.new()
var should_exit_mutex := Mutex.new()
var should_exit = false

## The property is true if the node only exists in memory while waiting
## to be reinstated by a redo.
var is_removed: int:
	set(val):
		is_removed = val
		stop_thread()
		if val:
			tcp_sender.disconnect_from_host()
			tcp_status = StreamPeerTCP.STATUS_NONE
		else:
			needs_reconnection = true
			start_thread()

func push_frame(frame: PackedByteArray):
	# don't infinitely accumulate stale frames to avoid out of memory errors.
	if queue_size() >= 1:
		#print("no place in queue")
		return
	frame_queue_mutex.lock()
	frame_queue.push_back(frame)
	frame_queue_mutex.unlock()
	sender_semaphore.post()

func pop_frame():
	frame_queue_mutex.lock()
	var frame = frame_queue.pop_back()
	frame_queue_mutex.unlock()
	return frame

func queue_size():
	frame_queue_mutex.lock()
	var q_size := frame_queue.size()
	frame_queue_mutex.unlock()
	return q_size

func exit_requested() -> bool:
	should_exit_mutex.lock()
	var result: bool = should_exit
	should_exit_mutex.unlock()
	return result

func put_data_non_blocking(point_frame:PackedByteArray, timeout_ms:int) -> bool:
	var start_send := Time.get_ticks_msec()
	var to_send := point_frame.size()
	var sent := 0
	while sent < to_send:
		if exit_requested() or Time.get_ticks_msec() - start_send > timeout_ms:
			return false
		var chunk := point_frame.slice(sent, mini(sent + send_chunk_size, to_send))
		var result := tcp_sender.put_partial_data(chunk)
		if result[0] != Error.OK:
			return false
		if result[1] > 0:
			sent += result[1]
		else:
			OS.delay_usec(500)
	return true

# the behaviour of this is to try to reconnect every 500ms if the connection
# is not active anymore or if an explicit need for reconnection if flagged.
func update_connection() -> bool:
	# this poll seems important to keep the connection up and running
	tcp_sender.poll()
	var status := tcp_sender.get_status()
	var is_down := status == StreamPeerTCP.STATUS_NONE or status == StreamPeerTCP.STATUS_ERROR
	var can_retry := Time.get_ticks_msec() - last_connection_attempt >= reconnect_interval_ms
	if needs_reconnection or (is_down and can_retry):
		needs_reconnection = false
		last_connection_attempt = Time.get_ticks_msec()
		tcp_sender.disconnect_from_host()
		if tcp_sender.connect_to_host(output_ip, output_port) == Error.OK:
			tcp_sender.set_no_delay(true)
			tcp_sender.poll()
		status = tcp_sender.get_status()
	tcp_status = status
	return status == StreamPeerTCP.STATUS_CONNECTED

func send(combined_point_cloud:PackedByteArray):
	if not update_connection():
		return
	# frame the message with a 32 bit int
	var point_cloud_frame := PackedByteArray()
	point_cloud_frame.resize(4)
	point_cloud_frame.encode_u32(0, len(combined_point_cloud))
	point_cloud_frame.append_array(combined_point_cloud)
	if not put_data_non_blocking(point_cloud_frame, send_timeout_ms):
		# disconnect on timeout, it resets the message framing so that
		# receivers are not still stuck in the middle of receiving a frame.
		tcp_sender.disconnect_from_host()
		tcp_status = StreamPeerTCP.STATUS_NONE

var output_port: int = 9898:
	set(port):
		%PortSpinBoxEdit.value = port
		output_port = port
var output_ip: String = "127.0.0.1"
var ip_regex = RegEx.new()
@export
var output_num: int

## Use this when loading a save or forcibly setting the port and ip from external
## values. This enforces the same validations as changing the ui values and
## forces a reconnection
func set_port_and_ip(port:int, ip:String):
	_on_port_spinbox_value_changed(port)
	%IPLineEdit.validate(ip)

func send_loop():
	while true:
		sender_semaphore.wait() # Wait until posted.
		if exit_requested():
			return
		while queue_size():
			var frame = pop_frame()
			# guard against a weird Nil bug, maybe ??
			if frame is PackedByteArray:
				send(frame)

func stop_thread():
	if send_thread == null:
		return
	should_exit_mutex.lock()
	should_exit = true
	should_exit_mutex.unlock()
	sender_semaphore.post()
	if send_thread.is_started():
		send_thread.wait_to_finish()
	send_thread = null
	should_exit_mutex.lock()
	should_exit = false
	should_exit_mutex.unlock()
	frame_queue_mutex.lock()
	frame_queue.clear()
	frame_queue_mutex.unlock()

func start_thread():
	stop_thread()
	send_thread = Thread.new()
	send_thread.start(send_loop)

func _exit_tree() -> void:
	stop_thread()

func _ready() -> void:
	ip_regex.compile("^((25[0-5]|(2[0-4]|1\\d|[1-9]|)\\d)\\.?\\b){4}$")
	start_thread()

func _process(_delta):
	match tcp_status:
		StreamPeerTCP.STATUS_NONE, StreamPeerTCP.STATUS_ERROR:
			%StatusLed.color = Color(1,0,0)
		StreamPeerTCP.STATUS_CONNECTING:
			%StatusLed.color = Color(1,1,0)
		StreamPeerTCP.STATUS_CONNECTED:
			%StatusLed.color = Color(0,1,0)

func _on_port_spinbox_value_changed(value: float) -> void:
	# minimum and maximum ports are handled in the spinbox's properties
	var old_port = output_port
	undo_manager.add_to_stack(
		"network_output_set_ip " + str(output_num),
		func():
			@warning_ignore("narrowing_conversion")
			self.output_port = value
			%PortSpinBoxEdit.set_value_no_signal(value)
			needs_reconnection = true,
		func():
			self.output_port = old_port
			%PortSpinBoxEdit.set_value_no_signal(old_port)
			needs_reconnection = true
	)

func _on_ip_line_edit_valid_change(new_output_ip: String) -> void:
	var old_ip = output_ip
	undo_manager.add_to_stack(
		"network_output_set_ip " + str(output_num),
		func():
			@warning_ignore("narrowing_conversion")
			self.output_ip = new_output_ip
			%IPLineEdit.validate_no_signal(new_output_ip)
			needs_reconnection = true,
		func():
			self.output_ip = old_ip
			%IPLineEdit.validate_no_signal(old_ip)
			needs_reconnection = true
	)

func _on_active_toggle_toggled(toggled_on: bool) -> void:
	undo_manager.add_to_stack("toggle network active",
		func():
			is_active = toggled_on
			%ActiveToggle.set_pressed_no_signal(toggled_on),
		func():
			is_active = not toggled_on
			%ActiveToggle.set_pressed_no_signal(not toggled_on)
	)

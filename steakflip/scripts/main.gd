extends Control

# ── Constants ─────────────────────────────────────────────────────────────────
const NUM_FLIPS      := 4
const ROUND_DURATION := 4.0    # seconds for demo and mimic windows
const PERFECT_WINDOW := 0.050  # ±50 ms
const GOOD_WINDOW    := 0.100  # ±100 ms

# Timeline pixel geometry (relative to the Timeline Control node)
const TL_LEFT := 100.0   # x-offset to the left edge of the strip
const TL_W    := 1080.0  # pixel width of the strip

const DONENESS_ORDERS: Array[String] = ["Rare", "Medium", "Well Done"]
const SCORE_PERFECT  := 100
const SCORE_GOOD     := 50

# ── Colours ───────────────────────────────────────────────────────────────────
const COL_TARGET  := Color(1.00, 0.85, 0.10, 1.0)   # yellow markers (demo)
const COL_TARGET_DIM := Color(1.00, 0.85, 0.10, 0.25) # faded during mimic
const COL_PLAYER  := Color(0.40, 0.70, 1.00, 0.90)  # blue player marks
const COL_PERFECT := Color(1.00, 0.92, 0.10, 1.0)
const COL_GOOD    := Color(0.40, 1.00, 0.40, 1.0)
const COL_MISS    := Color(1.00, 0.30, 0.30, 1.0)

const COL_STEAK_RAW    := Color(0.77, 0.31, 0.31, 1.0)
const COL_STEAK_COOKED := Color(0.35, 0.19, 0.08, 1.0)

# ── State machine ─────────────────────────────────────────────────────────────
enum GameState { IDLE, DEMO, MIMIC, RESULTS }
var state := GameState.IDLE

# ── Round data ────────────────────────────────────────────────────────────────
var current_order := "Medium"
var target_times:  Array[float] = []   # 6 sorted random times in [0.3, 3.7]
var player_times:  Array[float] = []   # player press times (mimic phase)
var flip_results:  Array[String] = []
var score          := 0

var phase_start    := 0.0  # Time.get_ticks_msec()/1000 at phase start
var demo_flip_idx  := 0
var cuts_done      := 0    # successful cuts only (Perfect or Good)

# Guards against stale coroutines when the player retries mid-round
var _seq_id        := 0

# Dynamically created marker nodes
var _target_nodes: Array[ColorRect] = []
var _player_nodes: Array[ColorRect] = []

# ── Node references ───────────────────────────────────────────────────────────
@onready var timeline:        Control    = $Timeline
@onready var order_label:     Label      = $OrderBanner/OrderLabel
# Four steak quarters — displaced outward one at a time as the player cuts
@onready var steak_tl: ColorRect = $SteakArea/SteakTL
@onready var steak_tr: ColorRect = $SteakArea/SteakTR
@onready var steak_bl: ColorRect = $SteakArea/SteakBL
@onready var steak_br: ColorRect = $SteakArea/SteakBR
@onready var target_markers:  Control    = $Timeline/TargetMarkers
@onready var player_markers:  Control    = $Timeline/PlayerMarkers
@onready var playhead:        ColorRect  = $Timeline/Playhead
@onready var flips_label:     Label      = $FlipsLabel
@onready var score_label:     Label      = $ScoreLabel
@onready var feedback_label:  Label      = $FeedbackLabel
@onready var countdown_label: Label      = $CountdownLabel
@onready var prompt_label:    Label      = $PromptLabel
@onready var feedback_timer:  Timer      = $FeedbackTimer
@onready var results_panel:   Panel      = $ResultsPanel
@onready var result_score_lbl:     Label = $ResultsPanel/Margin/VBox/ResultScore
@onready var result_grade_lbl:     Label = $ResultsPanel/Margin/VBox/ResultGrade
@onready var result_breakdown_lbl: Label = $ResultsPanel/Margin/VBox/ResultBreakdown
@onready var retry_button:    Button     = $ResultsPanel/Margin/VBox/RetryButton
@onready var next_button:     Button     = $ResultsPanel/Margin/VBox/NextButton
@onready var tick_player:     AudioStreamPlayer = $TickPlayer
@onready var sizzle_player:   AudioStreamPlayer = $SizzlePlayer

# ── Lifecycle ─────────────────────────────────────────────────────────────────

func _ready() -> void:
	tick_player.stream   = _build_tick()
	sizzle_player.stream = _build_sizzle()
	feedback_timer.timeout.connect(_clear_feedback)
	retry_button.pressed.connect(_start_round)
	next_button.pressed.connect(_pick_order_and_start)
	_setup_grid()
	_pick_order_and_start()

# Draw permanent half-second grid lines and labels on the timeline strip.
# Called once on startup since the grid never changes between rounds.
func _setup_grid() -> void:
	var t := 0.5
	while t <= ROUND_DURATION + 0.001:
		var px := TL_LEFT + (t / ROUND_DURATION) * TL_W
		var is_whole := fmod(t + 0.001, 1.0) < 0.002  # true for 1.0, 2.0, 3.0, 4.0

		var line := ColorRect.new()
		# Whole-second marks are slightly brighter
		line.color = Color(0.55, 0.50, 0.32, 0.55) if is_whole \
				else Color(0.40, 0.36, 0.24, 0.30)
		line.offset_left   = px - 1.0
		line.offset_top    = 10.0
		line.offset_right  = px + 1.0
		line.offset_bottom = 64.0
		timeline.add_child(line)

		# Only label whole-second marks to keep it readable
		if is_whole:
			var lbl := Label.new()
			lbl.text = str(int(round(t))) + "s"
			lbl.add_theme_font_size_override("font_size", 13)
			lbl.add_theme_color_override("font_color", Color(0.62, 0.57, 0.42, 0.70))
			lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
			lbl.offset_left   = px - 16.0
			lbl.offset_top    = 65.0
			lbl.offset_right  = px + 16.0
			lbl.offset_bottom = 82.0
			timeline.add_child(lbl)

		t += 0.5

# ── Per-frame update ──────────────────────────────────────────────────────────
func _process(_delta: float) -> void:
	match state:
		GameState.DEMO:
			var elapsed  := _elapsed()
			var progress := clampf(elapsed / ROUND_DURATION, 0.0, 1.0)
			_set_playhead(progress)
			# Fire demo ticks that have become due
			while demo_flip_idx < target_times.size() \
					and elapsed >= target_times[demo_flip_idx]:
				_fire_demo_tick(demo_flip_idx)
				demo_flip_idx += 1

		GameState.MIMIC:
			var elapsed  := _elapsed()
			var progress := clampf(elapsed / ROUND_DURATION, 0.0, 1.0)
			_set_playhead(progress)
			# Auto-end if time expired and player hasn't finished
			if elapsed >= ROUND_DURATION + 0.35 \
					and player_times.size() < NUM_FLIPS:
				_end_mimic()

# ── Round setup ───────────────────────────────────────────────────────────────
func _pick_order_and_start() -> void:
	current_order = DONENESS_ORDERS[randi() % DONENESS_ORDERS.size()]
	_start_round()

func _start_round() -> void:
	_seq_id += 1
	state = GameState.IDLE

	score = 0
	target_times.clear()
	player_times.clear()
	flip_results.clear()
	_clear_markers()
	_reset_steak()

	results_panel.visible = false
	feedback_label.text   = ""
	score_label.text      = "Score: 0"
	flips_label.text      = "Flips: 0 / %d" % NUM_FLIPS
	prompt_label.text     = ""
	_set_playhead(0.0)

	# Pool: every 0.5 s mark within the window → minimum spacing = 0.5 s.
	# Shuffle and take NUM_FLIPS; sorting guarantees ascending order.
	var pool: Array[float] = [0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0]
	pool.shuffle()
	for i in range(NUM_FLIPS):
		target_times.append(pool[i])
	target_times.sort()

	order_label.text = "%s   •   %d flips" % [current_order.to_upper(), NUM_FLIPS]

	_run_sequence()   # starts the async countdown → demo → mimic chain

# ── Async sequence (coroutine) ────────────────────────────────────────────────
func _run_sequence() -> void:
	var my_id := _seq_id

	# ── 3-2-1 countdown ──────────────────────────────────────────────────────
	countdown_label.text = "Get ready..."
	await get_tree().create_timer(0.8).timeout
	if _seq_id != my_id: return

	for i in range(3, 0, -1):
		countdown_label.text = str(i)
		tick_player.play()
		await get_tree().create_timer(0.65).timeout
		if _seq_id != my_id: return

	# ── Demo phase ───────────────────────────────────────────────────────────
	countdown_label.text = "LISTEN..."
	prompt_label.text    = "Watch the rhythm!"
	flips_label.text     = ""
	_begin_demo()

	await get_tree().create_timer(ROUND_DURATION + 0.35).timeout
	if _seq_id != my_id: return

	# ── Brief pause before mimic ──────────────────────────────────────────────
	state = GameState.IDLE
	countdown_label.text = "YOUR TURN!"
	prompt_label.text    = ""
	_set_playhead(0.0)
	# Dim the target markers so they're a subtle guide, not a giveaway
	for m in _target_nodes:
		if is_instance_valid(m):
			m.color = COL_TARGET_DIM

	await get_tree().create_timer(1.0).timeout
	if _seq_id != my_id: return

	# ── Mimic phase ───────────────────────────────────────────────────────────
	_begin_mimic()

# ── Demo ──────────────────────────────────────────────────────────────────────
func _begin_demo() -> void:
	state         = GameState.DEMO
	demo_flip_idx = 0
	phase_start   = Time.get_ticks_msec() / 1000.0

	# Pre-create all target marker nodes (start invisible; revealed on each tick)
	for t in target_times:
		var m := _make_marker(t, COL_TARGET)
		m.color.a = 0.0
		target_markers.add_child(m)
		_target_nodes.append(m)

func _fire_demo_tick(idx: int) -> void:
	tick_player.play()
	if idx < _target_nodes.size():
		_target_nodes[idx].color = COL_TARGET

# ── Mimic ─────────────────────────────────────────────────────────────────────
func _begin_mimic() -> void:
	state      = GameState.MIMIC
	cuts_done  = 0
	_reset_steak()
	phase_start = Time.get_ticks_msec() / 1000.0
	countdown_label.text = "GO!"
	prompt_label.text    = "Press  SPACE  to flip!"
	flips_label.text     = "Flips: 0 / %d" % NUM_FLIPS
	score_label.text     = "Score: 0"

func _end_mimic() -> void:
	if state != GameState.MIMIC:
		return   # guard against double-trigger
	state = GameState.RESULTS
	countdown_label.text = ""
	prompt_label.text    = ""
	_score_round()
	await get_tree().create_timer(0.5).timeout
	_show_results()

# ── Input ─────────────────────────────────────────────────────────────────────
func _input(event: InputEvent) -> void:
	if state != GameState.MIMIC:
		return
	if event.is_action_pressed("ui_accept"):
		if player_times.size() < NUM_FLIPS:
			_do_player_flip()

func _do_player_flip() -> void:
	var t := _elapsed()
	player_times.append(t)

	# Place a player marker on the timeline
	var m := _make_marker(t, COL_PLAYER)
	player_markers.add_child(m)
	_player_nodes.append(m)

	sizzle_player.stop()
	sizzle_player.play()

	# Grade this press against the matching target beat
	var idx := player_times.size() - 1
	var grade := "Miss"
	if idx < target_times.size():
		var diff := absf(t - target_times[idx])
		if diff <= PERFECT_WINDOW:
			grade = "Perfect"
		elif diff <= GOOD_WINDOW:
			grade = "Good"

	# Only cut the steak on a successful hit
	if grade != "Miss":
		_cut_piece(cuts_done)
		cuts_done += 1

	_show_feedback(grade)

	flips_label.text = "Flips: %d / %d" % [player_times.size(), NUM_FLIPS]

	if player_times.size() >= NUM_FLIPS:
		_end_mimic()

# ── Scoring ───────────────────────────────────────────────────────────────────
func _score_round() -> void:
	score = 0
	flip_results.clear()
	for i in range(NUM_FLIPS):
		if i >= player_times.size():
			flip_results.append("Miss")
		else:
			var diff := absf(player_times[i] - target_times[i])
			if diff <= PERFECT_WINDOW:
				flip_results.append("Perfect")
				score += SCORE_PERFECT
			elif diff <= GOOD_WINDOW:
				flip_results.append("Good")
				score += SCORE_GOOD
			else:
				flip_results.append("Miss")
	score_label.text = "Score: %d" % score

# ── Results screen ────────────────────────────────────────────────────────────
func _show_results() -> void:
	var perfects := flip_results.count("Perfect")
	var goods    := flip_results.count("Good")
	var misses   := flip_results.count("Miss")
	var max_score := NUM_FLIPS * SCORE_PERFECT
	var ratio     := float(score) / float(max_score)

	var stars: String
	if ratio >= 0.9:
		stars = "⭐⭐⭐   Excellent!"
	elif ratio >= 0.6:
		stars = "⭐⭐   Good job!"
	else:
		stars = "⭐   Keep practicing"

	result_score_lbl.text      = "Score:  %d / %d" % [score, max_score]
	result_grade_lbl.text      = stars
	result_breakdown_lbl.text  = "Perfect: %d     Good: %d     Miss: %d" % [perfects, goods, misses]
	results_panel.visible      = true

# ── Visual helpers ────────────────────────────────────────────────────────────
func _elapsed() -> float:
	return Time.get_ticks_msec() / 1000.0 - phase_start

func _set_playhead(progress: float) -> void:
	var px := TL_LEFT + progress * TL_W
	playhead.offset_left  = px
	playhead.offset_right = px + 5.0

# Snap all four quarters back to their original joined positions.
func _reset_steak() -> void:
	steak_tl.position = Vector2(290, 35)
	steak_tr.position = Vector2(540, 35)
	steak_bl.position = Vector2(290, 145)
	steak_br.position = Vector2(540, 145)

# Displace the nth quarter outward with a springy pop.
# Clockwise order: cut 0 = TR, 1 = BR, 2 = BL, 3 = TL.
func _cut_piece(cut_num: int) -> void:
	var quarter: ColorRect
	var displaced: Vector2
	match cut_num:
		0: quarter = steak_tr; displaced = Vector2(552, 23)
		1: quarter = steak_br; displaced = Vector2(552, 157)
		2: quarter = steak_bl; displaced = Vector2(278, 157)
		3: quarter = steak_tl; displaced = Vector2(278, 23)
		_: return
	var tween := create_tween()
	tween.set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	tween.tween_property(quarter, "position", displaced, 0.18)

# Returns a 8×50 ColorRect positioned at time t on the timeline strip
func _make_marker(t: float, col: Color) -> ColorRect:
	var m    := ColorRect.new()
	m.color  = col
	var px   := clampf((t / ROUND_DURATION) * TL_W - 4.0, 0.0, TL_W - 8.0)
	m.offset_left   = px
	m.offset_top    = 0.0
	m.offset_right  = px + 8.0
	m.offset_bottom = 50.0
	return m

func _clear_markers() -> void:
	for m in _target_nodes:
		if is_instance_valid(m): m.queue_free()
	for m in _player_nodes:
		if is_instance_valid(m): m.queue_free()
	_target_nodes.clear()
	_player_nodes.clear()

func _show_feedback(grade: String) -> void:
	match grade:
		"Perfect":
			feedback_label.text = "✦  PERFECT!"
			feedback_label.add_theme_color_override("font_color", COL_PERFECT)
		"Good":
			feedback_label.text = "✓  GOOD"
			feedback_label.add_theme_color_override("font_color", COL_GOOD)
		"Miss":
			feedback_label.text = "✗  MISS"
			feedback_label.add_theme_color_override("font_color", COL_MISS)
	feedback_timer.start()

func _clear_feedback() -> void:
	feedback_label.text = ""

# ── Procedural audio ──────────────────────────────────────────────────────────
func _build_tick() -> AudioStreamWAV:
	var rate := 44100; var dur := 0.06; var freq := 1000.0
	var n := int(rate * dur)
	var data := PackedByteArray(); data.resize(n * 2)
	for i in range(n):
		var t := float(i) / rate
		var s := sin(TAU * freq * t) * exp(-t * 60.0) * 0.9
		var v := clampi(int(s * 32767), -32768, 32767) & 0xFFFF
		data[i * 2] = v & 0xFF; data[i * 2 + 1] = (v >> 8) & 0xFF
	var st := AudioStreamWAV.new()
	st.format = AudioStreamWAV.FORMAT_16_BITS; st.mix_rate = rate
	st.stereo = false; st.data = data
	return st

func _build_sizzle() -> AudioStreamWAV:
	var rate := 44100; var dur := 0.45
	var n := int(rate * dur)
	var data := PackedByteArray(); data.resize(n * 2)
	for i in range(n):
		var t := float(i) / rate
		var s := randf_range(-1.0, 1.0) * exp(-t * 7.0) * 0.75
		var v := clampi(int(s * 32767), -32768, 32767) & 0xFFFF
		data[i * 2] = v & 0xFF; data[i * 2 + 1] = (v >> 8) & 0xFF
	var st := AudioStreamWAV.new()
	st.format = AudioStreamWAV.FORMAT_16_BITS; st.mix_rate = rate
	st.stereo = false; st.data = data
	return st

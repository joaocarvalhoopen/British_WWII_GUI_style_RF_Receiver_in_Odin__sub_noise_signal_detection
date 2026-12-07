// WWII British Admiralty / Marconi 4K Fullscreen Raylib GUI Main Loop & Control Deck
//
// Combines all DSP, SDRplay hardware, demodulators, decoders, circular RAM recorders,
// TOML 10,000-memory bank, and 24-core sub-noise archaeology with an authentic,
// ultra-high-tech 1945 British Admiralty Intercept Receiver console in native 4K fullscreen.

package main

import "core:fmt"
import "core:math"
import "core:sync"
import "core:thread"
import rl "rlv:raylib"

// Smooth ballistic physics state for analog moving-coil meters & EM34 Magic Eye tube.
GUI_Meter_Physics :: struct {
	s_norm      : f32,
	vu_norm     : f32,
	hdr_norm    : f32,
	eye_norm    : f32,
	tuned_dbm   : f64,
	tuned_snr   : f64,
}

// Asynchronous auto-gain calibration state so 60 FPS GUI never stalls during hardware calibration.
GUI_AutoCal_State :: struct {
	in_progress  : bool,
	save_startup : bool,
	app_ptr      : ^App_State,
}

@(private="file")
gui_trigger_autocal :: proc(ac: ^GUI_AutoCal_State, app: ^App_State, update_startup_snap: bool = false) {
	if sync.atomic_exchange_explicit(&ac.in_progress, true, .Acq_Rel) {
		return // Already calibrating
	}
	ac.app_ptr      = app
	ac.save_startup = update_startup_snap
	sync.mutex_lock(&app.mutex)
	app.status_msg = "AUTO-CALIBRATING optimal Fixed-Lock RF LNA + IF GR..."
	sync.mutex_unlock(&app.mutex)
	thread.create_and_start_with_data(ac, proc(data: rawptr) {
		st := (^GUI_AutoCal_State)(data)
		app_run_auto_gain_calibration(st.app_ptr)
		sync.mutex_lock(&st.app_ptr.mutex)
		if st.save_startup && st.app_ptr.cfg.startup_memory_slot <= 0 {
			st.app_ptr.startup_snap.cfg.lna_state = st.app_ptr.cfg.lna_state
			st.app_ptr.startup_snap.cfg.if_gr_db  = st.app_ptr.cfg.if_gr_db
		}
		if st.app_ptr.seek_dir != 0 {
			st.app_ptr.seek_wait_ms = now_unix_ms() + 650
		}
		sync.mutex_unlock(&st.app_ptr.mutex)
		sync.atomic_store_explicit(&st.in_progress, false, .Release)
	}, self_cleanup = true)
}

// Measures live real-time calibrated -dBm power & SNR inside active RF filter around tuned frequency.
// Uses se.psd_fast (~120 ms real-time RF detector) so the analog S-Meter responds immediately to
// live stations, voice/CW keying, fading, tuning, and gain changes rather than lagging behind
// the 10-300 s radiometric integrator!
@(private="file")
gui_measure_tuned_signal :: proc(ctx: ^UI_Context) -> (pwr_dbm: f64, snr_db: f64, ch_desc: string) {
	se := ctx.se
	ch_desc = "Manual VFO"
	cb_ch := cb_portugal_find_channel(ctx.tuned_freq_hz)
	if cb_ch > 0 {
		if info, ok := cb_portugal_channel_info(cb_ch); ok {
			off_hz := ctx.tuned_freq_hz - info.freq_hz
			if math.abs(off_hz) < 100.0 {
				ch_desc = fmt.tprintf("CB CH%02d (%s)", info.number, info.tag)
			} else {
				ch_desc = fmt.tprintf("CB CH%02d (%+.1fkHz)", info.number, off_hz / 1000.0)
			}
		}
	}

	pwr_dbm = se.noise_floor_dbm
	snr_db  = -30.0
	eff_rx  := ctx.tuned_freq_hz + ctx.clarifier_hz
	flt     := app_cfg_active_filter(ctx.cfg)
	m_lo, m_hi, _ := active_rf_filter_bounds(flt, ctx.active_demod)
	f_lo := eff_rx + math.clamp(m_lo, -120_000.0, 120_000.0)
	f_hi := eff_rx + math.clamp(m_hi, -120_000.0, 120_000.0)
	if f_hi - f_lo < max(300.0, 2.0 * se.bin_hz) {
		mid := 0.5 * (f_lo + f_hi)
		hm := max(150.0, se.bin_hz)
		f_lo = mid - hm
		f_hi = mid + hm
	}
	half_fs := 0.5 * se.sample_rate_hz
	if se.total_frames >= 1 && se.fft_size > 2 &&
	   eff_rx >= se.center_freq_hz - half_fs && eff_rx <= se.center_freq_hz + half_fs {
		b0 := math.clamp(spectrum_freq_to_bin(se, f_lo), 1, se.fft_size - 2)
		b1 := math.clamp(spectrum_freq_to_bin(se, f_hi), b0 + 1, se.fft_size - 1)
		sp := 0.0
		sn := 0.0
		for b in b0 ..< b1 {
			pf := se.psd_fast[b]
			if pf <= 0.0 { pf = se.psd_avg[b] }
			sp += pf
			sn += se.noise_floor[b]
		}
		enbw := max(1.0, se.win.enbw_bins)
		if sp > 1e-22 {
			pwr_dbm = power_to_db(sp / enbw) + se.dbm_offset_db
		}
		if sn <= 1e-18 {
			sn = math.pow(10.0, se.noise_floor_db / 10.0) * f64(b1 - b0)
		}
		if sn > 1e-20 {
			ex := (sp - sn) / sn
			snr_db = math.clamp(power_to_db(max(ex, 1e-3)), -30.0, 99.0)
		}
	}
	return pwr_dbm, snr_db, ch_desc
}

// Helper to execute a single keyboard/button action cleanly on App_State (100% parity with handle_keypress!).
@(private="file")
gui_dispatch_char_action :: proc(app: ^App_State, ps: ^GUI_Panels_State, ac: ^GUI_AutoCal_State, key: u8) -> (keep_running: bool) {
	// Modal-opening or outside-mutex actions first
	switch key {
	case 'h', 'H', '?':
		ps.modal = .Manual_Help
		ps.help_scroll = 0
		ps.just_opened = true
		return true
	case 'g', 'G':
		ps.modal = .Go_To
		ps.just_opened = true
		text_input_clear(&ps.input_a)
		return true
	case '#':
		ps.modal = .CB_Channel
		ps.just_opened = true
		text_input_clear(&ps.input_a)
		return true
	case ':':
		ps.modal = .Command_Line
		ps.just_opened = true
		text_input_clear(&ps.input_a)
		return true
	case 'B':
		ps.modal = .Band_Presets
		ps.just_opened = true
		return true
	case 'F':
		ps.modal = .Custom_Filter
		ps.just_opened = true
		text_input_clear(&ps.input_a)
		return true
	case 'S':
		ps.modal = .Sample_Rate
		ps.just_opened = true
		text_input_clear(&ps.input_a)
		return true
	case 'M':
		ps.modal = .Memory_Browser
		ps.just_opened = true
		text_input_clear(&ps.input_a)
		return true
	case 'P', 'y', 'Y':
		sync.mutex_lock(&app.mutex)
		def_slot := app.active_mem_slot if app.active_mem_slot > 0 else memory_bank_next_free_slot(&app.memories)
		sync.mutex_unlock(&app.mutex)
		ps.modal = .Memory_Save
		ps.just_opened = true
		ps.focus_field = 1 // Start ready to type Name (slot prefilled!)
		text_input_set(&ps.input_a, fmt.tprintf("%d", def_slot))
		text_input_set(&ps.input_b, fmt.tprintf("Mem_%05d", def_slot))
		text_input_clear(&ps.input_c)
		return true
	case 'd':
		ps.modal = .IQ_Dump
		ps.just_opened = true
		text_input_set(&ps.input_a, "rf_capture")
		return true
	case 'e', 'E':
		ps.modal = .IQ_Replay
		ps.just_opened = true
		text_input_clear(&ps.input_a)
		return true
	case 'v':
		ps.modal = .WAV_Save
		ps.just_opened = true
		text_input_set(&ps.input_a, "rf_audio")
		return true
	case 'c':
		gui_trigger_autocal(ac, app)
		return true
	case 'A':
		sync.mutex_lock(&app.mutex)
		next_port := Antenna_Port((int(app.cfg.antenna_port) + 1) % len(Antenna_Port))
		app.cfg.antenna_port = next_port
		use_sim := app.cfg.use_simulator
		sync.mutex_unlock(&app.mutex)
		ok_ant := true
		ant_msg := ""
		if !use_sim {
			ok_ant, ant_msg = sdr_input_set_antenna(&app.sdr_dev, next_port)
		}
		sync.mutex_lock(&app.mutex)
		spectrum_reset_integration(&app.spec, app.fs_work, app.center_freq_hz)
		zoom_reset(&app.zoom)
		if !ok_ant {
			app.status_msg = ant_msg
		} else if len(ant_msg) > 0 {
			app.status_msg = fmt.tprintf("Aerial: %s (%s)", antenna_port_name(next_port), ant_msg)
		} else {
			app.status_msg = fmt.tprintf("Switched Aerial to %s (integration baseline reset)", antenna_port_name(next_port))
		}
		sync.mutex_unlock(&app.mutex)
		return true
	case 'N':
		sync.mutex_lock(&app.mutex)
		next_m := FM_Notch_Mode((int(app.cfg.fm_notch_mode) + 1) % len(FM_Notch_Mode))
		app.cfg.fm_notch_mode = next_m
		use_sim := app.cfg.use_simulator
		fc := app.center_freq_hz
		sync.mutex_unlock(&app.mutex)
		if !use_sim {
			_ = sdr_input_set_fm_notch_mode(&app.sdr_dev, next_m)
		}
		sync.mutex_lock(&app.mutex)
		active_str := "ON" if should_enable_fm_notch(next_m, fc) else "OFF"
		app.status_msg = fmt.tprintf("FM Broadcast Notch (87.5-108 MHz): %s (live: %s)", fm_notch_mode_name(next_m), active_str)
		sync.mutex_unlock(&app.mutex)
		return true
	case 'D':
		sync.mutex_lock(&app.mutex)
		cur_gb := app.iq_ring.size_gb
		fs_now := app.fs_work if app.cfg.use_simulator else app.cfg.sample_rate_hz
		fc_now := app.center_freq_hz
		sync.mutex_unlock(&app.mutex)
		next_gb := 16 if cur_gb == 0 else (32 if cur_gb == 16 else 0)
		_, msg := iq_ring_enable_gb(&app.iq_ring, next_gb, fs_now, fc_now)
		sync.mutex_lock(&app.mutex)
		app.status_msg = msg
		sync.mutex_unlock(&app.mutex)
		return true
	case 'V':
		if app.aud_ring.active {
			audio_ring_disable(&app.aud_ring)
			sync.mutex_lock(&app.mutex)
			app.status_msg = "Audio 1 GB 48 kHz WAV Circular RAM Buffer: OFF (memory released)"
			sync.mutex_unlock(&app.mutex)
		} else {
			_, msg := audio_ring_enable_bytes(&app.aud_ring, AUDIO_REC_DEFAULT_BYTES)
			sync.mutex_lock(&app.mutex)
			app.status_msg = msg
			sync.mutex_unlock(&app.mutex)
		}
		return true
	}

	// All remaining single-key receiver actions execute cleanly via existing handle_keypress!
	dummy_ts := Terminal_State{}
	return handle_keypress(app, &dummy_ts, key)
}

// Helper to explicitly select a specific Aerial Port (Port A / B / C).
@(private="file")
gui_select_antenna_port :: proc(app: ^App_State, port: Antenna_Port) {
	sync.mutex_lock(&app.mutex)
	if app.cfg.antenna_port == port {
		sync.mutex_unlock(&app.mutex)
		return
	}
	app.cfg.antenna_port = port
	use_sim := app.cfg.use_simulator
	sync.mutex_unlock(&app.mutex)
	ok_ant := true
	ant_msg := ""
	if !use_sim {
		ok_ant, ant_msg = sdr_input_set_antenna(&app.sdr_dev, port)
	}
	sync.mutex_lock(&app.mutex)
	spectrum_reset_integration(&app.spec, app.fs_work, app.center_freq_hz)
	zoom_reset(&app.zoom)
	app.status_msg = ant_msg if !ok_ant else fmt.tprintf("Aerial Port switched to %s", antenna_port_name(port))
	sync.mutex_unlock(&app.mutex)
}

// Helper to explicitly select any of the 19 Demodulator modes.
@(private="file")
gui_select_demod :: proc(app: ^App_State, dm: Demod_Mode) {
	sync.mutex_lock(&app.mutex)
	app.cfg.demod_mode = dm
	demod_reset(&app.demod)
	demod_trigger_tune_fade(&app.demod)
	audio_nr_reset(&app.audio_nr)
	audio_nr_reset(&app.audio_nr_r)
	audio_output_trigger_micro_fade(&app.audio_out)
	app.status_msg = fmt.tprintf("Demodulator selected: %s", demod_mode_name(dm))
	sync.mutex_unlock(&app.mutex)
}

// Helper to step coarse VFO tuning by `steps` increments (+1/-1 kHz, or +10/-10 kHz in WBFM).
@(private="file")
gui_step_vfo :: proc(app: ^App_State, steps: int) {
	if steps == 0 { return }
	sync.mutex_lock(&app.mutex)
	step_hz := 10_000.0 if (app.active_demod == .WBFM || app.active_demod == .WBFM_Stereo) else 1000.0
	app_tune_to_frequency(app, app.tuned_freq_hz + f64(steps) * step_hz, true)
	app.status_msg = fmt.tprintf("VFO Tuned: %.5f MHz", app.tuned_freq_hz / 1e6)
	sync.mutex_unlock(&app.mutex)
}

// ---------------------------------------------------------------------------
// Main 4K Fullscreen British WWII Radio GUI Loop
// ---------------------------------------------------------------------------

run_wwii_gui :: proc(app: ^App_State) {
	rl.SetTraceLogLevel(.WARNING)

	flags := rl.ConfigFlags{.MSAA_4X_HINT, .VSYNC_HINT, .WINDOW_RESIZABLE}
	if !app.cfg.gui_windowed {
		flags += {.FULLSCREEN_MODE}
	}
	rl.SetConfigFlags(flags)

	init_w: i32 = 3840 if !app.cfg.gui_windowed else 1920
	init_h: i32 = 2160 if !app.cfg.gui_windowed else 1080
	rl.InitWindow(init_w, init_h, "ADMIRALTY SIGNALS ESTABLISHMENT - INTERCEPT RECEIVER TYPE R-9500 Mk.IX")
	if !rl.IsWindowReady() {
		fmt.eprintln("ERROR: Failed to initialize Raylib graphics window (check WAYLAND_DISPLAY / DISPLAY).")
		fmt.eprintln("Tip: Run with --tui to use the classic terminal UI.")
		return
	}
	defer rl.CloseWindow()

	// Ensure Escape does not exit the application (Escape cancels seek / closes modals!)
	rl.SetExitKey(.KEY_NULL)
	rl.SetTargetFPS(60)

	assets := gui_assets_init()
	defer gui_assets_destroy(&assets)

	crt := crt_state_init()
	defer crt_state_destroy(&crt)

	drag    := GUI_Drag_State{}
	panels  := GUI_Panels_State{}
	meters  := GUI_Meter_Physics{s_norm = 0.1, vu_norm = 0.0, hdr_norm = 0.5, eye_norm = 0.0}
	autocal := GUI_AutoCal_State{}

	// Launch optional startup auto-gain calibration asynchronously once GUI opens
	if app.cfg.auto_gain_on_start {
		gui_trigger_autocal(&autocal, app, true)
	}

	quit_requested := false
	gui_start_time := rl.GetTime()
	shot_taken     := false

	for !rl.WindowShouldClose() && !quit_requested {
		defer {
			sync.mutex_lock(&app.mutex)
			app_persist_status(app)
			sync.mutex_unlock(&app.mutex)
			free_all(context.temp_allocator)
		}

		// Toggle fullscreen/windowed anytime with F11; F12 saves 4K screenshot
		if rl.IsKeyPressed(.F11) {
			rl.ToggleFullscreen()
		}
		if rl.IsKeyPressed(.F12) {
			rl.TakeScreenshot("wwii_radio_capture.png")
			sync.mutex_lock(&app.mutex)
			app.status_msg = "Saved screenshot -> wwii_radio_capture.png"
			sync.mutex_unlock(&app.mutex)
		}

		// Execute deferred cross-band auto-gain recalibration asynchronously!
		sync.mutex_lock(&app.mutex)
		need_recal := app.need_auto_gain_recal
		if need_recal { app.need_auto_gain_recal = false }
		if !app.cfg.use_simulator && sync.atomic_load_explicit(&app.sdr_dev.device_removed, .Acquire) {
			app.status_msg = "ERROR: SDRplay USB device disconnected!"
		}
		sync.mutex_unlock(&app.mutex)
		if need_recal {
			gui_trigger_autocal(&autocal, app)
		}

		// -------------------------------------------------------------------
		// Keyboard Input Handling (100% Parity with Original TUI Shortcuts!)
		// -------------------------------------------------------------------
		if panels.modal == .None {
			shift := rl.IsKeyDown(.LEFT_SHIFT)   || rl.IsKeyDown(.RIGHT_SHIFT)
			ctrl  := rl.IsKeyDown(.LEFT_CONTROL) || rl.IsKeyDown(.RIGHT_CONTROL)
			alt   := rl.IsKeyDown(.LEFT_ALT)     || rl.IsKeyDown(.RIGHT_ALT)

			if rl.IsKeyPressed(.ESCAPE) {
				if !gui_dispatch_char_action(app, &panels, &autocal, 0x1b) { quit_requested = true }
			}
			if rl.IsKeyPressed(.TAB) {
				if !gui_dispatch_char_action(app, &panels, &autocal, '\t') { quit_requested = true }
			}
			if rl.IsKeyPressed(.UP) || rl.IsKeyPressedRepeat(.UP) {
				_ = gui_dispatch_char_action(app, &panels, &autocal, 'k')
			}
			if rl.IsKeyPressed(.DOWN) || rl.IsKeyPressedRepeat(.DOWN) {
				_ = gui_dispatch_char_action(app, &panels, &autocal, 'j')
			}
			if rl.IsKeyPressed(.LEFT) || rl.IsKeyPressedRepeat(.LEFT) {
				if shift      { _ = gui_dispatch_char_action(app, &panels, &autocal, '(') }
				else if ctrl  { _ = gui_dispatch_char_action(app, &panels, &autocal, '7') }
				else if alt   { _ = gui_dispatch_char_action(app, &panels, &autocal, 'J') }
				else          { _ = gui_dispatch_char_action(app, &panels, &autocal, '<'); drag.vfo_angle -= 0.14 }
			}
			if rl.IsKeyPressed(.RIGHT) || rl.IsKeyPressedRepeat(.RIGHT) {
				if shift      { _ = gui_dispatch_char_action(app, &panels, &autocal, ')') }
				else if ctrl  { _ = gui_dispatch_char_action(app, &panels, &autocal, '8') }
				else if alt   { _ = gui_dispatch_char_action(app, &panels, &autocal, 'K') }
				else          { _ = gui_dispatch_char_action(app, &panels, &autocal, '>'); drag.vfo_angle += 0.14 }
			}

			// Consume all typed ASCII characters cleanly
			for {
				ch := rl.GetCharPressed()
				if ch == 0 { break }
				if ch >= 32 && ch <= 126 {
					if !gui_dispatch_char_action(app, &panels, &autocal, u8(ch)) {
						quit_requested = true
						break
					}
					if panels.modal != .None {
						break // Remaining chars belong to newly opened modal on next frame
					}
				}
			}
		}

		// -------------------------------------------------------------------
		// Snapshot Live DSP State Safely Under Brief Lock & Update Meter Physics
		// -------------------------------------------------------------------
		sc := gui_make_scale(rl.GetScreenWidth(), rl.GetScreenHeight())
		dt := math.clamp(rl.GetFrameTime(), 0.001, 0.05)

		rl.BeginDrawing()
		rl.ClearBackground(COL_CHASSIS_BG)

		// Lock briefly to read consistent live UI_Context & spectrum slices during CRT + UI render
		// (DSP worker processes ~6 ms chunks; rendering takes ~2-3 ms on GPU, zero audio glitches!)
		sync.mutex_lock(&app.mutex)
		ctx := app_make_ui_context(app)

		// Update ballistic analog meter targets
		tuned_dbm, tuned_snr, ch_desc := gui_measure_tuned_signal(&ctx)
		meters.tuned_dbm = tuned_dbm
		meters.tuned_snr = tuned_snr

		// S-Meter range: -130 dBm (0.0) .. -30 dBm (1.0) -> exact IARU S0 (-127) .. S9 (-73) .. +40 dB (-33)!
		s_tgt := f32(math.clamp((tuned_dbm + 130.0) / 100.0, 0.0, 1.0))
		// VU Meter range: -48 dBFS (0.0) .. -2 dBFS (1.0)
		vu_tgt := f32(0.0)
		if ctx.audio_active && !ctx.cfg.audio_muted {
			vu_tgt = f32(math.clamp((ctx.audio_rms_dbfs + 48.0) / 46.0, 0.0, 1.0))
		}
		// ADC Headroom Meter: 0 dB (danger right) .. 60 dB (safe left) -> invert so right = hotter ADC!
		hdr_db := max(0.0, -ctx.adc_peak_dbfs)
		hdr_tgt := f32(math.clamp((60.0 - hdr_db) / 60.0, 0.0, 1.0))
		// EM34 Magic Eye closes smoothly with SNR (-5 dB -> 0.0, +35 dB -> 1.0)
		eye_tgt := f32(math.clamp((tuned_snr + 5.0) / 40.0, 0.0, 1.0))

		k_fast := 1.0 - math.exp(-14.0 * dt)
		k_slow := 1.0 - math.exp(-7.5 * dt)
		meters.s_norm   += (s_tgt   - meters.s_norm)   * (k_fast if s_tgt > meters.s_norm else k_slow)
		meters.vu_norm  += (vu_tgt  - meters.vu_norm)  * (k_fast if vu_tgt > meters.vu_norm else k_slow)
		meters.hdr_norm += (hdr_tgt - meters.hdr_norm) * k_slow
		meters.eye_norm += (eye_tgt - meters.eye_norm) * k_slow

		blocked := (panels.modal != .None)

		// -------------------------------------------------------------------
		// 1. Chassis Background + Rack Handles
		// -------------------------------------------------------------------
		draw_wwii_chassis(&assets, sc)

		// -------------------------------------------------------------------
		// 2. TOP ADMIRALTY HEADER BAY (y: 14..332, h: 318)
		// -------------------------------------------------------------------
		// 2A. Left Engraved Brass Admiralty Crest & Live Hardware Telemetry Plate
		draw_wwii_subpanel(&assets, sc, 74, 14, 812, 318, "")
		draw_broad_arrow(sc, 118, 60, 32, COL_BRASS_SHINE)
		draw_broad_arrow(sc, 842, 60, 32, COL_BRASS_SHINE)
		draw_text_engraved_c(assets.font_serif, "ADMIRALTY SIGNALS ESTABLISHMENT", gx(sc, 480), gy(sc, 32), gf(sc, 25.0), COL_BRASS_SHINE, 1.8)
		draw_text_engraved_c(assets.font_serif, "INTERCEPT RECEIVER  TYPE R-9500  Mk.IX", gx(sc, 480), gy(sc, 64), gf(sc, 22.0), COL_IVORY, 1.5)
		rl.DrawLineEx(gpt(sc, 102, 98), gpt(sc, 858, 98), gu(sc, 1.8), COL_BRASS_MID)

		bits := sdr_adc_bit_depth(ctx.cfg.sample_rate_hz)
		bt_gain_db := 5.0 * math.log10(max(1.0, 2400.0 * ctx.cfg.integration_sec))
		peak_dbm := ctx.adc_peak_dbfs + ctx.se.dbm_offset_db
		tile_s := fmt.tprintf("TILE %d/%d(%s)", ctx.tile_index + 1, ctx.tile_total, "LK" if ctx.tile_locked else "HP") if ctx.tile_total > 1 else "SINGLE-SPAN"

		tbox := grect(sc, 94, 108, 772, 204)
		rl.DrawRectangleRounded(tbox, 0.04, 6, rl.Color{5, 13, 8, 235})
		rl.DrawRectangleRoundedLinesEx(tbox, 0.04, 6, gu(sc, 1.5), COL_CRT_GRID)
		tx := tbox.x + gu(sc, 14)
		draw_text_l(assets.font_mono, fmt.ctprintf("SRC : %s", ctx.device_desc), tx, tbox.y + gu(sc, 10), gf(sc, 17.5), COL_CRT_BRIGHT, 0.4)
		draw_text_l(assets.font_mono, fmt.ctprintf("ADC : %.2f MSPS  %d-BIT  |  %s  |  %d-CORE POOL", ctx.cfg.sample_rate_hz / 1e6, bits, antenna_port_name(ctx.cfg.antenna_port), max(1, ctx.worker_threads)), tx, tbox.y + gu(sc, 42), gf(sc, 17.0), COL_AMBER_BRIGHT, 0.4)
		draw_text_l(assets.font_mono, fmt.ctprintf("SPAN: %.3f..%.3f MHz  |  RBW: %.1f Hz  |  %s", ctx.cfg.start_freq_hz / 1e6, ctx.cfg.stop_freq_hz / 1e6, ctx.se.bin_hz, tile_s), tx, tbox.y + gu(sc, 74), gf(sc, 16.5), COL_CRT_MID, 0.3)
		draw_text_l(assets.font_mono, fmt.ctprintf("FLR : %.1f dBm | INT: %.0fs (M=%.0f +%.1fdB) | AT-TUNE: %+.1fdBm", ctx.se.noise_floor_dbm, ctx.cfg.integration_sec, ctx.se.eff_averages, bt_gain_db, meters.tuned_dbm), tx, tbox.y + gu(sc, 106), gf(sc, 16.5), COL_CRT_MID, 0.3)
		draw_text_l(assets.font_mono, fmt.ctprintf("GAIN: %s LNA=%d GR=%ddB | PK=%+.1fdBm (HDR %.0fdB) OVL=%d",
			"LOCK" if ctx.cfg.gain_policy == .Fixed_Locked else "AGC!", ctx.cfg.lna_state, ctx.cfg.if_gr_db, peak_dbm, hdr_db, ctx.overload_count), tx, tbox.y + gu(sc, 138), gf(sc, 16.5), COL_LAMP_RED_ON if ctx.overload_count > 0 else COL_IVORY, 0.3)
		draw_text_l(assets.font_mono, fmt.ctprintf("MEM : %d SAVED  |  LOG: %s  |  FM-NOTCH: %s(%s)",
			ctx.mem_count, fmt.tprintf("ON(%d)", ctx.log_entries) if ctx.log_enabled else "OFF",
			"ON" if ctx.fm_notch_on else "OFF", fm_notch_mode_name(ctx.cfg.fm_notch_mode)), tx, tbox.y + gu(sc, 170), gf(sc, 16.0), COL_IVORY_DIM, 0.3)

		// 2B. Center Giant Warm Tungsten-Amber Illuminated Marconi Tuning Dial + Band Selector Row
		view_lo, view_hi := ui_current_view_bounds(&ctx)
		mode_badge: cstring = "PT CB 27MHz" if ctx.cfg.mode == .CB_Portugal else ("VFO CONTINUOUS" if ctx.vfo_free_tune else "WIDEBAND SCAN")
		dial_f, dial_clk := draw_illuminated_tuning_dial(
			&assets, sc, 900, 14, 1758, 208,
			ctx.tuned_freq_hz + ctx.clarifier_hz,
			view_lo, view_hi,
			ctx.cfg.start_freq_hz, ctx.cfg.stop_freq_hz,
			ctx.clarifier_hz, ctx.cfg.clarifier_step_hz,
			ctx.cfg.demod_mode, ctx.active_demod,
			fmt.ctprintf("%s", ch_desc),
			mode_badge,
			ctx.seek_dir, ctx.vfo_free_tune, blocked,
		)

		// Band Preset Illuminated Keybank + Quick System Buttons (y: 230..330)
		clicked_band_idx := -1
		band_presets := BAND_PRESETS
		for bp, bi in band_presets {
			bx := 900.0 + f32(bi) * 112.0
			blbl := fmt.ctprintf("%c:%s", bp.key, bp.short_name)
			if gui_push_button(&assets, sc, bx, 232, 106, 46, blbl, ctx.cfg.active_band_idx == bi, .Amber, 16.5, blocked) {
				clicked_band_idx = bi
			}
		}
		// Right of band presets: Direct system action keys (2 rows of 3)
		action_key: u8 = 0
		if gui_push_button(&assets, sc, 2026, 232, 118, 46, "GO-TO [g]", false, .Green, 15.5, blocked)  { action_key = 'g' }
		if gui_push_button(&assets, sc, 2150, 232, 118, 46, "MEM [M]",   ctx.active_mem_slot > 0, .Amber, 15.5, blocked) { action_key = 'M' }
		if gui_push_button(&assets, sc, 2274, 232, 118, 46, "SAVE [P]",  false, .Green, 15.5, blocked)  { action_key = 'P' }
		if gui_push_button(&assets, sc, 2398, 232, 126, 46, "RESET [R]", false, .Red,   15.5, blocked)  { action_key = 'R' }
		if gui_push_button(&assets, sc, 2530, 232, 128, 46, "MANUAL [h]",false, .Cyan,  15.5, blocked)  { action_key = 'h' }

		// Second utility row under band buttons (y: 284..328)
		if gui_push_button(&assets, sc, 900,  284, 194, 44, "CB / SCAN [Tab]", ctx.cfg.mode == .CB_Portugal, .Amber, 15.5, blocked) { action_key = '\t' }
		if gui_push_button(&assets, sc, 1102, 284, 174, 44, "BAND MENU [B]",   false, .Amber, 15.5, blocked) { action_key = 'B' }
		if gui_push_button(&assets, sc, 1284, 284, 184, 44, "CMD LINE [:]",    false, .Green, 15.5, blocked) { action_key = ':' }
		if gui_push_button(&assets, sc, 1476, 284, 214, 44, "FILTER DES. [F]", app_cfg_active_filter(ctx.cfg).enabled, .Green, 15.5, blocked) { action_key = 'F' }
		if gui_push_button(&assets, sc, 1698, 284, 214, 44, "SAMP RATE [S]",   false, .Cyan,  15.5, blocked) { action_key = 'S' }
		if gui_push_button(&assets, sc, 1920, 284, 230, 44, "AUTO-CAL GAIN [c]", sync.atomic_load_explicit(&autocal.in_progress, .Acquire), .Amber, 15.5, blocked) { action_key = 'c' }
		if gui_push_button(&assets, sc, 2158, 284, 240, 44, "CLEAR TRACKS [x]",false, .Red,   15.5, blocked) { action_key = 'x' }
		if gui_push_button(&assets, sc, 2406, 284, 252, 44, "FULLSCRN [F11]",  !app.cfg.gui_windowed, .Cyan, 15.5, blocked) { rl.ToggleFullscreen() }

		// 2C. Right Square Rounded-Corner Analog Panel Meters (Dual-Scale S-Meter, VU, ADC Load) & EM34 Magic Eye Tube
		vu_ticks := []cstring{"-40", "-20", "-10", "-3", "0"}
		hd_ticks := []cstring{"60", "40", "20", "0dB"}
		sq_pin_norm := f32(math.clamp((ctx.cfg.squelch_dbm + 130.0) / 100.0, 0.0, 1.0))

		draw_dual_scale_s_meter(
			&assets, sc, 2672, 21, 304, 304,
			meters.s_norm,
			fmt.ctprintf("%s | %+.1f dBm (SNR %+.0f)", format_s_unit_short(meters.tuned_dbm), meters.tuned_dbm, meters.tuned_snr),
			ctx.cfg.squelch_enabled, sq_pin_norm,
		)
		draw_analog_panel_meter(
			&assets, sc, 2984, 21, 304, 304,
			"A.F. OUTPUT LEVEL", "STEREO VU dBFS",
			meters.vu_norm, 0.78,
			"MUTED" if ctx.cfg.audio_muted else fmt.ctprintf("%.1f dBFS  VOL %d%%", ctx.audio_rms_dbfs, int(math.round(ctx.cfg.audio_volume * 100.0))),
			vu_ticks,
		)
		draw_analog_panel_meter(
			&assets, sc, 3296, 21, 304, 304,
			"A.D.C. LOAD", "HEADROOM",
			meters.hdr_norm, 0.76,
			fmt.ctprintf("HDR %.0fdB  OVL:%d", hdr_db, ctx.overload_count),
			hd_ticks,
		)
		// Recessed mounting bay for EM34 Magic Eye Vacuum Tube
		draw_wwii_subpanel(&assets, sc, 3608, 14, 158, 318, "")
		eye_cap := "STEREO" if (ctx.active_demod == .WBFM_Stereo && app.demod.fm_mpx.pilot_locked) else (fmt.ctprintf("SNR %+.0fdB", meters.tuned_snr))
		draw_magic_eye_tube(
			&assets, sc, 3687, 168, 58,
			meters.eye_norm,
			(ctx.active_demod == .WBFM_Stereo && app.demod.fm_mpx.pilot_locked) || meters.tuned_snr >= 12.0,
			ctx.overload_count > 0 || hdr_db < 4.0,
			eye_cap,
		)
		draw_jewel_lamp(sc, 3687, 290, 8.0, ctx.overload_count > 0 || hdr_db < 4.0, .Red)
		draw_text_c(assets.font_sans, "OVERLOAD", gx(sc, 3687), gy(sc, 303), gf(sc, 12.5), COL_IVORY_DIM, 0.8)

		// -------------------------------------------------------------------
		// 3. TWIN WWII P1 GREEN-PHOSPHOR CRT OSCILLOSCOPES (y: 344..1192, h: 848)
		// -------------------------------------------------------------------
		crt2d_act := draw_crt_2d_spectrum(&crt, &assets, sc, &ctx, 74, 344, 1838, 848, blocked)
		crt3d_act := draw_crt_3d_waterfall(&crt, &assets, sc, &ctx, 1928, 344, 1838, 848, blocked)

		// -------------------------------------------------------------------
		// 4. MIDDLE TELEMETRY / PORTUGAL CB 40-CH / RDS / CW MORSE STRIP (y: 1202..1286)
		// -------------------------------------------------------------------
		cb_strip_ch, clr_morse := draw_telemetry_and_decoder_strip(&assets, sc, &ctx, 74, 1202, 3692, 84, blocked)

		// -------------------------------------------------------------------
		// 5. LOWER DECK: BRITISH WWII CONTROL CONSOLE + SIGNALS INTELLIGENCE
		//    (y: 1298..2146, h: 848)
		// -------------------------------------------------------------------

		// ---- SUB-PANEL 1: MAIN VFO FLYWHEEL, PEAK-LOCK SEEK & CLARIFIER (x: 74..690, y: 1298..1720) ----
		draw_wwii_subpanel(&assets, sc, 74, 1298, 616, 422, "MAIN TUNING & B.F.O. CLARIFIER")

		vfo_step_lbl: cstring = "10 kHz" if (ctx.active_demod == .WBFM || ctx.active_demod == .WBFM_Stereo) else "1 kHz"
		vfo_delta := gui_main_vfo_wheel(&assets, sc, &drag, 240, 1482, 110, vfo_step_lbl, blocked)

		// Peak-Lock Seek buttons directly under VFO Flywheel
		if gui_push_button(&assets, sc, 94,  1624, 138, 42, "<< SEEK [(]", ctx.seek_dir < 0, .Amber, 15.5, blocked) { action_key = '(' }
		if gui_push_button(&assets, sc, 240, 1624, 138, 42, "SEEK >> [)]", ctx.seek_dir > 0, .Amber, 15.5, blocked) { action_key = ')' }
		if gui_push_button(&assets, sc, 94,  1672, 138, 36, "STEP - [<]",  false, .Green, 14.5, blocked) { vfo_delta -= 1; drag.vfo_angle -= 0.14 }
		if gui_push_button(&assets, sc, 240, 1672, 138, 36, "STEP + [>]",  false, .Green, 14.5, blocked) { vfo_delta += 1; drag.vfo_angle += 0.14 }

		// Clarifier / B.F.O. Fluted Bakelite Knob (right side of Sub-Panel 1)
		clar_norm := f32((ctx.clarifier_hz + CLARIFIER_MAX_HZ) / (2.0 * CLARIFIER_MAX_HZ))
		clar_delta := gui_bakelite_knob(
			&assets, sc, &drag, 101, 536, 1438, 54,
			clar_norm, "CLARIFIER / B.F.O.",
			fmt.ctprintf("%+.0f Hz", ctx.clarifier_hz), 10.0, blocked,
		)
		if gui_push_button(&assets, sc, 412, 1546, 132, 38, fmt.ctprintf("STEP %.0fHz [3]", ctx.cfg.clarifier_step_hz), false, .Amber, 13.5, blocked) { action_key = '3' }
		if gui_push_button(&assets, sc, 550, 1546, 122, 38, "ZERO [0]", math.abs(ctx.clarifier_hz) > 0.5, .Red, 14.5, blocked) { action_key = '0' }
		// Portugal CB quick step & direct channel buttons
		if gui_push_button(&assets, sc, 412, 1594, 84, 38, "CB- [,]", false, .Green, 14.0, blocked) { action_key = ',' }
		if gui_push_button(&assets, sc, 502, 1594, 84, 38, "CB+ [.]", false, .Green, 14.0, blocked) { action_key = '.' }
		if gui_push_button(&assets, sc, 592, 1594, 80, 38, "CB# [#]", false, .Amber, 14.0, blocked) { action_key = '#' }
		if gui_push_button(&assets, sc, 412, 1642, 260, 62, "STOP SEEK [Esc]", ctx.seek_dir != 0, .Red, 16.0, blocked) { action_key = 0x1b }

		// ---- SUB-PANEL 2: 19-MODE DEMODULATOR BANK & RF/AF PASSBAND SELECTIVITY (x: 704..2264, y: 1298..1720) ----
		draw_wwii_subpanel(&assets, sc, 704, 1298, 1560, 422, "DEMODULATION SELECTOR & DUAL PASSBAND FILTERS")

		// 19-Mode Illuminated Bakelite Demodulator Matrix (2 rows: 10 top + 9 bottom)
		sel_demod := Demod_Mode(-1)
		all_demods := [19]Demod_Mode{
			.Auto, .AM, .Sync_AM, .FM, .WBFM, .WBFM_Stereo, .USB, .LSB, .CW, .PM,
			.FSK, .ASK, .APSK, .BPSK, .GFSK, .OFDM, .DSSS, .FHSS, .QAM,
		}
		demod_short := [19]cstring{
			"AUTO", "AM", "SYNC-AM", "NBFM", "WBFM-M", "WBFM-ST", "USB", "LSB", "CW", "PM",
			"FSK", "ASK", "APSK", "BPSK", "GFSK", "OFDM", "DSSS", "FHSS", "QAM",
		}
		for i in 0 ..< 19 {
			row := 0 if i < 10 else 1
			col := i if i < 10 else (i - 10)
			bx := 726.0 + f32(col) * 151.0
			by := 1332.0 + f32(row) * 48.0
			bw := f32(143.0)
			is_cfg := (ctx.cfg.demod_mode == all_demods[i])
			is_act := (ctx.active_demod == all_demods[i])
			acc: Jewel_Color = .Amber if is_cfg else .Green
			if gui_push_button(&assets, sc, bx, by, bw, 40, demod_short[i], is_cfg || is_act, acc, 15.5, blocked) {
				sel_demod = all_demods[i]
			}
		}
		if gui_push_button(&assets, sc, 2085, 1380, 143, 40, "CYCLE [m]", false, .Cyan, 15.0, blocked) { action_key = 'm' }

		// Horizontal brass divider separating Demodulator Keybank from RF + Audio Passband Filter Knobs
		rl.DrawLineEx(gpt(sc, 724, 1434), gpt(sc, 2244, 1434), gu(sc, 1.5), COL_BRASS_DARK)

		// Left half of lower Sub-Panel 2: RF PASSBAND SELECTIVITY [7/8, J/K, 9, F]
		flt_cur := app_cfg_active_filter(ctx.cfg)
		rf_lo_hz, rf_hi_hz, rf_is_c := active_rf_filter_bounds(flt_cur, ctx.active_demod)
		is_wbfm_cur := (ctx.active_demod == .WBFM || ctx.active_demod == .WBFM_Stereo)
		rf_max_span := f64(120_000.0 if is_wbfm_cur else 11_000.0)
		rf_lo_norm := f32(math.clamp((rf_lo_hz + rf_max_span) / (2.0 * rf_max_span), 0.0, 1.0))
		rf_hi_norm := f32(math.clamp((rf_hi_hz + rf_max_span) / (2.0 * rf_max_span), 0.0, 1.0))

		rf_lo_delta := gui_bakelite_knob(
			&assets, sc, &drag, 201, 845, 1574, 52,
			rf_lo_norm, "RF FILT START [7/8]",
			fmt.ctprintf("%+.1fkHz", rf_lo_hz / 1000.0) if math.abs(rf_lo_hz) >= 1000.0 else fmt.ctprintf("%+.0fHz", rf_lo_hz),
			14.0, blocked,
		)
		rf_hi_delta := gui_bakelite_knob(
			&assets, sc, &drag, 202, 1055, 1574, 52,
			rf_hi_norm, "RF FILT END [J/K]",
			fmt.ctprintf("%+.1fkHz", rf_hi_hz / 1000.0) if math.abs(rf_hi_hz) >= 1000.0 else fmt.ctprintf("%+.0fHz", rf_hi_hz),
			14.0, blocked,
		)
		if gui_toggle_switch(&assets, sc, 1248, 1572, "RF FILTER [9]", "CUST ON" if rf_is_c else "DEFAULT", rf_is_c, .Green, blocked) {
			action_key = '9'
		}
		if gui_push_button(&assets, sc, 1326, 1546, 146, 56, "DESIGNER [F]", rf_is_c, .Amber, 15.0, blocked) {
			action_key = 'F'
		}

		// Vertical divider between RF Filter & Final Audio Bandpass
		rl.DrawLineEx(gpt(sc, 1492, 1448), gpt(sc, 1492, 1704), gu(sc, 1.5), COL_BRASS_DARK)

		// Right half of lower Sub-Panel 2: FINAL 6TH-ORDER BUTTERWORTH AUDIO BANDPASS [4/5, $/%, 6, Z]
		af_lo_norm := f32(math.clamp((ctx.cfg.audio_bpf_start_hz - 20.0) / 11_380.0, 0.0, 1.0))
		af_hi_norm := f32(math.clamp((ctx.cfg.audio_bpf_end_hz - 100.0) / 11_700.0, 0.0, 1.0))

		af_lo_delta := gui_bakelite_knob(
			&assets, sc, &drag, 203, 1615, 1574, 52,
			af_lo_norm, "AF BPF LOW [4/5]",
			fmt.ctprintf("%.0f Hz", ctx.cfg.audio_bpf_start_hz), 14.0, blocked,
		)
		af_hi_delta := gui_bakelite_knob(
			&assets, sc, &drag, 204, 1825, 1574, 52,
			af_hi_norm, "AF BPF HIGH [$/%]",
			fmt.ctprintf("%.0f Hz", ctx.cfg.audio_bpf_end_hz), 14.0, blocked,
		)
		if gui_toggle_switch(&assets, sc, 2018, 1572, "AUDIO BPF [6]", "ON 36dB" if ctx.cfg.audio_bpf_enabled else "BYPASS", ctx.cfg.audio_bpf_enabled, .Green, blocked) {
			action_key = '6'
		}
		if gui_push_button(&assets, sc, 2096, 1546, 146, 56, "RST 250-3.2k [Z]", false, .Amber, 14.0, blocked) {
			action_key = 'Z'
		}

		// ---- SUB-PANEL 3: RF GAIN, SQUELCH, AF VOLUME, NOISE REDUCTION & INTEGRATION (x: 74..1360, y: 1734..2146) ----
		draw_wwii_subpanel(&assets, sc, 74, 1734, 1286, 412, "R.F. GAIN, SQUELCH GATE, A.F. OUTPUT & SIGNAL ARCHAEOLOGY")

		max_lna := f32(sdr_max_lna_state_for_freq(app.sdr_dev.dev.hwVer, app.center_freq_hz) if (!ctx.cfg.use_simulator && app.sdr_dev.opened) else u8(18))
		lna_norm := f32(ctx.cfg.lna_state) / max(1.0, max_lna)
		gr_norm  := f32(ctx.cfg.if_gr_db - 20) / 39.0
		sq_norm  := f32(math.clamp((ctx.cfg.squelch_dbm + 140.0) / 130.0, 0.0, 1.0))
		vol_norm := f32(math.clamp(ctx.cfg.audio_volume / 3.0, 0.0, 1.0))

		lna_delta := gui_bakelite_knob(&assets, sc, &drag, 301, 185, 1875, 52, lna_norm, "RF LNA ATTN [{/}]", fmt.ctprintf("LNA %d", ctx.cfg.lna_state), 16.0, blocked)
		gr_delta  := gui_bakelite_knob(&assets, sc, &drag, 302, 385, 1875, 52, gr_norm,  "IF GAIN RED [[/]]", fmt.ctprintf("GR %d dB", ctx.cfg.if_gr_db), 14.0, blocked)
		sq_delta  := gui_bakelite_knob(&assets, sc, &drag, 303, 585, 1875, 52, sq_norm,  "SQUELCH [i/o]",     fmt.ctprintf("%.0f dBm", ctx.cfg.squelch_dbm) if ctx.cfg.squelch_enabled else "OFF", 14.0, blocked)
		vol_delta := gui_bakelite_knob(&assets, sc, &drag, 304, 785, 1875, 52, vol_norm, "A.F. VOLUME [+/-]", fmt.ctprintf("%d%%", int(math.round(ctx.cfg.audio_volume * 100.0))), 12.0, blocked)

		// 4-Position British Wafer Switch: Audio Noise Reduction (OFF / L1 / L2 / L3)
		nr_delta := gui_wafer_switch(&assets, sc, 995, 1875, 50, int(ctx.cfg.nr_level), 4, "NOISE REDUCER [f]", fmt.ctprintf("%s", nr_level_name(ctx.cfg.nr_level)), blocked)

		// 11-Position British Wafer Switch: Radiometric Integration Window (2s .. 300s)
		int_steps := INTEGRATION_STEPS_SEC
		int_idx := 2
		for s, idx in int_steps {
			if math.abs(s - ctx.cfg.integration_sec) < 0.6 { int_idx = idx; break }
		}
		int_delta := gui_wafer_switch(&assets, sc, 1215, 1875, 50, int_idx, len(int_steps), "INTEGRATION [t/T]", fmt.ctprintf("%.0f SEC", ctx.cfg.integration_sec), blocked)

		// Bottom Toggle Switch Row inside Sub-Panel 3 (y: 2058)
		is_fixed := ctx.cfg.gain_policy == .Fixed_Locked
		if gui_toggle_switch(&assets, sc, 185, 2058, "GAIN POLICY [a]", "FIXED-LOCK" if is_fixed else "HW-AGC (!)", is_fixed, .Green if is_fixed else .Red, blocked) {
			action_key = 'a'
		}
		if gui_push_button(&assets, sc, 282, 2034, 198, 52, "AUTO-CAL GAIN [c]", sync.atomic_load_explicit(&autocal.in_progress, .Acquire), .Amber, 15.5, blocked) {
			action_key = 'c'
		}
		sq_lamp: Jewel_Color = .Green if (ctx.cfg.squelch_enabled && ctx.squelch_open) else (.Red if ctx.cfg.squelch_enabled else .Amber)
		sq_st_txt: cstring = "OPEN" if (ctx.cfg.squelch_enabled && ctx.squelch_open) else ("SHUT" if ctx.cfg.squelch_enabled else "BYPASS")
		if gui_toggle_switch(&assets, sc, 585, 2058, "SQUELCH [I/O]", sq_st_txt, ctx.cfg.squelch_enabled, sq_lamp, blocked) {
			action_key = 'O'
		}
		if gui_toggle_switch(&assets, sc, 785, 2058, "SPEAKER [u]", "MUTED" if ctx.cfg.audio_muted else "LIVE", !ctx.cfg.audio_muted, .Green if !ctx.cfg.audio_muted else .Red, blocked) {
			action_key = 'u'
		}
		if gui_push_button(&assets, sc, 910, 2034, 200, 52, "RST INTEG [C]", false, .Amber, 15.5, blocked) {
			action_key = 'C'
		}
		if gui_push_button(&assets, sc, 1126, 2034, 210, 52, "CLEAR SIGS [x]", false, .Red, 15.5, blocked) {
			action_key = 'x'
		}

		// ---- SUB-PANEL 4: AERIAL PORT, SAMPLE RATE, SWITCHES & CIRCULAR RAM RECORDERS (x: 1374..2264, y: 1734..2146) ----
		draw_wwii_subpanel(&assets, sc, 1374, 1734, 890, 412, "AERIAL INPUT, HARDWARE SWITCHES & RAM RECORDERS")

		// Aerial Port A / B / C Selector Bank (Top-left of Sub-Panel 4)
		draw_text_l(assets.font_sans, "AERIAL PORT [A]:", gx(sc, 1400), gy(sc, 1772), gf(sc, 15.5), COL_IVORY_DIM, 0.8)
		sel_ant := Antenna_Port(-1)
		if gui_push_button(&assets, sc, 1400, 1796, 132, 46, "PORT A", ctx.cfg.antenna_port == .Port_A, .Green, 16.5, blocked) { sel_ant = .Port_A }
		if gui_push_button(&assets, sc, 1540, 1796, 132, 46, "PORT B", ctx.cfg.antenna_port == .Port_B, .Amber, 16.5, blocked) { sel_ant = .Port_B }
		if gui_push_button(&assets, sc, 1680, 1796, 132, 46, "PORT C", ctx.cfg.antenna_port == .Port_C, .Cyan,  16.5, blocked) { sel_ant = .Port_C }

		// Sample Rate Readout + Selector Button (Top-right of Sub-Panel 4)
		draw_text_l(assets.font_sans, "ADC SAMPLE RATE [S]:", gx(sc, 1844), gy(sc, 1772), gf(sc, 15.5), COL_IVORY_DIM, 0.8)
		if gui_push_button(&assets, sc, 1844, 1796, 396, 46, fmt.ctprintf("%.2f MSPS (%d-BIT ADC)  -  CHANGE [S]", ctx.cfg.sample_rate_hz / 1e6, bits), true, .Cyan, 15.5, blocked) {
			action_key = 'S'
		}

		// Heavy Chrome Toggle Switch Row (y: 1922)
		if gui_toggle_switch(&assets, sc, 1468, 1922, "IMPULSE NB [b]", "ON" if ctx.cfg.impulse_blanker_on else "OFF", ctx.cfg.impulse_blanker_on, .Green, blocked) {
			action_key = 'b'
		}
		if gui_toggle_switch(&assets, sc, 1656, 1922, "FM NOTCH [N]", fmt.ctprintf("%s(%s)", "ON" if ctx.fm_notch_on else "OFF", fm_notch_mode_name(ctx.cfg.fm_notch_mode)), ctx.fm_notch_on, .Amber, blocked) {
			action_key = 'N'
		}
		if gui_toggle_switch(&assets, sc, 1844, 1922, "TILE HOP [L]", "LOCKED" if ctx.tile_locked else "AUTO HOP", ctx.tile_locked, .Cyan, blocked) {
			action_key = 'L'
		}
		if gui_toggle_switch(&assets, sc, 2032, 1922, "UTC LOG [l]", fmt.ctprintf("ON(%d)", ctx.log_entries) if ctx.log_enabled else "OFF", ctx.log_enabled, .Red, blocked) {
			action_key = 'l'
		}
		if gui_push_button(&assets, sc, 2128, 1894, 112, 62, "QUIT [q]", false, .Red, 16.5, blocked) {
			quit_requested = true
		}

		// Circular RAM Recorder Deck (Bottom of Sub-Panel 4, y: 1998..2126)
		rl.DrawLineEx(gpt(sc, 1396, 1996), gpt(sc, 2242, 1996), gu(sc, 1.5), COL_BRASS_DARK)

		// Row 1: 16/32 GB Circular RAM IQ Recorder + Dump + Replay
		iq_lbl := fmt.ctprintf("IQ %dGB RING [D]", ctx.iq_ring_gb) if ctx.iq_ring_active else "IQ RING OFF [D]"
		if gui_push_button(&assets, sc, 1400, 2010, 218, 46, iq_lbl, ctx.iq_ring_active, .Red, 15.0, blocked) { action_key = 'D' }
		// IQ Ring fill gauge
		iq_bar := grect(sc, 1626, 2014, 304, 38)
		rl.DrawRectangleRounded(iq_bar, 0.14, 4, rl.Color{6, 15, 9, 240})
		if ctx.iq_ring_active && ctx.iq_ring_max_s > 0.0 {
			frac := f32(math.clamp(ctx.iq_ring_rec_s / ctx.iq_ring_max_s, 0.0, 1.0))
			rl.DrawRectangleRounded(rl.Rectangle{iq_bar.x + 2, iq_bar.y + 2, (iq_bar.width - 4) * frac, iq_bar.height - 4}, 0.14, 4, rl.Color{190, 48, 38, 200})
		}
		rl.DrawRectangleRoundedLinesEx(iq_bar, 0.14, 4, 1.4, COL_BRASS_DARK)
		iq_txt := fmt.ctprintf("REPLAY: %s", ctx.replay_name) if ctx.replay_active else (fmt.ctprintf("%.0fs / %.0fs", ctx.iq_ring_rec_s, ctx.iq_ring_max_s) if ctx.iq_ring_active else "IDLE (16 / 32 GB mmap)")
		draw_text_cmid(assets.font_mono, iq_txt, iq_bar.x + 0.5 * iq_bar.width, iq_bar.y + 0.5 * iq_bar.height, gf(sc, 14.5), COL_IVORY, 0.3)

		if gui_push_button(&assets, sc, 1938, 2010, 144, 46, "DUMP IQ [d]", false, .Amber, 15.0, blocked) { action_key = 'd' }
		if gui_push_button(&assets, sc, 2090, 2010, 150, 46, "REPLAY [e]", ctx.replay_active, .Cyan, 15.0, blocked) { action_key = 'e' }

		// Row 2: 1 GB 48 kHz Stereo WAV Circular RAM Recorder + Save WAV
		wv_lbl: cstring = "WAV 1GB ON [V]" if ctx.aud_ring_active else "WAV 1GB OFF [V]"
		if gui_push_button(&assets, sc, 1400, 2070, 218, 46, wv_lbl, ctx.aud_ring_active, .Red, 15.0, blocked) { action_key = 'V' }
		wv_bar := grect(sc, 1626, 2074, 384, 38)
		rl.DrawRectangleRounded(wv_bar, 0.14, 4, rl.Color{6, 15, 9, 240})
		if ctx.aud_ring_active && ctx.aud_ring_max_s > 0.0 {
			frac := f32(math.clamp(ctx.aud_ring_rec_s / ctx.aud_ring_max_s, 0.0, 1.0))
			rl.DrawRectangleRounded(rl.Rectangle{wv_bar.x + 2, wv_bar.y + 2, (wv_bar.width - 4) * frac, wv_bar.height - 4}, 0.14, 4, rl.Color{48, 185, 78, 200})
		}
		rl.DrawRectangleRoundedLinesEx(wv_bar, 0.14, 4, 1.4, COL_BRASS_DARK)
		max_m := int(ctx.aud_ring_max_s) / 60
		max_s := int(ctx.aud_ring_max_s) % 60
		wv_txt := fmt.ctprintf("%.0fs / max %dm%02ds (48kHz Stereo)", ctx.aud_ring_rec_s, max_m, max_s) if ctx.aud_ring_active else fmt.ctprintf("IDLE (max %dm%02ds Stereo WAV)", max_m, max_s)
		draw_text_cmid(assets.font_mono, wv_txt, wv_bar.x + 0.5 * wv_bar.width, wv_bar.y + 0.5 * wv_bar.height, gf(sc, 14.5), COL_IVORY, 0.3)
		if gui_push_button(&assets, sc, 2018, 2070, 222, 46, "SAVE .WAV [v]", false, .Green, 15.5, blocked) { action_key = 'v' }

		// ---- RIGHT LOWER PANEL: SIGNALS INTELLIGENCE INTERCEPT TABLE & ARCHAEOLOGICAL DOSSIER ----
		sig_act := draw_signals_intelligence_panel(&panels, &assets, sc, &ctx, 2280, 1298, 1486, 848, blocked)

		// Snapshot ctx for modal before releasing app.mutex (modals run hardware/memory commands safely!)
		ctx_snap := ctx
		sync.mutex_unlock(&app.mutex)

		// -------------------------------------------------------------------
		// 6. Execute Any Widget Interactions Collected This Frame!
		// -------------------------------------------------------------------
		if dial_clk {
			sync.mutex_lock(&app.mutex)
			app_tune_to_frequency(app, dial_f, true)
			app.status_msg = fmt.tprintf("Dial Tuned: %.5f MHz", app.tuned_freq_hz / 1e6)
			sync.mutex_unlock(&app.mutex)
		}
		if clicked_band_idx >= 0 && clicked_band_idx < len(band_presets) {
			sync.mutex_lock(&app.mutex)
			app_apply_band_preset(app, band_presets[clicked_band_idx], clicked_band_idx)
			sync.mutex_unlock(&app.mutex)
		}
		if cb_strip_ch > 0 {
			sync.mutex_lock(&app.mutex)
			app_tune_cb_channel(app, cb_strip_ch)
			sync.mutex_unlock(&app.mutex)
		}
		if clr_morse {
			_ = gui_dispatch_char_action(app, &panels, &autocal, 'z')
		}
		if vfo_delta != 0 {
			gui_step_vfo(app, vfo_delta)
		}
		if clar_delta != 0 {
			sync.mutex_lock(&app.mutex)
			app_set_clarifier(app, app.clarifier_hz + f64(clar_delta) * app.cfg.clarifier_step_hz)
			sync.mutex_unlock(&app.mutex)
		}
		if int(sel_demod) >= 0 {
			gui_select_demod(app, sel_demod)
		}
		if int(sel_ant) >= 0 {
			gui_select_antenna_port(app, sel_ant)
		}
		if rf_lo_delta != 0 {
			k: u8 = '8' if rf_lo_delta > 0 else '7'
			for _ in 0 ..< min(12, abs(rf_lo_delta)) { _ = gui_dispatch_char_action(app, &panels, &autocal, k) }
		}
		if rf_hi_delta != 0 {
			k: u8 = 'K' if rf_hi_delta > 0 else 'J'
			for _ in 0 ..< min(12, abs(rf_hi_delta)) { _ = gui_dispatch_char_action(app, &panels, &autocal, k) }
		}
		if af_lo_delta != 0 {
			k: u8 = '5' if af_lo_delta > 0 else '4'
			for _ in 0 ..< min(12, abs(af_lo_delta)) { _ = gui_dispatch_char_action(app, &panels, &autocal, k) }
		}
		if af_hi_delta != 0 {
			k: u8 = '%' if af_hi_delta > 0 else '$'
			for _ in 0 ..< min(12, abs(af_hi_delta)) { _ = gui_dispatch_char_action(app, &panels, &autocal, k) }
		}
		if lna_delta != 0 {
			k: u8 = '}' if lna_delta > 0 else '{'
			for _ in 0 ..< min(6, abs(lna_delta)) { _ = gui_dispatch_char_action(app, &panels, &autocal, k) }
		}
		if gr_delta != 0 {
			k: u8 = ']' if gr_delta > 0 else '['
			for _ in 0 ..< min(10, abs(gr_delta)) { _ = gui_dispatch_char_action(app, &panels, &autocal, k) }
		}
		if sq_delta != 0 {
			k: u8 = 'o' if sq_delta > 0 else 'i'
			for _ in 0 ..< min(10, abs(sq_delta)) { _ = gui_dispatch_char_action(app, &panels, &autocal, k) }
		}
		if vol_delta != 0 {
			k: u8 = '+' if vol_delta > 0 else '-'
			for _ in 0 ..< min(8, abs(vol_delta)) { _ = gui_dispatch_char_action(app, &panels, &autocal, k) }
		}
		if nr_delta != 0 {
			sync.mutex_lock(&app.mutex)
			next_nr := (int(app.cfg.nr_level) + nr_delta + 4) % 4
			app.cfg.nr_level = Noise_Reduction_Level(next_nr)
			audio_nr_reset(&app.audio_nr)
			audio_nr_reset(&app.audio_nr_r)
			app.status_msg = fmt.tprintf("Audio Noise Reduction: %s", nr_level_name(app.cfg.nr_level))
			sync.mutex_unlock(&app.mutex)
		}
		if int_delta != 0 {
			k: u8 = 't' if int_delta > 0 else 'T'
			_ = gui_dispatch_char_action(app, &panels, &autocal, k)
		}

		// 2D CRT actions (Click-to-Tune, Drag RF Filter Walls, Zoom, Reset Integ)
		switch crt2d_act.kind {
		case .None:
		case .Tune_Freq:
			sync.mutex_lock(&app.mutex)
			app_tune_to_frequency(app, crt2d_act.freq_hz, true)
			app.status_msg = fmt.tprintf("CRT Tuned: %.5f MHz", app.tuned_freq_hz / 1e6)
			sync.mutex_unlock(&app.mutex)
		case .Set_RF_Filter_Edge:
			sync.mutex_lock(&app.mutex)
			eff_d := app.active_demod if app.active_demod != .Auto else default_demod_for_freq(app.tuned_freq_hz)
			flt := app_cfg_active_filter(&app.cfg)
			lo, hi, _ := active_rf_filter_bounds(flt, eff_d)
			is_wb := (eff_d == .WBFM || eff_d == .WBFM_Stereo)
			lim := 120_000.0 if is_wb else 11_000.0
			min_bw := 2_000.0 if is_wb else 150.0
			if !crt2d_act.is_end {
				lo = math.clamp(crt2d_act.rel_off_hz, -lim, hi - min_bw)
			} else {
				hi = math.clamp(crt2d_act.rel_off_hz, lo + min_bw, +lim)
			}
			flt.enabled = true; flt.is_passband = true
			flt.freq_start_hz = lo; flt.freq_end_hz = hi
			flt.bw_hz = max(min_bw, hi - lo)
			flt.taps = custom_filter_auto_taps(flt.bw_hz)
			app_sync_custom_filter(app)
			app.status_msg = fmt.tprintf("RF Passband Dragged: [%s] (BW %s)", format_custom_filter_short(flt), format_bw_short(flt.bw_hz))
			sync.mutex_unlock(&app.mutex)
		case .Cycle_Zoom:
			_ = gui_dispatch_char_action(app, &panels, &autocal, '!')
		case .Reset_Integ:
			_ = gui_dispatch_char_action(app, &panels, &autocal, 'C')
		case .Toggle_WF_Mode, .Toggle_Refresh:
		}

		// 3D CRT actions (Waterfall Mode, Refresh Interval)
		switch crt3d_act.kind {
		case .Toggle_WF_Mode:
			_ = gui_dispatch_char_action(app, &panels, &autocal, 'w')
		case .Toggle_Refresh:
			_ = gui_dispatch_char_action(app, &panels, &autocal, 'r')
		case .None, .Tune_Freq, .Set_RF_Filter_Edge, .Cycle_Zoom, .Reset_Integ:
		}

		// Signal Intercept Table actions
		if sig_act.cycle_sort { _ = gui_dispatch_char_action(app, &panels, &autocal, 's') }
		if sig_act.step_sel > 0 { _ = gui_dispatch_char_action(app, &panels, &autocal, 'j') }
		if sig_act.step_sel < 0 { _ = gui_dispatch_char_action(app, &panels, &autocal, 'k') }
		if sig_act.select_track_id > 0 {
			sync.mutex_lock(&app.mutex)
			app.tracker.selected_id = sig_act.select_track_id
			if sel := tracker_find_selected(&app.tracker); sel != nil {
				app_tune_to_frequency(app, sel.f_center_hz, false)
				app.status_msg = fmt.tprintf("Intercept Selected: #%02d %s @ %.5f MHz", sel.id, modulation_name(sel.mod), sel.f_center_hz / 1e6)
			}
			sync.mutex_unlock(&app.mutex)
		}

		if action_key != 0 {
			if !gui_dispatch_char_action(app, &panels, &autocal, action_key) {
				quit_requested = true
			}
		}

		// -------------------------------------------------------------------
		// 7. Render Active WWII Brass Modal Overlay (if open)
		// -------------------------------------------------------------------
		if panels.modal != .None {
			gui_draw_and_handle_modal(&panels, &assets, sc, app, &ctx_snap)
			panels.just_opened = false
		}

		rl.EndDrawing()

		if len(app.cfg.screenshot_path) > 0 && !shot_taken && (rl.GetTime() - gui_start_time) >= 4.0 {
			shot_taken = true
			rl.TakeScreenshot(fmt.ctprintf("%s", app.cfg.screenshot_path))
			quit_requested = true
		}
	}

	// Ensure any active background auto-gain thread finishes cleanly before closing window/SDRplay
	for sync.atomic_load_explicit(&autocal.in_progress, .Acquire) {
		rl.WaitTime(0.01)
	}
}










// Twin WWII British P1 Green-Phosphor CRT Oscilloscope Displays
//
// 1. Left CRT:  2D Amplitude (-dBm) vs Frequency (MHz) Oscilloscope
//               - Uses the EXACT same frequency view bounds and calibrated -dBm Y-axis auto-scale
//                 as the classic terminal mode (ui_render_power_spectrum).
//               - Multi-pass P1 phosphor beam glow, decaying peak-hold ghost trace, dotted OS-CFAR
//                 noise floor, translucent RF Filter passband [freq_start..freq_end] with draggable
//                 walls, tuned dotted hairline, signal markers, click-to-tune & hover crosshair.
//
// 2. Right CRT: 3D Green-Phosphor Waterfall Oscilloscope (BeginMode3D + rlgl into RenderTexture2D)
//               - Uses the EXACT same [view_lo..view_hi] span, calibrated -dBm dynamic range, and
//                 hybrid Sub-Noise / Linear dBm waterfall modes as ui_render_waterfall.
//               - Depth-occluded dark-green phosphor terrain + bright glowing P1 oscilloscope
//                 ridge scanlines + sub-noise phosphor cyan-emerald ridges + 3D tuned cursor ribbon
//                 + interactive mouse-drag orbit/tilt camera!

// package main

// import "core:fmt"
// import "core:math"
// import rl "rlv:raylib"
import "rlv:raylib/rlgl"

CRT_SPEC_SAMPLES :: 512
CRT_WF_COLS      :: 128
CRT_WF_ROWS      :: 48
CRT_3D_RT_W      :: 1536
CRT_3D_RT_H      :: 768

// Persistent GPU resources and interactive state for both WWII CRT oscilloscope units.
CRT_State :: struct {
	// Pre-allocated 2D spectrum working arrays (zero per-frame heap allocations!)
	spec_pwr_dbm  : [CRT_SPEC_SAMPLES]f64,
	spec_nf_dbm   : [CRT_SPEC_SAMPLES]f64,
	spec_peak_dbm : [CRT_SPEC_SAMPLES]f64,
	pts_trace     : [CRT_SPEC_SAMPLES]rl.Vector2,
	pts_peak      : [CRT_SPEC_SAMPLES]rl.Vector2,

	// Interactive RF filter wall drag state on 2D CRT (0=none, 1=dragging left wall, 2=dragging right wall)
	drag_wall        : int,

	// Hysteresis-damped 2D Y-axis auto-scale bounds (exact same dBm range as text mode, zero 5-dB jitter!)
	y_scale_init     : bool,
	y_min_disp       : f64,
	y_max_disp       : f64,
	last_view_center : f64,
	last_view_span   : f64,
	last_frames      : u64,

	// 3D Waterfall offscreen framebuffer & working height/color grid
	wf_rt         : rl.RenderTexture2D,
	wf_rt_ready   : bool,
	wf_grid_h     : [CRT_WF_ROWS][CRT_WF_COLS]f32,
	wf_grid_sub   : [CRT_WF_ROWS][CRT_WF_COLS]bool, // Confirmed sub-noise ridge flag
	wf_grid_valid : int,

	// Interactive 3D CRT camera angles (orbit/tilt)
	cam_yaw       : f32, // radians around Y
	cam_pitch     : f32, // elevation angle radians
	cam_dist      : f32,
	dragging_3d   : bool,
	drag_last_x   : f32,
	drag_last_y   : f32,
}

crt_state_init :: proc() -> CRT_State {
	cs := CRT_State{
		cam_yaw   = -0.09,
		cam_pitch = 0.48,
		cam_dist  = 13.8,
	}
	cs.wf_rt = rl.LoadRenderTexture(CRT_3D_RT_W, CRT_3D_RT_H)
	if cs.wf_rt.id != 0 {
		rl.SetTextureFilter(cs.wf_rt.texture, .BILINEAR)
		cs.wf_rt_ready = true
	}
	return cs
}

crt_state_destroy :: proc(cs: ^CRT_State) {
	if cs.wf_rt_ready && cs.wf_rt.id != 0 {
		rl.UnloadRenderTexture(cs.wf_rt)
		cs.wf_rt_ready = false
	}
}

crt_reset_3d_camera :: proc(cs: ^CRT_State) {
	cs.cam_yaw   = -0.09
	cs.cam_pitch = 0.48
	cs.cam_dist  = 13.8
}

// Actions returned from interactive 2D/3D CRT controls back to the receiver controller.
CRT_Action_Kind :: enum {
	None,
	Tune_Freq,
	Set_RF_Filter_Edge,
	Cycle_Zoom,
	Reset_Integ,
	Toggle_WF_Mode,
	Toggle_Refresh,
}

CRT_Action :: struct {
	kind       : CRT_Action_Kind,
	freq_hz    : f64,
	is_end     : bool, // For Set_RF_Filter_Edge: false=freq_start, true=freq_end
	rel_off_hz : f64,  // Signed offset relative to eff_rx_hz
}

// Draws the heavy recessed WWII British cast-iron CRT hood bezel + brass placard + glass corners.
@(private="file")
draw_crt_housing :: proc(a: ^GUI_Assets, sc: GUI_Scale, x, y, w, h: f32, placard: cstring) -> rl.Rectangle {
	outer := grect(sc, x, y, w, h)

	// Cast-iron recessed housing shadow & flange
	rl.DrawRectangleRounded(
		rl.Rectangle{outer.x + gu(sc, 5), outer.y + gu(sc, 6), outer.width, outer.height},
		0.032, 10, rl.Color{0, 0, 0, 210},
	)
	rl.DrawRectangleRounded(outer, 0.032, 10, rl.Color{24, 28, 25, 255})
	rl.DrawRectangleRoundedLinesEx(outer, 0.032, 10, gu(sc, 3.0), COL_STEEL_MID)

	// Inner sloped rubber/iron CRT glare hood bevel
	bevel_pad := gu(sc, 16)
	hood := rl.Rectangle{outer.x + bevel_pad, outer.y + gu(sc, 42), outer.width - 2 * bevel_pad, outer.height - gu(sc, 58)}
	rl.DrawRectangleRounded(hood, 0.04, 12, rl.Color{9, 12, 10, 255})
	rl.DrawRectangleRoundedLinesEx(hood, 0.04, 12, gu(sc, 2.5), COL_BRASS_DARK)

	// 8 mounting screws around the CRT casting flange
	draw_brass_screw(sc, x + 22, y + 22, 7.0, 0.4)
	draw_brass_screw(sc, x + w - 22, y + 22, 7.0, -0.5)
	draw_brass_screw(sc, x + 22, y + h - 22, 7.0, -0.9)
	draw_brass_screw(sc, x + w - 22, y + h - 22, 7.0, 0.7)
	draw_brass_screw(sc, x + w * 0.5, y + h - 11, 5.5, 0.1)

	// Engraved brass placard at top-left of bezel
	draw_text_l(a.font_serif, placard, outer.x + gu(sc, 44), outer.y + gu(sc, 10), gf(sc, 21.0), COL_BRASS_SHINE, 1.3)

	// Recessed CRT phosphor glass rectangle inside the hood
	gpad := gu(sc, 10)
	glass := rl.Rectangle{hood.x + gpad, hood.y + gpad, hood.width - 2 * gpad, hood.height - 2 * gpad}
	rl.DrawRectangleRounded(glass, 0.035, 12, COL_CRT_BG)
	// Subtle P1 green cathode center illumination (strictly scissored inside CRT glass!)
	rl.BeginScissorMode(i32(glass.x), i32(glass.y), i32(glass.width), i32(glass.height))
	rl.DrawCircleGradient(
		rl.Vector2{glass.x + glass.width * 0.5, glass.y + glass.height * 0.5},
		max(glass.width, glass.height) * 0.58,
		COL_CRT_BG_CENTER,
		COL_CRT_BG,
	)
	rl.EndScissorMode()
	return glass
}

// ---------------------------------------------------------------------------
// 1. LEFT CRT: 2D Amplitude (-dBm) vs Frequency (MHz) WWII Oscilloscope
// ---------------------------------------------------------------------------

draw_crt_2d_spectrum :: proc(
	cs      : ^CRT_State,
	a       : ^GUI_Assets,
	sc      : GUI_Scale,
	ctx     : ^UI_Context,
	x, y, w, h : f32,
	blocked : bool,
) -> CRT_Action {
	act := CRT_Action{}
	glass := draw_crt_housing(a, sc, x, y, w, h, "CATHODE RAY INDICATOR TYPE 10A  -  AMPLITUDE (dBm) vs FREQUENCY (Mc/s)")

	// Inline compact bezel buttons at top-right of CRT flange (Zoom + Reset Integ)
	z_lbl := fmt.ctprintf("ZOOM %.0fx [!]", max(1.0, ctx.cfg.spectrum_zoom))
	if gui_push_button(a, sc, x + w - 365, y + 6, 170, 30, z_lbl, ctx.cfg.spectrum_zoom > 1.1, .Green, 14.5, blocked) {
		act.kind = .Cycle_Zoom
	}
	if gui_push_button(a, sc, x + w - 185, y + 6, 145, 30, "RST INTEG [C]", false, .Amber, 14.0, blocked) {
		act.kind = .Reset_Integ
	}

	se := ctx.se
	view_lo, view_hi := ui_current_view_bounds(ctx)
	span := max(1.0, view_hi - view_lo)

	// Plot margins inside CRT phosphor glass (leaving room for -dBm left axis, MHz bottom axis & markers)
	pad_l := gu(sc, 108)
	pad_r := gu(sc, 24)
	pad_t := gu(sc, 42)
	pad_b := gu(sc, 78)
	plot := rl.Rectangle{
		glass.x + pad_l,
		glass.y + pad_t,
		max(gu(sc, 60), glass.width - pad_l - pad_r),
		max(gu(sc, 60), glass.height - pad_t - pad_b),
	}

	// Sample exact integrated PSD, noise floor, and peak-hold across [view_lo .. view_hi]
	// Using the EXACT same dBm auto-scale math as ui_render_power_spectrum!
	dbm_off  := se.dbm_offset_db
	floor_db := se.noise_floor_dbm
	peak_db  := floor_db + 25.0

	n_samps := CRT_SPEC_SAMPLES
	if se.total_frames >= 1 && se.fft_size > 0 {
		for i in 0 ..< n_samps {
			f0 := view_lo + span * f64(i) / f64(n_samps)
			f1 := view_lo + span * f64(i + 1) / f64(n_samps)
			b0 := math.clamp(spectrum_freq_to_bin(se, f0), 0, se.fft_size - 1)
			b1 := math.clamp(spectrum_freq_to_bin(se, f1), b0 + 1, se.fft_size)
			p_max  := 1e-20
			pk_max := 1e-20
			nf_avg := 0.0
			for b in b0 ..< b1 {
				if se.psd_avg[b]  > p_max  { p_max  = se.psd_avg[b] }
				if se.psd_peak[b] > pk_max { pk_max = se.psd_peak[b] }
				nf_avg += se.noise_floor[b]
			}
			nf_avg /= f64(max(1, b1 - b0))
			pdb  := power_to_db(p_max) + dbm_off
			pkdb := power_to_db(pk_max) + dbm_off
			nfdb := power_to_db(max(1e-20, nf_avg)) + dbm_off
			cs.spec_pwr_dbm[i]  = pdb
			cs.spec_peak_dbm[i] = pkdb
			cs.spec_nf_dbm[i]   = nfdb
			if pdb > peak_db { peak_db = pdb }
		}
	} else {
		for i in 0 ..< n_samps {
			cs.spec_pwr_dbm[i]  = floor_db
			cs.spec_peak_dbm[i] = floor_db
			cs.spec_nf_dbm[i]   = floor_db
		}
	}

	tgt_min_db := math.floor((floor_db - 6.0) / 5.0) * 5.0
	tgt_max_db := math.ceil((peak_db + 3.0) / 5.0) * 5.0
	if tgt_max_db < tgt_min_db + 25.0 {
		tgt_max_db = tgt_min_db + 25.0
	}

	// Smooth deadband-hysteresis Y-axis tracking: snaps instantly on band/view/reset changes,
	// expands cleanly for new peaks, and ignores tiny +/-1 dB fluctuations so the amplitude plot
	// stays rock-steady (especially under Hardware AGC or near 5 dB quantization boundaries)!
	view_center := 0.5 * (view_lo + view_hi)
	view_jumped := !cs.y_scale_init ||
	               math.abs(view_center - cs.last_view_center) > max(1000.0, 0.05 * span) ||
	               math.abs(span - cs.last_view_span) > max(1000.0, 0.05 * span) ||
	               se.total_frames < cs.last_frames ||
	               math.abs(tgt_min_db - cs.y_min_disp) > 22.0 ||
	               math.abs(tgt_max_db - cs.y_max_disp) > 22.0
	if view_jumped {
		cs.y_min_disp   = tgt_min_db
		cs.y_max_disp   = tgt_max_db
		cs.y_scale_init = true
	} else {
		dt_y := f64(math.clamp(rl.GetFrameTime(), 0.001, 0.05))
		k_exp := 1.0 - math.exp(-7.0 * dt_y)
		k_rel := 1.0 - math.exp(-0.9 * dt_y)
		if tgt_min_db < cs.y_min_disp - 0.5 {
			cs.y_min_disp += (tgt_min_db - cs.y_min_disp) * k_exp
		} else if tgt_min_db > cs.y_min_disp + 3.5 {
			cs.y_min_disp += (tgt_min_db - cs.y_min_disp) * k_rel
		}
		if tgt_max_db > cs.y_max_disp + 0.5 {
			cs.y_max_disp += (tgt_max_db - cs.y_max_disp) * k_exp
		} else if tgt_max_db < cs.y_max_disp - 3.5 {
			cs.y_max_disp += (tgt_max_db - cs.y_max_disp) * k_rel
		}
		if cs.y_max_disp < cs.y_min_disp + 25.0 {
			cs.y_max_disp = cs.y_min_disp + 25.0
		}
	}
	cs.last_view_center = view_center
	cs.last_view_span   = span
	cs.last_frames      = se.total_frames

	y_min_db := cs.y_min_disp
	y_max_db := cs.y_max_disp
	y_span := max(1.0, y_max_db - y_min_db)

	db_to_y :: #force_inline proc(db, y_max_db, y_span: f64, plot: rl.Rectangle) -> f32 {
		t := math.clamp((y_max_db - db) / y_span, 0.0, 1.0)
		return plot.y + f32(t) * plot.height
	}
	freq_to_x :: #force_inline proc(f_hz, view_lo, span: f64, plot: rl.Rectangle) -> f32 {
		t := (f_hz - view_lo) / span
		return plot.x + f32(t) * plot.width
	}

	rl.BeginScissorMode(i32(glass.x), i32(glass.y), i32(glass.width), i32(glass.height))

	// -----------------------------------------------------------------------
	// Etched WWII Oscilloscope Graticule Lines (Labels drawn crisp on top of CRT glass!)
	// -----------------------------------------------------------------------
	n_y_div :: 8
	for j in 0 ..= n_y_div {
		frac := f64(j) / f64(n_y_div)
		yy := plot.y + f32(frac) * plot.height
		is_edge := (j == 0 || j == n_y_div)
		rl.DrawLineEx(
			rl.Vector2{plot.x, yy},
			rl.Vector2{plot.x + plot.width, yy},
			gu(sc, 1.5 if is_edge else 1.0),
			COL_CRT_GRID if is_edge else COL_CRT_GRID_SUB,
		)
	}

	n_x_div :: 10
	for j in 0 ..= n_x_div {
		frac := f64(j) / f64(n_x_div)
		xx := plot.x + f32(frac) * plot.width
		is_edge := (j == 0 || j == n_x_div)
		rl.DrawLineEx(
			rl.Vector2{xx, plot.y},
			rl.Vector2{xx, plot.y + plot.height},
			gu(sc, 1.5 if is_edge else 1.0),
			COL_CRT_GRID if is_edge else COL_CRT_GRID_SUB,
		)
	}
	// Classic WWII oscilloscope center crosshair minor vernier ticks!
	mid_y := plot.y + 0.5 * plot.height
	mid_x := plot.x + 0.5 * plot.width
	for k in 0 ..= 50 {
		tx := plot.x + f32(k) / 50.0 * plot.width
		rl.DrawLineEx(rl.Vector2{tx, mid_y - gu(sc, 4)}, rl.Vector2{tx, mid_y + gu(sc, 4)}, 1.0, COL_CRT_GRID)
	}
	for k in 0 ..= 40 {
		ty := plot.y + f32(k) / 40.0 * plot.height
		rl.DrawLineEx(rl.Vector2{mid_x - gu(sc, 4), ty}, rl.Vector2{mid_x + gu(sc, 4), ty}, 1.0, COL_CRT_GRID)
	}

	// -----------------------------------------------------------------------
	// Active RF Filter Passband Curtain [freq_start .. freq_end]
	// -----------------------------------------------------------------------
	eff_rx_hz := ctx.tuned_freq_hz + ctx.clarifier_hz
	flt := app_cfg_active_filter(ctx.cfg)
	rf_lo_hz, rf_hi_hz, rf_is_cust := active_rf_filter_bounds(flt, ctx.active_demod)
	f_lo_abs := eff_rx_hz + rf_lo_hz
	f_hi_abs := eff_rx_hz + rf_hi_hz

	x_lo_raw := freq_to_x(f_lo_abs, view_lo, span, plot)
	x_hi_raw := freq_to_x(f_hi_abs, view_lo, span, plot)
	x_tune   := freq_to_x(eff_rx_hz, view_lo, span, plot)

	if x_hi_raw >= plot.x && x_lo_raw <= plot.x + plot.width {
		cl_lo := math.clamp(x_lo_raw, plot.x, plot.x + plot.width)
		cl_hi := math.clamp(x_hi_raw, plot.x, plot.x + plot.width)
		curt_w := max(gu(sc, 3), cl_hi - cl_lo)
		rl.DrawRectangleRec(rl.Rectangle{cl_lo, plot.y, curt_w, plot.height}, COL_CRT_FILTER)
		// Top roof passband bracket
		rl.DrawLineEx(rl.Vector2{cl_lo, plot.y + gu(sc, 2)}, rl.Vector2{cl_lo + curt_w, plot.y + gu(sc, 2)}, gu(sc, 3.0), COL_CRT_WALL)
	}

	// -----------------------------------------------------------------------
	// P1 Green Phosphor Traces (Fill + Peak-Hold Ghost + Noise Floor + Core Beam)
	// -----------------------------------------------------------------------
	for i in 0 ..< n_samps {
		xx := plot.x + (f32(i) + 0.5) / f32(n_samps) * plot.width
		py := db_to_y(cs.spec_pwr_dbm[i], y_max_db, y_span, plot)
		pk := db_to_y(cs.spec_peak_dbm[i], y_max_db, y_span, plot)
		cs.pts_trace[i] = rl.Vector2{xx, py}
		cs.pts_peak[i]  = rl.Vector2{xx, pk}
	}

	// Soft emerald phosphor fill between trace and OS-CFAR noise floor
	rl.BeginScissorMode(i32(plot.x), i32(plot.y), i32(plot.width), i32(plot.height))
	step_w := max(f32(1.0), plot.width / f32(n_samps) + 0.8)
	for i in 0 ..< n_samps {
		ny := db_to_y(cs.spec_nf_dbm[i], y_max_db, y_span, plot)
		py := cs.pts_trace[i].y
		if py < ny {
			rl.DrawRectangleRec(
				rl.Rectangle{cs.pts_trace[i].x - step_w * 0.5, py, step_w, ny - py},
				rl.Color{32, 185, 68, 52},
			)
		}
	}

	// Decaying Peak-Hold Phosphor Afterglow Ghost Trace
	for i in 0 ..< n_samps - 1 {
		rl.DrawLineEx(cs.pts_peak[i], cs.pts_peak[i + 1], gu(sc, 1.4), rl.Color{34, 136, 58, 125})
	}

	// Dotted OS-CFAR Noise Floor Baseline
	for i := 0; i < n_samps - 2; i += 4 {
		ny0 := db_to_y(cs.spec_nf_dbm[i], y_max_db, y_span, plot)
		ny1 := db_to_y(cs.spec_nf_dbm[i + 2], y_max_db, y_span, plot)
		rl.DrawLineEx(
			rl.Vector2{cs.pts_trace[i].x, ny0},
			rl.Vector2{cs.pts_trace[i + 2].x, ny1},
			gu(sc, 1.6),
			rl.Color{160, 220, 120, 155},
		)
	}

	// Optional RF Power Squelch horizontal threshold line when squelch is enabled!
	if ctx.cfg.squelch_enabled && ctx.cfg.squelch_dbm >= y_min_db && ctx.cfg.squelch_dbm <= y_max_db {
		sq_y := db_to_y(ctx.cfg.squelch_dbm, y_max_db, y_span, plot)
		for sx := plot.x; sx < plot.x + plot.width; sx += gu(sc, 16) {
			rl.DrawLineEx(
				rl.Vector2{sx, sq_y},
				rl.Vector2{min(plot.x + plot.width, sx + gu(sc, 8)), sq_y},
				gu(sc, 1.8),
				rl.Color{255, 92, 68, 170},
			)
		}
		sq_lbl := fmt.ctprintf("SQ %.0fdBm", ctx.cfg.squelch_dbm)
		draw_text_r(a.font_mono, sq_lbl, plot.x + plot.width - gu(sc, 8), sq_y - gf(sc, 17), gf(sc, 14.0), rl.Color{255, 118, 92, 210}, 0.5)
	}

	// Multi-Pass P1 Phosphor Electron Beam Trace!
	// Pass 1: Wide soft bloom halo
	for i in 0 ..< n_samps - 1 {
		rl.DrawLineEx(cs.pts_trace[i], cs.pts_trace[i + 1], gu(sc, 6.5), rl.Color{46, 255, 92, 42})
	}
	// Pass 2: Bright P1 green glow
	for i in 0 ..< n_samps - 1 {
		rl.DrawLineEx(cs.pts_trace[i], cs.pts_trace[i + 1], gu(sc, 2.8), COL_CRT_BRIGHT)
	}
	// Pass 3: Razor-hot white-green cathode core
	for i in 0 ..< n_samps - 1 {
		rl.DrawLineEx(cs.pts_trace[i], cs.pts_trace[i + 1], gu(sc, 1.3), COL_CRT_CORE)
	}

	// -----------------------------------------------------------------------
	// Filter Walls [Start..End] (with Interactive Grab Handles!) & Tuned Dotted Line
	// -----------------------------------------------------------------------
	lo_in := f_lo_abs >= view_lo && f_lo_abs <= view_hi
	hi_in := f_hi_abs >= view_lo && f_hi_abs <= view_hi

	if lo_in {
		wcol := COL_AMBER_BRIGHT if cs.drag_wall == 1 else COL_CRT_WALL
		rl.DrawLineEx(rl.Vector2{x_lo_raw, plot.y}, rl.Vector2{x_lo_raw, plot.y + plot.height}, gu(sc, 2.6 if cs.drag_wall == 1 else 2.0), wcol)
		// Small grab tab at top of left filter wall
		rl.DrawTriangle(
			rl.Vector2{x_lo_raw, plot.y + gu(sc, 16)},
			rl.Vector2{x_lo_raw + gu(sc, 11), plot.y + gu(sc, 4)},
			rl.Vector2{x_lo_raw, plot.y + gu(sc, 4)},
			wcol,
		)
	}
	if hi_in {
		wcol := COL_AMBER_BRIGHT if cs.drag_wall == 2 else COL_CRT_WALL
		rl.DrawLineEx(rl.Vector2{x_hi_raw, plot.y}, rl.Vector2{x_hi_raw, plot.y + plot.height}, gu(sc, 2.6 if cs.drag_wall == 2 else 2.0), wcol)
		rl.DrawTriangle(
			rl.Vector2{x_hi_raw, plot.y + gu(sc, 16)},
			rl.Vector2{x_hi_raw, plot.y + gu(sc, 4)},
			rl.Vector2{x_hi_raw - gu(sc, 11), plot.y + gu(sc, 4)},
			wcol,
		)
	}

	// Crisp vertical dotted Tuned Cursor Line
	if eff_rx_hz >= view_lo && eff_rx_hz <= view_hi {
		for yy := plot.y; yy < plot.y + plot.height; yy += gu(sc, 12) {
			rl.DrawLineEx(
				rl.Vector2{x_tune, yy},
				rl.Vector2{x_tune, min(plot.y + plot.height, yy + gu(sc, 6))},
				gu(sc, 2.2),
				COL_CRT_TUNE,
			)
		}
	}
	rl.EndScissorMode()

	// Restore glass scissor for outer axis legends & signal markers
	rl.BeginScissorMode(i32(glass.x), i32(glass.y), i32(glass.width), i32(glass.height))

	// -----------------------------------------------------------------------
	// Detected Signal Markers Row directly under spectrum plot (*, ^, v)
	// -----------------------------------------------------------------------
	mark_y := plot.y + plot.height + gu(sc, 14)
	for i in 0 ..< ctx.tr.track_count {
		tk := &ctx.tr.tracks[i]
		if !tk.valid || tk.f_center_hz < view_lo || tk.f_center_hz > view_hi {
			continue
		}
		mx := freq_to_x(tk.f_center_hz, view_lo, span, plot)
		if tk.id == ctx.tr.selected_id {
			rl.DrawTriangle(
				rl.Vector2{mx, mark_y - gu(sc, 8)},
				rl.Vector2{mx - gu(sc, 6), mark_y + gu(sc, 5)},
				rl.Vector2{mx + gu(sc, 6), mark_y + gu(sc, 5)},
				COL_AMBER_BRIGHT,
			)
		} else if tk.features.snr_db < 0.0 {
			// Sub-noise marker: inverted cyan-emerald triangle!
			rl.DrawTriangle(
				rl.Vector2{mx, mark_y + gu(sc, 6)},
				rl.Vector2{mx + gu(sc, 5), mark_y - gu(sc, 4)},
				rl.Vector2{mx - gu(sc, 5), mark_y - gu(sc, 4)},
				COL_CRT_SUBNOISE,
			)
		} else {
			rl.DrawTriangle(
				rl.Vector2{mx, mark_y - gu(sc, 6)},
				rl.Vector2{mx - gu(sc, 4.5), mark_y + gu(sc, 4)},
				rl.Vector2{mx + gu(sc, 4.5), mark_y + gu(sc, 4)},
				COL_CRT_MID,
			)
		}
	}

	// Curved CRT glass scanlines + vignette overlay (drawn BEFORE bright phosphor HUD & axis numerals!)
	rl.DrawTexturePro(
		a.crt_glass_tex,
		rl.Rectangle{0, 0, f32(a.crt_glass_tex.width), f32(a.crt_glass_tex.height)},
		glass,
		rl.Vector2{0, 0},
		0.0,
		rl.WHITE,
	)

	// Crisp P1 Phosphor Y-axis (-dBm) & X-axis (MHz) Scale Numerals
	for j in 0 ..= n_y_div {
		frac := f64(j) / f64(n_y_div)
		yy := plot.y + f32(frac) * plot.height
		db_val := y_max_db - frac * y_span
		lbl := fmt.ctprintf("%+.0f dBm", db_val)
		draw_text_r(a.font_mono, lbl, plot.x - gu(sc, 10), yy - gf(sc, 8.5), gf(sc, 16.0), COL_CRT_BRIGHT, 0.4)
	}
	for j in 0 ..= n_x_div {
		frac := f64(j) / f64(n_x_div)
		xx := plot.x + f32(frac) * plot.width
		f_mhz := (view_lo + frac * span) / 1e6
		lbl := fmt.ctprintf("%.3f", f_mhz)
		draw_text_c(a.font_mono, lbl, xx, plot.y + plot.height + gu(sc, 34), gf(sc, 16.0), COL_CRT_BRIGHT, 0.4)
	}

	// Top CRT phosphor HUD bar (Range, RBW, Floor, Active RF Filter limits)
	rf_st := "CUST" if rf_is_cust else "DEF"
	rf_bw := max(50.0, rf_hi_hz - rf_lo_hz)
	hud_l := fmt.ctprintf("SPAN %.4f..%.4f MHz | RBW %.1f Hz | FLOOR %.1f dBm",
		view_lo / 1e6, view_hi / 1e6, se.bin_hz, floor_db)
	draw_text_l(a.font_mono, hud_l, plot.x + gu(sc, 4), glass.y + gu(sc, 10), gf(sc, 16.5), COL_CRT_BRIGHT, 0.5)

	hud_r := fmt.ctprintf("RF-FILT[%s]: %+.1f..%+.1fkHz (BW %s)",
		rf_st, rf_lo_hz / 1000.0, rf_hi_hz / 1000.0, format_bw_short(rf_bw))
	draw_text_r(a.font_mono, hud_r, plot.x + plot.width - gu(sc, 4), glass.y + gu(sc, 10), gf(sc, 16.5), COL_CRT_WALL, 0.5)

	// Bottom-left tiny legend & hover cursor frequency/dBm readout
	mp := rl.GetMousePosition()
	in_plot := !blocked && rl.CheckCollisionPointRec(mp, plot)
	if in_plot {
		u_x := math.clamp(f64((mp.x - plot.x) / max(1.0, plot.width)), 0.0, 1.0)
		u_y := math.clamp(f64((mp.y - plot.y) / max(1.0, plot.height)), 0.0, 1.0)
		hov_f  := view_lo + u_x * span
		hov_db := y_max_db - u_y * y_span

		// Faint phosphor crosshair
		rl.DrawLineEx(rl.Vector2{mp.x, plot.y}, rl.Vector2{mp.x, plot.y + plot.height}, 1.0, rl.Color{140, 255, 160, 75})
		rl.DrawLineEx(rl.Vector2{plot.x, mp.y}, rl.Vector2{plot.x + plot.width, mp.y}, 1.0, rl.Color{140, 255, 160, 75})

		ch_hov := cb_portugal_find_channel(hov_f)
		tip_s := fmt.ctprintf("%.5f MHz (CB%02d) | %+.1f dBm", hov_f / 1e6, ch_hov, hov_db) if ch_hov > 0 else fmt.ctprintf("%.5f MHz | %+.1f dBm", hov_f / 1e6, hov_db)
		tx := min(mp.x + gu(sc, 14), plot.x + plot.width - gu(sc, 290))
		ty := max(plot.y + gu(sc, 6), mp.y - gu(sc, 28))
		rl.DrawRectangleRec(rl.Rectangle{tx - gu(sc, 6), ty - gu(sc, 3), gu(sc, 285), gu(sc, 24)}, rl.Color{4, 18, 9, 225})
		rl.DrawRectangleLinesEx(rl.Rectangle{tx - gu(sc, 6), ty - gu(sc, 3), gu(sc, 285), gu(sc, 24)}, 1.0, COL_CRT_MID)
		draw_text_l(a.font_mono, tip_s, tx, ty, gf(sc, 15.5), COL_CRT_CORE, 0.5)

		// Interaction: Grab RF filter wall if within 12px, else click to tune directly!
		if rl.IsMouseButtonPressed(.LEFT) {
			grab_tol := gu(sc, 13)
			if lo_in && math.abs(mp.x - x_lo_raw) <= grab_tol {
				cs.drag_wall = 1
			} else if hi_in && math.abs(mp.x - x_hi_raw) <= grab_tol {
				cs.drag_wall = 2
			} else {
				act.kind    = .Tune_Freq
				act.freq_hz = hov_f
			}
		}
	}

	// Continue dragging RF filter wall even if cursor moves slightly outside plot vertically
	if !blocked && cs.drag_wall != 0 {
		if rl.IsMouseButtonDown(.LEFT) {
			u_x := math.clamp(f64((mp.x - plot.x) / max(1.0, plot.width)), 0.0, 1.0)
			cur_f := view_lo + u_x * span
			act.kind       = .Set_RF_Filter_Edge
			act.is_end     = (cs.drag_wall == 2)
			act.rel_off_hz = cur_f - eff_rx_hz
		} else {
			cs.drag_wall = 0
		}
	}

	rl.DrawRectangleRoundedLinesEx(glass, 0.035, 12, gu(sc, 2.2), rl.Color{24, 68, 34, 220})
	rl.EndScissorMode()

	return act
}

// ---------------------------------------------------------------------------
// 2. RIGHT CRT: 3D WWII Green-Phosphor Waterfall Oscilloscope (BeginMode3D + rlgl)
// ---------------------------------------------------------------------------

draw_crt_3d_waterfall :: proc(
	cs      : ^CRT_State,
	a       : ^GUI_Assets,
	sc      : GUI_Scale,
	ctx     : ^UI_Context,
	x, y, w, h : f32,
	blocked : bool,
) -> CRT_Action {
	act := CRT_Action{}
	glass := draw_crt_housing(a, sc, x, y, w, h, "CATHODE RAY SPECTRUM TERRAIN TYPE 10B  -  3D GREEN PHOSPHOR WATERFALL")

	// Bezel quick-toggle buttons (Waterfall Mode, Refresh 1s/2s, Reset 3D Camera)
	wf_is_sub := ctx.cfg.waterfall_mode == .Excess_ZScore
	wf_lbl: cstring = "SUB-NOISE+dBm [w]" if wf_is_sub else "LINEAR dBm [w]"
	if gui_push_button(a, sc, x + w - 498, y + 6, 196, 30, wf_lbl, wf_is_sub, .Cyan, 13.5, blocked) {
		act.kind = .Toggle_WF_Mode
	}
	ref_lbl := fmt.ctprintf("STEP %.0fs [r]", ctx.cfg.refresh_sec)
	if gui_push_button(a, sc, x + w - 294, y + 6, 126, 30, ref_lbl, false, .Amber, 13.5, blocked) {
		act.kind = .Toggle_Refresh
	}
	if gui_push_button(a, sc, x + w - 160, y + 6, 120, 30, "RESET VIEW", false, .Green, 13.5, blocked) {
		crt_reset_3d_camera(cs)
	}

	// Interactive 3D camera drag-orbit & wheel-zoom right on the 3D CRT glass!
	mp := rl.GetMousePosition()
	in_glass := !blocked && rl.CheckCollisionPointRec(mp, glass)
	if in_glass && rl.IsMouseButtonPressed(.LEFT) {
		cs.dragging_3d = true
		cs.drag_last_x = mp.x
		cs.drag_last_y = mp.y
	}
	if cs.dragging_3d {
		if !blocked && rl.IsMouseButtonDown(.LEFT) {
			dx := mp.x - cs.drag_last_x
			dy := mp.y - cs.drag_last_y
			cs.drag_last_x = mp.x
			cs.drag_last_y = mp.y
			cs.cam_yaw   = math.clamp(cs.cam_yaw   - dx * 0.0045, -1.15, 1.15)
			cs.cam_pitch = math.clamp(cs.cam_pitch + dy * 0.0045,  0.14, 1.28)
		} else {
			cs.dragging_3d = false
		}
	}
	if in_glass {
		whl := rl.GetMouseWheelMove()
		if math.abs(whl) > 0.05 {
			cs.cam_dist = math.clamp(cs.cam_dist - whl * 0.9, 9.5, 24.0)
		}
		if rl.IsMouseButtonPressed(.RIGHT) {
			crt_reset_3d_camera(cs)
		}
	}

	se := ctx.se
	view_lo, view_hi := ui_current_view_bounds(ctx)
	v_span := max(1.0, view_hi - view_lo)
	floor_db := se.noise_floor_dbm

	// Auto-range peak dBm across visible waterfall rows + live PSD (EXACT same calibration as ui_render_waterfall!)
	peak_db := floor_db + 18.0
	vis_hist := min(CRT_WF_ROWS - 1, se.wf_count)
	for r in 0 ..< vis_hist {
		idx := (se.wf_head - 1 - r + MAX_WATERFALL_ROWS) % MAX_WATERFALL_ROWS
		wf_row := &se.wf_rows[idx]
		for c in 0 ..< wf_row.cols {
			if wf_row.power_db[c] > peak_db {
				peak_db = wf_row.power_db[c]
			}
		}
	}
	for i in 0 ..< CRT_SPEC_SAMPLES {
		if cs.spec_pwr_dbm[i] > peak_db {
			peak_db = cs.spec_pwr_dbm[i]
		}
	}
	peak_db = math.ceil(peak_db / 2.0) * 2.0
	if peak_db < floor_db + 18.0 {
		peak_db = floor_db + 18.0
	}
	db_lo   := floor_db + 1.5
	db_span := max(8.0, peak_db - floor_db)
	sub_span := max(6.0, peak_db - db_lo)

	// Populate 3D height grid [row 0 = live front spectrum, rows 1..vis_hist = historical waterfall rows]
	n_rows := min(CRT_WF_ROWS, 1 + vis_hist)
	cs.wf_grid_valid = n_rows

	// Row 0: Live real-time front ridge from Spectrum_Engine (makes the 3D CRT breathe at 60 FPS!)
	if se.total_frames >= 1 && se.fft_size > 0 {
		for c in 0 ..< CRT_WF_COLS {
			f0 := view_lo + v_span * f64(c) / f64(CRT_WF_COLS)
			f1 := view_lo + v_span * f64(c + 1) / f64(CRT_WF_COLS)
			b0 := math.clamp(spectrum_freq_to_bin(se, f0), 0, se.fft_size - 1)
			b1 := math.clamp(spectrum_freq_to_bin(se, f1), b0 + 1, se.fft_size)
			max_p   := 1e-20
			max_z   := -10.0
			best_sn := -30.0
			for b in b0 ..< b1 {
				if se.psd_avg[b] > max_p { max_p = se.psd_avg[b] }
				if se.matched_z[b] > max_z {
					max_z   = se.matched_z[b]
					best_sn = se.matched_snr_db[b]
				}
			}
			col_p := power_to_db(max_p) + se.dbm_offset_db
			if wf_is_sub {
				if col_p >= db_lo && (max_z >= 3.0 || col_p >= db_lo + 3.0) {
					frac := math.clamp((col_p - db_lo) / sub_span, 0.0, 1.0)
					cs.wf_grid_h[0][c]   = f32(0.18 + 0.82 * frac)
					cs.wf_grid_sub[0][c] = false
				} else if max_z >= 3.8 {
					sub_h := 0.16 if (best_sn >= -6.0 || max_z >= 7.5) else 0.10
					cs.wf_grid_h[0][c]   = f32(sub_h)
					cs.wf_grid_sub[0][c] = true
				} else {
					cs.wf_grid_h[0][c]   = f32(math.clamp((col_p - floor_db) / db_span, 0.0, 0.05))
					cs.wf_grid_sub[0][c] = false
				}
			} else {
				cs.wf_grid_h[0][c]   = f32(math.clamp((col_p - floor_db) / db_span, 0.0, 1.0))
				cs.wf_grid_sub[0][c] = false
			}
		}
	} else {
		for c in 0 ..< CRT_WF_COLS {
			cs.wf_grid_h[0][c]   = 0.0
			cs.wf_grid_sub[0][c] = false
		}
	}

	// Rows 1 .. n_rows-1: Historical waterfall slices mapped cleanly onto current [view_lo .. view_hi]
	for r in 1 ..< n_rows {
		hist_r := r - 1
		idx := (se.wf_head - 1 - hist_r + MAX_WATERFALL_ROWS) % MAX_WATERFALL_ROWS
		wf_row := &se.wf_rows[idx]
		src_c := max(1, wf_row.cols)
		row_span := max(1.0, wf_row.span_hz)
		row_lo := wf_row.center_hz - 0.5 * row_span

		for c in 0 ..< CRT_WF_COLS {
			f0 := view_lo + v_span * f64(c) / f64(CRT_WF_COLS)
			f1 := view_lo + v_span * f64(c + 1) / f64(CRT_WF_COLS)
			u0 := (f0 - row_lo) / row_span
			u1 := (f1 - row_lo) / row_span
			if u1 <= 0.0 || u0 >= 1.0 {
				cs.wf_grid_h[r][c]   = 0.0
				cs.wf_grid_sub[r][c] = false
				continue
			}
			i0 := math.clamp(int(math.floor(u0 * f64(src_c))), 0, src_c - 1)
			i1 := math.clamp(int(math.ceil(u1 * f64(src_c))), i0 + 1, src_c)
			col_p   := -200.0
			col_z   := -10.0
			col_snr := -30.0
			for k in i0 ..< i1 {
				if wf_row.power_db[k] > col_p { col_p = wf_row.power_db[k] }
				if wf_row.excess_z[k] > col_z {
					col_z   = wf_row.excess_z[k]
					col_snr = wf_row.snr_db[k]
				}
			}

			if wf_is_sub {
				if col_p >= db_lo && (col_z >= 3.0 || col_p >= db_lo + 3.0) {
					frac := math.clamp((col_p - db_lo) / sub_span, 0.0, 1.0)
					cs.wf_grid_h[r][c]   = f32(0.18 + 0.82 * frac)
					cs.wf_grid_sub[r][c] = false
				} else if col_z >= 3.8 {
					sub_h := 0.16 if (col_snr >= -6.0 || col_z >= 7.5) else 0.10
					cs.wf_grid_h[r][c]   = f32(sub_h)
					cs.wf_grid_sub[r][c] = true
				} else {
					cs.wf_grid_h[r][c]   = 0.0
					cs.wf_grid_sub[r][c] = false
				}
			} else {
				cs.wf_grid_h[r][c]   = f32(math.clamp((col_p - floor_db) / db_span, 0.0, 1.0))
				cs.wf_grid_sub[r][c] = false
			}
		}
	}

	// Render 3D Green-Phosphor Waterfall Terrain into dedicated CRT RenderTexture2D!
	if cs.wf_rt_ready {
		rl.BeginTextureMode(cs.wf_rt)
		rl.ClearBackground(COL_CRT_BG)

		// Camera orbiting around center of 3D oscilloscope terrain
		target := rl.Vector3{0.0, 1.05, 0.2}
		cp := math.cos(cs.cam_pitch)
		sp := math.sin(cs.cam_pitch)
		cy := math.cos(cs.cam_yaw)
		sy := math.sin(cs.cam_yaw)
		cam := rl.Camera3D{
			position   = rl.Vector3{target.x + cs.cam_dist * cp * sy, target.y + cs.cam_dist * sp, target.z + cs.cam_dist * cp * cy},
			target     = target,
			up         = rl.Vector3{0.0, 1.0, 0.0},
			fovy       = 36.0,
			projection = .PERSPECTIVE,
		}

		// 3D Terrain physical dimensions inside CRT volume
		x_half :: f32(8.0)  // Frequency axis: -8.0 .. +8.0
		z_front :: f32(5.2) // Newest time slice (0s)
		z_back  :: f32(-5.4)// Oldest history slice (-Ns)
		y_scale :: f32(4.4) // Amplitude peak height

		rl.BeginMode3D(cam)
		rlgl.DisableBackfaceCulling()

		// 1. Etched 3D Phosphor Graticule Floor & Rear Amplitude Wall
		rlgl.Begin(rlgl.LINES)
		// Floor frequency lines
		for gi in 0 ..= 10 {
			gx_3d := -x_half + f32(gi) / 10.0 * (2.0 * x_half)
			rlgl.Color4ub(18, 72, 32, 145)
			rlgl.Vertex3f(gx_3d, 0.0, z_front)
			rlgl.Vertex3f(gx_3d, 0.0, z_back)
			// Vertical lines up back oscilloscope wall
			rlgl.Color4ub(14, 56, 26, 120)
			rlgl.Vertex3f(gx_3d, 0.0, z_back)
			rlgl.Vertex3f(gx_3d, y_scale, z_back)
		}
		// Floor time depth lines
		for gt in 0 ..= 8 {
			gz_3d := z_front + f32(gt) / 8.0 * (z_back - z_front)
			rlgl.Color4ub(16, 62, 28, 125)
			rlgl.Vertex3f(-x_half, 0.0, gz_3d)
			rlgl.Vertex3f(+x_half, 0.0, gz_3d)
		}
		// Back wall horizontal dBm amplitude lines
		for gy_i in 1 ..= 4 {
			gy_3d := f32(gy_i) / 4.0 * y_scale
			rlgl.Color4ub(18, 72, 32, 130)
			rlgl.Vertex3f(-x_half, gy_3d, z_back)
			rlgl.Vertex3f(+x_half, gy_3d, z_back)
		}
		rlgl.End()

		// Helper mapping height h [0..1] + depth fade [1..0.2] to authentic P1 green-phosphor terrain shade!
		surf_color :: #force_inline proc(h: f32, is_sub: bool, depth_fade: f32) -> (u8, u8, u8) {
			if is_sub {
				r := u8(math.clamp((10.0 + h * 75.0) * depth_fade, 2.0, 255.0))
				g := u8(math.clamp((55.0 + h * 190.0) * depth_fade, 8.0, 255.0))
				b := u8(math.clamp((48.0 + h * 165.0) * depth_fade, 6.0, 255.0))
				return r, g, b
			}
			// Classic P1 monochrome phosphor ramp: obsidian green -> deep emerald -> bright green -> hot phosphor core
			r := u8(math.clamp((2.0  + h * h * 145.0) * depth_fade, 2.0, 255.0))
			g := u8(math.clamp((14.0 + h * 215.0) * depth_fade, 6.0, 255.0))
			b := u8(math.clamp((6.0  + h * h * 135.0) * depth_fade, 3.0, 255.0))
			return r, g, b
		}

		// 2. Pass 1: Depth-Occluded Green-Phosphor 3D Terrain Surface (rlgl.TRIANGLES)
		if n_rows >= 2 {
			// Batch row-by-row to stay well inside rlgl's internal vertex buffer limit
			for r in 0 ..< n_rows - 1 {
				t0 := f32(r)     / f32(CRT_WF_ROWS - 1)
				t1 := f32(r + 1) / f32(CRT_WF_ROWS - 1)
				z0 := z_front + t0 * (z_back - z_front)
				z1 := z_front + t1 * (z_back - z_front)
				f0 := 1.0 - 0.68 * t0
				f1 := 1.0 - 0.68 * t1

				rlgl.Begin(rlgl.TRIANGLES)
				for c in 0 ..< CRT_WF_COLS - 1 {
					x0 := -x_half + f32(c)     / f32(CRT_WF_COLS - 1) * (2.0 * x_half)
					x1 := -x_half + f32(c + 1) / f32(CRT_WF_COLS - 1) * (2.0 * x_half)

					h00 := cs.wf_grid_h[r][c]
					h10 := cs.wf_grid_h[r][c + 1]
					h01 := cs.wf_grid_h[r + 1][c]
					h11 := cs.wf_grid_h[r + 1][c + 1]

					r00, g00, b00 := surf_color(h00, cs.wf_grid_sub[r][c], f0)
					r10, g10, b10 := surf_color(h10, cs.wf_grid_sub[r][c + 1], f0)
					r01, g01, b01 := surf_color(h01, cs.wf_grid_sub[r + 1][c], f1)
					r11, g11, b11 := surf_color(h11, cs.wf_grid_sub[r + 1][c + 1], f1)

					// Triangle 1: (00, 10, 11)
					rlgl.Color4ub(r00, g00, b00, 245); rlgl.Vertex3f(x0, h00 * y_scale, z0)
					rlgl.Color4ub(r10, g10, b10, 245); rlgl.Vertex3f(x1, h10 * y_scale, z0)
					rlgl.Color4ub(r11, g11, b11, 245); rlgl.Vertex3f(x1, h11 * y_scale, z1)

					// Triangle 2: (00, 11, 01)
					rlgl.Color4ub(r00, g00, b00, 245); rlgl.Vertex3f(x0, h00 * y_scale, z0)
					rlgl.Color4ub(r11, g11, b11, 245); rlgl.Vertex3f(x1, h11 * y_scale, z1)
					rlgl.Color4ub(r01, g01, b01, 245); rlgl.Vertex3f(x0, h01 * y_scale, z1)
				}
				rlgl.End()
			}
		}

		// 3. Pass 2: Glowing WWII Oscilloscope Scan-Trace Ridge Lines on top of Terrain!
		rlgl.SetLineWidth(1.8)
		for r in 0 ..< n_rows {
			tr := f32(r) / f32(CRT_WF_ROWS - 1)
			zz := z_front + tr * (z_back - z_front)
			fade := 1.0 - 0.72 * tr
			is_front := (r == 0)

			rlgl.Begin(rlgl.LINES)
			for c in 0 ..< CRT_WF_COLS - 1 {
				x0 := -x_half + f32(c)     / f32(CRT_WF_COLS - 1) * (2.0 * x_half)
				x1 := -x_half + f32(c + 1) / f32(CRT_WF_COLS - 1) * (2.0 * x_half)
				h0 := cs.wf_grid_h[r][c]
				h1 := cs.wf_grid_h[r][c + 1]
				hm := max(h0, h1)
				sub := cs.wf_grid_sub[r][c] || cs.wf_grid_sub[r][c + 1]

				lr, lg, lb: u8
				if sub {
					lr = u8(math.clamp((70.0  + hm * 110.0) * fade, 16.0, 255.0))
					lg = u8(math.clamp((225.0 + hm * 30.0)  * fade, 45.0, 255.0))
					lb = u8(math.clamp((195.0 + hm * 55.0)  * fade, 35.0, 255.0))
				} else if is_front {
					lr = u8(math.clamp(95.0  + hm * 155.0, 80.0, 255.0))
					lg = u8(math.clamp(225.0 + hm * 30.0, 210.0, 255.0))
					lb = u8(math.clamp(105.0 + hm * 145.0, 85.0, 255.0))
				} else {
					lr = u8(math.clamp((22.0 + hm * 185.0) * fade, 8.0, 255.0))
					lg = u8(math.clamp((96.0 + hm * 159.0) * fade, 26.0, 255.0))
					lb = u8(math.clamp((32.0 + hm * 165.0) * fade, 10.0, 255.0))
				}

				rlgl.Color4ub(lr, lg, lb, 255)
				rlgl.Vertex3f(x0, h0 * y_scale + 0.03, zz)
				rlgl.Vertex3f(x1, h1 * y_scale + 0.03, zz)
			}
			rlgl.End()
		}

		// 4. Pass 3: 3D Tuned Frequency Hairline & Filter Passband Track cutting through Terrain!
		eff_rx_hz := ctx.tuned_freq_hz + ctx.clarifier_hz
		if eff_rx_hz >= view_lo && eff_rx_hz <= view_hi {
			tu := f32((eff_rx_hz - view_lo) / v_span)
			tx := -x_half + tu * (2.0 * x_half)

			rlgl.DisableDepthMask()
			rlgl.Begin(rlgl.TRIANGLES)
			rlgl.Color4ub(255, 118, 76, 48)
			rlgl.Vertex3f(tx, 0.0,     z_front)
			rlgl.Vertex3f(tx, 0.0,     z_back)
			rlgl.Vertex3f(tx, y_scale, z_back)

			rlgl.Vertex3f(tx, 0.0,     z_front)
			rlgl.Vertex3f(tx, y_scale, z_back)
			rlgl.Vertex3f(tx, y_scale, z_front)
			rlgl.End()

			rlgl.Begin(rlgl.LINES)
			rlgl.Color4ub(255, 130, 82, 230)
			rlgl.Vertex3f(tx, 0.04, z_front)
			rlgl.Vertex3f(tx, 0.04, z_back)
			rlgl.Vertex3f(tx, 0.04, z_front)
			rlgl.Vertex3f(tx, y_scale, z_front)
			rlgl.End()
			rlgl.EnableDepthMask()
		}

		rlgl.SetLineWidth(1.0)
		rlgl.EnableBackfaceCulling()
		rl.EndMode3D()
		rl.EndTextureMode()

		// Blit flipped 3D RenderTexture2D cleanly into the right CRT phosphor glass!
		rl.BeginScissorMode(i32(glass.x), i32(glass.y), i32(glass.width), i32(glass.height))
		src_rt := rl.Rectangle{0, 0, f32(cs.wf_rt.texture.width), -f32(cs.wf_rt.texture.height)}
		rl.DrawTexturePro(cs.wf_rt.texture, src_rt, glass, rl.Vector2{0, 0}, 0.0, rl.WHITE)

		// Curved CRT glass scanlines + vignette overlay BEFORE crisp HUD legends!
		rl.DrawTexturePro(
			a.crt_glass_tex,
			rl.Rectangle{0, 0, f32(a.crt_glass_tex.width), f32(a.crt_glass_tex.height)},
			glass,
			rl.Vector2{0, 0},
			0.0,
			rl.WHITE,
		)

		// Phosphor HUD overlay inside 3D CRT glass (exact range, dBm scale & depth readout)
		hud_top := fmt.ctprintf("3D TERRAIN [%s] | %.4f..%.4f MHz | FLOOR %.0f .. PEAK %.0f dBm",
			"SUB-NOISE+dBm" if wf_is_sub else "LINEAR dBm",
			view_lo / 1e6, view_hi / 1e6, floor_db, peak_db,
		)
		draw_text_l(a.font_mono, hud_top, glass.x + gu(sc, 16), glass.y + gu(sc, 10), gf(sc, 16.0), COL_CRT_BRIGHT, 0.5)

		max_age := f64(max(0, vis_hist)) * ctx.cfg.refresh_sec
		hud_age := fmt.ctprintf("DEPTH 0s..-%.0fs | DRAG=ORBIT WHEEL=ZOOM", max_age)
		draw_text_r(a.font_mono, hud_age, glass.x + glass.width - gu(sc, 16), glass.y + gu(sc, 10), gf(sc, 15.0), COL_CRT_MID, 0.4)

		// Bottom frequency axis & green-phosphor dBm intensity legend bar
		draw_text_l(a.font_mono, fmt.ctprintf("%.3f MHz", view_lo / 1e6), glass.x + gu(sc, 20), glass.y + glass.height - gu(sc, 26), gf(sc, 15.5), COL_CRT_BRIGHT, 0.4)
		draw_text_c(a.font_mono, fmt.ctprintf("%.3f MHz", 0.5 * (view_lo + view_hi) / 1e6), glass.x + glass.width * 0.5, glass.y + glass.height - gu(sc, 26), gf(sc, 15.5), COL_CRT_BRIGHT, 0.4)
		draw_text_r(a.font_mono, fmt.ctprintf("%.3f MHz", view_hi / 1e6), glass.x + glass.width - gu(sc, 20), glass.y + glass.height - gu(sc, 26), gf(sc, 15.5), COL_CRT_BRIGHT, 0.4)

		// Compact P1 phosphor intensity gradient scale at bottom-left above axis
		leg_x := glass.x + gu(sc, 20)
		leg_y := glass.y + glass.height - gu(sc, 48)
		leg_w := gu(sc, 220)
		leg_h := gu(sc, 11)
		rl.DrawRectangleGradientH(i32(leg_x), i32(leg_y), i32(leg_w), i32(leg_h), rl.Color{6, 28, 12, 240}, COL_CRT_CORE)
		rl.DrawRectangleLinesEx(rl.Rectangle{leg_x, leg_y, leg_w, leg_h}, 1.0, COL_CRT_MID)
		draw_text_l(a.font_mono, fmt.ctprintf("%.0f..%.0f dBm", floor_db, peak_db), leg_x + leg_w + gu(sc, 10), leg_y - gu(sc, 3), gf(sc, 14.5), COL_CRT_BRIGHT, 0.4)
		if wf_is_sub {
			rl.DrawRectangleRec(rl.Rectangle{leg_x + leg_w + gu(sc, 152), leg_y, gu(sc, 14), leg_h}, COL_CRT_SUBNOISE)
			draw_text_l(a.font_mono, "SUB-NOISE (SNR<0dB)", leg_x + leg_w + gu(sc, 172), leg_y - gu(sc, 3), gf(sc, 14.5), COL_CRT_SUBNOISE, 0.4)
		}

		rl.DrawRectangleRoundedLinesEx(glass, 0.035, 12, gu(sc, 2.2), rl.Color{24, 68, 34, 220})
		rl.EndScissorMode()
	}

	return act
}









// WWII British Radio GUI — Decoder Strips, Portugal CB Lamp Bank, Intercept Table, Dossier & Modals
//
// Provides full feature parity with the terminal UI inside an authentic British Admiralty
// glass/brass interface:
//   - Interactive 40-channel Portugal CB lamp selector strip
//   - Live FM Stereo Pilot & IEC 62106 RDS teleprinter readout + CW Morse ticker tape
//   - Clickable, scrollable Signals Intelligence Intercept Table with phosphor ON/OFF timelines
//   - Full Archaeological Dossier card
//   - Non-blocking WWII brass-framed modals for Go-To, CB#, Command, Band Presets, Custom Filter
//     Designer, Sample Rate Selector, TOML 10,000-Memory Browser & Saver, IQ Dump/Replay,
//     WAV Save, and Full Operator's Manual!

// package main

// import "core:fmt"
// import "core:math"
import "core:strconv"
import "core:strings"
// import "core:sync"
// import rl "rlv:raylib"

// Active modal overlay kind (None = normal live radio console).
GUI_Modal_Kind :: enum {
	None,
	Go_To,
	CB_Channel,
	Command_Line,
	Band_Presets,
	Custom_Filter,
	Sample_Rate,
	Memory_Browser,
	Memory_Save,
	IQ_Dump,
	IQ_Replay,
	WAV_Save,
	Manual_Help,
}

// Self-contained editable single-line text field buffer for GUI modals.
GUI_Text_Input :: struct {
	buf : [256]u8,
	len : int,
}

text_input_set :: proc(ti: ^GUI_Text_Input, s: string) {
	n := min(len(s), len(ti.buf) - 1)
	if n > 0 {
		copy(ti.buf[:n], s[:n])
	}
	ti.len = n
	ti.buf[n] = 0
}

text_input_str :: proc(ti: ^GUI_Text_Input) -> string {
	return string(ti.buf[:ti.len])
}

text_input_clear :: proc(ti: ^GUI_Text_Input) {
	ti.len = 0
	ti.buf[0] = 0
}

// Polls raylib character & backspace input into an active GUI_Text_Input.
text_input_poll :: proc(ti: ^GUI_Text_Input) {
	for {
		ch := rl.GetCharPressed()
		if ch == 0 { break }
		if ch >= 32 && ch <= 126 && ti.len < len(ti.buf) - 1 {
			ti.buf[ti.len] = u8(ch)
			ti.len += 1
			ti.buf[ti.len] = 0
		}
	}
	if (rl.IsKeyPressed(.BACKSPACE) || rl.IsKeyPressedRepeat(.BACKSPACE)) && ti.len > 0 {
		ti.len -= 1
		ti.buf[ti.len] = 0
	}
}

// Persistent state for tables, scrolling, and active modals.
GUI_Panels_State :: struct {
	table_scroll   : int,
	modal          : GUI_Modal_Kind,
	input_a        : GUI_Text_Input, // Primary input (Go-To, Filter, Rate, Slot, Path)
	input_b        : GUI_Text_Input, // Secondary input (Memory Name)
	input_c        : GUI_Text_Input, // Tertiary input (Memory Description)
	focus_field    : int,            // 0, 1, or 2 in multi-field modals
	mem_scroll     : int,
	mem_sel_idx    : int,
	help_scroll    : int,
	just_opened    : bool, // Prevents same-frame hotkey (e.g. 'h') from closing the modal it just opened!
}

// ---------------------------------------------------------------------------
// 1. Middle Telemetry, Portugal CB 40-CH Strip, RDS Bar & CW Morse Tape
// ---------------------------------------------------------------------------

draw_telemetry_and_decoder_strip :: proc(
	a       : ^GUI_Assets,
	sc      : GUI_Scale,
	ctx     : ^UI_Context,
	x, y, w, h : f32,
	blocked : bool,
) -> (cb_clicked: int, clear_morse: bool) {
	rec := grect(sc, x, y, w, h)
	rl.DrawRectangleRounded(rec, 0.08, 6, rl.Color{10, 14, 11, 240})
	rl.DrawRectangleRoundedLinesEx(rec, 0.08, 6, gu(sc, 2.0), COL_BRASS_DARK)

	show_cb := (ctx.cfg.mode == .CB_Portugal || cb_portugal_find_channel(ctx.tuned_freq_hz) > 0) && ctx.cb_metrics != nil
	show_rds := len(ctx.rds_banner) > 0

	// Top row (y..y+42): Active Decoder (CB 40-CH Lamp Strip OR FM-RDS OR CW Morse Tape)
	if show_cb {
		// Interactive 40-Channel Portugal CB Lamp Strip!
		draw_text_l(a.font_serif, "PT CB 40-CH:", rec.x + gu(sc, 14), rec.y + gu(sc, 11), gf(sc, 16.5), COL_BRASS_SHINE, 0.8)
		tuned_ch := cb_portugal_find_channel(ctx.tuned_freq_hz)
		btn_x0 := x + 168.0
		btn_w  := (w - 350.0) / 40.0
		abv_cnt := 0
		sub_cnt := 0
		mp := rl.GetMousePosition()
		for i in 0 ..< CB_NUM_CHANNELS {
			m := ctx.cb_metrics[i]
			if m.above_noise { abv_cnt += 1 } else if m.sub_noise { sub_cnt += 1 }
			bx := btn_x0 + f32(i) * btn_w
			br := grect(sc, bx, y + 6, btn_w - 3.0, 34)
			hov := !blocked && rl.CheckCollisionPointRec(mp, br)
			is_t := (m.channel == tuned_ch)
			bg := rl.Color{18, 22, 19, 255}
			fg := COL_IVORY_FAINT
			bd := COL_STEEL_DARK
			if is_t {
				bg = rl.Color{74, 52, 16, 255}
				fg = COL_AMBER_BRIGHT
				bd = COL_AMBER_GLOW
			} else if m.above_noise {
				bg = rl.Color{16, 62, 26, 255}
				fg = COL_CRT_BRIGHT
				bd = COL_CRT_MID
			} else if m.sub_noise {
				bg = rl.Color{14, 52, 48, 255}
				fg = COL_CRT_SUBNOISE
				bd = COL_CRT_SUBNOISE
			}
			if hov { bd = COL_BRASS_SHINE }
			rl.DrawRectangleRounded(br, 0.18, 4, bg)
			rl.DrawRectangleRoundedLinesEx(br, 0.18, 4, gu(sc, 1.4), bd)
			draw_text_cmid(a.font_mono, fmt.ctprintf("%02d", m.channel), br.x + 0.5 * br.width, br.y + 0.52 * br.height, gf(sc, 14.5), fg, 0.2)
			if hov && rl.IsMouseButtonPressed(.LEFT) {
				cb_clicked = m.channel
			}
		}
		draw_text_r(a.font_mono, fmt.ctprintf("ABV:%d SUB:%d", abv_cnt, sub_cnt), rec.x + rec.width - gu(sc, 14), rec.y + gu(sc, 12), gf(sc, 15.5), COL_CRT_MID, 0.5)
	} else if ctx.show_morse {
		// Real-Time CW Morse Code Ticker Tape!
		draw_text_l(a.font_serif, fmt.ctprintf("CW MORSE (%.0f WPM):", ctx.morse_wpm), rec.x + gu(sc, 16), rec.y + gu(sc, 10), gf(sc, 18.0), COL_BRASS_SHINE, 0.8)
		tape_r := grect(sc, x + 260, y + 6, w - 410, 34)
		rl.DrawRectangleRounded(tape_r, 0.12, 4, COL_CRT_BG)
		rl.DrawRectangleRoundedLinesEx(tape_r, 0.12, 4, gu(sc, 1.4), COL_CRT_MID)
		tail := ctx.morse_text
		if len(tail) > 140 { tail = tail[len(tail) - 140:] }
		morse_line := fmt.ctprintf("%s [%s]", tail, ctx.morse_sym)
		draw_text_l(a.font_mono, morse_line, tape_r.x + gu(sc, 12), tape_r.y + gu(sc, 7), gf(sc, 18.5), COL_CRT_CORE, 0.8)
		if gui_push_button(a, sc, x + w - 138, y + 7, 124, 32, "CLR TAPE [z]", false, .Amber, 13.5, blocked) {
			clear_morse = true
		}
	} else if show_rds {
		// Glowing FM Stereo Pilot & IEC 62106 RDS Teleprinter Bar
		draw_jewel_lamp(sc, x + 26, y + 23, 8.0, strings.contains(ctx.rds_banner, "STEREO-LOCK"), .Green)
		rds_c := fmt.ctprintf("%s", ctx.rds_banner)
		draw_text_l(a.font_mono, rds_c, rec.x + gu(sc, 46), rec.y + gu(sc, 10), gf(sc, 18.5), COL_CRT_BRIGHT, 0.6)
	} else {
		// Default live telemetry line showing Active Filters & Recorders
		flt := app_cfg_active_filter(ctx.cfg)
		rf_lo, rf_hi, is_c := active_rf_filter_bounds(flt, ctx.active_demod)
		aud_max_m := int(ctx.aud_ring_max_s) / 60
		aud_max_s := int(ctx.aud_ring_max_s) % 60
		iq_s := fmt.tprintf("IQ-%dGB %.0f/%.0fs", ctx.iq_ring_gb, ctx.iq_ring_rec_s, ctx.iq_ring_max_s) if ctx.iq_ring_active else ("REPLAY" if ctx.replay_active else "IQ-RING:OFF")
		wv_s := fmt.tprintf("WAV-1GB %.0fs/%dm%02ds", ctx.aud_ring_rec_s, aud_max_m, aud_max_s) if ctx.aud_ring_active else fmt.tprintf("WAV-1GB:OFF(max %dm%02ds)", aud_max_m, aud_max_s)
		info := fmt.ctprintf(
			"RF-FILT[%s]: %+.1f..%+.1fkHz (BW %s)   |   AUD-BPF[%s]: %.0f..%.0f Hz   |   %s   |   %s",
			"CUST" if is_c else "DEF", rf_lo / 1000.0, rf_hi / 1000.0, format_bw_short(max(50.0, rf_hi - rf_lo)),
			"ON" if ctx.cfg.audio_bpf_enabled else "OFF", ctx.cfg.audio_bpf_start_hz, ctx.cfg.audio_bpf_end_hz,
			iq_s, wv_s,
		)
		draw_text_l(a.font_mono, info, rec.x + gu(sc, 18), rec.y + gu(sc, 11), gf(sc, 17.5), COL_CRT_MID, 0.5)
	}

	// Bottom row (y+46..y+78): Status Annunciator + Active Memory Slot + Seek Banner
	rl.DrawLineEx(
		rl.Vector2{rec.x + gu(sc, 10), rec.y + gu(sc, 44)},
		rl.Vector2{rec.x + rec.width - gu(sc, 10), rec.y + gu(sc, 44)},
		1.0, rl.Color{46, 54, 48, 160},
	)
	seek_tag := "  |  SEEKING <<" if ctx.seek_dir < 0 else ("  |  SEEKING >>" if ctx.seek_dir > 0 else "")
	mem_tag := ""
	if ctx.active_mem_slot > 0 {
		mem_tag = fmt.tprintf("  ||  MEM #%05d: %s (%s)", ctx.active_mem_slot, ctx.active_mem_name, ctx.active_mem_desc)
	}
	st_txt := ctx.status_msg if len(ctx.status_msg) > 0 else "ADMIRALTY INTERCEPT RECEIVER READY  -  CLICK SPECTRUM TO TUNE, DRAG FILTER WALLS, OR PRESS [h] FOR MANUAL"
	full_st := fmt.ctprintf("STATUS: %s%s%s", st_txt, seek_tag, mem_tag)
	st_col := COL_LAMP_RED_ON if strings.contains(st_txt, "ERROR") else (COL_AMBER_BRIGHT if ctx.seek_dir != 0 else COL_AMBER_GLOW)
	draw_text_l(a.font_mono, full_st, rec.x + gu(sc, 18), rec.y + gu(sc, 51), gf(sc, 17.0), st_col, 0.5)

	// Right-aligned live CW Morse alert or Audio BPF badge when CB/RDS occupies top row
	if show_cb || show_rds {
		flt := app_cfg_active_filter(ctx.cfg)
		abpf := fmt.ctprintf("AUD-BPF:%s[%.0f..%.0fHz] | RF:%s",
			"ON" if ctx.cfg.audio_bpf_enabled else "OFF",
			ctx.cfg.audio_bpf_start_hz, ctx.cfg.audio_bpf_end_hz,
			format_custom_filter_short(flt),
		)
		draw_text_r(a.font_mono, abpf, rec.x + rec.width - gu(sc, 16), rec.y + gu(sc, 51), gf(sc, 15.5), COL_IVORY_DIM, 0.4)
	}
	return cb_clicked, clear_morse
}

// ---------------------------------------------------------------------------
// 2. Right Panel: Intercepted Signals Table & Archaeological Dossier
// ---------------------------------------------------------------------------

Signals_Panel_Action :: struct {
	select_track_id : int,  // > 0 when user clicked a signal row
	cycle_sort      : bool,
	step_sel        : int,  // -1 prev, +1 next
}

draw_signals_intelligence_panel :: proc(
	ps      : ^GUI_Panels_State,
	a       : ^GUI_Assets,
	sc      : GUI_Scale,
	ctx     : ^UI_Context,
	x, y, w, h : f32,
	blocked : bool,
) -> Signals_Panel_Action {
	act := Signals_Panel_Action{}

	// Split height: Top 66% Intercept Table, Bottom 34% Selected Signal Archaeological Dossier
	tbl_h := h * 0.655
	dos_y := y + tbl_h + 12.0
	dos_h := h - tbl_h - 12.0

	// ---- TOP: DETECTED SIGNALS TABLE ----
	draw_wwii_subpanel(a, sc, x, y, w, tbl_h, "SIGNALS INTELLIGENCE INTERCEPT LOG")

	tr := ctx.tr
	order: [MAX_SIGNALS]int
	cnt := tracker_get_sorted_indices(tr, ctx.cfg.sort_mode, order[:])

	// Toolbar row inside panel
	tb_y := y + 28.0
	draw_text_l(a.font_mono, fmt.ctprintf("CONTACTS: %d  |  GREEN=ABOVE  CYAN=SUB-NOISE(SNR<0dB)", cnt), gx(sc, x + 22), gy(sc, tb_y + 5), gf(sc, 15.5), COL_CRT_MID, 0.4)

	sort_lbl := fmt.ctprintf("SORT: %s [s]", sort_mode_name(ctx.cfg.sort_mode))
	if gui_push_button(a, sc, x + w - 418, tb_y, 200, 30, sort_lbl, true, .Amber, 14.0, blocked) {
		act.cycle_sort = true
	}
	if gui_push_button(a, sc, x + w - 210, tb_y, 92, 30, "PREV [k]", false, .Green, 13.5, blocked) {
		act.step_sel = -1
	}
	if gui_push_button(a, sc, x + w - 110, tb_y, 92, 30, "NEXT [j]", false, .Green, 13.5, blocked) {
		act.step_sel = +1
	}

	// Dark P1 green-tinted glass table area
	box := grect(sc, x + 16, y + 66, w - 32, tbl_h - 82)
	rl.DrawRectangleRounded(box, 0.02, 6, rl.Color{4, 12, 7, 245})
	rl.DrawRectangleRoundedLinesEx(box, 0.02, 6, gu(sc, 1.6), COL_CRT_GRID)

	// Column headers (space-aligned cleanly with pad_right data columns!)
	hdr_y := box.y + gu(sc, 8)
	hdr: cstring = "SEL  ID   CH   MOD(CONF)        F_START  ..   F_STOP   BW(Hz) PWR(dBm) SNR(dB) Z(sig)   ST  DUTY"
	draw_text_l(a.font_mono, hdr, box.x + gu(sc, 10), hdr_y, gf(sc, 14.5), COL_BRASS_SHINE, 0.3)
	draw_text_l(a.font_mono, "ON/OFF TIMELINE", box.x + gu(sc, 1012), hdr_y, gf(sc, 14.5), COL_BRASS_SHINE, 0.3)
	rl.DrawLineEx(
		rl.Vector2{box.x + gu(sc, 6), hdr_y + gu(sc, 22)},
		rl.Vector2{box.x + box.width - gu(sc, 6), hdr_y + gu(sc, 22)},
		1.0, COL_CRT_GRID,
	)

	row_y0 := hdr_y + gu(sc, 26)
	row_h  := gu(sc, 25.0)
	vis_rows := max(1, int((box.y + box.height - row_y0 - gu(sc, 6)) / row_h))

	// Scroll wheel inside intercept table
	mp := rl.GetMousePosition()
	if !blocked && rl.CheckCollisionPointRec(mp, box) {
		whl := rl.GetMouseWheelMove()
		if whl > 0.1  { ps.table_scroll -= 2 }
		if whl < -0.1 { ps.table_scroll += 2 }
	}
	max_scr := max(0, cnt - vis_rows)
	ps.table_scroll = math.clamp(ps.table_scroll, 0, max_scr)

	rl.BeginScissorMode(i32(box.x), i32(row_y0), i32(box.width), i32(box.y + box.height - row_y0 - gu(sc, 4)))
	if cnt == 0 {
		draw_text_c(a.font_mono, "(Integrating radiometric spectrum... awaiting signals above 4.6 sigma threshold)",
			box.x + 0.5 * box.width, row_y0 + gu(sc, 40), gf(sc, 16.5), COL_CRT_DIM, 0.5)
	} else {
		end_p := min(cnt, ps.table_scroll + vis_rows)
		for p in ps.table_scroll ..< end_p {
			tk := &tr.tracks[order[p]]
			f  := &tk.features
			ry := row_y0 + f32(p - ps.table_scroll) * row_h
			rrec := rl.Rectangle{box.x + gu(sc, 4), ry, box.width - gu(sc, 8), row_h - gu(sc, 2)}
			is_sel := (tk.id == tr.selected_id)
			hov := !blocked && rl.CheckCollisionPointRec(mp, rrec)

			if is_sel {
				rl.DrawRectangleRounded(rrec, 0.14, 4, rl.Color{38, 72, 34, 170})
				rl.DrawRectangleRoundedLinesEx(rrec, 0.14, 4, 1.2, COL_AMBER_GLOW)
			} else if hov {
				rl.DrawRectangleRounded(rrec, 0.14, 4, rl.Color{18, 44, 24, 140})
			} else if (p & 1) == 1 {
				rl.DrawRectangleRec(rrec, rl.Color{8, 22, 12, 90})
			}

			if hov && rl.IsMouseButtonPressed(.LEFT) {
				act.select_track_id = tk.id
			}

			is_sub := f.snr_db < 0.0
			txt_col := COL_AMBER_BRIGHT if is_sel else (COL_CRT_SUBNOISE if is_sub else COL_CRT_BRIGHT)
			sel_m := ">>>" if is_sel else (" v " if is_sub else "   ")
			ch_s := fmt.tprintf("CH%02d", tk.cb_channel) if tk.cb_channel > 0 else " -- "
			st_s := "ON " if tk.is_on else "OFF"
			id_s   := pad_right(fmt.tprintf("#%d", tk.id), 4)
			conf_s := pad_right(fmt.tprintf("%.0f%%", tk.confidence), 4)
			f0_s   := pad_right(fmt.tprintf("%.5f", tk.f_start_hz / 1e6), 9)
			f1_s   := pad_right(fmt.tprintf("%.5f", tk.f_stop_hz / 1e6), 9)
			bw_s   := pad_right(fmt.tprintf("%.0f", tk.bw_hz), 6)
			pwr_s  := pad_right(fmt.tprintf("%+.1f", f.band_power_dbm), 7)
			snr_s  := pad_right(fmt.tprintf("%+.1f", f.snr_db), 6)
			z_s    := pad_right(fmt.tprintf("%.1f", f.z_score), 7)
			duty_s := pad_right(fmt.tprintf("%.0f%%", f.duty_cycle_pct), 4)
			row_s := fmt.ctprintf(
				"%s %s %4s %-9s(%s) %s..%s %s %s %s %s %s %s",
				sel_m, id_s, ch_s, modulation_name(tk.mod), conf_s,
				f0_s, f1_s, bw_s, pwr_s, snr_s, z_s, st_s, duty_s,
			)
			draw_text_l(a.font_mono, row_s, rrec.x + gu(sc, 6), ry + gu(sc, 4), gf(sc, 14.5), txt_col, 0.3)

			// Graphical Phosphor ON/OFF Sparkline Timeline on right side of row!
			tl_x := rrec.x + gu(sc, 1005)
			tl_w := max(gu(sc, 40), rrec.x + rrec.width - tl_x - gu(sc, 8))
			tl_y := ry + gu(sc, 5)
			tl_h := row_h - gu(sc, 11)
			rl.DrawRectangleRec(rl.Rectangle{tl_x, tl_y, tl_w, tl_h}, rl.Color{4, 16, 8, 200})
			n_slots := min(TIMELINE_SLOTS, max(1, tk.timeline_count))
			pip_w := tl_w / f32(TIMELINE_SLOTS)
			start_slot := (tk.timeline_head - n_slots + TIMELINE_SLOTS) % TIMELINE_SLOTS
			for s in 0 ..< n_slots {
				on_bit := tk.timeline[(start_slot + s) % TIMELINE_SLOTS]
				if on_bit {
					px := tl_x + f32(TIMELINE_SLOTS - n_slots + s) * pip_w
					pcol := COL_AMBER_GLOW if is_sel else (COL_CRT_SUBNOISE if is_sub else COL_CRT_BRIGHT)
					rl.DrawRectangleRec(rl.Rectangle{px, tl_y + 1, max(1.5, pip_w - 0.8), tl_h - 2}, pcol)
				}
			}
			rl.DrawRectangleLinesEx(rl.Rectangle{tl_x, tl_y, tl_w, tl_h}, 1.0, COL_CRT_GRID_SUB)
		}
	}
	rl.EndScissorMode()

	// ---- BOTTOM: SELECTED SIGNAL ARCHAEOLOGICAL DOSSIER ----
	draw_wwii_subpanel(a, sc, x, dos_y, w, dos_h, "SELECTED SIGNAL ARCHAEOLOGICAL DOSSIER")

	dbox := grect(sc, x + 16, dos_y + 28, w - 32, dos_h - 42)
	rl.DrawRectangleRounded(dbox, 0.03, 6, rl.Color{5, 14, 8, 240})
	rl.DrawRectangleRoundedLinesEx(dbox, 0.03, 6, gu(sc, 1.5), COL_CRT_GRID)

	tk := tracker_find_selected(tr)
	if tk == nil {
		draw_text_c(a.font_mono, "No target signal selected. Click any row above, click the 2D CRT, or press [j]/[k] / SEEK.",
			dbox.x + 0.5 * dbox.width, dbox.y + 0.45 * dbox.height, gf(sc, 17.0), COL_CRT_DIM, 0.5)
	} else {
		f := &tk.features
		now_ms := now_unix_ms()
		cur_dur := max(i64(0), now_ms - tk.last_change_ms)
		ch_note := ""
		if tk.cb_channel > 0 {
			if info, ok := cb_portugal_channel_info(tk.cb_channel); ok {
				ch_note = fmt.tprintf(" [PT-CB CH%02d %s]", info.number, info.tag)
			}
		}
		deep_tag := "DEEP-24kS/s + 1.46Hz-QRSS" if f.has_deep_iq else "WIDEBAND-SPEC"
		l1 := fmt.ctprintf("#%02d %s (%.0f%%)%s  |  Center %.6f MHz [%.6f .. %.6f MHz]  BW %.0f Hz",
			tk.id, modulation_name(tk.mod), tk.confidence, ch_note,
			tk.f_center_hz / 1e6, tk.f_start_hz / 1e6, tk.f_stop_hz / 1e6, tk.bw_hz)
		l2 := fmt.ctprintf("Analysis: %s  |  Evidence: %s", deep_tag, tk.reason)

		feat_buf: [220]u8
		feat_s := format_feature_summary(f, feat_buf[:])
		extra_dig := ""
		if tk.mod == .CW_Morse && f.cw_est_wpm > 0.0 {
			extra_dig = fmt.tprintf(" WPM=%.0f", f.cw_est_wpm)
		} else if tk.mod == .RTTY && f.twin_peak_sep_hz > 0.0 {
			extra_dig = fmt.tprintf(" Shift=%.0fHz", f.twin_peak_sep_hz)
		} else if f.pitch_f0_hz > 0.0 {
			extra_dig = fmt.tprintf(" VocalF0=%.0fHz", f.pitch_f0_hz)
		}
		l3 := fmt.ctprintf("Stats: %s%s", feat_s, extra_dig)
		l4 := fmt.ctprintf(
			"Timing: State=%s (%dms) | Burst=%dms Pause=%dms | Trans=%d | Duty=%.1f%% | Pwr=%+.1fdBm SNR=%+.1fdB (Z=%.1f sigma)",
			"ON" if tk.is_on else "OFF", cur_dur, tk.last_burst_ms, tk.last_pause_ms, tk.transition_count,
			f.duty_cycle_pct, f.band_power_dbm, f.snr_db, f.z_score,
		)

		dx := dbox.x + gu(sc, 16)
		draw_text_l(a.font_mono,     l1, dx, dbox.y + gu(sc, 14),  gf(sc, 18.5), COL_AMBER_BRIGHT, 0.4)
		draw_text_l(a.font_mono_reg, l2, dx, dbox.y + gu(sc, 50),  gf(sc, 16.5), COL_CRT_BRIGHT,   0.4)
		draw_text_l(a.font_mono_reg, l3, dx, dbox.y + gu(sc, 84),  gf(sc, 15.8), COL_CRT_SUBNOISE, 0.3)
		draw_text_l(a.font_mono,     l4, dx, dbox.y + gu(sc, 120), gf(sc, 16.5), COL_IVORY,        0.3)

		// Mini archaeological confidence & SNR bar strip along bottom of dossier
		bar_y := dbox.y + gu(sc, 164)
		draw_text_l(a.font_sans, "CONFIDENCE:", dx, bar_y, gf(sc, 14.5), COL_IVORY_DIM, 0.5)
		cb_x := dx + gu(sc, 120)
		cb_w := gu(sc, 260)
		rl.DrawRectangleRec(rl.Rectangle{cb_x, bar_y + gu(sc, 2), cb_w, gu(sc, 14)}, rl.Color{16, 26, 18, 255})
		rl.DrawRectangleRec(rl.Rectangle{cb_x, bar_y + gu(sc, 2), cb_w * f32(math.clamp(tk.confidence / 100.0, 0.0, 1.0)), gu(sc, 14)}, COL_CRT_BRIGHT)
		rl.DrawRectangleLinesEx(rl.Rectangle{cb_x, bar_y + gu(sc, 2), cb_w, gu(sc, 14)}, 1.0, COL_BRASS_DARK)

		draw_text_l(a.font_sans, "DUTY CYCLE:", cb_x + cb_w + gu(sc, 32), bar_y, gf(sc, 14.5), COL_IVORY_DIM, 0.5)
		db_x := cb_x + cb_w + gu(sc, 146)
		rl.DrawRectangleRec(rl.Rectangle{db_x, bar_y + gu(sc, 2), cb_w, gu(sc, 14)}, rl.Color{16, 26, 18, 255})
		rl.DrawRectangleRec(rl.Rectangle{db_x, bar_y + gu(sc, 2), cb_w * f32(math.clamp(f.duty_cycle_pct / 100.0, 0.0, 1.0)), gu(sc, 14)}, COL_AMBER_GLOW)
		rl.DrawRectangleLinesEx(rl.Rectangle{db_x, bar_y + gu(sc, 2), cb_w, gu(sc, 14)}, 1.0, COL_BRASS_DARK)

		// Live ON/OFF jewel indicator lamp on right side of dossier
		draw_jewel_lamp(sc, x + w - 58, dos_y + dos_h - 46, 11.0, tk.is_on, .Green)
		draw_text_r(a.font_mono, "KEY ON" if tk.is_on else "KEY OFF", dbox.x + dbox.width - gu(sc, 68), bar_y, gf(sc, 15.5), COL_CRT_BRIGHT if tk.is_on else COL_IVORY_FAINT, 0.5)
	}

	return act
}

// ---------------------------------------------------------------------------
// 3. Interactive Brass-Framed WWII Modals (All Menus & Prompts Live Over GUI!)
// ---------------------------------------------------------------------------

// Helper drawing a stylized brass-trimmed editable text box inside a modal.
@(private="file")
draw_modal_textbox :: proc(a: ^GUI_Assets, sc: GUI_Scale, x, y, w, h: f32, label: cstring, ti: ^GUI_Text_Input, focused: bool) -> bool {
	if label != nil && len(label) > 0 {
		draw_text_l(a.font_sans, label, gx(sc, x), gy(sc, y - 26), gf(sc, 17.5), COL_IVORY, 0.7)
	}
	rec := grect(sc, x, y, w, h)
	mp := rl.GetMousePosition()
	clicked := rl.CheckCollisionPointRec(mp, rec) && rl.IsMouseButtonPressed(.LEFT)

	rl.DrawRectangleRounded(rec, 0.10, 6, rl.Color{5, 16, 9, 255})
	rl.DrawRectangleRoundedLinesEx(rec, 0.10, 6, gu(sc, 2.2), COL_AMBER_BRIGHT if focused else COL_BRASS_DARK)

	cursor := "_" if (focused && (int(rl.GetTime() * 2.4) & 1) == 0) else ""
	shown := fmt.ctprintf("%s%s", text_input_str(ti), cursor)
	draw_text_l(a.font_mono, shown, rec.x + gu(sc, 14), rec.y + gu(sc, 11), gf(sc, 22.0), COL_CRT_CORE, 0.8)
	return clicked
}

// Helper drawing dimmed backdrop + centered Admiralty brass modal frame.
@(private="file")
begin_modal_frame :: proc(a: ^GUI_Assets, sc: GUI_Scale, w, h: f32, title: cstring) -> (mx, my: f32, close_clicked: bool) {
	rl.DrawRectangleRec(rl.Rectangle{0, 0, sc.scr_w, sc.scr_h}, rl.Color{4, 6, 5, 195})
	mx = 0.5 * (GUI_DESIGN_W - w)
	my = 0.5 * (GUI_DESIGN_H - h)
	rec := grect(sc, mx, my, w, h)
	rl.DrawRectangleRounded(rl.Rectangle{rec.x + gu(sc, 8), rec.y + gu(sc, 10), rec.width, rec.height}, 0.02, 8, rl.Color{0, 0, 0, 210})
	rl.DrawRectangleRounded(rec, 0.02, 8, rl.Color{20, 24, 21, 252})
	rl.DrawRectangleRoundedLinesEx(rec, 0.02, 8, gu(sc, 3.2), COL_BRASS_MID)

	// Header banner
	hdr := grect(sc, mx + 4, my + 4, w - 8, 56)
	rl.DrawRectangleRounded(hdr, 0.06, 6, rl.Color{30, 25, 16, 255})
	draw_text_l(a.font_serif, title, hdr.x + gu(sc, 24), hdr.y + gu(sc, 14), gf(sc, 26.0), COL_BRASS_SHINE, 1.4)

	if gui_push_button(a, sc, mx + w - 134, my + 12, 116, 38, "ESC / CLOSE", false, .Red, 15.0, false) {
		close_clicked = true
	}
	if rl.IsKeyPressed(.ESCAPE) {
		close_clicked = true
	}
	return mx, my, close_clicked
}

// Renders and handles the active modal dialog; executes receiver commands cleanly under app.mutex!
gui_draw_and_handle_modal :: proc(
	ps  : ^GUI_Panels_State,
	a   : ^GUI_Assets,
	sc  : GUI_Scale,
	app : ^App_State,
	ctx : ^UI_Context,
) {
	if ps.modal == .None {
		return
	}

	switch ps.modal {
	case .None:
		return

	case .Go_To:
		mx, my, close_c := begin_modal_frame(a, sc, 1120, 320, "DIRECT FREQUENCY / BAND / CB / MEMORY ENTRY  [G]")
		if close_c { ps.modal = .None; return }

		text_input_poll(&ps.input_a)
		draw_text_l(a.font_mono_reg, "Enter MHz (27.185, 97.4), kHz (14074k), CB (ch19), Scan Range (14.0-14.35), or Memory (42 M):",
			gx(sc, mx + 32), gy(sc, my + 82), gf(sc, 17.5), COL_IVORY_DIM, 0.4)
		_ = draw_modal_textbox(a, sc, mx + 32, my + 132, 1056, 52, "TARGET SPECIFICATION:", &ps.input_a, true)

		ok_go := gui_push_button(a, sc, mx + 32, my + 220, 240, 52, "TUNE / EXECUTE [ENTER]", true, .Green, 18.0) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER)
		if gui_push_button(a, sc, mx + 292, my + 220, 180, 52, "CANCEL [ESC]", false, .Red, 17.0) {
			ps.modal = .None
			return
		}
		if ok_go {
			line := strings.trim_space(text_input_str(&ps.input_a))
			if len(line) > 0 {
				low := strings.to_lower(line, context.temp_allocator)
				recalled_mem := false
				if strings.has_suffix(low, "m") || strings.has_prefix(low, "m") {
					if slot, ok_m := parse_memory_recall_spec(line); ok_m {
						sync.mutex_lock(&app.mutex)
						_, msg := app_recall_memory_slot(app, slot)
						app.status_msg = msg
						sync.mutex_unlock(&app.mutex)
						recalled_mem = true
					}
				}
				if !recalled_mem {
					parsed := parse_user_tune_input(line)
					sync.mutex_lock(&app.mutex)
					switch parsed.kind {
					case .CB_Channel:
						app_tune_cb_channel(app, parsed.cb_ch)
					case .Single_Freq:
						app_enter_vfo_frequency(app, parsed.freq_hz)
						ch := cb_portugal_find_channel(app.tuned_freq_hz)
						if app.vfo_free_tune {
							app.status_msg = fmt.tprintf("VFO Tuned %.5f MHz | Window %.3f-%.3f MHz (%.2f MSPS)",
								app.tuned_freq_hz / 1e6, app.cfg.start_freq_hz / 1e6, app.cfg.stop_freq_hz / 1e6, app.cfg.sample_rate_hz / 1e6)
						} else if ch > 0 {
							app.status_msg = fmt.tprintf("Tuned %.5f MHz (Portugal CB CH%02d)", app.tuned_freq_hz / 1e6, ch)
						} else {
							app.status_msg = fmt.tprintf("Tuned directly to %.5f MHz", app.tuned_freq_hz / 1e6)
						}
					case .Scan_Range:
						app.vfo_free_tune = false
						app.seek_dir      = 0
						app.cfg.mode = .Wideband_Scan
						app.cfg.active_band_idx = CUSTOM_FILTER_BAND_SLOTS - 1
						app.cfg.start_freq_hz = parsed.freq_hz
						app.cfg.stop_freq_hz  = parsed.stop_hz
						app.tuned_freq_hz     = 0.5 * (parsed.freq_hz + parsed.stop_hz)
						app.manual_tune_lock  = false
						app.tile_locked       = false
						app.need_reset        = true
						app.status_msg = fmt.tprintf("Wideband scan range set: %.4f .. %.4f MHz", parsed.freq_hz / 1e6, parsed.stop_hz / 1e6)
					case .Invalid:
						app.status_msg = fmt.tprintf("Could not parse '%s' (try 27.185, ch19, 14074k, or 14.0-14.35)", line)
					}
					sync.mutex_unlock(&app.mutex)
				}
			}
			ps.modal = .None
		}

	case .CB_Channel:
		mx, my, close_c := begin_modal_frame(a, sc, 820, 300, "PORTUGAL CITIZEN BAND CHANNEL SELECT  [#]")
		if close_c { ps.modal = .None; return }
		text_input_poll(&ps.input_a)
		_ = draw_modal_textbox(a, sc, mx + 32, my + 116, 756, 52, "ENTER PORTUGAL CB CHANNEL NUMBER (1 .. 40):", &ps.input_a, true)
		if gui_push_button(a, sc, mx + 32, my + 206, 220, 50, "TUNE CB [ENTER]", true, .Green, 18.0) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
			line := strings.trim_space(text_input_str(&ps.input_a))
			if ch, ok2 := strconv.parse_int(line); ok2 && ch >= 1 && ch <= CB_NUM_CHANNELS {
				sync.mutex_lock(&app.mutex)
				app_tune_cb_channel(app, ch)
				sync.mutex_unlock(&app.mutex)
			} else {
				sync.mutex_lock(&app.mutex)
				app.status_msg = fmt.tprintf("Invalid CB channel '%s' (must be 1..40)", line)
				sync.mutex_unlock(&app.mutex)
			}
			ps.modal = .None
		}

	case .Command_Line:
		mx, my, close_c := begin_modal_frame(a, sc, 1020, 310, "ADMIRALTY QUICK COMMAND CONSOLE  [:]")
		if close_c { ps.modal = .None; return }
		text_input_poll(&ps.input_a)
		draw_text_l(a.font_mono_reg, "Commands: '42 M' (recall memory), 'list' (memory browser), 'reset' (startup reset), 'seek+', 'seek-'",
			gx(sc, mx + 32), gy(sc, my + 82), gf(sc, 17.5), COL_IVORY_DIM, 0.4)
		_ = draw_modal_textbox(a, sc, mx + 32, my + 132, 956, 52, "COMMAND:", &ps.input_a, true)
		if gui_push_button(a, sc, mx + 32, my + 216, 220, 50, "EXECUTE [ENTER]", true, .Green, 18.0) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
			line := strings.trim_space(text_input_str(&ps.input_a))
			low := strings.to_lower(line, context.temp_allocator)
			ps.modal = .None
			switch low {
			case "reset", "rst":
				sync.mutex_lock(&app.mutex)
				app_reset_to_startup_state(app)
				sync.mutex_unlock(&app.mutex)
			case "list", "ls", "mem", "mems":
				ps.modal = .Memory_Browser
				text_input_clear(&ps.input_a)
			case "seek+", "seek>", "seek":
				sync.mutex_lock(&app.mutex)
				app_start_frequency_seek(app, +1)
				sync.mutex_unlock(&app.mutex)
			case "seek-", "seek<":
				sync.mutex_lock(&app.mutex)
				app_start_frequency_seek(app, -1)
				sync.mutex_unlock(&app.mutex)
			case:
				if slot, ok_s := parse_memory_recall_spec(line); ok_s {
					sync.mutex_lock(&app.mutex)
					_, msg := app_recall_memory_slot(app, slot)
					app.status_msg = msg
					sync.mutex_unlock(&app.mutex)
				} else if len(line) > 0 {
					sync.mutex_lock(&app.mutex)
					app.status_msg = fmt.tprintf("Unknown command '%s' (try '42 M', 'list', 'reset', 'seek+', 'seek-')", line)
					sync.mutex_unlock(&app.mutex)
				}
			}
		}

	case .Band_Presets:
		mx, my, close_c := begin_modal_frame(a, sc, 1340, 720, "SELECT RF BAND PRESET  [B]  (Click or Press 1..9, 0)")
		if close_c { ps.modal = .None; return }

		presets := BAND_PRESETS
		for p, idx in presets {
			ry := my + 82.0 + f32(idx) * 58.0
			flt := ctx.cfg.band_filters[idx]
			ftag := fmt.tprintf("Filt:%s", format_custom_filter_short(&flt)) if flt.enabled else "Filt:DEF"
			lbl := fmt.ctprintf("[%c] %-7s | %7.3f .. %7.3f MHz | %-35s | %-11s | %s",
				p.key, p.short_name, p.start_hz / 1e6, p.stop_hz / 1e6,
				p.description, demod_mode_name(p.default_demod), ftag)
			is_cur := (ctx.cfg.active_band_idx == idx)
			if gui_push_button(a, sc, mx + 28, ry, 1284, 50, lbl, is_cur, .Amber, 17.5) {
				sync.mutex_lock(&app.mutex)
				app_apply_band_preset(app, p, idx)
				sync.mutex_unlock(&app.mutex)
				ps.modal = .None
				return
			}
		}
		// Keyboard quick select 0..9
		ch := rl.GetCharPressed()
		if ch >= '0' && ch <= '9' {
			if preset, idx, ok := find_band_preset_by_key(u8(ch)); ok {
				sync.mutex_lock(&app.mutex)
				app_apply_band_preset(app, preset, idx)
				sync.mutex_unlock(&app.mutex)
				ps.modal = .None
			}
		}

	case .Custom_Filter:
		mx, my, close_c := begin_modal_frame(a, sc, 1480, 920, "PER-BAND CUSTOM FILTER & PASSBAND DESIGNER  [F]")
		if close_c { ps.modal = .None; return }

		cur := app_cfg_active_filter(ctx.cfg)
		bname := app_cfg_active_band_name(ctx.cfg)
		is_wb := (ctx.active_demod == .WBFM || ctx.active_demod == .WBFM_Stereo)

		draw_text_l(a.font_mono, fmt.ctprintf("Band: %s | Demod: %s | RF Filter: %s | Final Audio BPF: %s [%.0f..%.0f Hz]",
			bname, demod_mode_name(ctx.active_demod),
			format_custom_filter_short(cur),
			"ON" if ctx.cfg.audio_bpf_enabled else "OFF", ctx.cfg.audio_bpf_start_hz, ctx.cfg.audio_bpf_end_hz),
			gx(sc, mx + 30), gy(sc, my + 74), gf(sc, 18.0), COL_CRT_BRIGHT, 0.4)

		// Centered RF Presets grid (OFF + 9 presets in 2 columns)
		if gui_push_button(a, sc, mx + 30, my + 114, 695, 48, "[0] OFF - Disable RF Custom Filter (Demodulator Default)", !cur.enabled, .Amber, 16.5) {
			sync.mutex_lock(&app.mutex)
			flt := app_cfg_active_filter(&app.cfg)
			flt.enabled = false
			flt.is_passband = false
			app_sync_custom_filter(app)
			app.status_msg = fmt.tprintf("Custom Filter [%s]: OFF", bname)
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
			return
		}
		if gui_push_button(a, sc, mx + 750, my + 114, 700, 48, "[n] NARROW FM-DX 80 kHz (+/-40 kHz 255-tap Brick-Wall)", cur.enabled && math.abs(cur.bw_hz - 80_000.0) < 100.0, .Green, 16.5) {
			sync.mutex_lock(&app.mutex)
			flt := app_cfg_active_filter(&app.cfg)
			flt.enabled = true; flt.is_passband = false; flt.bw_hz = 80_000.0
			flt.freq_start_hz = -40_000.0; flt.freq_end_hz = +40_000.0
			flt.taps = custom_filter_auto_taps(80_000.0)
			app_sync_custom_filter(app)
			app.status_msg = fmt.tprintf("Custom Filter [%s]: ON (80 kHz FM-DX)", bname)
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
			return
		}

		presets := CUSTOM_FILTER_PRESETS
		for p, idx in presets {
			col := idx % 2
			row := idx / 2
			bx := mx + 30.0 + f32(col) * 720.0
			by := my + 174.0 + f32(row) * 56.0
			lbl := fmt.ctprintf("[%c] %s", p.key, p.label)
			act_b := cur.enabled && !cur.is_passband && math.abs(cur.bw_hz - p.bw_hz) < 10.0
			if gui_push_button(a, sc, bx, by, 695, 48, lbl, act_b, .Green, 16.0) {
				sync.mutex_lock(&app.mutex)
				flt := app_cfg_active_filter(&app.cfg)
				flt.enabled = true; flt.is_passband = false; flt.bw_hz = p.bw_hz
				flt.freq_start_hz = -0.5 * p.bw_hz; flt.freq_end_hz = +0.5 * p.bw_hz
				flt.taps = custom_filter_auto_taps(p.bw_hz)
				app_sync_custom_filter(app)
				app.status_msg = fmt.tprintf("Custom Filter [%s]: ON (%s)", bname, format_bw_short(p.bw_hz))
				sync.mutex_unlock(&app.mutex)
				ps.modal = .None
				return
			}
		}

		// Adjacent-Channel Cut-Right / Cut-Left + Audio BPF Toggle + All OFF
		r_lbl: cstring = "[r] CUT-RIGHT (-95k..+25kHz WBFM DX)" if is_wb else "[r] CUT-RIGHT (-5.0..+1.0kHz QRM)"
		l_lbl: cstring = "[l] CUT-LEFT (-25k..+95kHz WBFM DX)"  if is_wb else "[l] CUT-LEFT (-1.0..+5.0kHz QRM)"
		if gui_push_button(a, sc, mx + 30, my + 470, 695, 48, r_lbl, false, .Cyan, 16.5) {
			f_lo := -95_000.0 if is_wb else -5_000.0
			f_hi := +25_000.0 if is_wb else +1_000.0
			sync.mutex_lock(&app.mutex)
			flt := app_cfg_active_filter(&app.cfg)
			flt.enabled = true; flt.is_passband = true
			flt.freq_start_hz = f_lo; flt.freq_end_hz = f_hi; flt.bw_hz = f_hi - f_lo
			flt.taps = custom_filter_auto_taps(flt.bw_hz)
			app_sync_custom_filter(app)
			app.status_msg = fmt.tprintf("Custom RF Passband [%s]: CUT-RIGHT (%s)", bname, format_custom_filter_short(flt))
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
			return
		}
		if gui_push_button(a, sc, mx + 750, my + 470, 700, 48, l_lbl, false, .Cyan, 16.5) {
			f_lo := -25_000.0 if is_wb else -1_000.0
			f_hi := +95_000.0 if is_wb else +5_000.0
			sync.mutex_lock(&app.mutex)
			flt := app_cfg_active_filter(&app.cfg)
			flt.enabled = true; flt.is_passband = true
			flt.freq_start_hz = f_lo; flt.freq_end_hz = f_hi; flt.bw_hz = f_hi - f_lo
			flt.taps = custom_filter_auto_taps(flt.bw_hz)
			app_sync_custom_filter(app)
			app.status_msg = fmt.tprintf("Custom RF Passband [%s]: CUT-LEFT (%s)", bname, format_custom_filter_short(flt))
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
			return
		}
		if gui_push_button(a, sc, mx + 30, my + 530, 695, 48, "TOGGLE FINAL AUDIO BPF ON/OFF", ctx.cfg.audio_bpf_enabled, .Amber, 16.5) {
			sync.mutex_lock(&app.mutex)
			app.cfg.audio_bpf_enabled = !app.cfg.audio_bpf_enabled
			audio_final_bpf_set(&app.audio_bpf, app.cfg.audio_bpf_enabled, app.cfg.audio_bpf_start_hz, app.cfg.audio_bpf_end_hz)
			app.status_msg = fmt.tprintf("Final Audio BPF: %s [%.0f..%.0f Hz]", "ON" if app.cfg.audio_bpf_enabled else "OFF", app.cfg.audio_bpf_start_hz, app.cfg.audio_bpf_end_hz)
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
			return
		}
		if gui_push_button(a, sc, mx + 750, my + 530, 700, 48, "DISABLE ALL FILTERS (RF + AUDIO BPF OFF)", false, .Red, 16.5) {
			sync.mutex_lock(&app.mutex)
			flt := app_cfg_active_filter(&app.cfg)
			flt.enabled = false; flt.is_passband = false
			app_sync_custom_filter(app)
			app.cfg.audio_bpf_enabled = false
			audio_final_bpf_set(&app.audio_bpf, false, app.cfg.audio_bpf_start_hz, app.cfg.audio_bpf_end_hz)
			app.status_msg = fmt.tprintf("All Filters [%s]: OFF", bname)
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
			return
		}

		// Custom Free-Form Bandwidth or Passband Entry Box!
		text_input_poll(&ps.input_a)
		draw_text_l(a.font_mono_reg, "Enter BW (300, 2.4k, 80k) OR Passband (300-2800, -95k..+25k, 98.22-98.33) and press ENTER:",
			gx(sc, mx + 30), gy(sc, my + 610), gf(sc, 17.5), COL_IVORY_DIM, 0.4)
		_ = draw_modal_textbox(a, sc, mx + 30, my + 662, 1140, 54, "CUSTOM BANDWIDTH OR PASSBAND [freq_start .. freq_end]:", &ps.input_a, true)
		if gui_push_button(a, sc, mx + 1190, my + 662, 260, 54, "APPLY [ENTER]", true, .Green, 18.0) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
			line := strings.trim_space(text_input_str(&ps.input_a))
			if len(line) > 0 {
				parsed := parse_custom_filter_input(line, ctx.tuned_freq_hz)
				sync.mutex_lock(&app.mutex)
				if parsed.ok {
					flt := app_cfg_active_filter(&app.cfg)
					flt.enabled = true
					flt.is_passband = parsed.is_passband
					flt.freq_start_hz = parsed.freq_start_hz
					flt.freq_end_hz = parsed.freq_end_hz
					flt.bw_hz = parsed.bw_hz
					flt.taps = custom_filter_auto_taps(parsed.bw_hz)
					app_sync_custom_filter(app)
					if parsed.is_passband && parsed.freq_start_hz >= 0.0 && parsed.freq_end_hz <= 11_800.0 {
						a_lo := math.clamp(parsed.freq_start_hz, 20.0, 11_400.0)
						a_hi := math.clamp(parsed.freq_end_hz, max(a_lo + 50.0, 100.0), 11_800.0)
						app.cfg.audio_bpf_enabled  = true
						app.cfg.audio_bpf_start_hz = a_lo
						app.cfg.audio_bpf_end_hz   = a_hi
						audio_final_bpf_set(&app.audio_bpf, true, a_lo, a_hi)
					}
					app.status_msg = fmt.tprintf("Custom Filter [%s]: ON (%s)", bname, format_custom_filter_short(flt))
				} else {
					app.status_msg = fmt.tprintf("Invalid filter '%s' (try 2.4k, 300-2800, -95k..+25k)", line)
				}
				sync.mutex_unlock(&app.mutex)
			}
			ps.modal = .None
		}

		// Per-band saved filter summary footer
		sb_sum := strings.builder_make(0, 256, context.temp_allocator)
		strings.write_string(&sb_sum, "Saved per-band filters: ")
		any_s := false
		bpresets := BAND_PRESETS
		for b, bi in bpresets {
			if ctx.cfg.band_filters[bi].enabled {
				fmt.sbprintf(&sb_sum, "%s=%s  ", b.short_name, format_custom_filter_short(&ctx.cfg.band_filters[bi]))
				any_s = true
			}
		}
		if ctx.cfg.band_filters[CUSTOM_FILTER_BAND_SLOTS - 1].enabled {
			fmt.sbprintf(&sb_sum, "custom=%s", format_custom_filter_short(&ctx.cfg.band_filters[CUSTOM_FILTER_BAND_SLOTS - 1]))
			any_s = true
		}
		if !any_s { strings.write_string(&sb_sum, "(none enabled yet)") }
		draw_text_l(a.font_mono, fmt.ctprintf("%s", strings.to_string(sb_sum)), gx(sc, mx + 30), gy(sc, my + 755), gf(sc, 16.5), COL_AMBER_GLOW, 0.4)

	case .Sample_Rate:
		mx, my, close_c := begin_modal_frame(a, sc, 1340, 820, "SDRplay CUSTOM SAMPLE RATE & ADC BIT-DEPTH  [S]")
		if close_c { ps.modal = .None; return }

		draw_text_l(a.font_mono, fmt.ctprintf("Current: %.2f MSPS (%d-bit ADC)  |  <=6.048:14b  <=8.064:12b  <=9.216:10b  10.0:8b",
			ctx.cfg.sample_rate_hz / 1e6, sdr_adc_bit_depth(ctx.cfg.sample_rate_hz)),
			gx(sc, mx + 30), gy(sc, my + 74), gf(sc, 17.5), COL_CRT_BRIGHT, 0.4)

		apply_rate :: proc(app: ^App_State, new_fs: f64) {
			sync.mutex_lock(&app.mutex)
			cur_fs   := app.cfg.sample_rate_hz
			cur_span := app.cfg.stop_freq_hz - app.cfg.start_freq_hz
			is_vfo   := app.vfo_free_tune && !app.iq_replay.active
			use_sim  := app.cfg.use_simulator
			sync.mutex_unlock(&app.mutex)
			if math.abs(new_fs - cur_fs) < 1000.0 { return }
			req_span := sdr_usable_span_for_rate(new_fs) if is_vfo else cur_span
			ok_hw := true
			err_s := ""
			if !use_sim {
				ok_hw, err_s = sdr_input_set_sample_rate(&app.sdr_dev, new_fs, req_span)
			}
			sync.mutex_lock(&app.mutex)
			if ok_hw {
				app.cfg.sample_rate_hz = new_fs
				if app.vfo_free_tune && !app.iq_replay.active {
					lo, hi, c := vfo_compute_centered_window(app.tuned_freq_hz, new_fs)
					app_apply_vfo_window(app, lo, hi, c)
					app.status_msg = fmt.tprintf("VFO Sample Rate: %.2f MSPS (%d-bit ADC)", new_fs / 1e6, sdr_adc_bit_depth(new_fs))
				} else {
					app.need_reset = true
					app.status_msg = fmt.tprintf("Sample Rate set to %.2f MSPS (%d-bit ADC)", new_fs / 1e6, sdr_adc_bit_depth(new_fs))
				}
			} else {
				app.status_msg = err_s
			}
			sync.mutex_unlock(&app.mutex)
		}

		presets := SAMPLE_RATE_PRESETS
		for p, idx in presets {
			ry := my + 114.0 + f32(idx) * 54.0
			is_cur := math.abs(p.fs_hz - ctx.cfg.sample_rate_hz) < 1000.0
			lbl := fmt.ctprintf("[%c] %5.2f MSPS | %2d-bit ADC | IF BW %-9s | %s",
				p.key, p.fs_hz / 1e6, p.bits, p.if_bw_label, p.note)
			if gui_push_button(a, sc, mx + 28, ry, 1284, 46, lbl, is_cur, .Green, 16.5) {
				apply_rate(app, p.fs_hz)
				ps.modal = .None
				return
			}
		}

		text_input_poll(&ps.input_a)
		_ = draw_modal_textbox(a, sc, mx + 28, my + 694, 980, 50, "CUSTOM SAMPLE RATE IN MHz (2.00 .. 10.00):", &ps.input_a, true)
		if gui_push_button(a, sc, mx + 1028, my + 694, 284, 50, "SET RATE [ENTER]", true, .Amber, 17.5) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
			s := strings.to_lower(strings.trim_space(text_input_str(&ps.input_a)), context.temp_allocator)
			s = strings.trim_suffix(strings.trim_suffix(strings.trim_suffix(s, "mhz"), "msps"), "m")
			if v, ok2 := strconv.parse_f64(strings.trim_space(s)); ok2 && v >= 2.0 && v <= 10.0 {
				apply_rate(app, v * 1e6)
			}
			ps.modal = .None
		}

	case .Memory_Browser:
		mx, my, close_c := begin_modal_frame(a, sc, 1620, 960, "TOML 10,000-MEMORY BANK BROWSER & RECALL  [M]")
		if close_c { ps.modal = .None; return }

		// Collect populated slots
		slots := make([dynamic]int, 0, max(16, app.memories.count), context.temp_allocator)
		if app.memories.entries != nil {
			for i in 1 ..= MAX_MEMORIES {
				if app.memories.entries[i].used {
					append(&slots, i)
				}
			}
		}

		// Quick recall by slot number input at top
		text_input_poll(&ps.input_a)
		_ = draw_modal_textbox(a, sc, mx + 28, my + 98, 560, 48, fmt.ctprintf("QUICK RECALL SLOT [1..%d] (%d saved, e.g. '42' or '42 M'):", MAX_MEMORIES, len(slots)), &ps.input_a, true)
		if gui_push_button(a, sc, mx + 608, my + 98, 220, 48, "RECALL [ENTER]", true, .Green, 17.0) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
			line := strings.trim_space(text_input_str(&ps.input_a))
			req_slot := 0
			if len(line) > 0 {
				if s, ok_s := parse_memory_recall_spec(line); ok_s { req_slot = s }
			} else if len(slots) > 0 && ps.mem_sel_idx >= 0 && ps.mem_sel_idx < len(slots) {
				req_slot = slots[ps.mem_sel_idx]
			}
			if req_slot > 0 {
				sync.mutex_lock(&app.mutex)
				_, msg := app_recall_memory_slot(app, req_slot)
				app.status_msg = msg
				sync.mutex_unlock(&app.mutex)
				ps.modal = .None
				return
			}
		}
		if len(slots) > 0 && ps.mem_sel_idx >= 0 && ps.mem_sel_idx < len(slots) {
			if gui_push_button(a, sc, mx + 848, my + 98, 220, 48, "DELETE SELECTED", false, .Red, 16.5) {
				del_slot := slots[ps.mem_sel_idx]
				sync.mutex_lock(&app.mutex)
				if memory_bank_delete(&app.memories, del_slot) {
					if app.active_mem_slot == del_slot { app.active_mem_slot = 0 }
					_, smsg := memory_bank_save_toml(&app.memories)
					app.status_msg = fmt.tprintf("Deleted Memory #%d (%s)", del_slot, smsg)
				}
				sync.mutex_unlock(&app.mutex)
				return
			}
		}

		// Scrollable Memory List
		lbox := grect(sc, mx + 28, my + 168, 1564, 754)
		rl.DrawRectangleRounded(lbox, 0.02, 6, rl.Color{4, 13, 7, 245})
		rl.DrawRectangleRoundedLinesEx(lbox, 0.02, 6, gu(sc, 1.8), COL_CRT_GRID)

		draw_text_l(a.font_mono, "SLOT     FREQ (MHz)   MOD         RATE  ANT    NAME                     DESCRIPTION",
			lbox.x + gu(sc, 14), lbox.y + gu(sc, 10), gf(sc, 16.5), COL_BRASS_SHINE, 0.4)

		row_y0 := lbox.y + gu(sc, 38)
		row_h  := gu(sc, 30.0)
		vis := max(1, int((lbox.y + lbox.height - row_y0 - gu(sc, 8)) / row_h))
		if rl.CheckCollisionPointRec(rl.GetMousePosition(), lbox) {
			wmv := rl.GetMouseWheelMove()
			if wmv > 0.1  { ps.mem_scroll -= 3 }
			if wmv < -0.1 { ps.mem_scroll += 3 }
		}
		if rl.IsKeyPressed(.DOWN) { ps.mem_sel_idx = min(max(0, len(slots) - 1), ps.mem_sel_idx + 1) }
		if rl.IsKeyPressed(.UP)   { ps.mem_sel_idx = max(0, ps.mem_sel_idx - 1) }
		ps.mem_scroll = math.clamp(ps.mem_scroll, 0, max(0, len(slots) - vis))
		ps.mem_sel_idx = math.clamp(ps.mem_sel_idx, 0, max(0, len(slots) - 1))

		if len(slots) == 0 {
			draw_text_c(a.font_mono, "No memories saved yet! Close this window and press [P] or click SAVE MEM to program a slot.",
				lbox.x + 0.5 * lbox.width, row_y0 + gu(sc, 80), gf(sc, 19.0), COL_CRT_DIM, 0.5)
		} else {
			mp := rl.GetMousePosition()
			end_i := min(len(slots), ps.mem_scroll + vis)
			for idx in ps.mem_scroll ..< end_i {
				s_num := slots[idx]
				e := &app.memories.entries[s_num]
				ry := row_y0 + f32(idx - ps.mem_scroll) * row_h
				rrec := rl.Rectangle{lbox.x + gu(sc, 6), ry, lbox.width - gu(sc, 12), row_h - gu(sc, 2)}
				is_sel := (idx == ps.mem_sel_idx)
				hov := rl.CheckCollisionPointRec(mp, rrec)
				if is_sel {
					rl.DrawRectangleRounded(rrec, 0.12, 4, rl.Color{36, 72, 34, 180})
					rl.DrawRectangleRoundedLinesEx(rrec, 0.12, 4, 1.2, COL_AMBER_GLOW)
				} else if hov {
					rl.DrawRectangleRounded(rrec, 0.12, 4, rl.Color{16, 42, 22, 140})
				}
				if hov && rl.IsMouseButtonPressed(.LEFT) {
					if ps.mem_sel_idx == idx {
						// Second click recalls immediately!
						sync.mutex_lock(&app.mutex)
						_, msg := app_recall_memory_slot(app, s_num)
						app.status_msg = msg
						sync.mutex_unlock(&app.mutex)
						ps.modal = .None
						return
					}
					ps.mem_sel_idx = idx
				}
				nm := e.name if len(e.name) <= 23 else e.name[:23]
				ds := e.description if len(e.description) <= 68 else e.description[:68]
				line := fmt.ctprintf("#%05d %11.6f  %-11s %4.1fM %-6s %-24s %s",
					e.slot, e.freq_hz / 1e6, demod_mode_name(e.demod),
					e.sample_rate_hz / 1e6, antenna_port_name(e.antenna_port), nm, ds)
				draw_text_l(a.font_mono, line, rrec.x + gu(sc, 8), ry + gu(sc, 5), gf(sc, 16.0), COL_AMBER_BRIGHT if is_sel else COL_CRT_BRIGHT, 0.4)
			}
		}

	case .Memory_Save:
		mx, my, close_c := begin_modal_frame(a, sc, 1140, 490, "PROGRAM / SAVE RECEIVER MEMORY TO TOML  [P]")
		if close_c { ps.modal = .None; return }

		if rl.IsKeyPressed(.TAB) {
			ps.focus_field = (ps.focus_field + 1) % 3
		}
		if ps.focus_field == 0 { text_input_poll(&ps.input_a) }
		else if ps.focus_field == 1 { text_input_poll(&ps.input_b) }
		else { text_input_poll(&ps.input_c) }

		cur_mod := ctx.active_demod if ctx.cfg.demod_mode == .Auto else ctx.cfg.demod_mode
		draw_text_l(a.font_mono, fmt.ctprintf("Saving %.6f MHz | %s | %.1f MSPS %s | LNA=%d GR=%ddB (Tab cycles fields)",
			ctx.tuned_freq_hz / 1e6, demod_mode_name(cur_mod), ctx.cfg.sample_rate_hz / 1e6,
			antenna_port_name(ctx.cfg.antenna_port), ctx.cfg.lna_state, ctx.cfg.if_gr_db),
			gx(sc, mx + 32), gy(sc, my + 74), gf(sc, 17.5), COL_CRT_BRIGHT, 0.4)

		if draw_modal_textbox(a, sc, mx + 32, my + 138, 320, 50, "MEMORY SLOT (1 .. 10000):", &ps.input_a, ps.focus_field == 0) { ps.focus_field = 0 }
		if draw_modal_textbox(a, sc, mx + 32, my + 234, 1076, 50, "MEMORY NAME (1 LINE):", &ps.input_b, ps.focus_field == 1) { ps.focus_field = 1 }
		if draw_modal_textbox(a, sc, mx + 32, my + 330, 1076, 50, "DESCRIPTION (1 LINE, OPTIONAL):", &ps.input_c, ps.focus_field == 2) { ps.focus_field = 2 }

		if gui_push_button(a, sc, mx + 32, my + 408, 290, 52, "SAVE TO TOML [ENTER]", true, .Green, 18.0) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
			slot := memory_bank_next_free_slot(&app.memories)
			if s, ok_s := parse_memory_recall_spec(text_input_str(&ps.input_a)); ok_s {
				slot = s
			}
			nm := strings.trim_space(text_input_str(&ps.input_b))
			if len(nm) == 0 { nm = fmt.tprintf("Mem_%05d", slot) }
			ds := strings.trim_space(text_input_str(&ps.input_c))

			sync.mutex_lock(&app.mutex)
			entry := app_build_memory_entry(app, slot, nm, ds)
			if memory_bank_set(&app.memories, entry) {
				app.active_mem_slot = slot
				ok_sv, smsg := memory_bank_save_toml(&app.memories)
				if ok_sv {
					app.status_msg = fmt.tprintf("Saved MEM #%d [%s] (%.5f MHz %s) -> %s", slot, nm, entry.freq_hz / 1e6, demod_mode_name(entry.demod), app.memories.path)
				} else {
					app.status_msg = smsg
				}
			}
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
		}

	case .IQ_Dump:
		mx, my, close_c := begin_modal_frame(a, sc, 1040, 310, "DUMP IQ CIRCULAR RAM BUFFER TO /dev/shm  [d]")
		if close_c { ps.modal = .None; return }
		text_input_poll(&ps.input_a)
		fs_now := app.iq_ring.sample_rate_hz if app.iq_ring.active else ctx.cfg.sample_rate_hz
		bits_now := sdr_adc_bit_depth(fs_now)
		draw_text_l(a.font_mono_reg, fmt.ctprintf("Bare name writes /dev/shm/<name>.iq_%d_%dbit (or enter full /path/file)", i64(math.round(fs_now)), bits_now),
			gx(sc, mx + 32), gy(sc, my + 82), gf(sc, 17.5), COL_IVORY_DIM, 0.4)
		_ = draw_modal_textbox(a, sc, mx + 32, my + 132, 976, 52, "CAPTURE NAME OR PATH:", &ps.input_a, true)
		if gui_push_button(a, sc, mx + 32, my + 218, 250, 50, "DUMP IQ FILE [ENTER]", true, .Green, 18.0) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
			line := strings.trim_space(text_input_str(&ps.input_a))
			if len(line) > 0 {
				_, _, msg := iq_ring_dump_to_file(&app.iq_ring, line)
				sync.mutex_lock(&app.mutex)
				app.status_msg = msg
				sync.mutex_unlock(&app.mutex)
			}
			ps.modal = .None
		}

	case .IQ_Replay:
		mx, my, close_c := begin_modal_frame(a, sc, 1080, 320, "LOAD & REPLAY RECORDED .iq_* CAPTURE FILE  [e]")
		if close_c { ps.modal = .None; return }
		text_input_poll(&ps.input_a)
		draw_text_l(a.font_mono_reg, "Example: /dev/shm/capture.iq_6000000_14bit  (Leave empty or click STOP REPLAY to return to live SDR)",
			gx(sc, mx + 32), gy(sc, my + 82), gf(sc, 17.5), COL_IVORY_DIM, 0.4)
		_ = draw_modal_textbox(a, sc, mx + 32, my + 132, 1016, 52, "IQ FILE PATH:", &ps.input_a, true)
		do_load := gui_push_button(a, sc, mx + 32, my + 220, 260, 50, "LOAD & LOOP [ENTER]", true, .Green, 17.5) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER)
		do_stop := gui_push_button(a, sc, mx + 312, my + 220, 280, 50, "STOP REPLAY -> LIVE SDR", ctx.replay_active, .Red, 17.0)
		if do_stop || (do_load && len(strings.trim_space(text_input_str(&ps.input_a))) == 0) {
			sync.mutex_lock(&app.mutex)
			if app.iq_replay.active {
				iq_replay_close(&app.iq_replay)
				app.need_reset = true
				app.status_msg = "IQ Replay STOPPED -> returned to live RF input"
			}
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
		} else if do_load {
			line := strings.trim_space(text_input_str(&ps.input_a))
			sync.mutex_lock(&app.mutex)
			ok_rp, msg := iq_replay_open(&app.iq_replay, line, app.cfg.sample_rate_hz, app.center_freq_hz)
			if ok_rp {
				app.cfg.sample_rate_hz = math.clamp(app.iq_replay.sample_rate_hz, SDR_MIN_RATE_HZ, SDR_MAX_RATE_HZ)
				app.cfg.mode = .Wideband_Scan
				span_h := 0.45 * app.iq_replay.sample_rate_hz
				app.cfg.start_freq_hz = max(50_000.0, app.iq_replay.center_freq_hz - span_h)
				app.cfg.stop_freq_hz  = app.iq_replay.center_freq_hz + span_h
				app.tuned_freq_hz     = app.iq_replay.center_freq_hz
				app.tile_locked       = true
				app.vfo_free_tune     = false
				app.need_reset        = true
			}
			app.status_msg = msg
			sync.mutex_unlock(&app.mutex)
			ps.modal = .None
		}

	case .WAV_Save:
		mx, my, close_c := begin_modal_frame(a, sc, 1040, 310, "SAVE 1 GB 48 kHz STEREO AUDIO RING AS .WAV  [v]")
		if close_c { ps.modal = .None; return }
		text_input_poll(&ps.input_a)
		draw_text_l(a.font_mono_reg, "Bare name saves /dev/shm/<name>.wav, or enter full disk path /path/to/recording.wav:",
			gx(sc, mx + 32), gy(sc, my + 82), gf(sc, 17.5), COL_IVORY_DIM, 0.4)
		_ = draw_modal_textbox(a, sc, mx + 32, my + 132, 976, 52, "OUTPUT WAV FILENAME OR PATH:", &ps.input_a, true)
		if gui_push_button(a, sc, mx + 32, my + 218, 250, 50, "SAVE WAV [ENTER]", true, .Green, 18.0) || rl.IsKeyPressed(.ENTER) || rl.IsKeyPressed(.KP_ENTER) {
			line := strings.trim_space(text_input_str(&ps.input_a))
			if len(line) > 0 {
				_, _, msg := audio_ring_dump_wav(&app.aud_ring, line)
				sync.mutex_lock(&app.mutex)
				app.status_msg = msg
				sync.mutex_unlock(&app.mutex)
			}
			ps.modal = .None
		}

	case .Manual_Help:
		mx, my, close_c := begin_modal_frame(a, sc, 2120, 1420, "ADMIRALTY SIGNALS OPERATOR'S MANUAL & COMPLETE KEYBINDINGS  [H / ? / ESC TO CLOSE]")
		if close_c || (!ps.just_opened && (rl.IsKeyPressed(.H) || rl.IsKeyPressed(.Q))) { ps.modal = .None; return }

		help_lines := []cstring{
			"--- MOUSE & WWII HARDWARE PANEL CONTROLS ---",
			"  [2D CRT Oscilloscope]   Click anywhere to tune; drag gold RF Filter walls [Start..End]; hover for exact MHz/dBm",
			"  [3D Waterfall CRT]      Drag to orbit/tilt 3D phosphor terrain; Mouse Wheel zooms; Right-Click resets camera",
			"  [Giant VFO Flywheel]    Drag circularly or Mouse Wheel to tune; click Illuminated Slide-Rule Dial to jump",
			"  [Bakelite Knobs]        Drag up/down or Mouse Wheel (Clarifier, RF LNA, IF GR, Squelch, Volume, Filters)",
			"  [Intercept Log Table]   Click any detected signal row to tune & inspect its full Archaeological Dossier",
			"",
			"--- CLARIFIER (B.F.O. / RIT) & PRECISION TUNING ---",
			"  [1] / [2]               Clarifier fine-tune DOWN / UP (+/-5 kHz, phase-continuous, zero audio glitch)",
			"  [3] / [0]               Cycle Clarifier step (10/25/50/100/250/1000 Hz)  |  Reset Clarifier to 0 Hz",
			"  [<] / [>] (Arrows)      Coarse frequency step DOWN / UP (-/+1 kHz; -/+10 kHz WBFM; continuous VFO shifts)",
			"  [(] / [)] (Shift+LR)    Peak-Lock Frequency SEEK Backward / Forward (also \\ / /; Esc cancels multi-tile seek)",
			"  [,] / [.] / [#]         Step Portugal CB Channel DOWN / UP (CH01..CH40)  |  Direct CB Channel Jump",
			"  [g] / [B] / [Tab]       Direct Go-To (MHz/kHz/ch19/range/42M)  |  Band Preset Menu  |  Toggle CB <-> Scan",
			"  [j] / [k] (Down/Up)     Jump to Next / Previous detected signal in Intercept Log (aliases: n / p)",
			"",
			"--- TOML 10,000-MEMORY BANK & STARTUP RESET ---",
			"  [M] / [P] (or y)        Recall / Browse TOML Memory Bank (1..10000)  |  Program / Save current state + Name/Desc",
			"  [:] / [R]               Quick Command Console ('42 M', 'list', 'reset', 'seek+/-')  |  RESET to Startup State",
			"",
			"--- DEMODULATION, SQUELCH, 3-LEVEL NR, RF FILTER & FINAL AUDIO BPF ---",
			"  [m]                     Cycle all 19 Demodulators (AUTO, AM, SYNC-AM, NBFM, WBFM-M/ST, USB, LSB, CW, PM..QAM)",
			"  [f]                     Cycle 3-Level Ephraim-Malah MMSE-Wiener Audio NR (OFF -> L1 -> L2 -> L3; Stereo WBFM too!)",
			"  [i] / [o] / [I]/[O]     RF Power Squelch -/+2 dB (-dBm, 2 dB hyst, 220 ms hang)  |  Instant ON/OFF Toggle",
			"  [4]/[5], [$]/[%]        Final Audio BPF (6th-order Butterworth) freq_start / freq_end  ([6] Toggle, [Z] Reset)",
			"  [7]/[8], [J]/[K], [9]   Slide Tuned RF Filter Left wall / Right wall live on CRT  |  [9] Toggle Custom Filter",
			"  [Ctrl+LR] / [Alt+LR]    Arrow shortcuts to slide Tuned RF Filter freq_start (Ctrl) / freq_end (Alt)",
			"  [F] / [!] / [z]         Per-Band Custom Filter Designer  |  Cycle CRT Zoom (1x..64x)  |  Clear CW Morse Tape",
			"  [u] / [Space] / +/-     Mute / Unmute speaker audio  |  Audio Volume (0%..300%)",
			"",
			"--- SDRplay HARDWARE, GAIN, ARCHAEOLOGY & CIRCULAR RAM RECORDERS ---",
			"  [A] / [S] / [N]         Switch Aerial Port (A/B/C)  |  Sample Rate (2..10 MSPS, 14/12/10/8-bit)  |  FM Notch",
			"  [c] / [a]               One-Button Auto-Calibrate Optimal FIXED-LOCK Gain  |  Toggle FIXED-LOCK <-> HW-AGC",
			"  [ / ]  and  { / }       Manual Fixed IF GR (20..59 dB)  and  Manual Fixed RF LNA Attenuation State",
			"  [b] / [t]/[T] / [C]     RF Impulse Blanker  |  Integration Window (2..300 s)  |  Reset Integration Baseline",
			"  [w] / [r] / [s] / [L]   Waterfall Mode (Sub-Noise+dBm / Linear)  |  Refresh 1s/2s  |  Sort  |  Tile Lock",
			"  [D] / [d] / [e]         IQ Circular RAM Ring (OFF/16G/32G)  |  Dump to /dev/shm  |  Load & Replay .iq_* file",
			"  [V] / [v] / [l] / [x]   WAV 1GB 48kHz Stereo Ring (93m12s)  |  Save .wav  |  UTC Log  |  Clear Signal Table",
			"  [h] / [?] / [F11] / [F12] / [q]   Open/Close Keybindings Help  |  Fullscreen  |  Screenshot  |  Quit Cleanly",
		}

		hbox := grect(sc, mx + 26, my + 74, 2068, 1318)
		rl.DrawRectangleRounded(hbox, 0.015, 6, rl.Color{4, 13, 7, 245})
		rl.DrawRectangleRoundedLinesEx(hbox, 0.015, 6, gu(sc, 1.8), COL_CRT_GRID)

		whl := rl.GetMouseWheelMove()
		if whl > 0.1  { ps.help_scroll -= 2 }
		if whl < -0.1 { ps.help_scroll += 2 }
		if rl.IsKeyPressed(.DOWN) { ps.help_scroll += 2 }
		if rl.IsKeyPressed(.UP)   { ps.help_scroll -= 2 }

		lh := gu(sc, 32.0)
		vis := max(1, int((hbox.height - gu(sc, 24)) / lh))
		ps.help_scroll = math.clamp(ps.help_scroll, 0, max(0, len(help_lines) - vis))
		end_i := min(len(help_lines), ps.help_scroll + vis)
		for i in ps.help_scroll ..< end_i {
			ly := hbox.y + gu(sc, 16) + f32(i - ps.help_scroll) * lh
			hl_s := string(help_lines[i])
			col := COL_AMBER_BRIGHT if (len(hl_s) > 3 && hl_s[0] == '-') else COL_CRT_BRIGHT
			draw_text_l(a.font_mono, help_lines[i], hbox.x + gu(sc, 22), ly, gf(sc, 18.5), col, 0.4)
		}
	}
}







// WWII British Admiralty / Marconi High-Tech RF Receiver GUI — Theme, Fonts & Procedural Textures
//
// Designed natively for Full-Screen 4K (3840 x 2160) using Odin's built-in vendor:raylib,
// while scaling cleanly to any monitor resolution to utilize 100% of screen real estate.
// Aesthetic: 1944-1945 British Admiralty Signals Establishment / Bletchley Park / Marconi CR100
//            & Eddystone-inspired black crackle-enamel rack chassis, brushed brass nameplates,
//            warm tungsten-amber vernier dial, glass moving-coil meters, EM34 Magic Eye tube,
//            and twin primitive P1 green-phosphor CRT oscilloscopes (2D Spectrum + 3D Waterfall).

// package main

// import "core:fmt"
// import "core:math"
import "core:os"
// import rl "rlv:raylib"

// Native 4K design coordinate space
GUI_DESIGN_W :: f32(3840.0)
GUI_DESIGN_H :: f32(2160.0)

// ---------------------------------------------------------------------------
// British WWII Admiralty / Marconi / P1 Phosphor Color Palette
// ---------------------------------------------------------------------------

// Chassis & Cast Metal
COL_CHASSIS_BG     :: rl.Color{19, 22, 20, 255}    // Admiralty dark slate-olive black
COL_PANEL_RECESS   :: rl.Color{14, 17, 15, 255}    // Recessed sub-panel interior
COL_PANEL_RAISED   :: rl.Color{28, 32, 29, 255}    // Raised steel sub-plate
COL_STEEL_DARK     :: rl.Color{38, 43, 40, 255}    // Cast iron / dark gunmetal
COL_STEEL_MID      :: rl.Color{66, 74, 69, 255}    // Machined gunmetal highlight
COL_STEEL_BRIGHT   :: rl.Color{130, 140, 134, 255} // Chrome / steel edge catchlight

// Aged Brass & War Department Markings
COL_BRASS_DARK     :: rl.Color{92, 72, 34, 255}
COL_BRASS_MID      :: rl.Color{166, 134, 66, 255}
COL_BRASS_BRIGHT   :: rl.Color{218, 184, 102, 255}
COL_BRASS_SHINE    :: rl.Color{245, 224, 158, 255}

// Engraved Ivory / Cream Legends
COL_IVORY          :: rl.Color{232, 224, 198, 255}
COL_IVORY_DIM      :: rl.Color{164, 158, 138, 255}
COL_IVORY_FAINT    :: rl.Color{102, 100, 88, 255}

// Bakelite Hardware (Knobs & Keys)
COL_BAKELITE_DARK  :: rl.Color{18, 15, 13, 255}
COL_BAKELITE_MID   :: rl.Color{38, 30, 25, 255}
COL_BAKELITE_WARM  :: rl.Color{64, 46, 36, 255}
COL_BAKELITE_RIM   :: rl.Color{98, 76, 58, 255}

// Warm Tungsten-Amber Illuminated Dial & Parchment Meters
COL_DIAL_BG_TOP    :: rl.Color{36, 24, 10, 255}
COL_DIAL_BG_BOT    :: rl.Color{20, 13, 6, 255}
COL_AMBER_GLOW     :: rl.Color{255, 192, 76, 255}
COL_AMBER_BRIGHT   :: rl.Color{255, 228, 146, 255}
COL_AMBER_DIM      :: rl.Color{168, 114, 38, 255}
COL_METER_FACE     :: rl.Color{228, 214, 176, 255} // Warm aged ivory-parchment meter card
COL_METER_FACE_SH  :: rl.Color{196, 180, 138, 255} // Shaded outer parchment
COL_METER_INK      :: rl.Color{26, 24, 20, 255}    // Deep black engraved meter ticks
COL_METER_RED      :: rl.Color{188, 36, 28, 255}   // British Admiralty danger red zone

// Classic WWII P1 Green Phosphor CRT Oscilloscope Palette
COL_CRT_BG         :: rl.Color{3, 12, 6, 255}      // Deep P1 phosphor glass black-green
COL_CRT_BG_CENTER  :: rl.Color{6, 22, 11, 255}     // Slight cathode center glow
COL_CRT_GRID       :: rl.Color{20, 74, 34, 150}    // Etched graticule major lines
COL_CRT_GRID_SUB   :: rl.Color{14, 48, 24, 110}    // Etched graticule minor ticks
COL_CRT_DIM        :: rl.Color{28, 112, 48, 255}   // Dim phosphor persistence / labels
COL_CRT_MID        :: rl.Color{48, 198, 82, 255}   // Classic P1 green trace
COL_CRT_BRIGHT     :: rl.Color{116, 255, 134, 255} // Hot phosphor trace
COL_CRT_CORE       :: rl.Color{214, 255, 216, 255} // Electron beam white-green core
COL_CRT_SUBNOISE   :: rl.Color{74, 232, 192, 255}  // Sub-noise phosphor cyan-emerald highlight
COL_CRT_FILTER     :: rl.Color{96, 245, 124, 38}   // Translucent passband curtain
COL_CRT_WALL       :: rl.Color{235, 212, 92, 230}  // Amber-gold filter boundary walls
COL_CRT_TUNE       :: rl.Color{255, 112, 76, 235}  // Crisp vermilion-amber tuned hairline

// Glass Jewel Indicator Lamps
COL_LAMP_GREEN_ON  :: rl.Color{76, 255, 112, 255}
COL_LAMP_GREEN_OFF :: rl.Color{14, 40, 20, 255}
COL_LAMP_RED_ON    :: rl.Color{255, 68, 52, 255}
COL_LAMP_RED_OFF   :: rl.Color{48, 14, 12, 255}
COL_LAMP_AMB_ON    :: rl.Color{255, 186, 56, 255}
COL_LAMP_AMB_OFF   :: rl.Color{46, 32, 12, 255}
COL_LAMP_CYAN_ON   :: rl.Color{86, 240, 216, 255}
COL_LAMP_CYAN_OFF  :: rl.Color{14, 38, 36, 255}

// ---------------------------------------------------------------------------
// Scaling & Font / Texture Resources
// ---------------------------------------------------------------------------

GUI_Scale :: struct {
	scr_w : f32,
	scr_h : f32,
	sx    : f32, // Horizontal scale from 3840
	sy    : f32, // Vertical scale from 2160
	su    : f32, // Uniform scale = min(sx, sy) for fonts, circles, strokes
}

gui_make_scale :: proc(w, h: i32) -> GUI_Scale {
	fw := max(f32(320.0), f32(w))
	fh := max(f32(200.0), f32(h))
	sx := fw / GUI_DESIGN_W
	sy := fh / GUI_DESIGN_H
	return GUI_Scale{
		scr_w = fw,
		scr_h = fh,
		sx    = sx,
		sy    = sy,
		su    = min(sx, sy),
	}
}

gx :: #force_inline proc(sc: GUI_Scale, x: f32) -> f32 { return x * sc.sx }
gy :: #force_inline proc(sc: GUI_Scale, y: f32) -> f32 { return y * sc.sy }
gw :: #force_inline proc(sc: GUI_Scale, w: f32) -> f32 { return w * sc.sx }
gh :: #force_inline proc(sc: GUI_Scale, h: f32) -> f32 { return h * sc.sy }
gu :: #force_inline proc(sc: GUI_Scale, v: f32) -> f32 { return max(1.0, v * sc.su) }
gf :: #force_inline proc(sc: GUI_Scale, v: f32) -> f32 { return max(9.0, v * sc.su) }

grect :: #force_inline proc(sc: GUI_Scale, x, y, w, h: f32) -> rl.Rectangle {
	return rl.Rectangle{x * sc.sx, y * sc.sy, w * sc.sx, h * sc.sy}
}

gpt :: #force_inline proc(sc: GUI_Scale, x, y: f32) -> rl.Vector2 {
	return rl.Vector2{x * sc.sx, y * sc.sy}
}

// Holds all loaded TTF fonts and procedurally generated British WWII textures.
GUI_Assets :: struct {
	font_serif    : rl.Font, // Classic British Admiralty / Marconi headings & meter numerals
	font_sans     : rl.Font, // Crisp technical panel engravings
	font_mono     : rl.Font, // Bold CRT phosphor readouts, frequency display, signal table
	font_mono_reg : rl.Font, // Regular monospace for dense dossier & help manual
	serif_owned   : bool,
	sans_owned    : bool,
	mono_owned    : bool,
	monor_owned   : bool,

	crackle_tex   : rl.Texture2D, // Tileable WWII black crackle-enamel painted cast metal
	crt_glass_tex : rl.Texture2D, // Curved CRT glass vignette + faint phosphor scanlines
}

@(private="file")
load_font_fallback :: proc(candidates: []string, base_size: i32) -> (rl.Font, bool) {
	for path in candidates {
		if os.exists(path) {
			cpath := fmt.ctprintf("%s", path)
			f := rl.LoadFontEx(cpath, base_size, nil, 0)
			if f.texture.id != 0 && f.glyphCount > 0 {
				rl.SetTextureFilter(f.texture, .BILINEAR)
				return f, true
			}
		}
	}
	return rl.GetFontDefault(), false
}

// Generates a realistic tileable British WWII black crackle-enamel cast metal texture.
@(private="file")
gen_crackle_texture :: proc() -> rl.Texture2D {
	sz :: 256
	img := rl.GenImageColor(sz, sz, COL_CHASSIS_BG)
	defer rl.UnloadImage(img)

	// Deterministic hash for fine organic hammered-crackle metallic grain
	hash2 :: #force_inline proc(x, y: u32) -> u32 {
		h := x * 374761393 + y * 668265263
		h = (h ~ (h >> 13)) * 1274126177
		return h ~ (h >> 16)
	}

	pixels := ([^]rl.Color)(img.data)
	for y in 0 ..< sz {
		for x in 0 ..< sz {
			// Multi-scale crackle ripple + micro-grain
			h0 := hash2(u32(x), u32(y))
			h1 := hash2(u32(x / 2), u32(y / 2))
			h2 := hash2(u32(x / 4), u32(y / 4))
			v0 := f32(h0 & 0xFF) / 255.0
			v1 := f32(h1 & 0xFF) / 255.0
			v2 := f32(h2 & 0xFF) / 255.0

			// Crackle wrinkle ridge shading (subtle highlights on top-left of tiny dimples)
			wrinkle := (v0 * 0.45 + v1 * 0.35 + v2 * 0.20) - 0.50
			delta := i32(math.round(wrinkle * 16.0))
			// Occasional tiny metallic enamel glint
			if (h0 & 0x3FF) == 0 {
				delta += 10
			}
			r := u8(math.clamp(i32(20) + delta, 8, 42))
			g := u8(math.clamp(i32(23) + delta, 10, 46))
			b := u8(math.clamp(i32(21) + delta, 9, 43))
			pixels[y * sz + x] = rl.Color{r, g, b, 255}
		}
	}

	tex := rl.LoadTextureFromImage(img)
	rl.SetTextureFilter(tex, .BILINEAR)
	rl.SetTextureWrap(tex, .REPEAT)
	return tex
}

// Generates a reusable CRT curved-glass overlay (dark phosphor vignette, subtle scanlines & glass glint).
@(private="file")
gen_crt_glass_texture :: proc() -> rl.Texture2D {
	sz :: 512
	img := rl.GenImageColor(sz, sz, rl.Color{0, 0, 0, 0})
	defer rl.UnloadImage(img)

	pixels := ([^]rl.Color)(img.data)
	for y in 0 ..< sz {
		ny := (f32(y) / f32(sz - 1)) * 2.0 - 1.0 // -1 .. +1
		scan_dark := (y & 3) == 0
		for x in 0 ..< sz {
			nx := (f32(x) / f32(sz - 1)) * 2.0 - 1.0
			// Superellipse curved CRT glass falloff (gentle so graticule & corner HUD stay crisp!)
			r2 := nx * nx * 0.90 + ny * ny * 0.90
			r4 := r2 * r2
			vig := math.clamp((r4 - 0.42) * 0.72, 0.0, 0.56)

			// Subtle phosphor scanline darkening
			alpha_dark := vig
			if scan_dark {
				alpha_dark = min(0.66, alpha_dark + 0.11)
			}

			// Soft curved glass specular reflection near top-left
			gx_d := nx + 0.42
			gy_d := ny + 0.54
			glint := math.exp(-(gx_d * gx_d * 5.2 + gy_d * gy_d * 10.5)) * 0.10

			if glint > 0.01 && alpha_dark < 0.35 {
				ga := u8(math.clamp(glint * 255.0, 0.0, 48.0))
				pixels[y * sz + x] = rl.Color{165, 255, 190, ga}
			} else {
				da := u8(math.clamp(alpha_dark * 255.0, 0.0, 235.0))
				pixels[y * sz + x] = rl.Color{1, 6, 3, da}
			}
		}
	}

	tex := rl.LoadTextureFromImage(img)
	rl.SetTextureFilter(tex, .BILINEAR)
	return tex
}

// Loads all high-resolution TTF fonts and builds procedural WWII chassis & CRT textures.
gui_assets_init :: proc() -> GUI_Assets {
	a: GUI_Assets

	serif_paths := []string{
		"/usr/share/fonts/liberation/LiberationSerif-Bold.ttf",
		"/usr/share/fonts/noto/NotoSerif-Bold.ttf",
		"/usr/share/fonts/TTF/DejaVuSerif-Bold.ttf",
	}
	sans_paths := []string{
		"/usr/share/fonts/liberation/LiberationSans-Bold.ttf",
		"/usr/share/fonts/noto/NotoSans-Bold.ttf",
		"/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
	}
	mono_paths := []string{
		"/usr/share/fonts/TTF/JetBrainsMonoNerdFont-Bold.ttf",
		"/usr/share/fonts/TTF/BlexMonoNerdFont-Bold.ttf",
		"/usr/share/fonts/liberation/LiberationMono-Bold.ttf",
	}
	monor_paths := []string{
		"/usr/share/fonts/TTF/JetBrainsMonoNerdFont-Regular.ttf",
		"/usr/share/fonts/TTF/BlexMonoNerdFont-Medium.ttf",
		"/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
	}

	a.font_serif,    a.serif_owned = load_font_fallback(serif_paths, 72)
	a.font_sans,     a.sans_owned  = load_font_fallback(sans_paths,  64)
	a.font_mono,     a.mono_owned  = load_font_fallback(mono_paths,  72)
	a.font_mono_reg, a.monor_owned = load_font_fallback(monor_paths, 56)

	a.crackle_tex   = gen_crackle_texture()
	a.crt_glass_tex = gen_crt_glass_texture()
	return a
}

// Unloads all GPU textures and fonts cleanly before CloseWindow.
gui_assets_destroy :: proc(a: ^GUI_Assets) {
	if a.serif_owned { rl.UnloadFont(a.font_serif) }
	if a.sans_owned  { rl.UnloadFont(a.font_sans) }
	if a.mono_owned  { rl.UnloadFont(a.font_mono) }
	if a.monor_owned { rl.UnloadFont(a.font_mono_reg) }
	if a.crackle_tex.id != 0   { rl.UnloadTexture(a.crackle_tex) }
	if a.crt_glass_tex.id != 0 { rl.UnloadTexture(a.crt_glass_tex) }
	a^ = {}
}

// ---------------------------------------------------------------------------
// Typography Drawing Helpers (Crisp Spacing & Alignment)
// ---------------------------------------------------------------------------

draw_text_l :: proc(font: rl.Font, text: cstring, x, y, size: f32, col: rl.Color, spacing: f32 = 1.0) {
	rl.DrawTextEx(font, text, rl.Vector2{math.floor(x), math.floor(y)}, size, spacing, col)
}

draw_text_c :: proc(font: rl.Font, text: cstring, cx, y, size: f32, col: rl.Color, spacing: f32 = 1.0) {
	m := rl.MeasureTextEx(font, text, size, spacing)
	rl.DrawTextEx(font, text, rl.Vector2{math.floor(cx - 0.5 * m.x), math.floor(y)}, size, spacing, col)
}

draw_text_r :: proc(font: rl.Font, text: cstring, rx, y, size: f32, col: rl.Color, spacing: f32 = 1.0) {
	m := rl.MeasureTextEx(font, text, size, spacing)
	rl.DrawTextEx(font, text, rl.Vector2{math.floor(rx - m.x), math.floor(y)}, size, spacing, col)
}

draw_text_cmid :: proc(font: rl.Font, text: cstring, cx, cy, size: f32, col: rl.Color, spacing: f32 = 1.0) {
	m := rl.MeasureTextEx(font, text, size, spacing)
	rl.DrawTextEx(font, text, rl.Vector2{math.floor(cx - 0.5 * m.x), math.floor(cy - 0.5 * m.y)}, size, spacing, col)
}

// Draws text with a subtle engraved drop shadow (looks like stamped/engraved metal lettering).
draw_text_engraved_c :: proc(font: rl.Font, text: cstring, cx, y, size: f32, col: rl.Color, spacing: f32 = 1.2) {
	m := rl.MeasureTextEx(font, text, size, spacing)
	px := math.floor(cx - 0.5 * m.x)
	py := math.floor(y)
	rl.DrawTextEx(font, text, rl.Vector2{px + 1.0, py + 1.5}, size, spacing, rl.Color{0, 0, 0, 180})
	rl.DrawTextEx(font, text, rl.Vector2{px, py}, size, spacing, col)
}







// WWII British Admiralty / Marconi Hardware Widgets
//
// Implements tactile, authentic 1944-1945 British Royal Signals & Admiralty controls:
//   - Black crackle-enamel chassis, heavy cast-iron rack handles, slotted brass screws, Broad Arrow emblem
//   - Fluted Bakelite rotary knobs, giant Marconi/Eddystone VFO flywheel, multi-position wafer switches
//   - Heavy chrome bat-handle toggle switches, Bakelite/brass pushbuttons, faceted glass jewel pilot lamps
//   - Glass-bezel moving-coil analog panel meters (S-Meter, VU Meter, ADC Headroom)
//   - EM34 Cathode-Ray "Magic Eye" Vacuum Tube Tuning Indicator
//   - Warm tungsten-amber backlit Marconi slide-rule & mechanical drum frequency dial

// package main

// import "core:fmt"
// import "core:math"
// import rl "rlv:raylib"

// Tracks active mouse drag state across knobs & VFO wheel.
GUI_Drag_State :: struct {
	active_id    : int, // 0 = none
	start_y      : f32,
	start_x      : f32,
	start_angle  : f32,
	accum        : f32,
	vfo_angle    : f32, // Visual flywheel rotation angle (radians)
}

// ---------------------------------------------------------------------------
// Chassis, Rack Handles, Screws, Sub-Panels & British Broad Arrow Emblem
// ---------------------------------------------------------------------------

// Tiles the procedural WWII black crackle-enamel metal across the full screen + left/right rack handles.
draw_wwii_chassis :: proc(a: ^GUI_Assets, sc: GUI_Scale) {
	// Tile crackle enamel texture seamlessly across full screen
	src := rl.Rectangle{0, 0, sc.scr_w, sc.scr_h}
	dst := rl.Rectangle{0, 0, sc.scr_w, sc.scr_h}
	rl.DrawTexturePro(a.crackle_tex, src, dst, rl.Vector2{0, 0}, 0.0, rl.WHITE)

	// Outer machined steel rack flange border
	rl.DrawRectangleLinesEx(rl.Rectangle{0, 0, sc.scr_w, sc.scr_h}, gu(sc, 4), COL_STEEL_MID)
	rl.DrawRectangleLinesEx(rl.Rectangle{gu(sc, 4), gu(sc, 4), sc.scr_w - gu(sc, 8), sc.scr_h - gu(sc, 8)}, gu(sc, 2), rl.Color{8, 10, 9, 255})

	// Left & Right 19-inch Admiralty Equipment Rack Side Flanges + Heavy Cast-Iron Grab Handles
	draw_rack_side :: proc(sc: GUI_Scale, is_right: bool) {
		x0 := (GUI_DESIGN_W - 60.0) if is_right else 0.0
		flange := grect(sc, x0, 0, 60, GUI_DESIGN_H)
		rl.DrawRectangleRec(flange, rl.Color{16, 19, 17, 235})
		edge_x := gx(sc, x0) if is_right else gx(sc, 60)
		rl.DrawLineEx(rl.Vector2{edge_x, 0}, rl.Vector2{edge_x, sc.scr_h}, gu(sc, 2.5), COL_BRASS_DARK)

		// Rack mounting slots & heavy hex/slotted bolts along left/right rail
		bolt_ys := [6]f32{90, 420, 820, 1240, 1680, 2060}
		cx := x0 + 30.0
		for by in bolt_ys {
			draw_brass_screw(sc, cx, by, 14.0, 0.45 if is_right else -0.35)
		}

		// Heavy cast-iron U-shaped rack grab handle spanning middle-upper chassis
		hx := x0 + 13.0
		h_bar := grect(sc, hx, 580, 34, 980)
		rl.DrawRectangleRounded(
			rl.Rectangle{h_bar.x + gu(sc, 4), h_bar.y + gu(sc, 5), h_bar.width, h_bar.height},
			0.45, 8, rl.Color{0, 0, 0, 160},
		)
		rl.DrawRectangleGradientH(
			i32(h_bar.x), i32(h_bar.y), i32(h_bar.width), i32(h_bar.height),
			COL_STEEL_DARK, COL_STEEL_MID,
		)
		rl.DrawRectangleRoundedLinesEx(h_bar, 0.45, 8, gu(sc, 2.0), COL_STEEL_BRIGHT)

		// Handle knurled grip ribs
		for ry := f32(680); ry <= 1460; ry += 22.0 {
			rl.DrawLineEx(
				gpt(sc, hx + 5, ry), gpt(sc, hx + 29, ry),
				gu(sc, 1.5), rl.Color{16, 18, 17, 175},
			)
		}
		// Top & bottom cast mounting collars
		for cy in ([2]f32{600, 1540}) {
			col_r := grect(sc, x0 + 8, cy - 22, 44, 44)
			rl.DrawRectangleRounded(col_r, 0.25, 6, COL_STEEL_DARK)
			rl.DrawRectangleRoundedLinesEx(col_r, 0.25, 6, gu(sc, 2), COL_BRASS_DARK)
			draw_brass_screw(sc, cx, cy, 8.5, 0.8)
		}
	}

	draw_rack_side(sc, false)
	draw_rack_side(sc, true)
}

// Draws a realistic slotted brass/steel WWII chassis screw at design coordinates (cx, cy).
draw_brass_screw :: proc(sc: GUI_Scale, cx, cy, rad, angle: f32) {
	p := gpt(sc, cx, cy)
	r := gu(sc, rad)
	// Cast shadow
	rl.DrawCircleV(rl.Vector2{p.x + r * 0.18, p.y + r * 0.22}, r * 1.05, rl.Color{0, 0, 0, 170})
	// Outer beveled head
	rl.DrawCircleGradient(p, r, COL_BRASS_MID, COL_BRASS_DARK)
	rl.DrawCircleLinesV(p, r, rl.Color{24, 20, 12, 220})
	// Catchlight arc
	rl.DrawCircleV(rl.Vector2{p.x - r * 0.28, p.y - r * 0.28}, r * 0.26, rl.Color{250, 232, 172, 130})
	// Screwdriver slot
	dx := math.cos(angle) * r * 0.72
	dy := math.sin(angle) * r * 0.72
	rl.DrawLineEx(
		rl.Vector2{p.x - dx, p.y - dy},
		rl.Vector2{p.x + dx, p.y + dy},
		max(1.5, r * 0.24),
		rl.Color{18, 15, 10, 240},
	)
}

// Draws the authentic British War Department / Admiralty Broad Arrow (Pheons) mark in crisp brass.
draw_broad_arrow :: proc(sc: GUI_Scale, cx, cy, size: f32, col: rl.Color) {
	p := gpt(sc, cx, cy)
	s := gu(sc, size)
	th := max(1.8, s * 0.14)
	tip := rl.Vector2{p.x, p.y - s * 0.55}
	bot := rl.Vector2{p.x, p.y + s * 0.55}
	fl_l := rl.Vector2{p.x - s * 0.42, p.y + s * 0.18}
	fl_r := rl.Vector2{p.x + s * 0.42, p.y + s * 0.18}
	rl.DrawLineEx(tip, bot, th, col)
	rl.DrawLineEx(tip, fl_l, th, col)
	rl.DrawLineEx(tip, fl_r, th, col)
}

// Draws an engraved British Admiralty recessed equipment sub-panel with brass nameplate & corner screws.
draw_wwii_subpanel :: proc(a: ^GUI_Assets, sc: GUI_Scale, x, y, w, h: f32, title: cstring) {
	rec := grect(sc, x, y, w, h)
	// Drop shadow & recessed interior
	rl.DrawRectangleRounded(rec, 0.018, 6, rl.Color{12, 15, 13, 215})
	rl.DrawRectangleRoundedLinesEx(rec, 0.018, 6, gu(sc, 2.2), COL_STEEL_MID)

	inner := rl.Rectangle{rec.x + gu(sc, 5), rec.y + gu(sc, 5), rec.width - gu(sc, 10), rec.height - gu(sc, 10)}
	rl.DrawRectangleRoundedLinesEx(inner, 0.015, 6, gu(sc, 1.3), COL_BRASS_DARK)

	// Corner screws
	draw_brass_screw(sc, x + 16, y + 16, 6.5, 0.5)
	draw_brass_screw(sc, x + w - 16, y + 16, 6.5, -0.7)
	draw_brass_screw(sc, x + 16, y + h - 16, 6.5, 1.1)
	draw_brass_screw(sc, x + w - 16, y + h - 16, 6.5, 0.2)

	// Centered stamped brass nameplate along top rule
	if title != nil && len(title) > 0 {
		fsz := gf(sc, 20)
		m := rl.MeasureTextEx(a.font_serif, title, fsz, 1.6)
		pw := m.x + gu(sc, 38)
		ph := gu(sc, 28)
		px := rec.x + 0.5 * (rec.width - pw)
		py := rec.y - gu(sc, 8)
		plate := rl.Rectangle{px, py, pw, ph}
		rl.DrawRectangleRounded(plate, 0.25, 6, rl.Color{24, 21, 14, 250})
		rl.DrawRectangleRoundedLinesEx(plate, 0.25, 6, gu(sc, 1.8), COL_BRASS_MID)
		// Tiny nameplate rivets
		rl.DrawCircleV(rl.Vector2{px + gu(sc, 9), py + 0.5 * ph}, gu(sc, 3.0), COL_BRASS_BRIGHT)
		rl.DrawCircleV(rl.Vector2{px + pw - gu(sc, 9), py + 0.5 * ph}, gu(sc, 3.0), COL_BRASS_BRIGHT)
		draw_text_cmid(a.font_serif, title, px + 0.5 * pw, py + 0.5 * ph, fsz, COL_BRASS_SHINE, 1.6)
	}
}

// ---------------------------------------------------------------------------
// Faceted Glass Jewel Pilot Lamp
// ---------------------------------------------------------------------------

Jewel_Color :: enum {
	Green,
	Red,
	Amber,
	Cyan,
}

draw_jewel_lamp :: proc(sc: GUI_Scale, cx, cy, rad: f32, lit: bool, kind: Jewel_Color) {
	p := gpt(sc, cx, cy)
	r := gu(sc, rad)

	on_col, off_col, glow_col: rl.Color
	switch kind {
	case .Green:
		on_col   = COL_LAMP_GREEN_ON
		off_col  = COL_LAMP_GREEN_OFF
		glow_col = rl.Color{50, 255, 95, 95}
	case .Red:
		on_col   = COL_LAMP_RED_ON
		off_col  = COL_LAMP_RED_OFF
		glow_col = rl.Color{255, 55, 40, 110}
	case .Amber:
		on_col   = COL_LAMP_AMB_ON
		off_col  = COL_LAMP_AMB_OFF
		glow_col = rl.Color{255, 185, 50, 100}
	case .Cyan:
		on_col   = COL_LAMP_CYAN_ON
		off_col  = COL_LAMP_CYAN_OFF
		glow_col = rl.Color{75, 240, 215, 95}
	}

	// Outer glow halo when illuminated
	if lit {
		rl.DrawCircleGradient(p, r * 2.5, glow_col, rl.Color{glow_col.r, glow_col.g, glow_col.b, 0})
	}

	// Chrome knurled bezel ring
	rl.DrawCircleV(rl.Vector2{p.x + r * 0.12, p.y + r * 0.16}, r * 1.25, rl.Color{0, 0, 0, 170})
	rl.DrawCircleV(p, r * 1.22, COL_STEEL_MID)
	rl.DrawCircleV(p, r * 1.04, COL_STEEL_DARK)

	// Faceted glass lens
	if lit {
		rl.DrawCircleGradient(p, r * 0.92, rl.Color{255, 255, 240, 255}, on_col)
	} else {
		rl.DrawCircleGradient(p, r * 0.92, off_col, rl.Color{8, 10, 9, 255})
	}
	// Glass specular dot
	rl.DrawCircleV(rl.Vector2{p.x - r * 0.30, p.y - r * 0.32}, r * 0.25, rl.Color{255, 255, 255, 175 if lit else 65})
}

// ---------------------------------------------------------------------------
// Interactive WWII Bakelite & Brass Pushbutton
// ---------------------------------------------------------------------------

gui_push_button :: proc(
	a       : ^GUI_Assets,
	sc      : GUI_Scale,
	x, y, w, h : f32,
	label   : cstring,
	active  : bool,
	accent  : Jewel_Color = .Amber,
	font_sz : f32 = 17.0,
	blocked : bool = false,
) -> bool {
	rec := grect(sc, x, y, w, h)
	mp := rl.GetMousePosition()
	hover := !blocked && rl.CheckCollisionPointRec(mp, rec)
	pressed := hover && rl.IsMouseButtonDown(.LEFT)
	clicked := hover && rl.IsMouseButtonPressed(.LEFT)

	// Cast shadow
	rl.DrawRectangleRounded(
		rl.Rectangle{rec.x + gu(sc, 2), rec.y + gu(sc, 3), rec.width, rec.height},
		0.18, 6, rl.Color{0, 0, 0, 170},
	)

	// Bakelite body
	body_col := COL_BAKELITE_WARM if hover else COL_BAKELITE_MID
	if active {
		body_col = rl.Color{46, 38, 22, 255}
	}
	if pressed {
		body_col = COL_BAKELITE_DARK
	}
	draw_rec := rec
	if pressed {
		draw_rec.y += gu(sc, 1.5)
	}

	rl.DrawRectangleRounded(draw_rec, 0.18, 6, body_col)
	border_col := COL_BRASS_BRIGHT if active else (COL_BRASS_MID if hover else COL_STEEL_MID)
	rl.DrawRectangleRoundedLinesEx(draw_rec, 0.18, 6, gu(sc, 1.8), border_col)

	// Top illuminated jewel indicator bar if active
	if active {
		bar_c := COL_AMBER_GLOW
		switch accent {
		case .Green: bar_c = COL_LAMP_GREEN_ON
		case .Red:   bar_c = COL_LAMP_RED_ON
		case .Amber: bar_c = COL_LAMP_AMB_ON
		case .Cyan:  bar_c = COL_LAMP_CYAN_ON
		}
		bar := rl.Rectangle{draw_rec.x + gu(sc, 6), draw_rec.y + gu(sc, 3.5), draw_rec.width - gu(sc, 12), gu(sc, 4.0)}
		rl.DrawRectangleRounded(bar, 0.5, 4, bar_c)
	}

	txt_col := COL_AMBER_BRIGHT if active else (COL_IVORY if hover else COL_IVORY_DIM)
	if active && accent == .Green { txt_col = COL_CRT_BRIGHT }
	if active && accent == .Red   { txt_col = rl.Color{255, 130, 120, 255} }
	if active && accent == .Cyan  { txt_col = COL_CRT_SUBNOISE }

	draw_text_cmid(a.font_sans, label, draw_rec.x + 0.5 * draw_rec.width, draw_rec.y + 0.54 * draw_rec.height, gf(sc, font_sz), txt_col, 1.0)
	return clicked
}

// ---------------------------------------------------------------------------
// Heavy Chrome Bat-Handle WWII Toggle Switch (with Jewel Lamp)
// ---------------------------------------------------------------------------

gui_toggle_switch :: proc(
	a         : ^GUI_Assets,
	sc        : GUI_Scale,
	cx, cy    : f32,
	label     : cstring,
	state_txt : cstring,
	is_on     : bool,
	lamp_col  : Jewel_Color = .Green,
	blocked   : bool = false,
) -> bool {
	hit := grect(sc, cx - 58, cy - 52, 116, 108)
	mp := rl.GetMousePosition()
	hover := !blocked && rl.CheckCollisionPointRec(mp, hit)
	clicked := hover && rl.IsMouseButtonPressed(.LEFT)

	// Top engraved label
	draw_text_engraved_c(a.font_sans, label, gx(sc, cx), gy(sc, cy - 54), gf(sc, 15.5), COL_IVORY if hover else COL_IVORY_DIM, 1.0)

	// Jewel lamp next to top-right of switch collar
	draw_jewel_lamp(sc, cx + 34, cy - 16, 7.5, is_on, lamp_col)

	// Hex mounting nut + dark recessed collar
	p := gpt(sc, cx, cy)
	r_nut := gu(sc, 20)
	rl.DrawPoly(rl.Vector2{p.x + gu(sc, 2), p.y + gu(sc, 3)}, 6, r_nut * 1.06, 30.0, rl.Color{0, 0, 0, 170})
	rl.DrawPoly(p, 6, r_nut, 30.0, COL_STEEL_MID)
	rl.DrawPolyLinesEx(p, 6, r_nut, 30.0, gu(sc, 1.8), COL_STEEL_BRIGHT if hover else COL_STEEL_DARK)
	rl.DrawCircleV(p, gu(sc, 11.5), rl.Color{12, 14, 13, 255})

	// 3D Chrome bat-handle pointing UP (ON) or DOWN (OFF)
	dir: f32 = -1.0 if is_on else 1.0
	tip := rl.Vector2{p.x, p.y + dir * gu(sc, 26)}
	// Bat shadow
	rl.DrawLineEx(rl.Vector2{p.x + gu(sc, 4), p.y + gu(sc, 3)}, rl.Vector2{tip.x + gu(sc, 5), tip.y + gu(sc, 4)}, gu(sc, 9.0), rl.Color{0, 0, 0, 140})
	// Chrome shaft
	rl.DrawLineEx(p, tip, gu(sc, 9.5), COL_STEEL_MID)
	rl.DrawLineEx(rl.Vector2{p.x - gu(sc, 1.5), p.y}, rl.Vector2{tip.x - gu(sc, 1.5), tip.y}, gu(sc, 3.2), rl.Color{215, 224, 218, 230})
	// Rounded chrome bat tip
	rl.DrawCircleGradient(tip, gu(sc, 8.0), rl.Color{235, 240, 236, 255}, COL_STEEL_DARK)

	// Bottom live state tag
	st_col := COL_CRT_BRIGHT if (is_on && lamp_col == .Green) else (COL_AMBER_BRIGHT if is_on else COL_IVORY_FAINT)
	if is_on && lamp_col == .Red  { st_col = rl.Color{255, 110, 95, 255} }
	if is_on && lamp_col == .Cyan { st_col = COL_CRT_SUBNOISE }
	draw_text_c(a.font_mono, state_txt, gx(sc, cx), gy(sc, cy + 34), gf(sc, 15.0), st_col, 0.8)

	return clicked
}

// ---------------------------------------------------------------------------
// Fluted British WWII Bakelite Rotary Knob (Drag + Scroll Wheel)
// ---------------------------------------------------------------------------

// Draws an interactive fluted Bakelite knob and returns discrete delta steps (-N .. +N) on drag or wheel.
gui_bakelite_knob :: proc(
	a           : ^GUI_Assets,
	sc          : GUI_Scale,
	drag        : ^GUI_Drag_State,
	id          : int,
	cx, cy, rad : f32,
	norm_val    : f32, // 0.0 .. 1.0 position across 270 deg sweep (-135 deg .. +135 deg)
	label       : cstring,
	val_text    : cstring,
	px_per_step : f32 = 14.0,
	blocked     : bool = false,
) -> int {
	p := gpt(sc, cx, cy)
	r := gu(sc, rad)
	mp := rl.GetMousePosition()
	dist := math.hypot(mp.x - p.x, mp.y - p.y)
	hover := !blocked && (dist <= r * 1.32)

	steps_delta := 0
	if !blocked {
		if hover && rl.IsMouseButtonPressed(.LEFT) {
			drag.active_id = id
			drag.start_y   = mp.y
			drag.start_x   = mp.x
			drag.accum     = 0.0
		}
		if drag.active_id == id {
			if rl.IsMouseButtonDown(.LEFT) {
				dy := (drag.start_y - mp.y) + (mp.x - drag.start_x) * 0.35
				drag.start_y = mp.y
				drag.start_x = mp.x
				drag.accum += dy / max(4.0, px_per_step * sc.su)
				whole := int(math.trunc(drag.accum))
				if whole != 0 {
					steps_delta += whole
					drag.accum -= f32(whole)
				}
			} else {
				drag.active_id = 0
			}
		}
		if hover {
			whl := rl.GetMouseWheelMove()
			if whl > 0.1 {
				steps_delta += 1
			} else if whl < -0.1 {
				steps_delta -= 1
			}
		}
	}

	// Engraved top label
	draw_text_engraved_c(a.font_sans, label, p.x, p.y - r * 1.60, gf(sc, 16.0), COL_IVORY if (hover || drag.active_id == id) else COL_IVORY_DIM, 1.0)

	// Engraved brass dial tick marks around -135° .. +135° (270° arc, 0° = up -> in screen coords -90°)
	n_ticks :: 11
	for i in 0 ..< n_ticks {
		frac := f32(i) / f32(n_ticks - 1)
		ang_deg := -225.0 + frac * 270.0
		ang := ang_deg * math.RAD_PER_DEG
		c_a := math.cos(ang)
		s_a := math.sin(ang)
		inner_r := r * 1.08
		outer_r := r * (1.26 if (i == 0 || i == 5 || i == 10) else 1.19)
		t_col := COL_BRASS_BRIGHT if frac <= norm_val + 0.02 else COL_STEEL_MID
		rl.DrawLineEx(
			rl.Vector2{p.x + c_a * inner_r, p.y + s_a * inner_r},
			rl.Vector2{p.x + c_a * outer_r, p.y + s_a * outer_r},
			gu(sc, 2.2 if (i == 0 || i == 5 || i == 10) else 1.5),
			t_col,
		)
	}

	// Cast drop shadow
	rl.DrawCircleV(rl.Vector2{p.x + r * 0.14, p.y + r * 0.20}, r * 1.04, rl.Color{0, 0, 0, 175})

	// Outer machined skirt ring
	skirt_col := COL_BRASS_MID if (hover || drag.active_id == id) else COL_STEEL_MID
	rl.DrawCircleV(p, r * 1.02, COL_BAKELITE_DARK)
	rl.DrawCircleLinesV(p, r * 1.02, skirt_col)

	// Bakelite body gradient
	rl.DrawCircleGradient(rl.Vector2{p.x - r * 0.12, p.y - r * 0.12}, r * 0.95, COL_BAKELITE_WARM, COL_BAKELITE_DARK)

	// British fluted Bakelite perimeter notches (12 scalloped scallops rotating with knob!)
	ptr_deg := -225.0 + math.clamp(norm_val, 0.0, 1.0) * 270.0
	ptr_rad := ptr_deg * math.RAD_PER_DEG
	for f in 0 ..< 12 {
		fa := ptr_rad + f32(f) * (math.TAU / 12.0)
		fx := p.x + math.cos(fa) * r * 0.84
		fy := p.y + math.sin(fa) * r * 0.84
		rl.DrawCircleV(rl.Vector2{fx, fy}, r * 0.14, rl.Color{10, 8, 7, 195})
		rl.DrawCircleLinesV(rl.Vector2{fx, fy}, r * 0.14, rl.Color{78, 62, 48, 95})
	}

	// Inner brushed brass cap
	rl.DrawCircleGradient(p, r * 0.50, COL_BRASS_MID, COL_BRASS_DARK)
	rl.DrawCircleLinesV(p, r * 0.50, COL_BRASS_SHINE)

	// Crisp engraved ivory pointer line
	p0 := rl.Vector2{p.x + math.cos(ptr_rad) * r * 0.22, p.y + math.sin(ptr_rad) * r * 0.22}
	p1 := rl.Vector2{p.x + math.cos(ptr_rad) * r * 0.94, p.y + math.sin(ptr_rad) * r * 0.94}
	rl.DrawLineEx(p0, p1, max(2.2, r * 0.11), COL_IVORY)

	// Value readout pill directly beneath knob
	draw_text_c(a.font_mono, val_text, p.x, p.y + r * 1.24, gf(sc, 16.5), COL_AMBER_BRIGHT if (hover || drag.active_id == id) else COL_AMBER_GLOW, 0.8)

	return steps_delta
}

// ---------------------------------------------------------------------------
// Multi-Position British Rotary Wafer Selector Switch
// ---------------------------------------------------------------------------

// Click or scroll to cycle discrete steps; returns +1, -1, or 0.
gui_wafer_switch :: proc(
	a        : ^GUI_Assets,
	sc       : GUI_Scale,
	cx, cy, rad : f32,
	cur_idx  : int,
	num_pos  : int,
	label    : cstring,
	cur_txt  : cstring,
	blocked  : bool = false,
) -> int {
	p := gpt(sc, cx, cy)
	r := gu(sc, rad)
	mp := rl.GetMousePosition()
	hover := !blocked && math.hypot(mp.x - p.x, mp.y - p.y) <= r * 1.35

	delta := 0
	if hover {
		if rl.IsMouseButtonPressed(.LEFT)  { delta = +1 }
		if rl.IsMouseButtonPressed(.RIGHT) { delta = -1 }
		whl := rl.GetMouseWheelMove()
		if whl > 0.1  { delta = +1 }
		if whl < -0.1 { delta = -1 }
	}

	draw_text_engraved_c(a.font_sans, label, p.x, p.y - r * 1.62, gf(sc, 16.0), COL_IVORY if hover else COL_IVORY_DIM, 1.0)

	// Detent brass pins around arc (-215° .. +35° -> 250° total)
	n := max(2, num_pos)
	for i in 0 ..< n {
		frac := f32(i) / f32(n - 1)
		ang := (-215.0 + frac * 250.0) * math.RAD_PER_DEG
		tx := p.x + math.cos(ang) * r * 1.18
		ty := p.y + math.sin(ang) * r * 1.18
		active := (i == cur_idx)
		rl.DrawCircleV(rl.Vector2{tx, ty}, gu(sc, 4.5 if active else 3.0), COL_AMBER_BRIGHT if active else COL_BRASS_DARK)
	}

	// Base plate & shadow
	rl.DrawCircleV(rl.Vector2{p.x + r * 0.12, p.y + r * 0.16}, r * 0.96, rl.Color{0, 0, 0, 175})
	rl.DrawCircleV(p, r * 0.92, COL_BAKELITE_DARK)
	rl.DrawCircleLinesV(p, r * 0.92, COL_BRASS_BRIGHT if hover else COL_BRASS_DARK)

	// Iconic British WWII pointed "Chicken-Head" Bakelite selector lever
	frac_cur := f32(math.clamp(cur_idx, 0, n - 1)) / f32(n - 1)
	ang_cur := (-215.0 + frac_cur * 250.0) * math.RAD_PER_DEG
	ca := math.cos(ang_cur)
	sa := math.sin(ang_cur)
	perp_x := -sa
	perp_y := ca

	nose := rl.Vector2{p.x + ca * r * 0.96, p.y + sa * r * 0.96}
	tail := rl.Vector2{p.x - ca * r * 0.58, p.y - sa * r * 0.58}
	w_mid := r * 0.30
	w_tail := r * 0.24

	// Draw tapered chicken-head pointer bar
	rl.DrawTriangle(
		nose,
		rl.Vector2{p.x + perp_x * w_mid, p.y + perp_y * w_mid},
		rl.Vector2{p.x - perp_x * w_mid, p.y - perp_y * w_mid},
		COL_BAKELITE_WARM,
	)
	rl.DrawTriangle(
		rl.Vector2{tail.x + perp_x * w_tail, tail.y + perp_y * w_tail},
		rl.Vector2{p.x - perp_x * w_mid, p.y - perp_y * w_mid},
		rl.Vector2{p.x + perp_x * w_mid, p.y + perp_y * w_mid},
		COL_BAKELITE_MID,
	)
	rl.DrawTriangle(
		rl.Vector2{tail.x + perp_x * w_tail, tail.y + perp_y * w_tail},
		rl.Vector2{tail.x - perp_x * w_tail, tail.y - perp_y * w_tail},
		rl.Vector2{p.x - perp_x * w_mid, p.y - perp_y * w_mid},
		COL_BAKELITE_MID,
	)
	// Ivory centerline stripe on pointer
	rl.DrawLineEx(p, rl.Vector2{p.x + ca * r * 0.88, p.y + sa * r * 0.88}, gu(sc, 3.0), COL_IVORY)
	// Center brass bolt
	rl.DrawCircleGradient(p, r * 0.26, COL_BRASS_SHINE, COL_BRASS_DARK)

	draw_text_c(a.font_mono, cur_txt, p.x, p.y + r * 1.24, gf(sc, 16.5), COL_CRT_BRIGHT if hover else COL_AMBER_GLOW, 0.8)
	return delta
}

// ---------------------------------------------------------------------------
// Giant British Marconi / Eddystone Main VFO Vernier Flywheel
// ---------------------------------------------------------------------------

// Renders the massive central tuning flywheel; returns integer coarse tuning steps on drag/scroll.
gui_main_vfo_wheel :: proc(
	a       : ^GUI_Assets,
	sc      : GUI_Scale,
	drag    : ^GUI_Drag_State,
	cx, cy, rad : f32,
	step_lbl: cstring,
	blocked : bool = false,
) -> int {
	p := gpt(sc, cx, cy)
	r := gu(sc, rad)
	mp := rl.GetMousePosition()
	dist := math.hypot(mp.x - p.x, mp.y - p.y)
	hover := !blocked && dist <= r * 1.18

	steps := 0
	if !blocked {
		if hover && rl.IsMouseButtonPressed(.LEFT) {
			drag.active_id   = 9001
			drag.start_angle = math.atan2(mp.y - p.y, mp.x - p.x)
			drag.accum       = 0.0
		}
		if drag.active_id == 9001 {
			if rl.IsMouseButtonDown(.LEFT) {
				cur_a := math.atan2(mp.y - p.y, mp.x - p.x)
				da := cur_a - drag.start_angle
				for da > math.PI  { da -= math.TAU }
				for da < -math.PI { da += math.TAU }
				drag.start_angle = cur_a
				drag.vfo_angle += da
				drag.accum += da / 0.14 // ~45 steps per full revolution
				whole := int(math.trunc(drag.accum))
				if whole != 0 {
					steps += whole
					drag.accum -= f32(whole)
				}
			} else {
				drag.active_id = 0
			}
		}
		if hover {
			whl := rl.GetMouseWheelMove()
			if whl > 0.1 {
				steps += 1
				drag.vfo_angle += 0.18
			} else if whl < -0.1 {
				steps -= 1
				drag.vfo_angle -= 0.18
			}
		}
	}

	// Engraved brass vernier bezel ring (0 .. 100 divisions)
	rl.DrawCircleV(rl.Vector2{p.x + r * 0.09, p.y + r * 0.12}, r * 1.16, rl.Color{0, 0, 0, 190})
	rl.DrawCircleV(p, r * 1.14, rl.Color{30, 26, 18, 255})
	rl.DrawCircleLinesV(p, r * 1.14, COL_BRASS_BRIGHT if (hover || drag.active_id == 9001) else COL_BRASS_MID)
	rl.DrawCircleLinesV(p, r * 1.00, COL_BRASS_DARK)

	// Rotating engraved vernier ticks on brass skirt
	for i in 0 ..< 50 {
		ang := drag.vfo_angle + f32(i) * (math.TAU / 50.0)
		major := (i % 5) == 0
		r0 := r * (0.99 if major else 1.04)
		r1 := r * 1.13
		rl.DrawLineEx(
			rl.Vector2{p.x + math.cos(ang) * r0, p.y + math.sin(ang) * r0},
			rl.Vector2{p.x + math.cos(ang) * r1, p.y + math.sin(ang) * r1},
			gu(sc, 2.0 if major else 1.2),
			COL_BRASS_SHINE if major else COL_BRASS_MID,
		)
	}
	// Fixed ruby index triangle at top 12-o'clock position
	rl.DrawTriangle(
		rl.Vector2{p.x, p.y - r * 1.02},
		rl.Vector2{p.x + gu(sc, 8), p.y - r * 1.21},
		rl.Vector2{p.x - gu(sc, 8), p.y - r * 1.21},
		COL_LAMP_RED_ON,
	)

	// Heavy knurled black Bakelite flywheel disc
	rl.DrawCircleGradient(rl.Vector2{p.x - r * 0.15, p.y - r * 0.15}, r * 0.97, COL_BAKELITE_WARM, COL_BAKELITE_DARK)
	rl.DrawCircleLinesV(p, r * 0.97, COL_STEEL_MID)

	// 24 knurled perimeter grip grooves rotating smoothly
	for i in 0 ..< 24 {
		ang := drag.vfo_angle + f32(i) * (math.TAU / 24.0)
		gx0 := p.x + math.cos(ang) * r * 0.87
		gy0 := p.y + math.sin(ang) * r * 0.87
		rl.DrawCircleV(rl.Vector2{gx0, gy0}, r * 0.065, rl.Color{10, 9, 8, 210})
	}

	// Concentric machined aluminum/brass dress rings
	rl.DrawCircleLinesV(p, r * 0.72, rl.Color{110, 96, 62, 160})
	rl.DrawCircleLinesV(p, r * 0.36, COL_BRASS_MID)

	// Rotating recessed brass spinner finger-dimple cup!
	cup_a := drag.vfo_angle - 0.9
	cup_p := rl.Vector2{p.x + math.cos(cup_a) * r * 0.56, p.y + math.sin(cup_a) * r * 0.56}
	rl.DrawCircleV(cup_p, r * 0.19, rl.Color{10, 9, 7, 240})
	rl.DrawCircleGradient(rl.Vector2{cup_p.x + r * 0.04, cup_p.y + r * 0.04}, r * 0.15, COL_STEEL_MID, COL_BAKELITE_DARK)
	rl.DrawCircleLinesV(cup_p, r * 0.19, COL_BRASS_MID)

	// Central machined brass hub cap
	rl.DrawCircleGradient(rl.Vector2{p.x - r * 0.05, p.y - r * 0.05}, r * 0.30, COL_BRASS_SHINE, COL_BRASS_DARK)
	rl.DrawCircleLinesV(p, r * 0.30, COL_BRASS_BRIGHT)
	draw_text_cmid(a.font_serif, "V.F.O.", p.x, p.y - r * 0.06, gf(sc, 18.0), rl.Color{24, 18, 8, 255}, 1.2)
	draw_text_cmid(a.font_mono, step_lbl, p.x, p.y + r * 0.12, gf(sc, 13.5), rl.Color{36, 26, 10, 255}, 0.5)

	return steps
}

// ---------------------------------------------------------------------------
// Glass-Bezel Analog Moving-Coil Panel Meter (British Admiralty / Marconi Style)
// ---------------------------------------------------------------------------

draw_analog_panel_meter :: proc(
	a           : ^GUI_Assets,
	sc          : GUI_Scale,
	x, y, w, h  : f32,
	title       : cstring,
	unit_lbl    : cstring,
	norm_val    : f32,  // 0.0 .. 1.0 needle position
	red_start   : f32,  // 0.0 .. 1.0 where red danger zone starts (e.g. 0.72)
	val_readout : cstring,
	tick_labels : []cstring,
	has_pin     : bool = false,
	pin_norm    : f32  = 0.0, // Optional red threshold pin (e.g. Squelch)
) {
	rec := grect(sc, x, y, w, h)
	// Cast Bakelite square meter housing with rounded corners
	rl.DrawRectangleRounded(
		rl.Rectangle{rec.x + gu(sc, 3), rec.y + gu(sc, 4), rec.width, rec.height},
		0.18, 12, rl.Color{0, 0, 0, 185},
	)
	rl.DrawRectangleRounded(rec, 0.18, 12, COL_BAKELITE_DARK)
	rl.DrawRectangleRoundedLinesEx(rec, 0.18, 12, gu(sc, 2.5), COL_BRASS_MID)

	// Corner mounting screws on meter bezel
	draw_brass_screw(sc, x + 16, y + 16, 5.2, 0.6)
	draw_brass_screw(sc, x + w - 16, y + 16, 5.2, -0.4)
	draw_brass_screw(sc, x + 16, y + h - 16, 5.2, -0.8)
	draw_brass_screw(sc, x + w - 16, y + h - 16, 5.2, 0.3)

	// Recessed warm backlit parchment window (rounded corners matching square housing)
	pad := gu(sc, 14)
	bot_strip := gu(sc, 36)
	face := rl.Rectangle{rec.x + pad, rec.y + pad, rec.width - 2 * pad, rec.height - pad - bot_strip}
	rl.DrawRectangleRounded(face, 0.13, 10, COL_METER_FACE)
	// Warm tungsten top-edge lamp glow inside meter glass
	rl.DrawRectangleGradientV(
		i32(face.x + 2), i32(face.y + 2), i32(face.width - 4), i32(face.height * 0.45),
		rl.Color{255, 224, 145, 90}, rl.Color{255, 224, 145, 0},
	)
	// Subtle shaded lower-half parchment
	rl.DrawRectangleGradientV(
		i32(face.x + 2), i32(face.y + face.height * 0.55), i32(face.width - 4), i32(face.height * 0.43),
		rl.Color{140, 118, 72, 0}, rl.Color{96, 80, 46, 95},
	)

	// Meter title & unit printed cleanly in upper parchment header ABOVE the graduated arc!
	draw_text_c(a.font_serif, title, face.x + 0.5 * face.width, face.y + face.height * 0.08, gf(sc, 15.5), COL_METER_INK, 0.8)
	draw_text_c(a.font_mono, unit_lbl, face.x + 0.5 * face.width, face.y + face.height * 0.20, gf(sc, 12.0), rl.Color{72, 62, 44, 255}, 0.5)

	// Arc geometry positioned cleanly in lower-middle glass well below title!
	piv := rl.Vector2{face.x + 0.5 * face.width, face.y + face.height * 1.12}
	arc_r := min(face.width * 0.44, face.height * 0.66)
	ang_min :: f32(-132.0) // degrees (left)
	ang_max :: f32(-48.0)  // degrees (right)
	ang_span := ang_max - ang_min

	// Black primary arc + Red danger arc
	red_ang := ang_min + math.clamp(red_start, 0.0, 1.0) * ang_span
	rl.DrawRing(piv, arc_r - gu(sc, 3.0), arc_r, ang_min, red_ang, 28, COL_METER_INK)
	if red_start < 0.99 {
		rl.DrawRing(piv, arc_r - gu(sc, 5.0), arc_r + gu(sc, 1.5), red_ang, ang_max, 16, COL_METER_RED)
	}
	// Fine inner mirror anti-parallax arc
	rl.DrawRing(piv, arc_r * 0.78, arc_r * 0.80, ang_min, ang_max, 24, rl.Color{110, 102, 84, 130})

	// Graduated scale ticks
	n_minor :: 24
	for i in 0 ..= n_minor {
		frac := f32(i) / f32(n_minor)
		ang := (ang_min + frac * ang_span) * math.RAD_PER_DEG
		major := (i % 4) == 0
		r0 := arc_r - gu(sc, 12.0 if major else 7.0)
		r1 := arc_r + gu(sc, 3.0 if major else 0.5)
		tc := COL_METER_RED if frac >= red_start else COL_METER_INK
		rl.DrawLineEx(
			rl.Vector2{piv.x + math.cos(ang) * r0, piv.y + math.sin(ang) * r0},
			rl.Vector2{piv.x + math.cos(ang) * r1, piv.y + math.sin(ang) * r1},
			gu(sc, 2.2 if major else 1.2),
			tc,
		)
	}

	// Scale numeral labels along outer arc
	if len(tick_labels) >= 2 {
		for lbl, idx in tick_labels {
			frac := f32(idx) / f32(len(tick_labels) - 1)
			ang := (ang_min + frac * ang_span) * math.RAD_PER_DEG
			lr := arc_r + gu(sc, 16.0)
			lx := piv.x + math.cos(ang) * lr
			ly := piv.y + math.sin(ang) * lr
			tc := COL_METER_RED if frac >= red_start else COL_METER_INK
			draw_text_cmid(a.font_serif, lbl, lx, ly, gf(sc, 13.5), tc, 0.4)
		}
	}

	// Optional red threshold marker pin (e.g., Squelch level on S-Meter)
	if has_pin {
		pa := (ang_min + math.clamp(pin_norm, 0.0, 1.0) * ang_span) * math.RAD_PER_DEG
		p0 := rl.Vector2{piv.x + math.cos(pa) * (arc_r - gu(sc, 15)), piv.y + math.sin(pa) * (arc_r - gu(sc, 15))}
		p1 := rl.Vector2{piv.x + math.cos(pa) * (arc_r + gu(sc, 6)),  piv.y + math.sin(pa) * (arc_r + gu(sc, 6))}
		rl.DrawLineEx(p0, p1, gu(sc, 2.6), COL_METER_RED)
	}

	// Live spring-damped blued-steel needle (clipped cleanly inside glass face!)
	rl.BeginScissorMode(i32(face.x), i32(face.y), i32(face.width), i32(face.height))
	na := (ang_min + math.clamp(norm_val, 0.0, 1.0) * ang_span) * math.RAD_PER_DEG
	tip := rl.Vector2{piv.x + math.cos(na) * (arc_r + gu(sc, 4)), piv.y + math.sin(na) * (arc_r + gu(sc, 4))}
	// Needle shadow on parchment
	rl.DrawLineEx(
		rl.Vector2{piv.x + gu(sc, 3), piv.y + gu(sc, 2)},
		rl.Vector2{tip.x + gu(sc, 3), tip.y + gu(sc, 3)},
		gu(sc, 2.8),
		rl.Color{0, 0, 0, 72},
	)
	// Crisp dark blued-steel / crimson-tipped pointer needle
	rl.DrawLineEx(piv, tip, gu(sc, 2.8), rl.Color{22, 24, 30, 255})
	tip_base := rl.Vector2{piv.x + math.cos(na) * (arc_r * 0.72), piv.y + math.sin(na) * (arc_r * 0.72)}
	rl.DrawLineEx(tip_base, tip, gu(sc, 2.4), COL_METER_RED)

	// Bottom pivot cover cap inside glass
	cap_r := gu(sc, 24)
	rl.DrawCircleV(rl.Vector2{face.x + 0.5 * face.width, face.y + face.height + gu(sc, 4)}, cap_r, COL_BAKELITE_DARK)
	rl.DrawCircleLinesV(rl.Vector2{face.x + 0.5 * face.width, face.y + face.height + gu(sc, 4)}, cap_r, COL_BRASS_MID)

	// Diagonal curved glass reflection sheen
	rl.DrawTriangle(
		rl.Vector2{face.x, face.y},
		rl.Vector2{face.x, face.y + face.height * 0.42},
		rl.Vector2{face.x + face.width * 0.52, face.y},
		rl.Color{255, 252, 235, 34},
	)
	rl.EndScissorMode()

	// Inner dark bezel ring around glass window
	rl.DrawRectangleRoundedLinesEx(face, 0.13, 10, gu(sc, 2.2), rl.Color{16, 14, 10, 240})

	// Recessed dark enamel numeric readout strip cleanly below the glass face!
	pill := rl.Rectangle{rec.x + gu(sc, 24), rec.y + rec.height - gu(sc, 31), rec.width - gu(sc, 48), gu(sc, 23)}
	rl.DrawRectangleRounded(pill, 0.25, 4, rl.Color{9, 12, 10, 245})
	rl.DrawRectangleRoundedLinesEx(pill, 0.25, 4, 1.0, COL_BRASS_DARK)
	draw_text_cmid(a.font_mono, val_readout, pill.x + 0.5 * pill.width, pill.y + 0.52 * pill.height, gf(sc, 14.0), COL_AMBER_BRIGHT, 0.4)
}

// Formats calibrated power_dbm as classic IARU S-unit string (S0=-127dBm .. S9=-73dBm .. S9+40dB=-33dBm).
format_s_unit_short :: proc(pwr_dbm: f64) -> string {
	if pwr_dbm >= -73.0 {
		over := math.round(pwr_dbm + 73.0)
		if over < 1.0 { return "S9" }
		return fmt.tprintf("S9+%.0f", over)
	}
	s_val := math.clamp(math.floor((pwr_dbm + 127.0) / 6.0 + 0.5), 0.0, 9.0)
	return fmt.tprintf("S%.0f", s_val)
}

// Dual-Scale Square Rounded-Corner British S-Meter:
//   - Upper Arc: Full S0, S1, S2, S3, S4, S5, S6, S7, S8, S9 (black, 6 dB/unit, S9=-73 dBm)
//                and 0 .. +40 dB over S9 (+10, +20, +30, +40 dB in red)
//   - Lower Arc: Full calibrated -dBm scale (-130 dBm .. -30 dBm, exact 1:1 physical alignment!)
draw_dual_scale_s_meter :: proc(
	a           : ^GUI_Assets,
	sc          : GUI_Scale,
	x, y, w, h  : f32,
	norm_val    : f32,  // 0.0 (-130 dBm) .. 1.0 (-30 dBm) needle position
	val_readout : cstring,
	has_pin     : bool = false,
	pin_norm    : f32  = 0.0, // Optional red Squelch threshold marker pin (-130..-30 dBm)
) {
	rec := grect(sc, x, y, w, h)
	// Cast Bakelite square housing with rounded corners
	rl.DrawRectangleRounded(
		rl.Rectangle{rec.x + gu(sc, 3), rec.y + gu(sc, 4), rec.width, rec.height},
		0.18, 12, rl.Color{0, 0, 0, 185},
	)
	rl.DrawRectangleRounded(rec, 0.18, 12, COL_BAKELITE_DARK)
	rl.DrawRectangleRoundedLinesEx(rec, 0.18, 12, gu(sc, 2.5), COL_BRASS_MID)

	// Corner mounting screws
	draw_brass_screw(sc, x + 16, y + 16, 5.2, 0.6)
	draw_brass_screw(sc, x + w - 16, y + 16, 5.2, -0.4)
	draw_brass_screw(sc, x + 16, y + h - 16, 5.2, -0.8)
	draw_brass_screw(sc, x + w - 16, y + h - 16, 5.2, 0.3)

	// Warm backlit aged-parchment square window with rounded corners
	pad := gu(sc, 14)
	bot_strip := gu(sc, 36)
	face := rl.Rectangle{rec.x + pad, rec.y + pad, rec.width - 2 * pad, rec.height - pad - bot_strip}
	rl.DrawRectangleRounded(face, 0.13, 10, COL_METER_FACE)
	rl.DrawRectangleGradientV(
		i32(face.x + 2), i32(face.y + 2), i32(face.width - 4), i32(face.height * 0.45),
		rl.Color{255, 224, 145, 90}, rl.Color{255, 224, 145, 0},
	)
	rl.DrawRectangleGradientV(
		i32(face.x + 2), i32(face.y + face.height * 0.55), i32(face.width - 4), i32(face.height * 0.43),
		rl.Color{140, 118, 72, 0}, rl.Color{96, 80, 46, 95},
	)

	// Engraved title at top of glass card
	draw_text_c(a.font_serif, "S-UNITS / +dB  &  dBm", face.x + 0.5 * face.width, face.y + face.height * 0.045, gf(sc, 14.5), COL_METER_INK, 0.7)

	// Shared pivot & dual concentric arcs spanning -130 dBm (0.0) .. -30 dBm (1.0)
	piv := rl.Vector2{face.x + 0.5 * face.width, face.y + face.height * 0.99}
	arc_r_top := min(face.width * 0.54, face.height * 0.65)
	arc_r_bot := arc_r_top * 0.67
	ang_min  :: f32(-136.0)
	ang_max  :: f32(-44.0)
	ang_span :: ang_max - ang_min

	dbm_to_ang :: #force_inline proc(dbm: f32) -> f32 {
		t := math.clamp((dbm + 130.0) / 100.0, 0.0, 1.0)
		return ang_min + t * ang_span
	}

	// ---- UPPER SCALE: S0..S9 (Black, -127..-73 dBm) & 0..+40 dB (Red, -73..-33 dBm) ----
	ang_s0  := dbm_to_ang(-127.0)
	ang_s9  := dbm_to_ang(-73.0)
	ang_p40 := dbm_to_ang(-33.0)
	rl.DrawRing(piv, arc_r_top - gu(sc, 2.8), arc_r_top, ang_s0, ang_s9, 28, COL_METER_INK)
	rl.DrawRing(piv, arc_r_top - gu(sc, 4.5), arc_r_top + gu(sc, 1.2), ang_s9, ang_p40, 20, COL_METER_RED)

	// Every S-unit S0, S1, S2, S3, S4, S5, S6, S7, S8, S9 (with clean alternating radial tiers so all 10 are crystal clear!)
	s_labels := [10]cstring{"S0", "S1", "S2", "S3", "S4", "S5", "S6", "S7", "S8", "S9"}
	for s in 0 ..< 10 {
		dbm := f32(-127.0 + f32(s) * 6.0)
		ang_deg := dbm_to_ang(dbm)
		ang := ang_deg * math.RAD_PER_DEG
		ca := math.cos(ang)
		sa := math.sin(ang)
		is_odd := (s & 1) == 1
		t_in  := arc_r_top - gu(sc, 8.5)
		t_out := arc_r_top + gu(sc, 11.0 if is_odd else 4.0)
		rl.DrawLineEx(
			rl.Vector2{piv.x + ca * t_in,  piv.y + sa * t_in},
			rl.Vector2{piv.x + ca * t_out, piv.y + sa * t_out},
			gu(sc, 2.0 if (s == 0 || s == 9) else 1.5),
			COL_METER_INK,
		)
		lr := arc_r_top + gu(sc, 23.5 if is_odd else 12.5)
		draw_text_cmid(a.font_sans, s_labels[s], piv.x + ca * lr, piv.y + sa * lr, gf(sc, 11.0), COL_METER_INK, 0.2)
	}

	// Plus 0 to +40 dB over S9 in British Admiralty Red (0 at S9, +10, +20, +30, +40 dB)
	// Draw intermediate +5, +15, +25, +35 minor ticks too!
	for d := 0; d <= 40; d += 5 {
		dbm := f32(-73.0 + f32(d))
		ang := dbm_to_ang(dbm) * math.RAD_PER_DEG
		ca := math.cos(ang)
		sa := math.sin(ang)
		is_maj := (d % 10) == 0
		t_in  := arc_r_top - gu(sc, 9.0 if is_maj else 5.5)
		t_out := arc_r_top + gu(sc, 5.5 if is_maj else 2.0)
		rl.DrawLineEx(
			rl.Vector2{piv.x + ca * t_in,  piv.y + sa * t_in},
			rl.Vector2{piv.x + ca * t_out, piv.y + sa * t_out},
			gu(sc, 2.0 if is_maj else 1.2),
			COL_METER_RED,
		)
		if is_maj {
			if d == 0 {
				// Mark "0" right beneath S9 on the inner side of the upper arc!
				lr := arc_r_top - gu(sc, 16.0)
				draw_text_cmid(a.font_sans, "0", piv.x + ca * lr, piv.y + sa * lr, gf(sc, 10.5), COL_METER_RED, 0.2)
			} else {
				lbl := fmt.ctprintf("+%d", d)
				lr := arc_r_top + gu(sc, 15.5)
				draw_text_cmid(a.font_sans, lbl, piv.x + ca * lr, piv.y + sa * lr, gf(sc, 11.5), COL_METER_RED, 0.2)
			}
		}
	}
	// Small "+dB" annotation near right end of red scale
	ang_db_tag := dbm_to_ang(-38.0) * math.RAD_PER_DEG
	draw_text_cmid(a.font_sans, "+dB", piv.x + math.cos(ang_db_tag) * (arc_r_top - gu(sc, 17.5)), piv.y + math.sin(ang_db_tag) * (arc_r_top - gu(sc, 17.5)), gf(sc, 10.0), COL_METER_RED, 0.2)

	// ---- LOWER SCALE: FULL CALIBRATED -dBm ARC (-130 .. -30 dBm) ----
	rl.DrawRing(piv, arc_r_bot - gu(sc, 2.2), arc_r_bot, ang_min, ang_max, 28, rl.Color{42, 36, 26, 235})
	// Subtle red S9 reference alignment mark at -73 dBm on the lower -dBm arc (directly beneath S9 / 0 dB!)
	{
		ang_ref := dbm_to_ang(-73.0) * math.RAD_PER_DEG
		rl.DrawLineEx(
			rl.Vector2{piv.x + math.cos(ang_ref) * (arc_r_bot - gu(sc, 3.0)), piv.y + math.sin(ang_ref) * (arc_r_bot - gu(sc, 3.0))},
			rl.Vector2{piv.x + math.cos(ang_ref) * (arc_r_bot + gu(sc, 7.5)), piv.y + math.sin(ang_ref) * (arc_r_bot + gu(sc, 7.5))},
			gu(sc, 1.8),
			COL_METER_RED,
		)
	}
	for d := -130; d <= -30; d += 5 {
		ang := dbm_to_ang(f32(d)) * math.RAD_PER_DEG
		ca := math.cos(ang)
		sa := math.sin(ang)
		is_10 := ((-d) % 10) == 0
		is_20 := ((-d) % 20) == 10 // -130, -110, -90, -70, -50, -30
		t_in  := arc_r_bot - gu(sc, 7.5 if is_10 else 4.5)
		t_out := arc_r_bot + gu(sc, 3.0 if is_10 else 1.0)
		tc := COL_METER_RED if d > -73 else COL_METER_INK
		rl.DrawLineEx(
			rl.Vector2{piv.x + ca * t_in,  piv.y + sa * t_in},
			rl.Vector2{piv.x + ca * t_out, piv.y + sa * t_out},
			gu(sc, 1.8 if is_10 else 1.1),
			tc,
		)
		if is_20 {
			lbl := fmt.ctprintf("%d", d)
			lr := arc_r_bot - gu(sc, 16.5)
			draw_text_cmid(a.font_mono, lbl, piv.x + ca * lr, piv.y + sa * lr, gf(sc, 10.2), tc, 0.1)
		}
	}
	draw_text_c(a.font_mono, "-dBm", face.x + 0.5 * face.width, face.y + face.height * 0.72, gf(sc, 12.5), rl.Color{66, 56, 38, 255}, 0.6)

	// Optional red Squelch threshold marker pin spanning both scales!
	if has_pin {
		pa := (ang_min + math.clamp(pin_norm, 0.0, 1.0) * ang_span) * math.RAD_PER_DEG
		p0 := rl.Vector2{piv.x + math.cos(pa) * (arc_r_bot - gu(sc, 6)), piv.y + math.sin(pa) * (arc_r_bot - gu(sc, 6))}
		p1 := rl.Vector2{piv.x + math.cos(pa) * (arc_r_top + gu(sc, 6)), piv.y + math.sin(pa) * (arc_r_top + gu(sc, 6))}
		rl.DrawLineEx(p0, p1, gu(sc, 2.2), rl.Color{210, 36, 28, 210})
	}

	// Live spring-damped blued-steel needle sweeping across BOTH scales!
	rl.BeginScissorMode(i32(face.x), i32(face.y), i32(face.width), i32(face.height))
	na := (ang_min + math.clamp(norm_val, 0.0, 1.0) * ang_span) * math.RAD_PER_DEG
	tip := rl.Vector2{piv.x + math.cos(na) * (arc_r_top + gu(sc, 4)), piv.y + math.sin(na) * (arc_r_top + gu(sc, 4))}
	rl.DrawLineEx(
		rl.Vector2{piv.x + gu(sc, 3), piv.y + gu(sc, 2)},
		rl.Vector2{tip.x + gu(sc, 3), tip.y + gu(sc, 3)},
		gu(sc, 2.6),
		rl.Color{0, 0, 0, 70},
	)
	rl.DrawLineEx(piv, tip, gu(sc, 2.6), rl.Color{20, 22, 28, 255})
	tip_base := rl.Vector2{piv.x + math.cos(na) * (arc_r_bot * 0.95), piv.y + math.sin(na) * (arc_r_bot * 0.95)}
	rl.DrawLineEx(tip_base, tip, gu(sc, 2.2), COL_METER_RED)

	// Bottom pivot cover cap inside glass
	cap_r := gu(sc, 22)
	rl.DrawCircleV(rl.Vector2{face.x + 0.5 * face.width, face.y + face.height + gu(sc, 4)}, cap_r, COL_BAKELITE_DARK)
	rl.DrawCircleLinesV(rl.Vector2{face.x + 0.5 * face.width, face.y + face.height + gu(sc, 4)}, cap_r, COL_BRASS_MID)

	// Diagonal curved glass reflection sheen
	rl.DrawTriangle(
		rl.Vector2{face.x, face.y},
		rl.Vector2{face.x, face.y + face.height * 0.40},
		rl.Vector2{face.x + face.width * 0.50, face.y},
		rl.Color{255, 252, 235, 32},
	)
	rl.EndScissorMode()

	rl.DrawRectangleRoundedLinesEx(face, 0.13, 10, gu(sc, 2.2), rl.Color{16, 14, 10, 240})

	// Recessed dark enamel numeric readout pill below the glass face
	pill := rl.Rectangle{rec.x + gu(sc, 20), rec.y + rec.height - gu(sc, 31), rec.width - gu(sc, 40), gu(sc, 23)}
	rl.DrawRectangleRounded(pill, 0.25, 4, rl.Color{9, 12, 10, 245})
	rl.DrawRectangleRoundedLinesEx(pill, 0.25, 4, 1.0, COL_BRASS_DARK)
	draw_text_cmid(a.font_mono, val_readout, pill.x + 0.5 * pill.width, pill.y + 0.52 * pill.height, gf(sc, 13.8), COL_AMBER_BRIGHT, 0.4)
}

// ---------------------------------------------------------------------------
// WWII British EM34 / 6U5 Cathode-Ray "Magic Eye" Tuning Indicator Tube
// ---------------------------------------------------------------------------

draw_magic_eye_tube :: proc(
	a          : ^GUI_Assets,
	sc         : GUI_Scale,
	cx, cy, rad: f32,
	strength   : f32,  // 0.0 (wide shadow) .. 1.0 (closed tight green eye!)
	locked     : bool, // Stereo pilot or peak-lock glow boost
	overload   : bool, // Overload warning rim
	caption    : cstring,
) {
	p := gpt(sc, cx, cy)
	r := gu(sc, rad)

	// Deep recessed gunmetal hood bezel
	rl.DrawCircleV(rl.Vector2{p.x + r * 0.08, p.y + r * 0.12}, r * 1.18, rl.Color{0, 0, 0, 195})
	rl.DrawCircleV(p, r * 1.15, COL_STEEL_DARK)
	rl.DrawCircleLinesV(p, r * 1.15, COL_LAMP_RED_ON if overload else COL_BRASS_MID)
	rl.DrawCircleV(p, r * 1.02, rl.Color{4, 10, 6, 255})

	// Glowing P1 emerald phosphor fluorescent target cone
	s := math.clamp(strength, 0.0, 1.0)
	glow_r := r * 0.96
	outer_g := rl.Color{44, 245, 92, 245} if locked else rl.Color{32, 205, 74, 235}
	inner_g := rl.Color{170, 255, 180, 255} if locked else rl.Color{110, 255, 134, 245}
	rl.DrawCircleGradient(p, glow_r, inner_g, outer_g)

	// Subtle phosphor spill glow onto bezel
	rl.DrawCircleGradient(p, r * 1.35, rl.Color{60, 255, 100, 48}, rl.Color{60, 255, 100, 0})

	// Twin symmetrical EM34 shadow sectors (close from 75 deg down to 3 deg as signal increases!)
	half_shadow := (1.0 - s) * 72.0 + 3.0
	// Bottom shadow wedge (centered at 90 deg)
	rl.DrawCircleSector(p, glow_r * 1.01, 90.0 - half_shadow, 90.0 + half_shadow, 20, rl.Color{5, 22, 10, 240})
	// Top dual-sensitivity EM34 shadow wedge (closes faster at lower signals!)
	s_hi := math.clamp(s * 1.65, 0.0, 1.0)
	half_top := (1.0 - s_hi) * 65.0 + 2.0
	rl.DrawCircleSector(p, glow_r * 1.01, -90.0 - half_top, -90.0 + half_top, 20, rl.Color{6, 26, 12, 230})

	// Central metallic cathode cap with faint warm orange vacuum-tube heater glow peeking around rim
	rl.DrawCircleV(p, r * 0.36, rl.Color{255, 118, 30, 110})
	rl.DrawCircleGradient(rl.Vector2{p.x - r * 0.05, p.y - r * 0.05}, r * 0.31, COL_STEEL_MID, rl.Color{14, 15, 14, 255})
	rl.DrawCircleLinesV(p, r * 0.31, rl.Color{20, 24, 20, 255})

	// Curved glass reflection arc
	rl.DrawCircleV(rl.Vector2{p.x - r * 0.34, p.y - r * 0.38}, r * 0.16, rl.Color{220, 255, 230, 75})
	rl.DrawCircleLinesV(p, r * 1.00, rl.Color{12, 28, 16, 255})

	// Engraved caption underneath
	draw_text_c(a.font_serif, "MAGIC EYE", p.x, p.y - r * 1.48, gf(sc, 14.5), COL_BRASS_SHINE, 1.0)
	draw_text_c(a.font_mono, caption, p.x, p.y + r * 1.20, gf(sc, 14.0), COL_CRT_BRIGHT if locked else COL_IVORY_DIM, 0.6)
}

// ---------------------------------------------------------------------------
// Warm Backlit Marconi / Eddystone Slide-Rule & Mechanical Drum Frequency Dial
// ---------------------------------------------------------------------------

draw_illuminated_tuning_dial :: proc(
	a             : ^GUI_Assets,
	sc            : GUI_Scale,
	x, y, w, h    : f32,
	eff_rx_hz     : f64,
	view_lo_hz    : f64,
	view_hi_hz    : f64,
	span_lo_hz    : f64,
	span_hi_hz    : f64,
	clar_hz       : f64,
	clar_step_hz  : f64,
	demod_cfg     : Demod_Mode,
	demod_act     : Demod_Mode,
	ch_desc       : cstring,
	mode_badge    : cstring,
	seek_dir      : int,
	vfo_free      : bool,
	blocked       : bool,
) -> (clicked_freq_hz: f64, did_click: bool) {
	rec := grect(sc, x, y, w, h)

	// Heavy brass-framed recessed glass dial bezel
	rl.DrawRectangleRounded(
		rl.Rectangle{rec.x + gu(sc, 3), rec.y + gu(sc, 4), rec.width, rec.height},
		0.05, 8, rl.Color{0, 0, 0, 200},
	)
	rl.DrawRectangleRounded(rec, 0.05, 8, COL_DIAL_BG_BOT)
	rl.DrawRectangleGradientV(
		i32(rec.x + 3), i32(rec.y + 3), i32(rec.width - 6), i32(rec.height - 6),
		COL_DIAL_BG_TOP, COL_DIAL_BG_BOT,
	)
	// Warm tungsten dial edge-lighting pools (strictly scissored inside glass bezel!)
	rl.BeginScissorMode(i32(rec.x), i32(rec.y), i32(rec.width), i32(rec.height))
	rl.DrawCircleGradient(rl.Vector2{rec.x + rec.width * 0.14, rec.y + rec.height * 0.25}, rec.width * 0.28, rl.Color{255, 178, 52, 38}, rl.Color{255, 178, 52, 0})
	rl.DrawCircleGradient(rl.Vector2{rec.x + rec.width * 0.86, rec.y + rec.height * 0.25}, rec.width * 0.28, rl.Color{255, 178, 52, 38}, rl.Color{255, 178, 52, 0})
	rl.EndScissorMode()
	rl.DrawRectangleRoundedLinesEx(rec, 0.05, 8, gu(sc, 3.0), COL_BRASS_MID)

	// Top half: Giant crisp frequency mechanical drum counter + status badges
	mhz_int := i64(eff_rx_hz / 1_000_000.0)
	rem_hz  := i64(math.round(eff_rx_hz)) - mhz_int * 1_000_000
	if rem_hz < 0 { rem_hz = 0 }
	khz_part := rem_hz / 1000
	hz_part  := rem_hz % 1000

	freq_str := fmt.ctprintf("%3d.%03d.%03d", mhz_int, khz_part, hz_part)
	// Recessed mechanical drum window
	drum := rl.Rectangle{rec.x + gu(sc, 22), rec.y + gu(sc, 14), gu(sc, 640), gu(sc, 96)}
	rl.DrawRectangleRounded(drum, 0.12, 8, rl.Color{10, 7, 3, 240})
	rl.DrawRectangleRoundedLinesEx(drum, 0.12, 8, gu(sc, 2.0), COL_BRASS_DARK)
	// Subtle glowing bloom behind main frequency numerals
	draw_text_l(a.font_mono, freq_str, drum.x + gu(sc, 20), drum.y + gu(sc, 12), gf(sc, 72.0), rl.Color{255, 170, 36, 70}, 2.0)
	draw_text_l(a.font_mono, freq_str, drum.x + gu(sc, 18), drum.y + gu(sc, 10), gf(sc, 72.0), COL_AMBER_BRIGHT, 2.0)
	draw_text_l(a.font_serif, "Mc/s", drum.x + gu(sc, 535), drum.y + gu(sc, 44), gf(sc, 30.0), COL_AMBER_DIM, 1.0)

	// Right of drum: Active Mode, Demodulator, Channel & Clarifier engraved glass pills
	bx := drum.x + drum.width + gu(sc, 22)
	by := rec.y + gu(sc, 16)
	demod_s := fmt.ctprintf("DEMOD: %s (%s)", demod_mode_name(demod_cfg), demod_mode_name(demod_act))
	draw_text_l(a.font_mono, demod_s, bx, by, gf(sc, 23.0), COL_CRT_BRIGHT, 1.0)

	ch_line := fmt.ctprintf("%s  |  %s", ch_desc, mode_badge)
	draw_text_l(a.font_sans, ch_line, bx, by + gu(sc, 34), gf(sc, 20.0), COL_IVORY, 0.8)

	clar_s := fmt.ctprintf("B.F.O. / CLARIFIER: %+.0f Hz (Step %.0f Hz)%s%s",
		clar_hz, clar_step_hz,
		"  [VFO FREE]" if vfo_free else "",
		"  [SEEK <<]" if seek_dir < 0 else ("  [SEEK >>]" if seek_dir > 0 else ""),
	)
	clar_col := COL_LAMP_RED_ON if seek_dir != 0 else (COL_AMBER_GLOW if math.abs(clar_hz) > 0.5 else COL_IVORY_DIM)
	draw_text_l(a.font_mono, clar_s, bx, by + gu(sc, 66), gf(sc, 18.0), clar_col, 0.6)

	// Bottom half: Interactive Marconi Glass Slide-Rule Frequency Scale!
	scale_r := rl.Rectangle{rec.x + gu(sc, 22), rec.y + gu(sc, 120), rec.width - gu(sc, 44), gu(sc, 74)}
	rl.DrawRectangleRounded(scale_r, 0.08, 6, rl.Color{16, 11, 5, 235})
	rl.DrawRectangleRoundedLinesEx(scale_r, 0.08, 6, gu(sc, 1.5), COL_BRASS_DARK)

	// Scale covers active band [span_lo_hz .. span_hi_hz]
	s_lo := min(span_lo_hz, view_lo_hz)
	s_hi := max(span_hi_hz, view_hi_hz)
	s_span := max(1000.0, s_hi - s_lo)

	// Highlight current visible CRT window inside full band span
	v0 := f32(math.clamp((view_lo_hz - s_lo) / s_span, 0.0, 1.0))
	v1 := f32(math.clamp((view_hi_hz - s_lo) / s_span, 0.0, 1.0))
	win_r := rl.Rectangle{
		scale_r.x + v0 * scale_r.width,
		scale_r.y + gu(sc, 4),
		max(gu(sc, 6), (v1 - v0) * scale_r.width),
		scale_r.height - gu(sc, 8),
	}
	rl.DrawRectangleRec(win_r, rl.Color{48, 198, 82, 34})
	rl.DrawRectangleLinesEx(win_r, gu(sc, 1.5), rl.Color{80, 235, 110, 140})

	// Horizontal brass guide rails inside slide-rule glass
	rl.DrawLineEx(
		rl.Vector2{scale_r.x + gu(sc, 8), scale_r.y + scale_r.height * 0.48},
		rl.Vector2{scale_r.x + scale_r.width - gu(sc, 8), scale_r.y + scale_r.height * 0.48},
		gu(sc, 1.5), COL_AMBER_DIM,
	)

	// Engraved graduation ticks + MHz scale numerals
	n_maj :: 10
	n_sub :: 50
	for i in 0 ..= n_sub {
		frac := f32(i) / f32(n_sub)
		tx := scale_r.x + gu(sc, 12) + frac * (scale_r.width - gu(sc, 24))
		is_maj := (i % (n_sub / n_maj)) == 0
		th := scale_r.height * (0.34 if is_maj else 0.17)
		rl.DrawLineEx(
			rl.Vector2{tx, scale_r.y + scale_r.height * 0.48 - th * 0.5},
			rl.Vector2{tx, scale_r.y + scale_r.height * 0.48 + th * 0.5},
			gu(sc, 2.0 if is_maj else 1.1),
			COL_AMBER_BRIGHT if is_maj else COL_AMBER_DIM,
		)
		if is_maj {
			f_mhz := (s_lo + f64(frac) * s_span) / 1e6
			lbl := fmt.ctprintf("%.3f", f_mhz)
			draw_text_c(a.font_mono, lbl, tx, scale_r.y + scale_r.height - gu(sc, 22), gf(sc, 14.0), COL_AMBER_GLOW, 0.4)
		}
	}

	// Moving ruby-red glass hairline tuning cursor
	tf := f32(math.clamp((eff_rx_hz - s_lo) / s_span, 0.0, 1.0))
	cx_ptr := scale_r.x + gu(sc, 12) + tf * (scale_r.width - gu(sc, 24))
	rl.DrawLineEx(
		rl.Vector2{cx_ptr, scale_r.y + gu(sc, 2)},
		rl.Vector2{cx_ptr, scale_r.y + scale_r.height - gu(sc, 2)},
		gu(sc, 3.2),
		COL_LAMP_RED_ON,
	)
	rl.DrawTriangle(
		rl.Vector2{cx_ptr, scale_r.y + gu(sc, 12)},
		rl.Vector2{cx_ptr + gu(sc, 8), scale_r.y + gu(sc, 1)},
		rl.Vector2{cx_ptr - gu(sc, 8), scale_r.y + gu(sc, 1)},
		COL_LAMP_RED_ON,
	)

	// Click or drag directly along the slide-rule dial to tune!
	mp := rl.GetMousePosition()
	if !blocked && rl.CheckCollisionPointRec(mp, scale_r) && rl.IsMouseButtonPressed(.LEFT) {
		u := math.clamp(f64((mp.x - (scale_r.x + gu(sc, 12))) / max(1.0, scale_r.width - gu(sc, 24))), 0.0, 1.0)
		return s_lo + u * s_span, true
	}
	return 0.0, false
}

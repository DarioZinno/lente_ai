-- Lente AI: app sugli occhiali Frame (firmware v25 o successivi).
-- Conta i tap (un puntino sulla lente per ogni tap), scatta aspettando esposizione giusta
-- e testa ferma, disegna le pagine mandate dal telefono.
-- Memoria: gli occhiali hanno circa 100 KB per tutto, quindi codice corto, messaggi e
-- pagine liberati appena usati e raccolta della memoria frequente.

if frame.HARDWARE_VERSION == nil then frame.HARDWARE_VERSION = 'Frame' end
-- raccolta della memoria piu frequente (di base aspetta che la memoria raddoppi)
pcall(collectgarbage, 'incremental', 110, 200)

local phone_display_on = true -- come vuole il display il telefono
local overlay = nil -- nostro segnale sulla lente: 'taps', 'capture' o 'error'
local overlay_until = 0

function show_error(msg)
	pcall(function()
		local text = 'ERR ' .. tostring(msg)
		frame.display.text(' ', 1, 1)
		local y = 1
		for i = 1, #text, 24 do
			frame.display.text(string.sub(text, i, i + 23), 1, y)
			y = y + 50
			if y > 360 then break end
		end
		frame.display.show()
		if not phone_display_on then
			frame.display.power_save(false)
			overlay = 'error'
			overlay_until = frame.time.utc() + 10
		end
	end)
	print(msg)
end

local function load_lib(name)
	local ok, lib = pcall(require, name)
	if not ok then
		show_error(name .. ': ' .. tostring(lib))
		error(lib)
	end
	return lib
end

local data = load_lib('data.min')
local battery = load_lib('battery.min')
local camera = load_lib('camera.min')
local code = load_lib('code.min')
local isb_lib = load_lib('image_sprite_block.min')

-- telefono -> occhiali
local TEXT_MSG = 0x0a
local CAPTURE_MSG = 0x0d
local AUTO_EXP_MSG = 0x0e
local TAP_SUBS_MSG = 0x10
local CLEAR_MSG = 0x12
local BRIGHTNESS_MSG = 0x13
local DISPLAY_POWER_MSG = 0x14
local POSITION_MSG = 0x15
local PAGE_MSG = 0x20
-- occhiali -> telefono
local TAP_MSG = 0x09
local AE_INFO_MSG = 0x1E

local pos_x, pos_y = 0, 1 -- posizione della pagina (x = 0: centrata)

local parsers = {}
parsers[TEXT_MSG] = function(raw) return {} end -- l'SDK lo usa solo per pulire il display
parsers[CAPTURE_MSG] = camera.parse_capture_settings
parsers[AUTO_EXP_MSG] = camera.parse_auto_exp_settings
parsers[TAP_SUBS_MSG] = code.parse_code
parsers[CLEAR_MSG] = code.parse_code
parsers[BRIGHTNESS_MSG] = code.parse_code
parsers[DISPLAY_POWER_MSG] = code.parse_code
parsers[POSITION_MSG] = function(raw)
	return { x = string.byte(raw, 1) << 8 | string.byte(raw, 2), y = string.byte(raw, 3) << 8 | string.byte(raw, 4) }
end
parsers[PAGE_MSG] = isb_lib.parse_image_sprite_block

------------------------------------------------------------------------------- tap
-- handle_tap gira in un "hook" del firmware: deve solo annotare il tap. Il ciclo
-- principale raggruppa i tap in un gesto e lo manda al telefono come [0x09, n].
local tap_window = 0.45 -- pausa che chiude il gesto (la manda il telefono)
local tap_raw_last, tap_last = 0, 0
local tap_total, tap_done, tap_drawn = 0, 0, 0
local tap_queue = {}

function handle_tap()
	local now = frame.time.utc()
	local gap = now - tap_raw_last
	tap_raw_last = now
	if gap < 0.06 then return end -- rimbalzo dello stesso colpo
	tap_last = now
	tap_total = tap_total + 1
end

--------------------------------------------------------------------------- display
local function clear_display()
	frame.display.text(' ', 1, 1)
	frame.display.show()
end

local function set_display_power(on)
	pcall(frame.display.power_save, not on)
end

-- quadratini 16x16 (uno per tap) e barra 64x6 (scatto in corso), in alto al centro
local DOT = string.rep('\xFF', 32)
local BAR = string.rep('\xFF', 48)

local function show_overlay(kind, draw, until_t)
	local rc, err = pcall(function()
		draw()
		frame.display.show()
		if not phone_display_on then frame.display.power_save(false) end
	end)
	if rc == false then print(err) return end
	overlay = kind
	overlay_until = until_t
end

local function end_overlay()
	overlay = nil
	pcall(function()
		clear_display()
		if not phone_display_on then frame.display.power_save(true) end
	end)
end

local function poll_taps()
	local total = tap_total
	if total == tap_done then return end
	if total ~= tap_drawn then
		tap_drawn = total
		-- puntini solo col display spento: se il telefono mostra qualcosa la risposta al
		-- gesto si vede subito
		if not phone_display_on and overlay ~= 'capture' then
			local n = math.min(total - tap_done, 3)
			show_overlay('taps', function()
				local x = (640 - (n * 28 - 12)) // 2 + 1
				for i = 0, n - 1 do frame.display.bitmap(x + i * 28, 8, 16, 2, 0, DOT) end
			end, tap_last + tap_window + 0.35)
		end
	end
	local now = frame.time.utc()
	if now - tap_last >= tap_window then
		tap_queue[#tap_queue + 1] = { n = math.min(total - tap_done, 3), t = now }
		tap_done = total
	end
end

local function flush_taps()
	while tap_queue[1] ~= nil do
		local g = tap_queue[1]
		if pcall(frame.bluetooth.send, string.char(TAP_MSG, g.n)) then
			table.remove(tap_queue, 1)
		elseif frame.time.utc() - g.t > 3 then
			table.remove(tap_queue, 1) -- telefono irraggiungibile: il gesto si perde
		else
			return -- Bluetooth occupato: si riprova al prossimo giro
		end
	end
end

---------------------------------------------------------------------------- foto
local last_pan = nil
local last_capture_end = 0 -- per riconoscere gli scatti dello stesso gesto
local ae_gain_limit, ae_shutter_limit = 16, 16383
local ae_last = nil

local function run_ae()
	local ok, r = pcall(camera.run_auto_exposure)
	if ok and type(r) == 'table' then ae_last = r end
	return ok, r
end

-- tempo, guadagno, errore e luce misurata dell'esposizione, per la riga nell'app
local function send_ae_info()
	local r = ae_last
	if type(r) ~= 'table' then return end
	local b = type(r.brightness) == 'table' and r.brightness.center_weighted_average or -1
	pcall(frame.bluetooth.send, string.char(AE_INFO_MSG) .. string.format('%d %d %d %d %.2f %.3f',
		math.floor((r.shutter or 0) + 0.5), ae_shutter_limit, math.floor((r.analog_gain or 0) + 0.5),
		ae_gain_limit, r.error or 0, b or -1))
end

local function ae_settled(r)
	if type(r) ~= 'table' or type(r.error) ~= 'number' then return true end
	if math.abs(r.error - 1) < 0.08 then return true end
	-- non puo fare di meglio: guadagno al massimo (poca luce) o tempo al minimo
	if r.error > 1 and (r.analog_gain or 0) >= ae_gain_limit - 0.5 then return true end
	if r.error < 1 and (r.shutter or 99) <= 4.5 then return true end
	return false
end

local function accel()
	local ok, v = pcall(frame.imu.raw)
	if ok and type(v) == 'table' and type(v.accelerometer) == 'table' and type(v.accelerometer.x) == 'number' then
		return v.accelerometer
	end
	return nil
end

-- Prima del primo scatto di un gesto: esposizione assestata e testa ferma
-- (accelerometro filtrato fermo entro 0,01 g per 0,25 s). Al massimo 1,5 s.
local function settle_before_capture()
	local start = frame.time.utc()
	local exposed = not camera.is_auto_exp
	local last_ae, use_imu, limit = 0, true, nil
	local sx, sy, sz, rx, ry, rz
	local ref_t = start
	while true do
		local now = frame.time.utc()
		if now - start >= 1.5 then return end
		if camera.is_auto_exp and now - last_ae >= 0.1 then
			last_ae = now
			local ok, r = run_ae()
			exposed = (not ok) or ae_settled(r)
		end
		if use_imu then
			local a = accel()
			if a == nil then
				use_imu = false
			elseif limit == nil then
				-- la gravita da la scala, qualunque sia la risoluzione dell'accelerometro
				local g = math.sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
				if g < 10 then use_imu = false else
					limit = g * 0.01
					sx, sy, sz = a.x, a.y, a.z
					rx, ry, rz, ref_t = sx, sy, sz, now
				end
			else
				sx, sy, sz = sx + 0.5 * (a.x - sx), sy + 0.5 * (a.y - sy), sz + 0.5 * (a.z - sz)
				if math.abs(sx - rx) > limit or math.abs(sy - ry) > limit or math.abs(sz - rz) > limit then
					rx, ry, rz, ref_t = sx, sy, sz, now
				end
			end
		end
		if exposed and ((not use_imu) or now - ref_t >= 0.25) then return end
		frame.sleep(0.02)
	end
end

local function send_photo_data(d)
	local try_until = frame.time.utc() + 2
	while frame.time.utc() < try_until do
		if pcall(frame.bluetooth.send, d) then return end
	end
	error('invio foto fallito')
end

local function wait_image_ready(seconds)
	local until_t = frame.time.utc() + seconds
	while not frame.camera.image_ready() do
		if frame.time.utc() > until_t then return false end
		frame.sleep(0.005)
	end
	return true
end

-- scatta e invia la foto (JPEG completo, a pezzi 0x07 ... 0x08)
local function capture_and_send(args)
	frame.camera.capture { resolution = args.resolution, quality = args.quality, pan = args.pan }
	if not wait_image_ready(5) then error('foto non pronta dopo 5 s') end
	local size = math.min(frame.bluetooth.max_length() - 1, 240)
	while true do
		local d = frame.camera.read(size)
		if d == nil then
			send_photo_data(string.char(0x08))
			break
		elseif d ~= '' then
			send_photo_data(string.char(0x07) .. d)
		end
	end
end

------------------------------------------------------------------------ messaggi
local handlers = {}

handlers[TEXT_MSG] = function() clear_display() end

handlers[CAPTURE_MSG] = function(p)
	-- primo scatto di un gesto (quelli dopo arrivano uno dietro l'altro): barra sulla
	-- lente, poi esposizione e testa ferma
	local first = frame.time.utc() - last_capture_end > 1.0
	if first or overlay ~= 'capture' then
		show_overlay('capture', function() frame.display.bitmap(289, 13, 64, 2, 0, BAR) end, frame.time.utc() + 30)
	end
	local rc, err = pcall(function()
		if frame.camera.image_ready == nil then error('aggiorna il firmware degli occhiali') end
		if first then settle_before_capture() end
		-- cambiando zona il primo fotogramma puo avere ancora la finestra vecchia:
		-- uno scatto a vuoto, non inviato
		if p.pan ~= last_pan then
			frame.camera.capture { resolution = p.resolution, quality = p.quality, pan = p.pan }
			wait_image_ready(3)
			last_pan = p.pan
		end
		if first then send_ae_info() end
		capture_and_send(p)
	end)
	last_capture_end = frame.time.utc()
	-- la barra resta finche il telefono mostra "FOTO n"; se non arriva niente sparisce
	if overlay == 'capture' then overlay_until = last_capture_end + 6 end
	if rc == false then
		last_pan = nil
		show_error('foto: ' .. tostring(err))
	end
end

handlers[AUTO_EXP_MSG] = function(p)
	if type(p.analog_gain_limit) == 'number' and p.analog_gain_limit >= 1 then ae_gain_limit = p.analog_gain_limit end
	if type(p.shutter_limit) == 'number' and p.shutter_limit >= 4 then ae_shutter_limit = p.shutter_limit end
	pcall(camera.set_auto_exp_settings, p)
end

-- 0 = niente tap; 1 = finestra predefinita; 2..255 = finestra in centesimi di secondo
handlers[TAP_SUBS_MSG] = function(p)
	local v = p.value or 0
	if v == 0 then
		frame.imu.tap_callback(nil)
	else
		if v >= 2 then tap_window = math.max(0.2, math.min(1.0, v / 100)) end
		tap_done, tap_drawn = tap_total, tap_total
		frame.imu.tap_callback(handle_tap)
	end
end

handlers[CLEAR_MSG] = function()
	overlay = nil
	clear_display()
	if not phone_display_on then set_display_power(false) end
end

handlers[BRIGHTNESS_MSG] = function(p)
	pcall(frame.display.set_brightness, p.value - 2) -- 0..4 -> -2..2
end

handlers[DISPLAY_POWER_MSG] = function(p)
	-- il telefono riprende il display: i nostri segnali finiscono qui
	phone_display_on = p.value == 1
	overlay = nil
	set_display_power(phone_display_on)
end

handlers[POSITION_MSG] = function(p)
	pos_x = p.x
	pos_y = math.max(p.y, 1)
end

-- disegna la pagina quando sono arrivate tutte le strisce, poi la libera dalla memoria
handlers[PAGE_MSG] = function(isb)
	if isb == nil or isb.current_sprite_index == 0 then return end
	if isb.active_sprites < isb.total_sprites then return end
	local width = math.min(isb.width, 640)
	local x = pos_x
	if x == 0 then x = (640 - width) // 2 + 1 end
	for i = 1, isb.active_sprites do
		local spr = isb.sprites[i]
		if spr ~= nil then
			if i == 1 then isb_lib.set_palette(spr.num_colors, spr.palette_data) end
			frame.display.bitmap(x, pos_y + isb.sprite_line_height * (i - 1), spr.width, 1 << spr.bpp, 0, spr.pixel_data)
		end
		isb.sprites[i] = nil
	end
	frame.display.show()
end

---------------------------------------------------------------------------- ciclo
local state = {}
local last_batt, last_ae_t = 0, 0

local function step()
	local items = data.process_raw_items()
	for i = 1, #items do
		local flag, raw = items[i][1], items[i][2]
		-- il messaggio grezzo non serve piu: cosi la memoria si puo liberare subito
		items[i] = nil
		local parser = parsers[flag]
		if parser ~= nil then
			local parsed
			if flag == PAGE_MSG then
				parsed = parser(raw, state[flag])
				state[flag] = parsed
			else
				parsed = parser(raw)
			end
			raw = nil
			if handlers[flag] ~= nil then handlers[flag](parsed) end
		end
	end
	items = nil

	poll_taps()
	flush_taps()
	if overlay ~= nil and frame.time.utc() >= overlay_until then end_overlay() end

	last_batt = battery.send_batt_if_elapsed(last_batt, 120)
	-- esposizione automatica 10 volte al secondo (come l'esempio ufficiale), ferma
	-- durante gli scatti di un gesto: stessa esposizione per tutte le foto
	local now = frame.time.utc()
	if camera.is_auto_exp and now - last_capture_end >= 1.0 and now - last_ae_t > 0.1 then
		run_ae()
		last_ae_t = now
	end
	frame.sleep(0.02)
end

clear_display()
print('Lente AI avviata')
while true do
	local rc, err = pcall(step)
	if rc == false then
		if string.find(tostring(err), 'break signal', 1, true) then
			pcall(clear_display)
		else
			show_error(err)
		end
		pcall(frame.sleep, 0.04)
		break
	end
end

-- Lente AI: app che gira sugli occhiali Frame.
-- Conta i tap (un puntino sulla lente per ogni tap sentito) e manda al telefono il gesto
-- completo; scatta aspettando esposizione giusta e testa ferma, e invia le foto; mostra le
-- immagini (pagine di testo disegnate dal telefono); regola luminosità, posizione e
-- accensione del display.
-- Basata sugli esempi ufficiali vision_api e sprite_viewer del Brilliant SDK.

-- Firmware vecchi (prima di v25.008) non hanno frame.HARDWARE_VERSION:
-- senza questa riga lo script e le librerie dell'SDK credono di girare su Halo
-- e si bloccano all'avvio (sul display resta "Loading...").
-- Attenzione: frame.HARDWARE_VERSION impostato da noi resta in memoria finche gli
-- occhiali non si riavviano, quindi il firmware vecchio si riconosce dalla versione
-- (es. v24.310.0800) e dalle funzioni della fotocamera, non da quel campo.
local fw_year, fw_day = tostring(frame.FIRMWARE_VERSION or ''):match('(%d+)%.(%d+)')
OLD_FIRMWARE = frame.HARDWARE_VERSION == nil
	or (fw_year ~= nil and tonumber(fw_year) * 1000 + tonumber(fw_day) < 25008)
	or frame.camera.image_ready == nil
if frame.HARDWARE_VERSION == nil then frame.HARDWARE_VERSION = 'Frame' end
-- luminosita obiettivo dell'esposizione automatica sui firmware vecchi (Noa usava -0.5;
-- piu basso = foto piu scura, utile per fogli bianchi)
OLD_EXPOSURE = -0.5

-- Stato del display. Il telefono decide se e acceso (phone_display_on) e cosa mostra
-- (last_page). Noi a volte mostriamo per poco un nostro segnale (overlay): i puntini dei
-- tap o la barra dello scatto; se il display era spento lo accendiamo solo per quel tempo.
local phone_display_on = true
local overlay = nil -- nil, 'taps', 'capture' o 'error'
local overlay_until = 0
local last_page = nil

-- Mostra un errore direttamente sulla lente, cosi si vede senza un Mac.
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
			-- display spento: lo accendiamo per 10 secondi, il tempo di leggere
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
local plain_text = load_lib('plain_text.min')
local image_sprite_block = load_lib('image_sprite_block.min')

-- Messaggi telefono -> occhiali (i primi sono gli stessi di BrilliantVisionAppState)
TEXT_MSG = 0x0a
CAPTURE_SETTINGS_MSG = 0x0d
AUTO_EXP_SETTINGS_MSG = 0x0e
MANUAL_EXP_SETTINGS_MSG = 0x0f
TAP_SUBS_MSG = 0x10
CLICK_SUBS_MSG = 0x11
-- messaggi specifici di Lente AI
CLEAR_MSG = 0x12
BRIGHTNESS_MSG = 0x13
DISPLAY_POWER_MSG = 0x14
POSITION_MSG = 0x15
IMAGE_SPRITE_BLOCK_MSG = 0x20

-- Messaggi occhiali -> telefono
TAP_MSG = 0x09
CLICK_MSG = 0x0B
AE_INFO_MSG = 0x1E -- esposizione usata per la foto (per la diagnosi nell'app)

local is_frame = string.sub(frame.HARDWARE_VERSION, 1, 5) == 'Frame'

-- posizione della pagina sul display (x = 0 significa centrata)
local pos_x = 0
local pos_y = 1

-- posizione: 4 byte, x e y come Uint16
function parse_position(raw)
	local p = {}
	p.x = string.byte(raw, 1) << 8 | string.byte(raw, 2)
	p.y = string.byte(raw, 3) << 8 | string.byte(raw, 4)
	return p
end

local parsers = {}
parsers[TEXT_MSG] = plain_text.parse_plain_text
parsers[CAPTURE_SETTINGS_MSG] = camera.parse_capture_settings
parsers[AUTO_EXP_SETTINGS_MSG] = camera.parse_auto_exp_settings
parsers[MANUAL_EXP_SETTINGS_MSG] = camera.parse_manual_exp_settings
parsers[TAP_SUBS_MSG] = code.parse_code
parsers[CLICK_SUBS_MSG] = code.parse_code
parsers[CLEAR_MSG] = code.parse_code
parsers[BRIGHTNESS_MSG] = code.parse_code
parsers[DISPLAY_POWER_MSG] = code.parse_code
parsers[POSITION_MSG] = parse_position
parsers[IMAGE_SPRITE_BLOCK_MSG] = image_sprite_block.parse_image_sprite_block

-- messaggi che si accumulano su piu pacchetti (le pagine): serve lo stato precedente
local state = {}

------------------------------------------------------------------------------- tap
-- Il tap lo sente l'accelerometro (colpi laterali sulla stanghetta). Il firmware chiama
-- handle_tap dentro un "hook" che deve durare pochissimo: qui si annota solo il tap.
-- Il ciclo principale raggruppa i tap in un gesto, mostra un puntino per ogni tap e
-- manda al telefono il gesto completo [0x09, n] (n = 1, 2 o 3). Contarli qui, e non sul
-- telefono, evita che i ritardi del Bluetooth spezzino un doppio tap in due tap singoli.
local TAP_DEBOUNCE = 0.06 -- colpi piu vicini di cosi sono rimbalzi dello stesso tap
local tap_window = 0.45 -- pausa che chiude il gesto (il telefono la puo cambiare)
local tap_raw_last = 0 -- ultimo colpo sentito (anche rimbalzi)
local tap_last = 0 -- ultimo tap contato
local tap_total = 0 -- tap contati dall'avvio (lo scrive solo handle_tap)
local tap_done = 0 -- tap gia raggruppati in gesti
local tap_drawn = 0 -- tap gia mostrati con i puntini
local tap_queue = {} -- gesti da inviare (se il Bluetooth e occupato si riprova)

function handle_tap()
	local now = frame.time.utc()
	local gap = now - tap_raw_last
	tap_raw_last = now
	if gap < TAP_DEBOUNCE then return end
	tap_last = now
	tap_total = tap_total + 1
end

-- Halo: single (1), double (2), long (3)
function handle_click(type)
	local rc, err = pcall(frame.bluetooth.send, string.char(CLICK_MSG) .. string.char(type))
	if rc == false then print(err) end
end

--------------------------------------------------------------------------- display
function clear_display()
	if is_frame then
		frame.display.text(' ', 1, 1)
		frame.display.show()
	else
		frame.display.clear()
	end
end

function set_display_power(on)
	local rc, err = pcall(frame.display.power_save, not on)
	if rc == false then print(err) end
end

-- valore 0..4 dal telefono -> livello -2..2 di Frame
function set_brightness(value)
	local rc, err
	if is_frame then
		rc, err = pcall(frame.display.set_brightness, value - 2)
	else
		rc, err = pcall(frame.display.brightness, (value + 1) * 20)
	end
	if rc == false then print(err) end
end

function print_text(parsed)
	local i = 0
	for line in parsed.string:gmatch('([^\n]*)\n?') do
		if line ~= '' then
			if is_frame then
				frame.display.text(line, 1, i * 60 + 1)
			else
				frame.display.text(line, 1, i * 20 + 1, 0xFFFFFF)
			end
			i = i + 1
		end
	end
	if is_frame then frame.display.show() end
end

-- disegna una pagina completa ricevuta dal telefono (strisce di 1 bit per pixel)
local function draw_page(isb)
	local width = math.min(isb.width, 640)
	local x_offset = pos_x
	if x_offset == 0 then x_offset = (640 - width) // 2 + 1 end
	for index = 1, isb.active_sprites do
		local spr = isb.sprites[index]
		if spr ~= nil then
			if index == 1 then
				-- la palette porta il colore del testo scelto nell'app
				image_sprite_block.set_palette(spr.num_colors, spr.palette_data)
			end
			local y = pos_y + isb.sprite_line_height * (index - 1)
			frame.display.bitmap(x_offset, y, spr.width, 1 << spr.bpp, 0, spr.pixel_data)
		end
	end
	frame.display.show()
end

-- segnali nostri: quadratini 16x16 (uno per tap) e barra 64x6 (scatto in corso),
-- in alto al centro, nel colore del testo
local DOT = string.rep('\xFF', 2 * 16)
local BAR = string.rep('\xFF', 8 * 6)

local function draw_dots(n)
	local size, gap = 16, 12
	local x = (640 - (n * size + (n - 1) * gap)) // 2 + 1
	for i = 0, n - 1 do
		frame.display.bitmap(x + i * (size + gap), 8, size, 2, 0, DOT)
	end
end

local function draw_capture_bar()
	frame.display.bitmap((640 - 64) // 2 + 1, 13, 64, 2, 0, BAR)
end

local function show_overlay(kind, draw, until_t)
	if not is_frame then return end
	local rc, err = pcall(function()
		draw()
		frame.display.show()
		if not phone_display_on then frame.display.power_save(false) end
	end)
	if rc == false then
		print(err)
		return
	end
	overlay = kind
	overlay_until = until_t
end

-- fine del segnale: torna quello che aveva deciso il telefono
local function end_overlay()
	overlay = nil
	local rc, err = pcall(function()
		if phone_display_on and last_page ~= nil then
			draw_page(last_page)
		else
			frame.display.text(' ', 1, 1)
			frame.display.show()
			if not phone_display_on then frame.display.power_save(true) end
		end
	end)
	if rc == false then print(err) end
end

-- un puntino per ogni tap del gesto in corso. Solo col display spento: se il telefono
-- sta mostrando qualcosa la risposta al gesto (pagina successiva, etichetta) si vede subito
local function show_tap_dots(n)
	if phone_display_on or overlay == 'capture' then return end
	show_overlay('taps', function() draw_dots(math.min(n, 3)) end, tap_last + tap_window + 0.35)
end

local function poll_taps()
	local total = tap_total
	if total == tap_done then return end
	if total ~= tap_drawn then
		tap_drawn = total
		show_tap_dots(total - tap_done)
	end
	local now = frame.time.utc()
	if now - tap_last >= tap_window then
		local n = math.min(total - tap_done, 3)
		tap_done = total
		tap_queue[#tap_queue + 1] = { n = n, t = now }
	end
end

local function flush_taps()
	while tap_queue[1] ~= nil do
		local g = tap_queue[1]
		if pcall(frame.bluetooth.send, string.char(TAP_MSG, g.n)) then
			table.remove(tap_queue, 1)
		elseif frame.time.utc() - g.t > 3 then
			table.remove(tap_queue, 1) -- telefono irraggiungibile da 3 s: il gesto si perde
		else
			return -- Bluetooth occupato: si riprova al prossimo giro
		end
	end
end

---------------------------------------------------------------------------- foto
local last_pan = nil -- zona del sensore dell'ultimo scatto (nil = sconosciuta)
local last_capture_end = 0 -- fine dell'ultimo scatto: serve a riconoscere una raffica
local ae_gain_limit = 16 -- limite del guadagno ricevuto dal telefono
local ae_shutter_limit = 16383
local ae_last = nil -- ultimo risultato dell'esposizione automatica

-- esegue l'esposizione automatica e ne ricorda il risultato
local function run_ae()
	local ok, r = pcall(camera.run_auto_exposure)
	if ok and type(r) == 'table' then ae_last = r end
	return ok, r
end

-- manda al telefono tempo, guadagno, errore e luminosita misurata dell'ultima esposizione
local function send_ae_info()
	local r = ae_last
	if type(r) ~= 'table' then return end
	local b = type(r.brightness) == 'table' and r.brightness.center_weighted_average or -1
	pcall(frame.bluetooth.send, string.char(AE_INFO_MSG) .. string.format('%d %d %d %d %.2f %.3f',
		math.floor((r.shutter or 0) + 0.5), ae_shutter_limit, math.floor((r.analog_gain or 0) + 0.5),
		ae_gain_limit, r.error or 0, b or -1))
end

-- Prima del primo scatto di un gesto: esposizione assestata e testa ferma.
-- Al massimo SETTLE_MAX secondi: meglio una foto un po' mossa che nessuna foto.
local SETTLE_MAX = 1.5
local STILL_TIME = 0.25 -- per quanto la testa deve restare ferma
local STILL_G = 0.01 -- variazione massima dell'accelerometro, in g (circa mezzo grado)

local function ae_settled(r)
	if type(r) ~= 'table' or type(r.error) ~= 'number' then return true end
	if math.abs(r.error - 1) < 0.08 then return true end
	-- non puo fare di meglio: guadagno al massimo (poca luce) o tempo al minimo (troppa)
	if r.error > 1 and type(r.analog_gain) == 'number' and r.analog_gain >= ae_gain_limit - 0.5 then
		return true
	end
	if r.error < 1 and type(r.shutter) == 'number' and r.shutter <= 4.5 then return true end
	return false
end

local function accel()
	local ok, v = pcall(frame.imu.raw)
	if ok and type(v) == 'table' and type(v.accelerometer) == 'table'
		and type(v.accelerometer.x) == 'number' then
		return v.accelerometer
	end
	return nil
end

function settle_before_capture()
	local start = frame.time.utc()
	local exposed = not camera.is_auto_exp
	local last_ae = 0
	local use_imu = true
	local limit = nil
	local sx, sy, sz -- accelerometro filtrato (media mobile: meno rumore)
	local rx, ry, rz -- valore all'inizio del periodo di quiete
	local ref_t = start
	while true do
		local now = frame.time.utc()
		if now - start >= SETTLE_MAX then return false end
		-- esposizione: 10 volte al secondo, come l'esempio ufficiale
		if camera.is_auto_exp and now - last_ae >= 0.1 then
			last_ae = now
			local ok, r = run_ae()
			exposed = (not ok) or ae_settled(r)
		end
		-- testa ferma: l'accelerometro non deve cambiare per STILL_TIME secondi
		if use_imu then
			local a = accel()
			if a == nil then
				use_imu = false
			elseif limit == nil then
				-- la gravita da la scala (unita per g), qualunque sia la risoluzione
				local g = math.sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
				if g < 10 then
					use_imu = false
				else
					limit = g * STILL_G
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
		if exposed and ((not use_imu) or now - ref_t >= STILL_TIME) then return true end
		frame.sleep(0.02)
	end
end

-- Scatto per firmware vecchi (prima di v25.008): la fotocamera accetta solo
-- quality_factor (100/50/25/10) e va svegliata; resolution e pan non esistono.
-- 50 e il valore predefinito usato da Noa su questi firmware
local old_quality = {VERY_LOW = 10, LOW = 25, MEDIUM = 50, HIGH = 50, VERY_HIGH = 50}

local function send_photo_data(data)
	local try_until = frame.time.utc() + 2
	while frame.time.utc() < try_until do
		if pcall(frame.bluetooth.send, data) then return end
	end
	error('invio foto fallito')
end

-- Questi firmware non dicono quando la foto e pronta: se si legge troppo presto
-- arriva un'immagine troncata (solo una striscia in alto, il resto grigio).
-- L'FPGA espone quanti byte di JPEG ha scritto (registro 0x21 = indirizzo + 4).
-- Finche il sensore non inizia il fotogramma quel numero resta fermo (a 4 o al
-- valore della foto precedente): quindi si aspetta che CAMBI rispetto a prima
-- dello scatto, che superi 1 KB e poi che resti fermo per 1 s (massimo 10 s).
function fpga_image_bytes()
	local raw = frame.fpga.read(0x21, 2)
	return (string.byte(raw, 1) << 8) | string.byte(raw, 2)
end

function wait_image_old(before)
	if frame.fpga == nil or frame.fpga.read == nil or before == nil then
		frame.sleep(5)
		return
	end
	local started = frame.time.utc()
	local last, stable, changed = -1, 0, false
	local deadline = started + 10
	while frame.time.utc() < deadline do
		local n = fpga_image_bytes()
		if n ~= before then changed = true end
		if changed and n > 1000 and n == last then
			stable = stable + 1
			-- fermo da 1 s e almeno 2,5 s dallo scatto: la compressione e finita.
			-- Meglio qualche secondo in piu che una foto troncata.
			if stable >= 20 and frame.time.utc() - started >= 2.5 then return end
		else
			stable = 0
		end
		last = n
		frame.sleep(0.05)
	end
end

-- legge il JPEG appena scattato e lo invia a pezzi (0x07 ... 0x08), sempre completo
-- di intestazione (vedi l'handler dello scatto)
local function send_image()
	local size = math.min(frame.bluetooth.max_length() - 1, 240)
	while true do
		local data = frame.camera.read(size)
		if data == nil then
			send_photo_data(string.char(0x08))
			break
		elseif data ~= '' then
			send_photo_data(string.char(0x07) .. data)
		end
	end
end

local function wait_image_ready(seconds)
	local until_t = frame.time.utc() + seconds
	while not frame.camera.image_ready() do
		if frame.time.utc() > until_t then return false end
		frame.sleep(0.005)
	end
	return true
end

-- come camera.capture_and_send dell'SDK, ma senza restare bloccati per sempre se la
-- foto non arriva
local function capture_and_send(args)
	frame.camera.capture { resolution = args.resolution, quality = args.quality, pan = args.pan }
	if not wait_image_ready(5) then error('foto non pronta dopo 5 s') end
	send_image()
end

local function capture_and_send_old(args)
	local settings = { quality_factor = old_quality[args.quality] or 50 }
	local before = nil
	if frame.fpga ~= nil and frame.fpga.read ~= nil then
		local ok_b, b = pcall(fpga_image_bytes)
		if ok_b then before = b end
	end
	local ok, err = pcall(frame.camera.capture, settings)
	if not ok then
		-- sveglia la fotocamera solo se dorme davvero: svegliarla sempre
		-- azzera l'esposizione e la foto viene scura o grigia
		if string.find(tostring(err), 'asleep', 1, true) and frame.camera.wake ~= nil then
			frame.camera.wake()
			frame.sleep(1)
			frame.camera.capture(settings)
		else
			error(err)
		end
	end
	if frame.camera.image_ready ~= nil then
		if not wait_image_ready(5) then error('foto non pronta dopo 5 s') end
	else
		wait_image_old(before)
	end
	send_image()
end

-- Cambiando zona (pan) il primo fotogramma puo arrivare ancora con la finestra vecchia:
-- si fa uno scatto a vuoto, che non viene inviato, e si usa il successivo.
local function prime_pan(args)
	frame.camera.capture { resolution = args.resolution, quality = args.quality, pan = args.pan }
	wait_image_ready(3)
	last_pan = args.pan
end

local handlers = {}

handlers[TEXT_MSG] = function(parsed)
	last_page = nil
	if parsed.string ~= nil then print_text(parsed) end
end

handlers[CAPTURE_SETTINGS_MSG] = function(parsed)
	-- l'app riceve sempre un JPEG completo (RxPhoto con isRaw false): se dagli occhiali
	-- arrivassero solo i dati senza intestazione, dalla seconda foto in poi
	-- l'immagine sarebbe illeggibile
	parsed.raw = false
	-- primo scatto di un gesto (il telefono chiede gli scatti di una raffica uno dopo
	-- l'altro, senza pause): barra sulla lente, poi esposizione e testa ferma
	local first = frame.time.utc() - last_capture_end > 1.0
	if first or overlay ~= 'capture' then
		show_overlay('capture', draw_capture_bar, frame.time.utc() + 30)
	end
	local rc, err
	if OLD_FIRMWARE then
		rc, err = pcall(capture_and_send_old, parsed)
	elseif is_frame then
		rc, err = pcall(function()
			if first then settle_before_capture() end
			if parsed.pan ~= last_pan then prime_pan(parsed) end
			if first then send_ae_info() end
			capture_and_send(parsed)
		end)
	else
		rc, err = pcall(camera.capture_and_send, {resolution = 640, quality = parsed.quality})
	end
	last_capture_end = frame.time.utc()
	-- la barra resta finche il telefono mostra il risultato ("FOTO n"); se non arriva
	-- niente (errore) sparisce da sola
	if overlay == 'capture' then overlay_until = last_capture_end + 6 end
	-- se lo scatto fallisce, il motivo compare sulla lente
	if rc == false then
		last_pan = nil
		show_error('foto: ' .. tostring(err))
	end
end

handlers[AUTO_EXP_SETTINGS_MSG] = function(parsed)
	if is_frame then
		if type(parsed.analog_gain_limit) == 'number' and parsed.analog_gain_limit >= 1 then
			ae_gain_limit = parsed.analog_gain_limit
		end
		if type(parsed.shutter_limit) == 'number' and parsed.shutter_limit >= 4 then
			ae_shutter_limit = parsed.shutter_limit
		end
		local rc, err = pcall(camera.set_auto_exp_settings, parsed)
		if rc == false then print(err) end
	end
end

handlers[MANUAL_EXP_SETTINGS_MSG] = function(parsed)
	if is_frame then
		local rc, err = pcall(camera.set_manual_exp_settings, parsed)
		if rc == false then print(err) end
	end
end

-- 0 = niente tap; 1 = tap con la finestra predefinita; 2..255 = finestra del gesto
-- in centesimi di secondo (es. 45 = 0,45 s)
handlers[TAP_SUBS_MSG] = function(parsed)
	local v = parsed.value or 0
	if v == 0 then
		frame.imu.tap_callback(nil)
	else
		if v >= 2 then tap_window = math.max(0.2, math.min(1.0, v / 100)) end
		tap_done = tap_total
		tap_drawn = tap_total
		frame.imu.tap_callback(handle_tap)
	end
end

handlers[CLICK_SUBS_MSG] = function(parsed)
	if parsed.value == 1 then
		frame.button.single(function() handle_click(1) end)
		frame.button.double(function() handle_click(2) end)
		frame.button.long(function() handle_click(3) end)
	else
		frame.button.single(nil)
		frame.button.double(nil)
		frame.button.long(nil)
	end
end

handlers[CLEAR_MSG] = function(parsed)
	last_page = nil
	overlay = nil
	clear_display()
	if not phone_display_on then set_display_power(false) end
end

handlers[BRIGHTNESS_MSG] = function(parsed)
	set_brightness(parsed.value)
end

handlers[DISPLAY_POWER_MSG] = function(parsed)
	-- il telefono riprende il display: i nostri segnali finiscono qui
	phone_display_on = parsed.value == 1
	overlay = nil
	set_display_power(phone_display_on)
end

handlers[POSITION_MSG] = function(parsed)
	pos_x = parsed.x
	pos_y = math.max(parsed.y, 1)
end

-- disegna la pagina quando sono arrivate tutte le strisce
handlers[IMAGE_SPRITE_BLOCK_MSG] = function(isb)
	if isb == nil or isb.current_sprite_index == 0 then
		-- inizia una pagina nuova: la vecchia viene cancellata dalla memoria
		last_page = nil
		return
	end
	if isb.active_sprites < isb.total_sprites then return end

	if is_frame then
		last_page = isb
		draw_page(isb)
	else
		-- Halo (non ancora ottimizzato): centrato
		local width = math.min(isb.width, 256)
		local x_offset = (256 - width) // 2 + 1
		for index = 1, isb.active_sprites do
			local spr = isb.sprites[index]
			local y = isb.sprite_line_height * (index - 1) + 1
			frame.display.bitmap(x_offset, y, spr.width, 2^spr.bpp, 0, spr.pixel_data, {palette_data = spr.palette_data})
		end
	end
end

function app_loop()
	clear_display()
	local last_batt_update = 0
	local last_auto_exp = 0

	if not is_frame then
		frame.camera.power_save(false)
	end

	print('Lente AI avviata')

	while true do
		local rc, err = pcall(
			function()
				local items = data.process_raw_items()

				for i = 1, #items do
					local flag = items[i][1]
					local raw = items[i][2]

					if parsers[flag] == nil then
						print('Nessun parser per il messaggio: ' .. tostring(flag))
					else
						local parsed
						if flag == IMAGE_SPRITE_BLOCK_MSG then
							-- messaggio che si accumula: serve lo stato precedente
							parsed = parsers[flag](raw, state[flag])
							state[flag] = parsed
						else
							parsed = parsers[flag](raw)
						end

						if handlers[flag] ~= nil then
							handlers[flag](parsed)
						end
					end
				end

				-- gesti dei tap: puntini sulla lente e invio al telefono
				poll_taps()
				flush_taps()

				-- fine dei nostri segnali sulla lente
				if overlay ~= nil and frame.time.utc() >= overlay_until then end_overlay() end

				if is_frame then
					last_batt_update = battery.send_batt_if_elapsed(last_batt_update, 120)
					local now = frame.time.utc()
					if OLD_FIRMWARE then
						-- firmware vecchi: l'esposizione automatica usa un'altra scala (-2..2)
						-- e va chiamata ogni 0,1 s, come faceva Noa. Chiamata 50 volte al
						-- secondo con i valori dei firmware nuovi, la foto esce tutta bianca.
						if now - last_auto_exp > 0.1 then
							pcall(frame.camera.auto, { metering = 'CENTER_WEIGHTED', exposure = OLD_EXPOSURE })
							last_auto_exp = now
						end
					elseif camera.is_auto_exp and now - last_capture_end >= 1.0 then
						-- firmware nuovi: come l'esempio ufficiale vision_api, 10 volte al secondo.
						-- Ferma durante gli scatti di un gesto: stessa esposizione per tutte le
						-- foto, che il telefono fonde e unisce.
						if now - last_auto_exp > 0.1 then
							run_ae()
							last_auto_exp = now
						end
					end
				end

				-- breve pausa: possono arrivare molti dati Bluetooth (le pagine)
				frame.sleep(0.02)
			end
		)
		if rc == false then
			if string.find(tostring(err), 'break signal', 1, true) then
				-- il telefono ha chiesto di fermare l'app: pulisci ed esci
				clear_display()
			else
				-- errore vero: mostralo sulla lente cosi si capisce cosa non va
				show_error(err)
			end
			frame.sleep(0.04)
			break
		end
	end
end

-- se qualcosa va storto all'avvio, l'errore compare sulla lente invece di "Loading..."
local ok, err = pcall(app_loop)
if not ok and not string.find(tostring(err), 'break signal', 1, true) then show_error(err) end

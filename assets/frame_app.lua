-- Lente AI: app che gira sugli occhiali Frame.
-- Fa poche cose: segnala i tap, scatta e invia le foto, mostra le immagini
-- (pagine di testo disegnate dal telefono), regola luminosità, posizione e accensione del display.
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

function handle_tap()
	local rc, err = pcall(frame.bluetooth.send, string.char(TAP_MSG))
	if rc == false then print(err) end
end

-- Halo: single (1), double (2), long (3)
function handle_click(type)
	local rc, err = pcall(frame.bluetooth.send, string.char(CLICK_MSG) .. string.char(type))
	if rc == false then print(err) end
end

function clear_display()
	if is_frame then
		frame.display.text(' ', 1, 1)
		frame.display.show()
	else
		frame.display.clear()
	end
end

-- piccolo quadrato nell'angolo come conferma dello scatto (discreto)
function show_capture_dot()
	if is_frame then
		frame.display.bitmap(1, 1, 16, 2, 0, string.rep('\xFF', 32))
		frame.display.show()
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

local handlers = {}

handlers[TEXT_MSG] = function(parsed)
	if parsed.string ~= nil then print_text(parsed) end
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
		local until_t = frame.time.utc() + 5
		while not frame.camera.image_ready() do
			if frame.time.utc() > until_t then error('foto non pronta dopo 5 s') end
			frame.sleep(0.005)
		end
	else
		wait_image_old(before)
	end
	local size = math.min(frame.bluetooth.max_length() - 1, 240)
	while true do
		-- sempre JPEG completo, con intestazione (vedi handler)
		local data = frame.camera.read(size)
		if data == nil then
			send_photo_data(string.char(0x08))
			break
		elseif data ~= '' then
			send_photo_data(string.char(0x07) .. data)
		end
	end
end

handlers[CAPTURE_SETTINGS_MSG] = function(parsed)
	show_capture_dot()
	-- l'app riceve sempre un JPEG completo (RxPhoto con isRaw false): se dagli occhiali
	-- arrivassero solo i dati senza intestazione, dalla seconda foto in poi
	-- l'immagine sarebbe illeggibile
	parsed.raw = false
	local rc, err
	if OLD_FIRMWARE then
		rc, err = pcall(capture_and_send_old, parsed)
	elseif is_frame then
		rc, err = pcall(camera.capture_and_send, parsed)
	else
		rc, err = pcall(camera.capture_and_send, {resolution = 640, quality = parsed.quality})
	end
	-- se lo scatto fallisce, il motivo compare sulla lente
	if rc == false then show_error('foto: ' .. tostring(err)) end
end

handlers[AUTO_EXP_SETTINGS_MSG] = function(parsed)
	if is_frame then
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

handlers[TAP_SUBS_MSG] = function(parsed)
	if parsed.value == 1 then
		frame.imu.tap_callback(handle_tap)
	else
		frame.imu.tap_callback(nil)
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
	clear_display()
end

handlers[BRIGHTNESS_MSG] = function(parsed)
	set_brightness(parsed.value)
end

handlers[DISPLAY_POWER_MSG] = function(parsed)
	set_display_power(parsed.value == 1)
end

handlers[POSITION_MSG] = function(parsed)
	pos_x = parsed.x
	pos_y = math.max(parsed.y, 1)
end

-- disegna la pagina quando sono arrivate tutte le strisce
handlers[IMAGE_SPRITE_BLOCK_MSG] = function(isb)
	if isb == nil or isb.current_sprite_index == 0 then return end
	if isb.active_sprites < isb.total_sprites then return end

	if is_frame then
		local width = math.min(isb.width, 640)
		local x_offset = pos_x
		if x_offset == 0 then x_offset = (640 - width) // 2 + 1 end

		for index = 1, isb.active_sprites do
			local spr = isb.sprites[index]
			if index == 1 then
				-- la palette porta il colore del testo scelto nell'app
				image_sprite_block.set_palette(spr.num_colors, spr.palette_data)
			end
			local y = pos_y + isb.sprite_line_height * (index - 1)
			frame.display.bitmap(x_offset, y, spr.width, 2^spr.bpp, 0, spr.pixel_data)
		end
		frame.display.show()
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
	local state = {}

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

				if is_frame then
					last_batt_update = battery.send_batt_if_elapsed(last_batt_update, 120)
					if OLD_FIRMWARE then
						-- firmware vecchi: l'esposizione automatica usa un'altra scala (-2..2)
						-- e va chiamata ogni 0,1 s, come faceva Noa. Chiamata 50 volte al
						-- secondo con i valori dei firmware nuovi, la foto esce tutta bianca.
						local now = frame.time.utc()
						if now - last_auto_exp > 0.1 then
							frame.camera.auto { metering = 'CENTER_WEIGHTED', exposure = OLD_EXPOSURE }
							last_auto_exp = now
						end
					elseif camera.is_auto_exp then
						-- firmware nuovi: come l'esempio ufficiale vision_api, 10 volte al secondo
						local now = frame.time.utc()
						if now - last_auto_exp > 0.1 then
							camera.run_auto_exposure()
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

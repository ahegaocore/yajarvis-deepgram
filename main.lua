-- Deepgram STT-TTS для «Своего пайплайна» YaJarvis: Nova-3 распознаёт,
-- Flux TTS озвучивает русскими голосами, ключ один на оба шага.
-- Язык задаётся принудительно (по умолчанию русский), командные слова
-- подсказываются модели через keyterm. Аудио уходит в облако Deepgram.

local API = "https://api.deepgram.com/v1/listen"
local PROJECTS = "https://api.deepgram.com/v1/projects"
local SPEAK = "https://api.deepgram.com/v2/speak"
local last_warmup = 0

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function api_key()
  return trim(jarvis.settings.api_key)
end

local function language()
  local raw = tostring(jarvis.settings.language or "")
  local code = raw:match("%(([%a%-]+)%)")
  if code and code ~= "" then return code end
  if raw ~= "" then return raw end
  return "ru"
end

local function keyterms()
  local out, seen = {}, {}
  local raw = tostring(jarvis.settings.keyterms or "")
  for term in raw:gmatch("[^,\n;]+") do
    term = trim(term)
    if term ~= "" and not seen[term] then
      seen[term] = true
      out[#out + 1] = term
      if #out >= 50 then break end
    end
  end
  return out
end

local function build_url()
  local parts = {
    "model=" .. jarvis.urlencode(tostring(jarvis.settings.model or "nova-3")),
    "language=" .. jarvis.urlencode(language()),
    "mip_opt_out=true",
  }
  if jarvis.settings.smart_format ~= false then
    parts[#parts + 1] = "smart_format=true"
  else
    parts[#parts + 1] = "punctuate=true"
  end
  for _, term in ipairs(keyterms()) do
    parts[#parts + 1] = "keyterm=" .. jarvis.urlencode(term)
  end
  return API .. "?" .. table.concat(parts, "&")
end

-- Выборочная оценка громкости WAV (PCM16) прямо по base64, без полного
-- декодирования: берём до ~300 равномерно разбросанных отсчётов.
local B64 = {}
do
  local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  for i = 1, #alphabet do B64[alphabet:sub(i, i)] = i - 1 end
  B64["="] = 0
end

local function decode_group(b64, g)
  local i = g * 4 + 1
  local a = B64[b64:sub(i, i)]
  local b = B64[b64:sub(i + 1, i + 1)]
  local c = B64[b64:sub(i + 2, i + 2)]
  local d = B64[b64:sub(i + 3, i + 3)]
  if not (a and b and c and d) then return nil end
  return (a << 2) | (b >> 4),
    ((b & 15) << 4) | (c >> 2),
    ((c & 3) << 6) | d
end

local function peak_amplitude(b64)
  local groups = math.floor(#b64 / 4)
  if groups < 20 then return 0 end
  -- Ищем начало PCM-данных в заголовке WAV, чтобы отсчёты PCM16
  -- читались с правильным выравниванием.
  local head = {}
  for g = 0, math.min(groups - 1, 170) do
    local b1, b2, b3 = decode_group(b64, g)
    if not b1 then break end
    head[#head + 1] = string.char(b1, b2, b3)
  end
  local data_at = table.concat(head):find("data", 1, true)
  local data_start = data_at and (data_at + 7) or 44 -- 0-based смещение PCM
  local step = math.max(2, math.floor(groups / 300))
  if step % 2 == 1 then step = step + 1 end
  local peak, sum, n = 0, 0, 0
  -- Группа g покрывает байты g*3..g*3+2; чётность g задаёт чётность
  -- смещения, шаг чётный — выравнивание сохраняется на всём проходе.
  local first = math.ceil(data_start / 3)
  if (first * 3) % 2 ~= data_start % 2 then first = first + 1 end
  for g = first, groups - 1, step do
    local b1, b2 = decode_group(b64, g)
    if b1 then
      local s = b1 | (b2 << 8)
      if s >= 32768 then s = s - 65536 end
      local m = math.abs(s)
      if m > peak then peak = m end
      sum = sum + m
      n = n + 1
    end
  end
  if n == 0 then return 0 end
  return peak, sum / n
end

local function is_silence(b64)
  if jarvis.settings.silence_filter == false then return false end
  local peak, avg = peak_amplitude(b64)
  -- Порог намеренно очень низкий: отсекается только почти полная тишина.
  return peak < 120 and (avg or 0) < 40
end

local function status()
  if api_key() == "" then
    jarvis.status("Нужен API-ключ Deepgram")
  else
    jarvis.status("Готов: Nova-3 (" .. language() .. ") + Flux TTS")
  end
end

local function check_key()
  local key = api_key()
  if key == "" then
    return { message = "Сначала вставьте API-ключ Deepgram в настройках плагина и сохраните." }
  end
  local ok, res = pcall(jarvis.fetch, PROJECTS, {
    method = "GET",
    timeout_ms = 10000,
    headers = { ["Authorization"] = "Token " .. key },
  })
  if not ok then
    return { message = "Deepgram недоступен: " .. tostring(res) }
  end
  if res.status == 200 then
    return { message = "Ключ работает. Выберите Deepgram на шагах «1. Распознавание (STT)» и «3. Озвучка (TTS)» в «Своём пайплайне» профиля ассистента." }
  end
  if res.status == 401 or res.status == 403 then
    return { message = "Deepgram отклонил ключ (HTTP " .. res.status .. "). Проверьте ключ в console.deepgram.com." }
  end
  return { message = "Deepgram ответил HTTP " .. tostring(res.status) .. "." }
end


-- Flux TTS: русские голоса, тот же ключ, что у распознавания.
local VOICES = {
  { id = "flux-natalia-ru", name = "Natalia", note = "женский, чёткий и энергичный" },
  { id = "flux-olga-ru", name = "Olga", note = "женский, тёплый и вежливый" },
  { id = "flux-polina-ru", name = "Polina", note = "женский молодой, энергичный" },
  { id = "flux-andrei-ru", name = "Andrei", note = "мужской, спокойный" },
  { id = "flux-kirill-ru", name = "Kirill", note = "мужской, профессиональный" },
  { id = "flux-maxim-ru", name = "Maxim", note = "мужской, непринуждённый" },
  { id = "flux-mikhail-ru", name = "Mikhail", note = "мужской, уверенный" },
  { id = "flux-nikolai-ru", name = "Nikolai", note = "мужской, энергичный" },
  { id = "flux-vladimir-ru", name = "Vladimir", note = "мужской, надёжный" },
}

local function voice_model(raw)
  raw = trim(raw):lower()
  for _, v in ipairs(VOICES) do
    if raw == v.id or raw == v.name:lower() then return v.id end
  end
  local found = raw:match("(flux%-[%a%-]+)")
  if found then return found end
  return nil
end

local function char_count(s)
  local n = 0
  for i = 1, #s do
    local b = s:byte(i)
    if b < 128 or b >= 192 then n = n + 1 end
  end
  return n
end

local function month_key()
  -- Грубая граница месяца по UTC из миллисекунд: счётчик справочный.
  local days = math.floor(jarvis.now() / 86400000)
  return "tts_chars_" .. tostring(math.floor(days / 30))
end

local function count_chars(n)
  pcall(function()
    local total = tonumber(jarvis.store.get("tts_chars_total")) or 0
    jarvis.store.set("tts_chars_total", total + n)
    local mk = month_key()
    local month = tonumber(jarvis.store.get(mk)) or 0
    jarvis.store.set(mk, month + n)
  end)
end

local function usage_message()
  local total, month = 0, 0
  pcall(function()
    total = tonumber(jarvis.store.get("tts_chars_total")) or 0
    month = tonumber(jarvis.store.get(month_key())) or 0
  end)
  local function fmt(n)
    return tostring(n):reverse():gsub("(%d%d%d)", "%1 "):reverse():gsub("^%s+", "")
  end
  return "Озвучено Flux TTS: за последние ~30 дней " .. fmt(month)
    .. " знаков, всего " .. fmt(total) .. " знаков. Тариф Deepgram — $45 за миллион знаков, расход идёт из кредита или баланса вашего аккаунта; точный баланс смотрите в console.deepgram.com."
end

return {
  init = function()
    status()
  end,

  configure = function()
    status()
  end,

  -- Прогрев: пока человек говорит, заранее открываем соединение к Deepgram
  -- (DNS/TLS и проверка ключа), чтобы запрос распознавания стартовал быстрее.
  on_event = function(ev)
    if type(ev) ~= "table" or ev.type ~= "dialog.listening" then return end
    local key = api_key()
    if key == "" then return end
    local now = jarvis.now()
    if now - last_warmup < 120000 then return end
    last_warmup = now
    pcall(jarvis.fetch, PROJECTS, {
      method = "GET",
      timeout_ms = 1200,
      headers = { ["Authorization"] = "Token " .. key },
    })
  end,

  panel_action = function(req)
    local action = type(req) == "table" and req.action or ""
    if action == "check" then
      return check_key()
    end
    if action == "usage" then
      return { message = usage_message() }
    end
    if action == "how-to" then
      return { message = "1) Вставьте API-ключ Deepgram выше и сохраните. 2) Нажмите «Проверить ключ Deepgram». 3) Профиль ассистента → вкладка «Модель» → «Свой пайплайн (STT → LLM → TTS)» → шаг «1. Распознавание (STT)» → Deepgram и шаг «3. Озвучка (TTS)» → Deepgram, голос выберите там же или в настройках плагина. Поле «Модель (необязательно)» можно оставить пустым." }
    end
    return { message = "Неизвестное действие." }
  end,

  transcribe = function(req)
    local key = api_key()
    if key == "" then
      error("Deepgram: вставьте API-ключ в настройках плагина")
    end
    local audio = type(req) == "table" and tostring(req.audio_b64 or "") or ""
    -- WAV 16 кГц моно PCM16: ~43 КБ base64 в секунду. Короче четверти
    -- секунды речи не бывает — это шум, в Deepgram не отправляем.
    if #audio < 10000 then
      return { text = "" }
    end
    if is_silence(audio) then
      jarvis.log("Deepgram: тишина, запрос не отправлен")
      return { text = "" }
    end
    local format = type(req) == "table" and tostring(req.format or "wav") or "wav"
    local started = jarvis.now()
    local ok, res = pcall(jarvis.fetch, build_url(), {
      method = "POST",
      timeout_ms = 15000,
      headers = {
        ["Authorization"] = "Token " .. key,
        ["Content-Type"] = "audio/" .. format,
      },
      body_base64 = audio,
    })
    if not ok then
      error("Deepgram недоступен: " .. tostring(res))
    end
    if not res.ok then
      local detail = ""
      local ok_json, data = pcall(jarvis.json.decode, res.body or "")
      if ok_json and type(data) == "table" then
        detail = tostring(data.err_msg or data.message or "")
      end
      if res.status == 401 or res.status == 403 then
        error("Deepgram отклонил ключ (HTTP " .. res.status .. ")")
      end
      error("Deepgram: HTTP " .. tostring(res.status) .. (detail ~= "" and (" — " .. detail) or ""))
    end
    local ok_json, data = pcall(jarvis.json.decode, res.body or "")
    if not ok_json or type(data) ~= "table" then
      error("Deepgram вернул некорректный ответ")
    end
    local text = ""
    local channels = data.results and data.results.channels
    local alt = channels and channels[1] and channels[1].alternatives
      and channels[1].alternatives[1]
    if alt and alt.transcript then text = trim(alt.transcript) end
    jarvis.log("Deepgram: " .. tostring(jarvis.now() - started) .. " мс, текст: " .. text)
    return { text = text }
  end,

  voices = function()
    return VOICES
  end,

  speak = function(req)
    local key = api_key()
    if key == "" then
      error("Deepgram: вставьте API-ключ в настройках плагина")
    end
    local text = trim(type(req) == "table" and req.text or "")
    if text == "" then error("Deepgram TTS: пустой текст") end
    local model = voice_model(type(req) == "table" and req.voice or "")
      or voice_model(jarvis.settings.tts_voice)
      or "flux-natalia-ru"
    local speed = tostring(jarvis.settings.tts_speed or ""):match("%(([%d%.]+)%)") or "1.0"
    local url = SPEAK .. "?model=" .. jarvis.urlencode(model)
      .. "&encoding=linear16&container=none&sample_rate=24000"
      .. "&speed=" .. speed .. "&mip_opt_out=true"
    local started = jarvis.now()
    local ok, res = pcall(jarvis.fetch, url, {
      method = "POST",
      timeout_ms = 25000,
      headers = {
        ["Authorization"] = "Token " .. key,
        ["Content-Type"] = "application/json",
      },
      body = jarvis.json.encode({ text = text }),
      response_encoding = "base64",
    })
    if not ok then
      error("Deepgram TTS недоступен: " .. tostring(res))
    end
    if not res.ok then
      if res.status == 401 or res.status == 403 then
        error("Deepgram отклонил ключ (HTTP " .. res.status .. ")")
      end
      error("Deepgram TTS: HTTP " .. tostring(res.status))
    end
    local audio = res.body_base64 or ""
    if audio == "" then error("Deepgram TTS вернул пустой звук") end
    count_chars(char_count(text))
    jarvis.log("Deepgram TTS: " .. model .. ", " .. tostring(jarvis.now() - started) .. " мс")
    return { audio = audio, rate = 24000 }
  end,
}

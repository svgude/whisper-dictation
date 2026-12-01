-- Whisper / Pianissimo Dictation for Hammerspoon
-- Trigger keys are set per machine in local.lua (not committed):
--   return { trigger = "shift" }     -- default
--   return { trigger = "ctrl_cmd" }
--
-- shift:    left-shift ×2 → English, right-shift ×2 → Swedish
-- ctrl_cmd: ctrl ×2       → English, cmd ×2         → Swedish
-- Tap again to stop + transcribe. esc aborts the current recording.

-- Resolve the repo dir through the ~/.hammerspoon symlink
local function projectDir()
  local src = debug.getinfo(1, "S").source:gsub("^@", "")
  local abs = hs.fs.pathToAbsolute(src)
  return abs and abs:match("(.*)/") or (os.getenv("HOME") .. "/Developer/whisper-dictation")
end

local PROJECT_DIR       = projectDir()
local TRANSCRIBE_SCRIPT = PROJECT_DIR .. "/transcribe.sh"
local SOX_BIN           = "/opt/homebrew/bin/sox"
local LOG_FILE          = "/tmp/whisper-dictate.log"
local LAST_TEXT_FILE    = "/tmp/whisper-last.txt"
local DOUBLE_TAP_MS     = 300
local SOX_STOP_TIMEOUT  = 1.5

local localConfig = {}
do
  local ok, cfg = pcall(dofile, PROJECT_DIR .. "/local.lua")
  if ok and type(cfg) == "table" then localConfig = cfg end
end

local function logLine(msg)
  local f = io.open(LOG_FILE, "a")
  if f then
    f:write(os.date("%Y-%m-%d %H:%M:%S ") .. msg .. "\n")
    f:close()
  end
end

-- Stop any previous objects on config reload
if _G.whisperDictationObjs then
  if _G.whisperDictationObjs.flagsTap then _G.whisperDictationObjs.flagsTap:stop() end
  if _G.whisperDictationObjs.keyTap then _G.whisperDictationObjs.keyTap:stop() end
  if _G.whisperDictationObjs.escHotkey then _G.whisperDictationObjs.escHotkey:disable() end
  if _G.whisperDictationObjs.pasteLastHotkey then _G.whisperDictationObjs.pasteLastHotkey:delete() end
  if _G.whisperDictationObjs.watchdog then _G.whisperDictationObjs.watchdog:stop() end
end

-- Clean up any orphaned sox processes left from before a reload/crash
hs.execute("pkill -f '/opt/homebrew/bin/sox .*/tmp/whisper-dictation' 2>/dev/null || true")

-- Hardware left/right modifier bits in CGEventFlags (e:rawFlags())
-- Reading real modifier bits avoids press/release state inversion forever.
local GROUP_MASK = {
  shift = 0x0006,  -- NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK
  ctrl  = 0x2001,  -- NX_DEVICELCTLKEYMASK   | NX_DEVICERCTLKEYMASK
  cmd   = 0x0018,  -- NX_DEVICELCMDKEYMASK   | NX_DEVICERCMDKEYMASK
}

local TRIGGERS = {
  shift = {
    [56] = { lang = "en", flag = "shift", mask = 0x0002 }, -- left shift
    [60] = { lang = "sv", flag = "shift", mask = 0x0004 }, -- right shift
  },
  ctrl_cmd = {
    [59] = { lang = "en", flag = "ctrl",  mask = 0x0001 }, -- left ctrl
    [62] = { lang = "en", flag = "ctrl",  mask = 0x2000 }, -- right ctrl
    [55] = { lang = "sv", flag = "cmd",   mask = 0x0008 }, -- left cmd
    [54] = { lang = "sv", flag = "cmd",   mask = 0x0010 }, -- right cmd
  },
}
local TRIGGER = TRIGGERS[localConfig.trigger or "shift"] or TRIGGERS.shift

-- Prevent garbage collection of taps, hotkeys, timers and in-flight hs.task objects
_G.whisperDictationObjs = {
  activeTasks = {},
  timers = {},
}

local recordingTask = nil
local recordingFile = nil
local recordingSeq  = 0
local currentLang   = nil
local alertUuid     = nil
local isPasting     = false

local keyState = {}
for kc, key in pairs(TRIGGER) do
  keyState[kc] = {
    lang = key.lang,
    flag = key.flag,
    mask = key.mask,
    down = false,
    alone = false,
    lastTap = 0,
  }
end

local function now_ms()
  return hs.timer.absoluteTime() / 1e6
end

local function keepTimer(delay, fn)
  local id = tostring({})
  local t
  t = hs.timer.doAfter(delay, function()
    _G.whisperDictationObjs.timers[id] = nil
    fn()
  end)
  _G.whisperDictationObjs.timers[id] = t
  return id, t
end

local function cancelTimer(id)
  if not id then return end
  local t = _G.whisperDictationObjs.timers[id]
  if t then
    t:stop()
    _G.whisperDictationObjs.timers[id] = nil
  end
end

local function showAlert(text)
  if alertUuid then hs.alert.closeSpecific(alertUuid) end
  alertUuid = hs.alert.show(text, 999)
end

local function clearAlert()
  if alertUuid then
    hs.alert.closeSpecific(alertUuid)
    alertUuid = nil
  end
end

local function resetModifierState()
  for _, s in pairs(keyState) do
    s.down = false
    s.alone = false
    s.lastTap = 0
  end
end

local function saveLastText(text)
  local f = io.open(LAST_TEXT_FILE, "w")
  if f then
    f:write(text)
    f:close()
  end
end

local function readLastText()
  local f = io.open(LAST_TEXT_FILE, "r")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  if text and text ~= "" then return text end
  return nil
end

local function typeText(text)
  if not text or text == "" then return end
  saveLastText(text)

  local prev = hs.pasteboard.getContents()
  isPasting = true
  hs.pasteboard.setContents(text)

  -- Brief settle so macOS pasteboard updates before Cmd+V, plus 20ms key hold
  -- (0ms synthetic keystrokes are occasionally dropped by Warp/Electron/terminals)
  keepTimer(0.05, function()
    hs.eventtap.keyStroke({"cmd"}, "v", 20000)
    keepTimer(0.08, function()
      isPasting = false
      resetModifierState()
    end)
    keepTimer(0.8, function()
      if prev and hs.pasteboard.getContents() == text then
        hs.pasteboard.setContents(prev)
      end
    end)
  end)
end

local function transcribe(lang, audioFile)
  showAlert("⏳ Transcribing...")
  local taskId = tostring({})
  local startedAt = now_ms()

  local task = hs.task.new("/bin/bash",
    function(exitCode, stdout, stderr)
      _G.whisperDictationObjs.activeTasks[taskId] = nil
      clearAlert()
      local ms = math.floor(now_ms() - startedAt)

      -- Clean up temporary wav file now that transcription is done
      if audioFile then os.remove(audioFile) end

      if exitCode == 0 and stdout and stdout:match("%S") then
        local text = stdout:gsub("^%s+", ""):gsub("%s+$", "")
        logLine(string.format("ok lang=%s ms=%d chars=%d", lang, ms, #text))
        typeText(text)
      elseif exitCode ~= 0 then
        logLine(string.format("fail lang=%s exit=%s ms=%d stderr=%s", lang, tostring(exitCode), ms, tostring(stderr):gsub("\n", " ")))
        hs.alert.show("Transcription failed (" .. tostring(exitCode) .. ")")
        print("[whisper] stderr:", stderr)
      else
        logLine(string.format("empty lang=%s ms=%d stderr=%s", lang, ms, tostring(stderr):gsub("\n", " ")))
        hs.alert.show("(empty)")
      end
    end,
    { TRANSCRIBE_SCRIPT, audioFile, lang })

  if not task then
    clearAlert()
    logLine("error could not create transcribe hs.task")
    hs.alert.show("Transcription failed (task)")
    if audioFile then os.remove(audioFile) end
    return
  end

  -- Retain strong global reference so Lua GC never kills an in-flight transcription
  _G.whisperDictationObjs.activeTasks[taskId] = task
  if not task:start() then
    _G.whisperDictationObjs.activeTasks[taskId] = nil
    clearAlert()
    logLine("error could not start transcribe hs.task")
    hs.alert.show("Transcription failed (start)")
    if audioFile then os.remove(audioFile) end
  end
end

local function startRecording(lang)
  if recordingTask or currentLang then return end
  recordingSeq = recordingSeq + 1
  local audioFile = string.format("/tmp/whisper-dictation-%d-%d.wav", os.time(), recordingSeq)
  currentLang = lang
  recordingFile = audioFile
  local label = (lang == "sv") and "🇸🇪 Spelar in..." or "🇬🇧 Recording..."
  showAlert(label)

  local recState = {
    lang = lang,
    file = audioFile,
    stopping = false,
    doTranscribe = false,
    finished = false,
    timeoutId = nil,
  }

  local recTask
  recTask = hs.task.new(SOX_BIN,
    function(exitCode, stdout, stderr)
      if recState.finished then return end
      recState.finished = true
      cancelTimer(recState.timeoutId)
      if recordingTask == recTask then
        recordingTask = nil
        recordingFile = nil
      end
      if currentLang == lang and not recState.stopping then
        -- sox died unexpectedly while recording
        currentLang = nil
        _G.whisperDictationObjs.escHotkey:disable()
        clearAlert()
        logLine("sox unexpected exit=" .. tostring(exitCode) .. " stderr=" .. tostring(stderr):gsub("\n", " "))
        hs.alert.show("Recording stopped unexpectedly")
        os.remove(recState.file)
        return
      end
      if recState.doTranscribe then
        transcribe(recState.lang, recState.file)
      else
        os.remove(recState.file)
      end
    end,
    { "-d", "-r", "16000", "-c", "1", "-b", "16", audioFile })

  if not recTask or not recTask:start() then
    hs.alert.show("Could not start sox (is it installed?)")
    logLine("error could not start sox")
    currentLang = nil
    recordingTask = nil
    recordingFile = nil
    clearAlert()
    return
  end

  recordingTask = recTask
  _G.whisperDictationObjs.currentRec = { task = recTask, state = recState }
  _G.whisperDictationObjs.escHotkey:enable()
end

local function stopRecording(doTranscribe)
  if not currentLang then return end
  local rec = _G.whisperDictationObjs.currentRec
  currentLang = nil
  recordingTask = nil
  recordingFile = nil
  _G.whisperDictationObjs.currentRec = nil
  _G.whisperDictationObjs.escHotkey:disable()
  clearAlert()

  if not rec then return end
  local recTask = rec.task
  local recState = rec.state
  recState.stopping = true
  recState.doTranscribe = doTranscribe

  if recTask and recTask:isRunning() then
    -- Send SIGINT so sox flushes & finalizes the WAV header cleanly
    recTask:interrupt()
    -- Safety net: if sox hangs in CoreAudio, force-kill after timeout and proceed
    recState.timeoutId = keepTimer(SOX_STOP_TIMEOUT, function()
      if recState.finished then return end
      logLine("sox hang on stop; force-killing pid=" .. tostring(recTask:pid()))
      local pid = recTask:pid()
      recTask:terminate()
      if pid then
        hs.execute("kill -9 " .. tostring(pid) .. " 2>/dev/null || true")
      end
      recState.finished = true
      if recState.doTranscribe then
        transcribe(recState.lang, recState.file)
      else
        os.remove(recState.file)
      end
    end)
  elseif not recState.finished then
    recState.finished = true
    if doTranscribe then
      transcribe(recState.lang, recState.file)
    else
      os.remove(recState.file)
    end
  end
end

_G.whisperDictationObjs.escHotkey = hs.hotkey.new({}, "escape", function()
  stopRecording(false)
  hs.alert.show("❌ Cancelled")
end)

-- Ctrl+V: re-paste the last dictated text (preserves Cmd+C clipboard)
_G.whisperDictationObjs.pasteLastHotkey = hs.hotkey.bind({"ctrl"}, "v", function()
  resetModifierState()
  local text = readLastText()
  if text then
    logLine(string.format("repaste chars=%d", #text))
    typeText(text)
  else
    hs.alert.show("(no previous dictation)")
  end
end)

local function handleDoubleTap(lang)
  if currentLang then
    stopRecording(true)
  else
    startRecording(lang)
  end
end

-- Any keyDown while a trigger key is held → not a clean tap
_G.whisperDictationObjs.keyTap = hs.eventtap.new({ hs.eventtap.event.types.keyDown }, function(e)
  if isPasting then return false end
  for _, s in pairs(keyState) do
    if s.down then s.alone = false end
  end
  return false
end)
_G.whisperDictationObjs.keyTap:start()

-- Determine real physical pressed state of a tracked modifier key from CGEventFlags.
local function keyIsPhysicallyDown(kc, s, flags, rawFlags, eventKc)
  if not flags[s.flag] then
    return false
  end
  local gmask = GROUP_MASK[s.flag] or 0
  if rawFlags and gmask ~= 0 and (rawFlags & gmask) ~= 0 then
    return (rawFlags & s.mask) ~= 0
  end
  -- Fallback if an external keyboard doesn't emit side bits
  if kc == eventKc then
    return not s.down
  end
  return s.down
end

-- Detect clean double-taps of a trigger key using real hardware modifier bits.
_G.whisperDictationObjs.flagsTap = hs.eventtap.new({ hs.eventtap.event.types.flagsChanged }, function(e)
  if isPasting then return false end

  local flags = e:getFlags()
  local rawFlags = e:rawFlags()
  local kc = e:getKeyCode()
  local t = now_ms()

  -- Sync all tracked keys' real down state first so stale state can never accumulate
  local prevDown = {}
  for k, st in pairs(keyState) do
    prevDown[k] = st.down
    st.down = keyIsPhysicallyDown(k, st, flags, rawFlags, kc)
  end

  local s = keyState[kc]
  if s then
    if not prevDown[kc] and s.down then
      -- Genuine press
      local otherMods = 0
      for fname, v in pairs(flags) do
        if v and fname ~= s.flag then otherMods = otherMods + 1 end
      end
      local otherKeyDown = false
      for kc2, s2 in pairs(keyState) do
        if kc2 ~= kc and s2.down then otherKeyDown = true end
      end
      s.alone = (otherMods == 0 and not otherKeyDown)
      if otherKeyDown then
        for _, s2 in pairs(keyState) do s2.alone = false end
      end
    elseif prevDown[kc] and not s.down then
      -- Genuine release
      if s.alone then
        s.alone = false
        if t - s.lastTap < DOUBLE_TAP_MS then
          s.lastTap = 0
          handleDoubleTap(s.lang)
        else
          s.lastTap = t
        end
      end
    end
  else
    -- Some other modifier changed while a trigger key is held → not a clean tap
    for _, s2 in pairs(keyState) do
      if s2.down then s2.alone = false end
    end
  end

  return false
end)
_G.whisperDictationObjs.flagsTap:start()

-- Watchdog: macOS can silently disable CGEventTaps after sleep/wake or Secure Input
_G.whisperDictationObjs.watchdog = hs.timer.doEvery(5, function()
  local ft = _G.whisperDictationObjs.flagsTap
  local kt = _G.whisperDictationObjs.keyTap
  if ft and not ft:isEnabled() then
    ft:start()
    resetModifierState()
    logLine("watchdog re-enabled flagsTap")
  end
  if kt and not kt:isEnabled() then
    kt:start()
    logLine("watchdog re-enabled keyTap")
  end
end)

logLine("loaded trigger=" .. (localConfig.trigger or "shift"))
print("[whisper-dictation] loaded, trigger = " .. (localConfig.trigger or "shift"))

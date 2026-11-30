--[[
  mu_core.lua — shared core of the MuScriptor <-> REAPER bridge.

  Loaded with dofile() from:
      "MuScriptor Transcribe.lua"
      "MuScriptor Settings.lua"

  Responsibilities:
    * settings (stored in reaper-extstate.ini)
    * rendering a media item to a WAV file through the render dialog settings
    * building the muscriptor command line
    * running it in the background (so REAPER stays responsive)
    * importing the resulting MIDI at the right position

  Requires REAPER 6+ (Lua 5.3/5.4 for the bitwise operators).
]]

local M = {}

local SECTION = "MUSCRIPTOR"

local DEFAULTS = {
  template = 'uvx --python 3.12 muscriptor transcribe "{audio}" -o "{midi}"',
  timing   = "project", -- project | detect
  quantize = "0",       -- 0 | 1
  grid     = "",        -- steps per beat, "" = auto
  fill     = "0",       -- beats
  source   = "item",    -- item | master
  instruments = "",     -- space separated conditioning names, "" = auto-detect
  velocity = "off",     -- off | audio (derive velocities from the rendered audio)
  demucs = 'uvx --python 3.12 --torch-backend=cu128 --with numpy --with soundfile --from demucs demucs -n htdemucs_6s -o "{outdir}" "{audio}"',
}

-- The instrument groups muscriptor knows (from `muscriptor list-instruments`).
-- Listing some of them forbids every other instrument from being decoded.
local KNOWN_INSTRUMENTS = {
  "acoustic_piano", "electric_piano", "chromatic_percussion", "organ",
  "acoustic_guitar", "clean_electric_guitar", "distorted_electric_guitar",
  "acoustic_bass", "electric_bass", "violin", "viola", "cello", "contrabass",
  "orchestral_harp", "timpani", "string_ensemble", "synth_strings", "voice",
  "orchestra_hit", "trumpet", "trombone", "tuba", "french_horn",
  "brass_section", "soprano_and_alto_sax", "tenor_sax", "baritone_sax",
  "oboe", "english_horn", "bassoon", "clarinet", "flutes", "synth_lead",
  "synth_pad", "drums",
}

-- render settings we briefly change; all of them are restored afterwards
local INT_KEYS = {
  "RENDER_BOUNDSFLAG", "RENDER_SRATE", "RENDER_CHANNELS",
  "RENDER_SETTINGS", "RENDER_TAILFLAG", "RENDER_NORMALIZE",
}
local STR_KEYS = { "RENDER_FILE", "RENDER_PATTERN", "RENDER_FORMAT" }

-- RENDER_SETTINGS bits that select the render source
local SOURCE_MASK = 0x10EB
local SOURCE_ITEMS = 0x20         -- "Selected media items"
local SOURCE_ITEMS_MASTER = 0x40  -- "Selected media items via master"

-- Action "File: Render project, using the most recent render settings, auto-close render dialog"
local RENDER_ACTION = 42230

local BAR_OFFSET_MARKER = "muscriptor:bar_offset="

---------------------------------------------------------------------------
-- tiny helpers
---------------------------------------------------------------------------

function M.is_win()
  return tostring(reaper.GetOS() or ""):match("^Win") ~= nil
end

function M.read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

function M.read_tail(path, max_bytes)
  local f = io.open(path, "rb")
  if not f then return "" end
  local size = f:seek("end") or 0
  local start = 0
  if size > max_bytes then start = size - max_bytes end
  f:seek("set", start)
  local data = f:read("*a") or ""
  f:close()
  return data
end

local function write_file(path, content)
  local f, err = io.open(path, "wb")
  if not f then return nil, tostring(err) end
  local ok, werr = f:write(content)
  f:close()
  if not ok then return nil, tostring(werr) end
  return true
end

local function quote_posix(path)
  return "'" .. path:gsub("'", "'\\''") .. "'"
end

-- For Windows we always run the command from a generated .cmd file, so the
-- only thing that needs escaping is '%' (cmd would try to expand %FOO%).
local function quote_win(path)
  local p = path:gsub("%%", function() return "%%" end)
  return '"' .. p .. '"'
end

local function shell_quote(path)
  if M.is_win() then return quote_win(path) end
  return quote_posix(path)
end

function M.fmt_hms(seconds)
  seconds = math.floor(tonumber(seconds) or 0)
  local h = math.floor(seconds / 3600)
  local m = math.floor((seconds % 3600) / 60)
  local s = seconds % 60
  if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
  return string.format("%02d:%02d", m, s)
end

---------------------------------------------------------------------------
-- settings
---------------------------------------------------------------------------

function M.get(key)
  local v = reaper.GetExtState(SECTION, key)
  if v == nil or v == "" then return nil end
  return v
end

function M.put(key, value)
  reaper.SetExtState(SECTION, key, tostring(value or ""), true)
end

function M.settings()
  local s = {}
  for key, default in pairs(DEFAULTS) do
    local stored = M.get(key)
    if stored == nil then s[key] = default else s[key] = stored end
  end
  s.configured = (M.get("configured") == "1")
  return s
end

local function split_fields(str, sep, count)
  local out, pos = {}, 1
  for i = 1, count - 1 do
    local p = str:find(sep, pos, true)
    if not p then
      out[i] = str:sub(pos)
      pos = #str + 1
    else
      out[i] = str:sub(pos, p - 1)
      pos = p + #sep
    end
  end
  out[count] = str:sub(pos)
  return out
end

function M.first_run_message()
  reaper.MB(
    "MuScriptor for REAPER — first run.\n\n" ..
    "1) Install uv (or a plain Python with pip) and log in to Hugging Face:\n" ..
    "     uvx hf auth login\n" ..
    "2) Accept the model license at huggingface.co/MuScriptor\n" ..
    "3) Check the command template below (that one line is all the bridge needs).\n\n" ..
    "Default:\n  " .. DEFAULTS.template .. "\n\n" ..
    "Click OK to open the settings.", "MuScriptor", 0)
end

function M.instrument_names()
  return KNOWN_INSTRUMENTS
end

-- "timp drums" / "drums;timp" / "drums,timp" -> "timp,drums"; also returns the
-- tokens that resolve to nothing, and the ones that match several groups
-- (mirrors muscriptor's own resolution: exact name, else unique substring).
function M.normalize_instruments(text)
  local tokens = {}
  for token in tostring(text or ""):gmatch("[^%s,;]+") do
    tokens[#tokens + 1] = token
  end
  local unknown, ambiguous = {}, {}
  for _, token in ipairs(tokens) do
    local lower = token:lower()
    local exact, hits = false, {}
    for _, name in ipairs(KNOWN_INSTRUMENTS) do
      if name == lower then
        exact = true
        break
      end
      if name:find(lower, 1, true) then hits[#hits + 1] = name end
    end
    if not exact then
      if #hits > 1 then
        ambiguous[#ambiguous + 1] = string.format("%s (%s)", token,
          table.concat(hits, ", "))
      elseif #hits == 0 then
        unknown[#unknown + 1] = token
      end
    end
  end
  return table.concat(tokens, ","), unknown, ambiguous
end

function M.show_settings()
  local s = M.settings()
  local captions = table.concat({
    "timing (detect or project)",
    "quantize (0 or 1)",
    "grid: steps per beat",
    "fill gaps: beats",
    "render: item or master",
    "instruments: names",
    "velocity (off or audio)",
    "separate command",
    "command template",
    "extrawidth=620",
  }, ",")
  local defaults = table.concat({
    s.timing, s.quantize, s.grid, s.fill, s.source,
    (s.instruments or ""):gsub(",", " "), s.velocity or "off", s.demucs or DEFAULTS.demucs,
    s.template,
  }, ",")

  local ok, csv = reaper.GetUserInputs("MuScriptor — settings", 9, captions, defaults)
  if not ok then return false end

  local f = split_fields(csv or "", ",", 9)

  local timing = (f[1] or ""):lower():gsub("%s", "")
  if timing ~= "project" then timing = "detect" end

  local quantize = (f[2] == "1") and "1" or "0"

  local grid = (f[3] or ""):gsub("%s", "")
  if grid ~= "" then
    local n = tonumber(grid)
    if not n or n < 1 or n > 32 or n % 1 ~= 0 then grid = "" end
  end

  local fill = (f[4] or ""):gsub("%s", ""):gsub(",", ".")
  local fill_n = tonumber(fill)
  if not fill_n or fill_n < 0 then fill = "0" end

  local source = ((f[5] or ""):lower():gsub("%s", "") == "master") and "master" or "item"

  local template = f[9] or ""
  template = template:gsub("^%s+", ""):gsub("%s+$", "")

  local demucs = f[8] or ""
  demucs = demucs:gsub("^%s+", ""):gsub("%s+$", "")
  if demucs == "" then demucs = DEFAULTS.demucs end

  -- A comma typed into one of the earlier fields shifts everything after it,
  -- which is how a whole separator command ends up inside the template. Cross
  -- check the placeholders so a broken dialog result never gets saved.
  local problems = {}
  if not (template:find("{audio}", 1, true) and template:find("{midi}", 1, true)) then
    problems[#problems + 1] = "the command template must contain {audio} and {midi}"
  end
  if template:find("{outdir}", 1, true) then
    problems[#problems + 1] =
      "the command template contains {outdir} - that belongs to the separate command"
  end
  if not (demucs:find("{audio}", 1, true) and demucs:find("{outdir}", 1, true)) then
    problems[#problems + 1] = "the separate command must contain {audio} and {outdir}"
  end
  if demucs:find("{midi}", 1, true) then
    problems[#problems + 1] =
      "the separate command contains {midi} - that belongs to the command template"
  end

  if #problems > 0 then
    local message = table.concat(problems, "\n") .. "\n\nNothing was changed.\n\n" ..
      "Tip: keep commas out of the command fields (a comma in an earlier\n" ..
      "field shifts all the ones after it). If a command needs commas, put\n" ..
      "it in a .cmd/.sh file and point the field at that file."
    if s.configured then
      reaper.MB(message, "MuScriptor", 0)
      return false
    end
    template, demucs = DEFAULTS.template, DEFAULTS.demucs
  end

  local instruments, unknown, ambiguous = M.normalize_instruments(f[6])
  if #unknown > 0 or #ambiguous > 0 then
    local message = {}
    if #unknown > 0 then
      message[#message + 1] = "Unknown instrument(s): " .. table.concat(unknown, ", ")
    end
    if #ambiguous > 0 then
      message[#message + 1] = "Ambiguous, pick one of the names in brackets:\n  "
        .. table.concat(ambiguous, "\n  ")
    end
    message[#message + 1] = "\nThe previous list was kept.\n\nValid names:\n  "
      .. table.concat(KNOWN_INSTRUMENTS, ", ")
    reaper.MB(table.concat(message, "\n"), "MuScriptor", 0)
    instruments = s.instruments or ""
  end

  M.put("timing", timing)
  M.put("quantize", quantize)
  M.put("grid", grid)
  M.put("fill", fill)
  M.put("source", source)
  M.put("instruments", instruments)
  local velocity = (f[7] or ""):lower():gsub("%s", "")
  M.put("velocity", (velocity == "audio" or velocity == "1") and "audio" or "off")
  M.put("demucs", demucs)
  M.put("template", template)
  M.put("configured", "1") return true
end

---------------------------------------------------------------------------
-- tempo / bar line of the project at a given time
---------------------------------------------------------------------------

function M.project_timing(pos)
  if not (reaper.TimeMap2_GetDividedBpmAtTime and reaper.TimeMap2_timeToQN
          and reaper.TimeMap2_QNToTime and reaper.TimeMap_GetTimeSigAtTime) then
    return nil
  end
  local bpm = reaper.TimeMap2_GetDividedBpmAtTime(0, pos)
  if not bpm or bpm < 20 or bpm > 400 then return nil end

  local num, denom = reaper.TimeMap_GetTimeSigAtTime(0, pos)
  num = tonumber(num) or 4
  denom = tonumber(denom) or 4
  if denom <= 0 then denom = 4 end

  local beats_per_bar = num * 4 / denom        -- in quarter notes
  local rounded = math.floor(beats_per_bar + 0.5)
  -- muscriptor only writes n/4 time signatures: hand it one only when the
  -- project's meter really is n/4, otherwise leave the bar lines to it
  local bpb_int = nil
  if denom == 4 and math.abs(beats_per_bar - rounded) < 1e-6 then
    bpb_int = rounded
  end

  local qn = reaper.TimeMap2_timeToQN(0, pos)
  local bar_qn = math.floor(qn / beats_per_bar + 1e-9) * beats_per_bar
  local bar_time = reaper.TimeMap2_QNToTime(0, bar_qn)

  return {
    bpm = bpm,
    beats_per_bar = bpb_int,
    -- how far the item starts after the last project bar line, in seconds
    offset = pos - bar_time,
  }
end

---------------------------------------------------------------------------
-- command line
---------------------------------------------------------------------------

function M.substitute(template, audio, midi)
  local qa, qm = shell_quote(audio), shell_quote(midi)
  local t = template
  t = t:gsub('"{audio}"', function() return qa end)
  t = t:gsub('"{midi}"', function() return qm end)
  t = t:gsub("{audio}", function() return qa end)
  t = t:gsub("{midi}", function() return qm end)
  return t
end

function M.build_command(s, audio, midi, item_pos)
  local extra = {}

  if s.timing == "project" then
    local ctx = M.project_timing(item_pos)
    if ctx then
      -- Ask muscriptor for the project's own tempo and bar lines instead of a
      -- tempo map: nothing in the project changes and the bars stay on the grid.
      extra[#extra + 1] = "--detect-tempo false"
      extra[#extra + 1] = string.format("--bpm=%.6f", ctx.bpm)
      if ctx.beats_per_bar then
        extra[#extra + 1] = string.format("--beats-per-bar=%d", ctx.beats_per_bar)
      end
      extra[#extra + 1] = string.format("--first-downbeat=%.6f", -ctx.offset)
      extra[#extra + 1] = "--fixed-tempo"
    end
  end

  if s.quantize == "1" then
    extra[#extra + 1] = "--quantize"
    if s.grid ~= "" then extra[#extra + 1] = "--grid=" .. s.grid end
  end

  -- the model's only "prompt": a list of instrument groups it may decode
  if s.instruments and s.instruments ~= "" then
    extra[#extra + 1] = "--instruments=" .. s.instruments
  end

  local fill = tonumber(s.fill or "0")
  if fill and fill > 0 then
    extra[#extra + 1] = string.format("--fill-gaps=%g", fill)
  end

  local cmd = M.substitute(s.template, audio, midi)
  if #extra > 0 then cmd = cmd .. " " .. table.concat(extra, " ") end
  return cmd
end

-- `uvx ... muscriptor transcribe ...` -> `uvx ... muscriptor list-instruments`
function M.instruments_command(template)
  local base = tostring(template or ""):match("^(.-)%s+transcribe%s")
  if not base or base == "" then
    base = "uvx --python 3.12 muscriptor"
  end
  return base .. " list-instruments"
end

---------------------------------------------------------------------------
-- temp directories
---------------------------------------------------------------------------

-- Where the job directories (log, WAV, MIDI, launcher scripts) live.
-- REAPER's resource path may contain non-ASCII characters (a Cyrillic user
-- name on Windows, for instance), and not every file API on Windows likes
-- those, so a shared folder is preferred when it is writable: the whole
-- pipeline (Lua, cmd.exe, Python, PowerShell) is then plain ASCII.
function M.temp_root()
  local roots = {}
  local function add_ascii(path)
    if path and path ~= "" and not path:find("[^\32-\126]") then
      roots[#roots + 1] = path .. "/REAPER-MuScriptor"
    end
  end

  if M.is_win() then
    add_ascii(os.getenv("PROGRAMDATA"))
    add_ascii(os.getenv("TEMP"))
  else
    roots[#roots + 1] = "/tmp/REAPER-MuScriptor"
  end
  roots[#roots + 1] = reaper.GetResourcePath() .. "/MuScriptor"

  for _, root in ipairs(roots) do
    reaper.RecursiveCreateDirectory(root, 0)
    local probe = root .. "/.write-test"
    local f = io.open(probe, "wb")
    if f then
      f:close()
      os.remove(probe)
      return root
    end
  end
  return roots[#roots]
end

function M.new_job_dir()
  local stamp = os.date("%Y%m%d-%H%M%S")
  local dir
  for _ = 1, 20 do
    dir = string.format("%s/job-%s-%d", M.temp_root(), stamp, math.random(1000, 9999))
    if not reaper.file_exists(dir .. "/pid.txt") then break end
  end
  reaper.RecursiveCreateDirectory(dir, 0)
  return dir
end

---------------------------------------------------------------------------
-- audio: render one media item to a WAV file
---------------------------------------------------------------------------

local function find_rendered(dir, base)
  local ext = { ".wav", ".WAV", ".mp3", ".flac", ".aif", ".aiff", ".wv", ".ogg", ".opus", ".m4a" }
  for _, e in ipairs(ext) do
    local p = dir .. "/" .. base .. e
    if reaper.file_exists(p) then return p end
  end
  local i = 0
  while true do
    local name = reaper.EnumerateFiles(dir, i)
    if not name then break end
    if name:sub(1, #base) == base then return dir .. "/" .. name end
    i = i + 1
  end
  return nil
end

-- Renders `item` on its own (item/take FX, fades and playrate included) and
-- returns the path of the resulting audio file.
function M.render_item(item, out_dir, base)
  local proj = 0
  if not item or not reaper.ValidatePtr(item, "MediaItem*") then
    return nil, "the item no longer exists"
  end
  if (reaper.GetMediaItemInfo_Value(item, "B_MUTE") or 0) > 0.5 then
    return nil, "the item is muted"
  end
  local take = reaper.GetActiveTake(item)
  if not take then return nil, "the item has no active take" end
  if reaper.TakeIsMIDI(take) then return nil, "this is a MIDI item, not audio" end

  local saved_int, saved_str = {}, {}
  for _, k in ipairs(INT_KEYS) do
    saved_int[k] = reaper.GetSetProjectInfo(proj, k, 0, false)
  end
  for _, k in ipairs(STR_KEYS) do
    local _, v = reaper.GetSetProjectInfo_String(proj, k, "", false)
    saved_str[k] = v
  end

  local selected = {}
  for i = 0, reaper.CountSelectedMediaItems(proj) - 1 do
    selected[#selected + 1] = reaper.GetSelectedMediaItem(proj, i)
  end
  local cursor = reaper.GetCursorPosition()

  local ok, err = pcall(function()
    reaper.GetSetProjectInfo_String(proj, "RENDER_FILE", out_dir, true)
    reaper.GetSetProjectInfo_String(proj, "RENDER_PATTERN", base, true)

    local settings = math.floor(tonumber(saved_int.RENDER_SETTINGS) or 0)
    local bits = (M.get("source") == "master") and SOURCE_ITEMS_MASTER or SOURCE_ITEMS
    settings = (settings & ~SOURCE_MASK) | bits
    reaper.GetSetProjectInfo(proj, "RENDER_SETTINGS", settings, true)

    reaper.GetSetProjectInfo(proj, "RENDER_BOUNDSFLAG", 4, true) -- selected media items
    reaper.GetSetProjectInfo(proj, "RENDER_SRATE", 44100, true)
    reaper.GetSetProjectInfo(proj, "RENDER_CHANNELS", 2, true)
    reaper.GetSetProjectInfo(proj, "RENDER_TAILFLAG", 0, true)
    reaper.GetSetProjectInfo(proj, "RENDER_NORMALIZE", 0, true)
    reaper.GetSetProjectInfo_String(proj, "RENDER_FORMAT", "evaw", true) -- WAV, default settings

    reaper.SelectAllMediaItems(proj, false)
    reaper.SetMediaItemSelected(item, true)
    reaper.UpdateArrange()

    reaper.Main_OnCommand(RENDER_ACTION, 0)
  end)

  -- restore everything we touched, even if the render call failed
  for _, k in ipairs(INT_KEYS) do
    reaper.GetSetProjectInfo(proj, k, saved_int[k] or 0, true)
  end
  for _, k in ipairs(STR_KEYS) do
    reaper.GetSetProjectInfo_String(proj, k, saved_str[k] or "", true)
  end
  reaper.SelectAllMediaItems(proj, false)
  for _, it in ipairs(selected) do reaper.SetMediaItemSelected(it, true) end
  reaper.SetEditCurPos(cursor, false, false)
  reaper.UpdateArrange()

  if not ok then return nil, "render failed: " .. tostring(err) end

  local file = find_rendered(out_dir, base)
  if not file then
    return nil, "REAPER produced no render (check the render settings / the action 42230)"
  end
  return file
end

---------------------------------------------------------------------------
-- background process
---------------------------------------------------------------------------

function M.start_job(dir, cmd)
  local native = M.is_win() and dir:gsub("/", "\\") or dir

  if M.is_win() then
    local ok, err = write_file(dir .. "/job.cmd", table.concat({
      "@echo off",
      -- the file is UTF-8, and the paths in the command may be non-ASCII
      "chcp 65001 >nul",
      -- with redirected output Python falls back to the ANSI code page and dies
      -- on the model's "×"/"→" in its own log lines; force UTF-8 for it
      'set "PYTHONUTF8=1"',
      'set "PYTHONIOENCODING=utf-8"',
      -- %~dp0 comes from the (Unicode) command line, so it survives any
      -- non-ASCII character in the resource path
      'cd /d "%~dp0"',
      cmd .. ' >"out.log" 2>&1',
      -- capture the code before anything else can overwrite it, and pass it on
      -- (a plain "echo %ERRORLEVEL%" would report the echo's own 0)
      'set "MUSCRIPTOR_CODE=%ERRORLEVEL%"',
      '>"exit.txt" echo %MUSCRIPTOR_CODE%',
      "exit /b %MUSCRIPTOR_CODE%",
      "",
    }, "\r\n"))
    if not ok then return nil, "cannot write job.cmd: " .. tostring(err) end

    ok, err = write_file(dir .. "/job.ps1", table.concat({
      "$ErrorActionPreference = 'Continue'",
      -- $PSScriptRoot instead of a literal path: this file stays pure ASCII,
      -- whatever the (possibly non-ASCII) resource path is
      "$dir = $PSScriptRoot",
      "$env:MUSCRIPTOR_JOB_CMD = Join-Path $dir 'job.cmd'",
      "Set-Content -LiteralPath (Join-Path $dir 'pid.txt') -Value $PID -Encoding ascii",
      "& cmd.exe /c '\"\"%MUSCRIPTOR_JOB_CMD%\"\"'",
      "$code = $LASTEXITCODE",
      "if ($null -eq $code) { $code = 1 }",
      "Set-Content -LiteralPath (Join-Path $dir 'exit.txt') -Value $code -Encoding ascii",
      "",
    }, "\r\n"))
    if not ok then return nil, "cannot write job.ps1: " .. tostring(err) end

    -- start /b: no extra console window; -WindowStyle Hidden: keep PowerShell quiet
    os.execute('start "" /b powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "'
      .. (dir .. "/job.ps1"):gsub("/", "\\") .. '"')
  else
    local ok, err = write_file(dir .. "/job.sh", table.concat({
      "#!/bin/sh",
      "export PYTHONUTF8=1",
      "export PYTHONIOENCODING=utf-8",
      "cd " .. quote_posix(native) .. " || exit 1",
      "echo $$ > pid.txt",
      cmd .. " >out.log 2>&1",
      "echo $? > exit.txt",
      "",
    }, "\n"))
    if not ok then return nil, "cannot write job.sh: " .. tostring(err) end

    os.execute("sh " .. quote_posix(dir .. "/job.sh") .. " >/dev/null 2>&1 &")
  end

  return true
end

function M.job_state(dir)
  local exit = M.read_file(dir .. "/exit.txt")
  if exit ~= nil then
    local code = exit:match("(-?%d+)")
    return "done", code and tonumber(code) or -1
  end
  return "running"
end

function M.kill_job(dir)
  local pid = M.read_file(dir .. "/pid.txt")
  pid = pid and pid:match("%d+")
  if not pid then return false end
  if M.is_win() then
    os.execute('taskkill /F /T /PID ' .. pid .. ' >nul 2>&1')
  else
    os.execute("pkill -TERM -P " .. pid .. " >/dev/null 2>&1; kill -TERM " .. pid
      .. " >/dev/null 2>&1")
  end
  return true
end

---------------------------------------------------------------------------
-- MIDI back into the project
---------------------------------------------------------------------------

-- muscriptor records in a marker how far the score had to be shifted so that
-- bar 1 lands on a downbeat. The audio starts that many seconds after tick 0.
function M.read_bar_offset(path)
  local data = M.read_file(path)
  if not data then return 0 end
  local at = data:find(BAR_OFFSET_MARKER, 1, true)
  if not at then return 0 end
  local rest = data:sub(at + #BAR_OFFSET_MARKER)
  local number = rest:match("^%-?%d+%.?%d*")
  return tonumber(number) or 0
end

-- Inserts the MIDI as new tracks/items, with `target_pos` (seconds) as the
-- score's tick 0. `audio_path` is the rendered WAV, used to derive velocities
-- when the settings ask for it.
--
-- REAPER's own MIDI import (reaper.InsertMedia) is not used on purpose: with a
-- file that carries markers/tempo (muscriptor always writes a bar-offset
-- marker) it pops a modal "MIDI File Import" dialog and imports nothing when
-- driven from a script. So the file is parsed here and the items are built
-- directly, which also gives one track per instrument.
function M.import_midi(path, target_pos, settings, audio_path)
  local midi, err = M.parse_midi(path)
  if not midi then return nil, err end

  local note_count = 0
  for _, track in ipairs(midi.tracks) do note_count = note_count + #track.notes end
  if note_count == 0 then return nil, "the MIDI file contains no notes" end

  -- muscriptor writes every note at velocity 100 (the model has no dynamics);
  -- optionally take the level of the audio around each onset instead
  local groups = {}
  for _, track in ipairs(midi.tracks) do
    local group = { name = track.name, notes = {} }
    for _, note in ipairs(track.notes) do
      note.start_s = M.midi_seconds(note.start_tick, midi)
      note.end_s = M.midi_seconds(note.end_tick, midi)
      group.notes[#group.notes + 1] = note
    end
    groups[#groups + 1] = group
  end
  if settings and settings.velocity == "audio" and audio_path then
    M.note_velocities(audio_path, groups)
  end

  local proj = 0
  reaper.Undo_BeginBlock2(proj)
  reaper.PreventUIRefresh(1)

  local ok, thrown = pcall(function()
    -- in "detect" mode the recorded tempo map becomes the project's, so the
    -- bar lines end up on the music rather than on the old grid
    if settings and settings.timing == "detect" then
      M.apply_tempo_map(midi, target_pos)
    end

    reaper.SelectAllMediaItems(proj, false)

    for _, track in ipairs(midi.tracks) do
      local finish = 0
      for _, note in ipairs(track.notes) do
        if note.end_s > finish then finish = note.end_s end
      end

      local index = reaper.CountTracks(proj)
      reaper.InsertTrackAtIndex(index, false)
      local tr = reaper.GetTrack(proj, index)
      if tr and track.name and track.name ~= "" then
        reaper.GetSetMediaTrackInfo_String(tr, "P_NAME", track.name, true)
      end

      local item = tr and reaper.CreateNewMIDIItemInProj(tr, target_pos, target_pos + finish + 0.5, false)
      local take = item and reaper.GetActiveTake(item)
      if take then
        local channel = track.channel or 0
        if track.program then
          reaper.MIDI_InsertCC(take, false, false, 0, 0xC0, channel, track.program, 0)
        end
        for _, note in ipairs(track.notes) do
          local start_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, target_pos + note.start_s)
          local end_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, target_pos + note.end_s)
          if end_ppq <= start_ppq then end_ppq = start_ppq + 1 end
          reaper.MIDI_InsertNote(take, false, false, start_ppq, end_ppq,
            note.channel or channel, note.pitch, note.velocity, true)
        end
        reaper.MIDI_Sort(take)
        reaper.SetMediaItemSelected(item, true)
      end
    end
  end)

  reaper.PreventUIRefresh(-1)
  reaper.Undo_EndBlock2(proj, "MuScriptor: import transcription", -1)
  reaper.UpdateArrange()

  if not ok then return nil, tostring(thrown) end
  return true
end

---------------------------------------------------------------------------
-- MIDI file parsing
---------------------------------------------------------------------------

local function read_u16(s, p)
  return s:byte(p) * 256 + s:byte(p + 1)
end

local function read_u32(s, p)
  local a, b, c, d = s:byte(p, p + 3)
  if not d then return nil end
  return ((a * 256 + b) * 256 + c) * 256 + d
end

local function read_vlq(s, p)
  local value = 0
  while true do
    local byte = s:byte(p)
    if not byte then return value, p end
    p = p + 1
    value = value * 128 + (byte % 128)
    if byte < 128 then break end
  end
  return value, p
end

-- Seconds of a MIDI tick, through the tempo map of the file.
function M.midi_seconds(tick, midi)
  local division = midi.division
  local seconds, last_tick, microseconds = 0, 0, midi.tempos[1].us
  for _, change in ipairs(midi.tempos) do
    if change.tick > tick then break end
    seconds = seconds + (change.tick - last_tick) * microseconds / (division * 1000000)
    last_tick, microseconds = change.tick, change.us
  end
  return seconds + (tick - last_tick) * microseconds / (division * 1000000)
end

function M.parse_midi(path)
  local data = M.read_file(path)
  if not data then return nil, "cannot read " .. tostring(path) end
  if data:sub(1, 4) ~= "MThd" then return nil, "not a Standard MIDI File" end

  local header_len = read_u32(data, 5)
  if not header_len then return nil, "truncated MIDI header" end
  local track_count = read_u16(data, 11)
  local division = read_u16(data, 13)
  if division == 0 or division >= 0x8000 then
    return nil, "unsupported MIDI time division"
  end

  local p = 9 + header_len
  local tracks, tempos, meter = {}, {}, nil

  for _ = 1, track_count do
    if data:sub(p, p + 3) ~= "MTrk" then break end
    local length = read_u32(data, p + 4)
    if not length then break end
    local stop = p + 8 + length
    p = p + 8

    local track = { notes = {}, name = nil, program = nil, channel = nil }
    local tick, status = 0, nil
    local open = {}

    while p < stop do
      local delta
      delta, p = read_vlq(data, p)
      tick = tick + delta
      local byte = data:byte(p)
      if not byte then break end

      if byte == 0xFF then
        local meta = data:byte(p + 1)
        local mlen
        mlen, p = read_vlq(data, p + 2)
        local body = data:sub(p, p + mlen - 1)
        p = p + mlen
        status = nil
        if meta == 0x03 then
          track.name = body
        elseif meta == 0x51 and mlen == 3 then
          local a, b, c = body:byte(1, 3)
          if a then
            tempos[#tempos + 1] = { tick = tick, us = a * 65536 + b * 256 + c }
          end
        elseif meta == 0x58 and mlen >= 2 then
          local num, den = body:byte(1, 2)
          if num and num > 0 then meter = { num = num, den = 2 ^ den } end
        end
      elseif byte == 0xF0 or byte == 0xF7 then
        local mlen
        mlen, p = read_vlq(data, p + 1)
        p = p + mlen
        status = nil
      else
        if byte >= 0x80 then
          status = byte
          p = p + 1
        end
        if not status then break end

        local kind = math.floor(status / 16)
        local channel = status % 16

        if kind == 0x9 or kind == 0x8 then
          local pitch, velocity = data:byte(p), data:byte(p + 1)
          p = p + 2
          if pitch and velocity then
            local key = channel * 128 + pitch
            if kind == 0x9 and velocity > 0 then
              open[key] = { tick = tick, velocity = velocity, pitch = pitch, channel = channel }
              if not track.channel then track.channel = channel end
            else
              local started = open[key]
              if started then
                track.notes[#track.notes + 1] = {
                  start_tick = started.tick,
                  end_tick = math.max(tick, started.tick + 1),
                  pitch = pitch,
                  velocity = started.velocity,
                  channel = channel,
                }
                open[key] = nil
              end
            end
          end
        elseif kind == 0xC then
          track.program = data:byte(p)
          if not track.channel then track.channel = channel end
          p = p + 1
        elseif kind == 0xD then
          p = p + 1
        else
          p = p + 2
        end
      end
    end

    -- notes that never got a note-off
    for _, started in pairs(open) do
      track.notes[#track.notes + 1] = {
        start_tick = started.tick,
        end_tick = math.max(tick, started.tick + 1),
        pitch = started.pitch,
        velocity = started.velocity,
        channel = started.channel,
      }
    end

    p = stop
    if #track.notes > 0 then tracks[#tracks + 1] = track end
  end

  table.sort(tempos, function(a, b) return a.tick < b.tick end)
  if #tempos == 0 or tempos[1].tick > 0 then
    table.insert(tempos, 1, { tick = 0, us = 500000 })
  end

  return { division = division, tracks = tracks, tempos = tempos, meter = meter }
end

-- Puts the transcription's tempo map on the project, starting at `target`.
function M.apply_tempo_map(midi, target)
  if #midi.tempos < 2 then return end
  for index, change in ipairs(midi.tempos) do
    local time = target + M.midi_seconds(change.tick, midi)
    local num, den = 0, 0
    if index == 1 and midi.meter then
      num, den = midi.meter.num, midi.meter.den
    end
    pcall(reaper.SetTempoTimeSigMarker, 0, -1, time, -1, -1,
      60000000 / change.us, num, den, false)
  end
end

---------------------------------------------------------------------------
-- velocities from the audio
---------------------------------------------------------------------------

-- Minimal RIFF/WAVE reader for what REAPER writes (16/24/32-bit PCM and
-- 32-bit float). Anything else returns nil and velocities are left as they are.
local function read_wav(path)
  local data = M.read_file(path)
  if not data or #data < 44 or data:sub(1, 4) ~= "RIFF" or data:sub(9, 12) ~= "WAVE" then
    return nil
  end

  local p, fmt, datapos, datalen = 13, nil, nil, nil
  while p + 7 <= #data do
    local id = data:sub(p, p + 3)
    local size = string.unpack("<I4", data, p + 4)
    if id == "fmt " then
      local tag, channels, rate = string.unpack("<I2I2I4", data, p + 8)
      local bits = string.unpack("<I2", data, p + 22)
      if tag == 0xFFFE then tag = string.unpack("<I2", data, p + 32) end
      fmt = { tag = tag, channels = channels, rate = rate, bits = bits }
    elseif id == "data" then
      datapos, datalen = p + 8, size
      break
    end
    p = p + 8 + size + (size % 2)
  end

  if not fmt or not datapos or fmt.channels < 1 or fmt.rate < 1 then return nil end
  local bytes = math.floor(fmt.bits / 8)
  if bytes < 1 then return nil end
  local frame_bytes = bytes * fmt.channels
  local available = #data - datapos + 1
  local frames = math.floor(math.min(datalen, available) / frame_bytes)
  if frames < 1 then return nil end

  return {
    data = data, datapos = datapos, frames = frames, rate = fmt.rate,
    channels = fmt.channels, bits = fmt.bits, bps = bytes, tag = fmt.tag,
  }
end

-- One sample of the file, mixed to mono, as a float.
local function sample_at(wav, frame)
  local i = wav.datapos + frame * wav.bps * wav.channels
  local data = wav.data
  if wav.tag == 3 and wav.bps == 4 then
    return string.unpack("<f", data, i)
  elseif wav.bps == 3 then
    local b1, b2, b3 = data:byte(i, i + 2)
    local v = b1 + b2 * 256 + b3 * 65536
    if v >= 8388608 then v = v - 16777216 end
    return v / 8388608
  elseif wav.bps == 2 then
    return string.unpack("<i2", data, i) / 32768
  end
  return string.unpack("<i4", data, i) / 2147483648
end

-- Second-order band-pass (RBJ cookbook), used to look only at the frequency
-- range an instrument lives in: on a mastered mix the broadband level is the
-- same everywhere, its band is not.
local function biquad(fc, q, rate)
  local w0 = 2 * math.pi * fc / rate
  local alpha = math.sin(w0) / (2 * q)
  local a0 = 1 + alpha
  return {
    b0 = alpha / a0, b1 = 0, b2 = -alpha / a0,
    a1 = -2 * math.cos(w0) / a0, a2 = (1 - alpha) / a0,
  }
end

-- Where an instrument's energy is, roughly, by the name muscriptor gives the
-- track ("clean electric guitar", "electric bass", "drums", ...).
local function instrument_band(name)
  local n = tostring(name or ""):lower()
  if n:find("bass", 1, true) or n:find("contrabass", 1, true)
    or n:find("timpani", 1, true) or n:find("tuba", 1, true)
    or n:find("bassoon", 1, true) then
    return { fc = 110, q = 0.8 }
  end
  if n:find("drum", 1, true) or n:find("percussion", 1, true)
    or n:find("cymbal", 1, true) or n:find("orchestra_hit", 1, true) then
    return { fc = 2800, q = 0.7 }
  end
  if n:find("piano", 1, true) or n:find("organ", 1, true)
    or n:find("guitar", 1, true) or n:find("harp", 1, true)
    or n:find("string", 1, true) or n:find("synth", 1, true)
    or n:find("voice", 1, true) then
    return { fc = 700, q = 0.6 }
  end
  if n:find("flute", 1, true) or n:find("sax", 1, true)
    or n:find("trumpet", 1, true) or n:find("horn", 1, true)
    or n:find("trombone", 1, true) or n:find("clarinet", 1, true)
    or n:find("oboe", 1, true) then
    return { fc = 1400, q = 0.8 }
  end
  return { fc = 900, q = 0.6 }
end

-- Peak of `window` seconds of the signal after `start_s`, filtered to the band.
local function band_peak(wav, start_s, band, window, stride)
  local rate = wav.rate / stride
  local f = biquad(band.fc, band.q, rate)
  local first = math.floor((start_s or 0) * wav.rate)
  local last = math.min(wav.frames - 1, first + math.floor((window or 0.05) * wav.rate))
  if first < 0 then first = 0 end

  local x1, x2, y1, y2, peak = 0, 0, 0, 0, 0
  local frame = first
  while frame <= last do
    local x = sample_at(wav, frame)
    local y = f.b0 * x + f.b1 * x1 + f.b2 * x2 - f.a1 * y1 - f.a2 * y2
    x2, x1 = x1, x
    y2, y1 = y1, y
    if y < 0 then y = -y end
    if y > peak then peak = y end
    frame = frame + stride
  end
  return peak
end

-- Velocities 40..127 for every note, from the level of the audio in the band
-- its instrument occupies, right after the onset. The scale is computed per
-- instrument (per MIDI track); groups too small for a range of their own fall
-- back to the range of the whole item. When a track has no measurable
-- dynamics at all (a limited master, say) its notes are left at the model's
-- velocity instead of inventing a curve.
function M.note_velocities(audio_path, groups)
  local wav = read_wav(audio_path)
  if not wav then return nil, "cannot read the rendered WAV" end

  local stride = 4
  local level_db = {}
  local function levels_for(group)
    local band = instrument_band(group.name)
    local values = {}
    for i, note in ipairs(group.notes) do
      local peak = band_peak(wav, note.start_s, band, 0.05, stride)
      if peak < 1e-6 then peak = 1e-6 end
      values[i] = 20 * math.log(peak, 10)
    end
    return values
  end

  local everything = {}
  for _, group in ipairs(groups) do
    local values = levels_for(group)
    level_db[group] = values
    for i = 1, #values do everything[#everything + 1] = values[i] end
  end
  if #everything == 0 then return nil, "no notes" end

  local function range(values)
    local sorted = {}
    for i = 1, #values do sorted[#sorted + 1] = values[i] end
    local n = #sorted
    if n == 0 then return nil end
    table.sort(sorted)
    local lo = sorted[math.max(1, math.floor((n - 1) * 0.05) + 1)]
    local hi = sorted[math.min(n, math.floor((n - 1) * 0.95) + 1)]
    return lo, hi
  end

  local global_lo, global_hi = range(everything)
  local done = 0
  for _, group in ipairs(groups) do
    local values = level_db[group]
    local lo, hi = range(values)
    if not lo or #values < 10 then lo, hi = global_lo, global_hi end
    if lo and hi and hi - lo >= 4 then
      for i, note in ipairs(group.notes) do
        local t = (values[i] - lo) / (hi - lo)
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
        note.velocity = math.floor(40 + 87 * t + 0.5)
        done = done + 1
      end
    end
  end

  if done == 0 then
    return 0, "the audio has no measurable dynamics"
  end
  return done
end

---------------------------------------------------------------------------
-- source separation helpers
---------------------------------------------------------------------------

-- separator command line: {audio} and {outdir}
function M.separate_command(s, audio, outdir)
  local template = (s and s.demucs) or DEFAULTS.demucs
  local qa, qo = shell_quote(audio), shell_quote(outdir)
  local t = template
  t = t:gsub('"{audio}"', function() return qa end)
  t = t:gsub('"{outdir}"', function() return qo end)
  t = t:gsub("{audio}", function() return qa end)
  t = t:gsub("{outdir}", function() return qo end)
  return t
end

-- every .wav under `dir`, a few levels deep
function M.find_wavs(dir, depth)
  depth = depth or 3
  local found, i = {}, 0
  while true do
    local name = reaper.EnumerateFiles(dir, i)
    if not name then break end
    if name:lower():match("%.wav$") then found[#found + 1] = dir .. "/" .. name end
    i = i + 1
  end
  if depth > 1 then
    local s = 0
    while true do
      local sub = reaper.EnumerateSubdirectories(dir, s)
      if not sub then break end
      for _, path in ipairs(M.find_wavs(dir .. "/" .. sub, depth - 1)) do
        found[#found + 1] = path
      end
      s = s + 1
    end
  end
  return found
end

-- drums, bass, guitar, piano, other, vocals, then whatever else
function M.stem_name(path)
  local name = tostring(path):match("[^/\\]+$") or tostring(path)
  return (name:gsub("%.[^.]*$", ""))
end

function M.stem_rank(path)
  local order = { drums = 1, bass = 2, guitar = 3, piano = 4, other = 5, vocals = 6 }
  return order[M.stem_name(path):lower()] or 99
end

function M.copy_file(src, dst)
  local input = io.open(src, "rb")
  if not input then return nil, "cannot read " .. tostring(src) end
  local output = io.open(dst, "wb")
  if not output then
    input:close()
    return nil, "cannot write " .. tostring(dst)
  end
  while true do
    local chunk = input:read(1024 * 1024)
    if not chunk then break end
    local ok, err = output:write(chunk)
    if not ok then
      input:close()
      output:close()
      return nil, tostring(err)
    end
  end
  input:close()
  output:close()
  return true
end

-- insert audio as its own track at `position`
function M.import_audio(path, position, name)
  local proj = 0
  local before = {}
  for i = 0, reaper.CountMediaItems(proj) - 1 do
    before[reaper.GetMediaItem(proj, i)] = true
  end
  reaper.SetEditCurPos(position, false, false)
  reaper.PreventUIRefresh(1)
  local ok, err = pcall(reaper.InsertMedia, path, 1)
  reaper.PreventUIRefresh(-1)
  if not ok then return nil, tostring(err) end

  local item
  for i = 0, reaper.CountMediaItems(proj) - 1 do
    local candidate = reaper.GetMediaItem(proj, i)
    if not before[candidate] then
      item = candidate
      break
    end
  end
  if not item then return nil, "REAPER did not import " .. tostring(path) end

  reaper.SetMediaItemInfo_Value(item, "D_POSITION", position)
  local track = reaper.GetMediaItem_Track(item)
  if track and name and name ~= "" then
    reaper.GetSetMediaTrackInfo_String(track, "P_NAME", name, true)
  end
  reaper.UpdateArrange()
  return item
end

-- A quick sanity check of the stored commands, so a mis-filled settings dialog
-- fails with a clear message instead of rendering and running nonsense.
-- Returns nil when everything looks usable.
function M.check_commands(s)
  s = s or M.settings()
  local problems = {}
  local template = tostring(s.template or "")
  local demucs = tostring(s.demucs or "")

  if not (template:find("{audio}", 1, true) and template:find("{midi}", 1, true)) then
    problems[#problems + 1] = "command template: {audio} and/or {midi} are missing"
  end
  if template:find("{outdir}", 1, true) then
    problems[#problems + 1] = "command template contains {outdir} (that is the separate command)"
  end
  if demucs ~= "" then
    if not (demucs:find("{audio}", 1, true) and demucs:find("{outdir}", 1, true)) then
      problems[#problems + 1] = "separate command needs {audio} and {outdir}"
    end
    if demucs:find("{midi}", 1, true) then
      problems[#problems + 1] = "separate command contains {midi} (that is the command template)"
    end
  end

  if #problems == 0 then return nil end
  return "MuScriptor is not configured correctly:\n\n  " .. table.concat(problems, "\n  ")
    .. "\n\nOpen MuScriptor Settings and fix the fields."
end

-- Housekeeping: the rendered WAV and the separator's raw output are only
-- needed until the result is imported, and they are large (tens of MB each).
function M.remove_file(path)
  if path and path ~= "" then os.remove(path) end
end

function M.remove_dir(path)
  if not path or path == "" then return end
  if M.is_win() then
    os.execute('rmdir /s /q "' .. path:gsub("/", "\\") .. '" >nul 2>&1')
  else
    os.execute("rm -rf " .. quote_posix(path) .. " >/dev/null 2>&1")
  end
end

return M

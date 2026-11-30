--[[
  MuScriptor Transcribe.lua
  Action for REAPER: transcribe the selected media item(s) with MuScriptor
  (https://github.com/muscriptor/muscriptor) and import the MIDI back under
  the audio, aligned in time.

  Install: put this file, "MuScriptor Settings.lua", "MuScriptor Instruments.lua",
  "MuScriptor Separate.lua", "mu_core.lua" and "mu_ui.lua" in
  <REAPER resource>/Scripts/MuScriptor/, then add this file to the Action List
  (Actions -> Show action list -> New action -> Load ReaScript).
]]

local _, script_path = reaper.get_action_context()
local script_dir = (tostring(script_path or "")):match("^(.*)[/\\][^/\\]*$")
  or reaper.GetResourcePath()

local core, ui
do
  local ok, mod = pcall(dofile, script_dir .. "/mu_core.lua")
  if not ok or type(mod) ~= "table" then
    reaper.MB("mu_core.lua was not found next to this script.\n\n" .. tostring(mod),
      "MuScriptor", 0)
    return
  end
  core = mod
  local ok2, mod2 = pcall(dofile, script_dir .. "/mu_ui.lua")
  if not ok2 or type(mod2) ~= "table" then
    reaper.MB("mu_ui.lua was not found next to this script.\n\n" .. tostring(mod2),
      "MuScriptor", 0)
    return
  end
  ui = mod2
end

local MAX_RUN_SECONDS = 3 * 3600

local S = {
  items = {},
  idx = 0,
  phase = "idle",
  cancelled = false,
  errors = {},
  item = nil,
  item_pos = 0,
  label = "",
  dir = nil,
  audio = nil,
  midi = nil,
  log = nil,
  t0 = 0,
}

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------

local function item_label(item, index)
  local take = reaper.GetActiveTake(item)
  if take then
    local _, name = reaper.GetSetMediaItemTakeInfo_String(take, "P_NAME", "", false)
    if not name or name == "" then
      local src = reaper.GetMediaItemTake_Source(take)
      if src then
        local file = reaper.GetMediaSourceFileName(src, "")
        name = tostring(file or ""):match("[^/\\]+$")
      end
    end
    if name and name ~= "" then return name end
  end
  return string.format("item %d", index or 0)
end

local step

local function finish(reason)
  ui.quit()
  reaper.UpdateArrange()

  if reason == "cancel" then
    reaper.MB("MuScriptor: cancelled.", "MuScriptor", 0)
  end
  if #S.errors > 0 then
    local msg = table.concat(S.errors, "\n\n")
    reaper.ShowConsoleMsg("\n--- MuScriptor ---\n" .. msg .. "\n")
    reaper.MB(msg, "MuScriptor", 0)
  end
end

local function finish_item(code)
  if code ~= 0 or not reaper.file_exists(S.midi) then
    return false, string.format(
      "muscriptor failed on \"%s\" (exit code %s).\nLog: %s\n\n%s",
      S.label, tostring(code), S.log, core.read_tail(S.log, 1500))
  end
  local offset = core.read_bar_offset(S.midi)
  local target = S.item_pos - offset
  local ok, err = core.import_midi(S.midi, target, core.settings(), S.audio)
  if not ok then
    return false, string.format("Could not import the MIDI for \"%s\": %s",
      S.label, tostring(err))
  end
  -- the rendered WAV was only needed until now
  core.remove_file(S.audio)
  return true
end

local function poll()
  if S.phase ~= "run" then return end

  local state, code = core.job_state(S.dir)
  local st = ui.state
  st.elapsed = reaper.time_precise() - S.t0
  st.log_text = core.read_tail(S.log, 3000)
  ui.draw()

  if st.cancel_requested then
    core.kill_job(S.dir)
    S.cancelled = true
    return finish("cancel")
  end

  if state == "done" and (code == nil or code == -1) then
    -- Set-Content truncates the file before writing it, so a poll can catch it
    -- empty. Give it a moment, but do not wait forever either.
    S.empty_exit = (S.empty_exit or 0) + 1
    if S.empty_exit < 60 then return reaper.defer(poll) end
  end

  if state == "done" then
    S.phase = "idle"
    local ok, err = finish_item(code)
    if not ok then S.errors[#S.errors + 1] = err end
    return step()
  end

  if st.elapsed > MAX_RUN_SECONDS then
    core.kill_job(S.dir)
    S.errors[#S.errors + 1] = "Timed out after 3 hours; the process was killed."
    return step()
  end

  -- PowerShell writes pid.txt before anything else: if it never appears, the
  -- launcher itself did not start (execution policy, antivirus, ...).
  if not S.launch_checked and st.elapsed > 45 then
    S.launch_checked = true
    if not core.read_file(S.dir .. "/pid.txt") and not core.read_file(S.dir .. "/exit.txt") then
      S.errors[#S.errors + 1] = string.format(
        "The background launcher did not start for \"%s\".\nJob directory: %s",
        S.label, S.dir)
      return step()
    end
  end

  reaper.defer(poll)
end

step = function()
  while true do
    if S.cancelled then return finish("cancel") end

    S.idx = S.idx + 1
    local item = S.items[S.idx]
    if not item then return finish("done") end

    if not reaper.ValidatePtr(item, "MediaItem*") then
      S.errors[#S.errors + 1] = "A selected item disappeared; skipped."
    else
      S.item = item
      S.label = item_label(item, S.idx)
      S.item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
      S.dir = core.new_job_dir()
      S.audio = S.dir .. "/item.wav"
      S.midi = S.dir .. "/out.mid"
      S.log = S.dir .. "/out.log"

      ui.state.title = string.format("%d / %d  ·  %s", S.idx, #S.items, S.label)
      ui.state.status = "rendering the item to WAV..."
      ui.state.log_text = ""
      ui.draw()

      local audio, render_err = core.render_item(item, S.dir, "item")
      if not audio then
        S.errors[#S.errors + 1] = string.format("Could not render \"%s\": %s",
          S.label, tostring(render_err))
      else
        S.audio = audio
        local cmd = core.build_command(core.settings(), S.audio, S.midi, S.item_pos)
        local ok, job_err = core.start_job(S.dir, cmd)
        if not ok then
          S.errors[#S.errors + 1] = string.format(
            "Could not start muscriptor for \"%s\": %s", S.label, tostring(job_err))
        else
          ui.state.status = "transcribing with muscriptor..."
          S.phase = "run"
          S.launch_checked = false
          S.empty_exit = nil
          S.t0 = reaper.time_precise()
          reaper.defer(poll)
          return
        end
      end
    end
  end
end

local function main()
  local settings = core.settings()
  if not settings.configured then
    core.first_run_message()
    core.show_settings()
    return
  end

  local problem = core.check_commands(settings)
  if problem then
    reaper.MB(problem, "MuScriptor", 0)
    return
  end

  local count = reaper.CountSelectedMediaItems(0)
  if count == 0 then
    reaper.MB("Select one or more audio items first.", "MuScriptor", 0)
    return
  end

  S.items = {}
  for i = 0, count - 1 do
    S.items[#S.items + 1] = reaper.GetSelectedMediaItem(0, i)
  end

  ui.init("MuScriptor for REAPER")
  ui.state.title = string.format("0 / %d", #S.items)
  ui.state.status = "preparing..."
  ui.draw()

  step()
end

main()

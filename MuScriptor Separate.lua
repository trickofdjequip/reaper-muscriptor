--[[
  MuScriptor Separate.lua
  Action for REAPER: split the selected audio item(s) into stems with Demucs
  (drums / bass / guitar / piano / other / vocals) and drop them on new tracks,
  aligned with the original.

  Stems are saved next to the project ("MuScriptor stems/<item name>/") when the
  project has been saved, otherwise in the job folder under
  %ProgramData%\REAPER-MuScriptor.

  Transcribing a stem afterwards gives better results than a mix: the model
  hears one instrument, and the velocity measurement becomes exact.

  Install next to "MuScriptor Transcribe.lua" and add it to the Action List.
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

local MAX_RUN_SECONDS = 2 * 3600

local S = {
  items = {},
  idx = 0,
  phase = "idle",
  cancelled = false,
  errors = {},
  label = "",
  item_pos = 0,
  dir = nil,
  audio = nil,
  outdir = nil,
  log = nil,
  t0 = 0,
}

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

local function safe_name(name)
  return (tostring(name):gsub('[\\/:*?"<>|]+', "_"):gsub("^%s+", ""):gsub("%s+$", ""))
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

local function import_stems()
  local wavs = core.find_wavs(S.outdir, 3)
  if #wavs == 0 then
    return false, "the separator produced no WAV files (see the log)"
  end
  table.sort(wavs, function(a, b)
    local ra, rb = core.stem_rank(a), core.stem_rank(b)
    if ra ~= rb then return ra < rb end
    return a < b
  end)

  local _, project_dir = reaper.GetProjectPath("")
  local dest = S.dir .. "/stems_kept"
  if project_dir and project_dir ~= "" then
    dest = project_dir .. "/MuScriptor stems/" .. safe_name(S.label)
  end
  reaper.RecursiveCreateDirectory(dest, 0)

  reaper.Undo_BeginBlock2(0)
  reaper.SelectAllMediaItems(0, false)
  local imported, problems = 0, {}
  for _, path in ipairs(wavs) do
    local name = core.stem_name(path)
    local target = dest .. "/" .. name .. ".wav"
    local copied = core.copy_file(path, target)
    local file = copied and target or path
    local item, err = core.import_audio(file, S.item_pos, name)
    if item then
      imported = imported + 1
      reaper.SetMediaItemSelected(item, true)
    else
      problems[#problems + 1] = string.format("%s: %s", name, tostring(err))
    end
  end
  reaper.Undo_EndBlock2(0, "MuScriptor: import stems", -1)
  reaper.UpdateArrange()

  if imported == 0 then
    return false, "no stem could be imported:\n" .. table.concat(problems, "\n")
  end
  -- stems are kept (the project may reference them); the separator's own
  -- output and the rendered WAV are not needed any more
  core.remove_dir(S.outdir)
  core.remove_file(S.audio)
  reaper.ShowConsoleMsg(string.format("MuScriptor: %d stem(s) for %s\n  %s\n",
    imported, S.label, dest))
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
    S.empty_exit = (S.empty_exit or 0) + 1
    if S.empty_exit < 60 then return reaper.defer(poll) end
  end

  if state == "done" then
    S.phase = "importing"
    ui.state.status = "importing the stems..."
    ui.draw()
    if code ~= 0 then
      S.errors[#S.errors + 1] = string.format(
        "separation failed on \"%s\" (exit code %s).\nLog: %s\n\n%s",
        S.label, tostring(code), S.log, core.read_tail(S.log, 1500))
    else
      local ok, err = import_stems()
      if not ok then S.errors[#S.errors + 1] = err end
    end
    S.phase = "idle"
    return step()
  end

  if st.elapsed > MAX_RUN_SECONDS then
    core.kill_job(S.dir)
    S.errors[#S.errors + 1] = "Timed out after 2 hours; the process was killed."
    return step()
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
      S.label = item_label(item, S.idx)
      S.item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
      S.dir = core.new_job_dir()
      S.audio = S.dir .. "/item.wav"
      S.outdir = S.dir .. "/stems"
      S.log = S.dir .. "/out.log"

      ui.state.title = string.format("%d / %d  ·  %s", S.idx, #S.items, S.label)
      ui.state.status = "rendering the item to WAV..."
      ui.state.log_text = ""
      ui.draw()

      local settings = core.settings()
      local audio, render_err = core.render_item(item, S.dir, "item")
      if not audio then
        S.errors[#S.errors + 1] = string.format("Could not render \"%s\": %s",
          S.label, tostring(render_err))
      else
        S.audio = audio
        reaper.RecursiveCreateDirectory(S.outdir, 0)
        local cmd = core.separate_command(settings, S.audio, S.outdir)
        local ok, job_err = core.start_job(S.dir, cmd)
        if not ok then
          S.errors[#S.errors + 1] = string.format(
            "Could not start the separator for \"%s\": %s", S.label, tostring(job_err))
        else
          ui.state.status = "separating with Demucs (the first run downloads the model)..."
          S.phase = "run"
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
    reaper.MB("Select one or more audio items to split into stems.", "MuScriptor", 0)
    return
  end

  S.items = {}
  for i = 0, count - 1 do
    S.items[#S.items + 1] = reaper.GetSelectedMediaItem(0, i)
  end

  ui.init("MuScriptor — stems")
  ui.state.title = string.format("0 / %d", #S.items)
  ui.state.status = "preparing..."
  ui.draw()

  step()
end

main()

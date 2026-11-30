--[[
  MuScriptor Instruments.lua
  Action for REAPER: ask muscriptor which instrument groups it knows, so the
  "instruments" field of the settings can be filled in.

  Runs `<command from the settings template> list-instruments` and shows the
  names both in a message box and in the REAPER console (where the text can be
  selected and copied).

  Install next to "MuScriptor Transcribe.lua" and add it to the Action List.
]]

local _, script_path = reaper.get_action_context()
local script_dir = (tostring(script_path or "")):match("^(.*)[/\\][^/\\]*$")
  or reaper.GetResourcePath()

local ok, core = pcall(dofile, script_dir .. "/mu_core.lua")
if not ok or type(core) ~= "table" then
  reaper.MB("mu_core.lua was not found next to this script.\n\n" .. tostring(core),
    "MuScriptor", 0)
  return
end

local command = core.instruments_command(core.settings().template)
local raw = reaper.ExecProcess(command, 180000)
if not raw then
  reaper.MB("Could not run:\n" .. command .. "\n\nSee the README (uv, PATH).",
    "MuScriptor", 0)
  return
end

-- ExecProcess gives "<exit code>\n<output>"
local code, body = tostring(raw):match("^(%-?%d+)\r?\n(.*)$")
body = (body or tostring(raw)):gsub("\r", ""):gsub("%s+$", "")
if code ~= "0" or body == "" then
  reaper.MB("list-instruments failed (exit " .. tostring(code) .. ").\n\n" ..
    body, "MuScriptor", 0)
  return
end

local names = {}
for line in body:gmatch("[^\n]+") do
  if not line:match("^warning:") then names[#names + 1] = line end
end

reaper.ShowConsoleMsg("\nMuScriptor instruments (put them in the 'instruments' field, space separated):\n")
for _, name in ipairs(names) do reaper.ShowConsoleMsg(name .. "\n") end
reaper.MB("Instrument groups muscriptor knows (" .. #names .. "):\n\n" ..
  table.concat(names, ", "), "MuScriptor", 0)

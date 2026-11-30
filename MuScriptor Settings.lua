--[[
  MuScriptor Settings.lua
  Action for REAPER: edit the settings of the MuScriptor bridge
  (timing mode, quantize, grid, gap filling, render source, command template).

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

core.show_settings()

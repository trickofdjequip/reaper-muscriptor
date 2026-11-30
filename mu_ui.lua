--[[
  mu_ui.lua — the little progress window shared by the MuScriptor actions.

      local ui = require("mu_ui")     -- actually dofile(), see below
      ui.init("MuScriptor for REAPER")
      ui.state.title  = "1 / 2 · bass.wav"
      ui.state.status = "transcribing..."
      ui.state.log_text = "..."
      ui.state.elapsed  = 12.5
      ui.draw()
      if ui.state.cancel_requested then ... end
      ui.quit()

  Closing the window does not stop the job; Esc or the Cancel button sets
  state.cancel_requested.
]]

local M = {}

M.state = {
  inited = false,
  closed = false,
  title = "",
  status = "",
  log_text = "",
  elapsed = 0,
  cancel_requested = false,
}

local function fmt_time(seconds)
  seconds = math.floor(tonumber(seconds) or 0)
  local h = math.floor(seconds / 3600)
  local m = math.floor((seconds % 3600) / 60)
  local s = seconds % 60
  if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
  return string.format("%02d:%02d", m, s)
end

local function poll_keys()
  local S = M.state
  if not S.inited or S.closed then return end
  if (gfx.w or 0) <= 0 or (gfx.h or 0) <= 0 then
    S.closed = true
    gfx.quit()
    return
  end
  while true do
    local c = gfx.getchar()
    if not c or c == 0 then break end
    if c == 27 then S.cancel_requested = true end
    if c == -1 then
      S.closed = true
      gfx.quit()
      return
    end
  end
end

local function fit(text, max_width)
  text = tostring(text or ""):gsub("[\r\n\t]+", " ")
  if #text > 400 then text = text:sub(1, 400) .. "..." end
  if gfx.measurestr(text) <= max_width then return text end
  while #text > 0 do
    text = text:sub(1, -2)
    if gfx.measurestr(text .. "...") <= max_width then return text .. "..." end
  end
  return ""
end

function M.init(title)
  local S = M.state
  if S.inited or S.closed then return end
  gfx.init(title or "MuScriptor", 680, 250, 0, 320, 260)
  S.inited = true
end

function M.quit()
  local S = M.state
  if S.inited and not S.closed then gfx.quit() end
  S.inited = false
  S.closed = true
end

function M.draw()
  local S = M.state
  if not S.inited or S.closed then return end
  poll_keys()
  if S.closed then return end

  local w, h = gfx.w, gfx.h

  gfx.set(0.09, 0.09, 0.10, 1)
  gfx.rect(0, 0, w, h, 1)

  gfx.set(1.00, 0.76, 0.25, 1)
  gfx.setfont(1, "Arial", 20, 1)
  gfx.x, gfx.y = 18, 14
  gfx.drawstr("MuScriptor")

  gfx.set(0.72, 0.72, 0.76, 1)
  gfx.setfont(2, "Arial", 15, 0)
  gfx.x, gfx.y = 138, 19
  gfx.drawstr(fit(S.title, w - 158))

  gfx.set(0.92, 0.92, 0.94, 1)
  gfx.setfont(3, "Arial", 16, 0)
  gfx.x, gfx.y = 18, 48
  gfx.drawstr(fit(S.status, w - 36))

  gfx.set(0.55, 0.60, 0.66, 1)
  gfx.setfont(4, "Courier New", 14, 0)
  local lines = {}
  for line in (S.log_text or ""):gmatch("[^\r\n]+") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  local max_lines = math.max(1, math.floor((h - 78 - 56) / 18))
  local y = 78
  for i = math.max(1, #lines - max_lines + 1), #lines do
    gfx.x, gfx.y = 18, y
    gfx.drawstr(fit(lines[i], w - 36))
    y = y + 18
  end

  local bw, bh = 118, 30
  local bx, by = 18, h - bh - 14
  local hover = gfx.mouse_x >= bx and gfx.mouse_x <= bx + bw
    and gfx.mouse_y >= by and gfx.mouse_y <= by + bh
  gfx.set(hover and 0.62 or 0.34, 0.16, 0.16, 1)
  gfx.rect(bx, by, bw, bh, 1)
  gfx.set(0.96, 0.93, 0.93, 1)
  gfx.setfont(5, "Arial", 15, 0)
  gfx.x, gfx.y = bx + 31, by + 7
  gfx.drawstr("Cancel")
  if hover and (gfx.mouse_cap & 1) == 1 then S.cancel_requested = true end

  gfx.set(0.45, 0.45, 0.50, 1)
  gfx.setfont(6, "Arial", 14, 0)
  gfx.x, gfx.y = bx + bw + 16, by + 8
  gfx.drawstr("Esc cancels  ·  " .. fmt_time(S.elapsed))

  gfx.update()
end

return M

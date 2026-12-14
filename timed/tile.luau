--!nonstrict
-- Timed control-center tile: active while an activity is running. Click stops
-- it or resumes the latest one, right click opens the panel.

local function render(status)
  local running = status ~= nil and status.running == true
  shortcut.setLabel(running and "Tracking" or "Timed")
  shortcut.setIcon("clock", "clock-off")
  shortcut.setActive(running)
end

noctalia.state.watch("status", render)
render(noctalia.state.get("status"))

function onClick()
  noctalia.state.set("cmd", { op = "toggle", seq = noctalia.nowMs() })
end

function onRightClick()
  noctalia.togglePanel("jon4hz/timed:panel")
end

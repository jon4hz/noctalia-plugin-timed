--!nonstrict
-- Timed bar widget: a clock, today's worked time and a ring filling toward the
-- daily target. Highlighted while an activity is running and marked as an
-- error while logged out. The tooltip has the details. Click opens the panel,
-- right click stops the running activity or resumes the latest one.

local T = require("./lib/timed.luau")

local RING_SIZE = 13

local status = noctalia.state.get("status") or {}
local day = noctalia.state.get("day") or {}

local function tooltip(running)
  if status.loggedIn == false then
    return "Not logged in"
  end
  local rows = { { "Status", "No activity running" } }
  if status.running then
    rows = { { "Task", status.label }, { "Running for", T.formatDuration(running) } }
    if status.comment ~= "" then
      table.insert(rows, 2, { "Comment", status.comment })
    end
  end
  for _, row in ipairs(T.dayRows(day, running)) do
    table.insert(rows, row)
  end
  if day.balance and day.balanceDate then
    table.insert(rows, { "Balance as of", day.balanceDate })
  end
  return rows
end

local function render()
  -- Without a color the glyph and label follow the bar's own foreground.
  local glyph, color = "clock", nil
  if status.loggedIn == false then
    glyph, color = "clock-exclamation", "error"
  elseif status.running then
    glyph, color = "clock-play", "tertiary"
  end
  local running = status.running and math.max(0, os.time() - status.startTs) or 0
  local worked = day.worked and day.worked + running
  local target = day.target or 0
  local vertical = barWidget.isVertical()

  local children = { ui.glyph({ name = glyph, color = color }) }
  if noctalia.getConfig("show_label") then
    table.insert(children, ui.label({ text = worked and T.formatDuration(worked) or "Timed", color = color }))
  end
  if worked and target > 0 and not vertical then
    table.insert(children, ui.ring({
      progress = math.min(1, worked / target),
      thickness = 2,
      width = RING_SIZE,
      height = RING_SIZE,
      fill = worked >= target and "tertiary" or "primary",
    }))
  end
  barWidget.render((vertical and ui.column or ui.row)({ gap = vertical and 2 or 6, align = "center" }, children))
  barWidget.setTooltip(tooltip(running))
end

noctalia.state.watch("status", function(value)
  status = value or {}
  render()
end)

noctalia.state.watch("day", function(value)
  day = value or {}
  render()
end)

-- Keeps the worked time and the tooltip fresh.
function update()
  noctalia.setUpdateInterval(60000)
  render()
end

function onClick()
  noctalia.togglePanel("jon4hz/timed:panel")
end

function onRightClick()
  noctalia.state.set("cmd", { op = "toggle", seq = noctalia.nowMs() })
end

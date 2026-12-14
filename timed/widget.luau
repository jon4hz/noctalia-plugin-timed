--!nonstrict
-- Timed bar widget: a clock and "Timed", highlighted while an activity is
-- running and marked as an error while logged out. Click opens the panel.

local T = require("./lib/timed.luau")

local status = noctalia.state.get("status") or {}

local function render()
  local color = "on_surface"
  if status.loggedIn == false then
    color = "error"
  elseif status.running then
    color = "tertiary"
  end
  barWidget.setGlyph("clock")
  barWidget.setText(noctalia.getConfig("show_label") and "Timed" or "")
  barWidget.setColor(color)
  barWidget.setGlyphColor(color)

  if status.loggedIn == false then
    barWidget.setTooltip("Not logged in")
  elseif status.running then
    local rows = {
      { "Task", status.label },
      { "Running for", T.formatDuration(os.time() - status.startTs) },
    }
    if status.comment ~= "" then
      table.insert(rows, 2, { "Comment", status.comment })
    end
    barWidget.setTooltip(rows)
  else
    barWidget.setTooltip("No activity running")
  end
end

noctalia.state.watch("status", function(value)
  status = value or {}
  render()
end)

-- Keeps the tooltip's duration fresh.
function update()
  noctalia.setUpdateInterval(60000)
  render()
end

function onClick()
  noctalia.togglePanel("jon4hz/timed:panel")
end

--!nonstrict
-- Pure helpers shared by the service and the panel: formatting, JSON:API
-- payloads and response handling. No host calls, so tests/timed_test.luau can
-- run this file under a plain Luau interpreter.

local M = {}

function M.taskToString(task)
  if not task then
    return ""
  end
  return `{task.customerName} > {task.projectName} > {task.taskName}`
end

-- "HH:MM:SS" -> seconds since midnight
function M.parseTime(text)
  local h, m, s = string.match(text or "", "^(%d+):(%d+):?(%d*)")
  return (tonumber(h) or 0) * 3600 + (tonumber(m) or 0) * 60 + (tonumber(s) or 0)
end

function M.formatDuration(seconds)
  local h = seconds // 3600
  local m = (seconds % 3600) // 60
  return h > 0 and `{h}h {m}m` or `{m}m`
end

function M.formatElapsed(seconds)
  seconds = math.max(0, seconds)
  local h = seconds // 3600
  local m = (seconds % 3600) // 60
  local s = seconds % 60
  if h > 0 then
    return `{h}h {m}m {s}s`
  elseif m > 0 then
    return `{m}m {s}s`
  end
  return `{s}s`
end

-- Local wall-clock date and time for a unix timestamp, as Timed expects them.
function M.date(ts)
  return os.date("%Y-%m-%d", ts)
end

function M.time(ts)
  return os.date("%H:%M:%S", ts)
end

local function dayNumber(date)
  local y, m, d = string.match(date, "^(%d+)-(%d+)-(%d+)")
  return os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 }) // 86400
end

-- Unix timestamp of a local date + time. Derived from `now` instead of
-- os.time(table) so it does not depend on how the interpreter treats the table's
-- timezone. Only used to display elapsed time and time the long-activity
-- reminder; payloads always send the original date/time strings.
-- ponytail: off by the DST shift for an activity that spans a DST change.
function M.startTs(date, fromTime, now)
  local days = dayNumber(M.date(now)) - dayNumber(date)
  return now - M.parseTime(M.time(now)) - days * 86400 + M.parseTime(fromTime)
end

-- Request body for creating (id == nil) or updating an activity. A nil toTime
-- is left out, which the backend treats as "still running".
function M.payload(id, fromTime, toTime, comment, date, taskId, userId)
  return {
    data = {
      id = id,
      type = "activities",
      attributes = {
        ["from-time"] = fromTime,
        ["to-time"] = toTime,
        comment = comment,
        date = date,
      },
      relationships = {
        task = { data = { type = "tasks", id = taskId } },
        user = { data = { type = "users", id = userId } },
      },
    },
  }
end

-- The task of the single running activity, from the response's `included`.
function M.taskFromIncluded(included)
  local task = { customerId = 0, customerName = "", projectId = 0, projectName = "", taskId = 0, taskName = "" }
  for _, inc in ipairs(included or {}) do
    if inc.type == "customers" then
      task.customerId, task.customerName = inc.id, inc.attributes.name
    elseif inc.type == "projects" then
      task.projectId, task.projectName = inc.id, inc.attributes.name
    elseif inc.type == "tasks" then
      task.taskId, task.taskName = inc.id, inc.attributes.name
    end
  end
  return task
end

local function relId(inc, name)
  local rel = inc.relationships and inc.relationships[name]
  return rel and rel.data and rel.data.id
end

-- Today's activities grouped by task + comment with summed durations.
-- Returns the rows in first-seen order and the total seconds.
function M.groupToday(response, nowSeconds)
  local included = {}
  for _, inc in ipairs(response.included or {}) do
    included[`{inc.type}:{inc.id}`] = inc
  end

  local rows, byKey, total = {}, {}, 0
  for _, activity in ipairs(response.data or {}) do
    local attrs = activity.attributes
    local taskId = activity.relationships.task.data.id
    local comment = attrs.comment or ""
    local key = `{taskId}:{comment}`
    local row = byKey[key]
    if not row then
      row = { taskId = taskId, comment = comment, seconds = 0, active = false }
      byKey[key] = row
      table.insert(rows, row)
    end
    local from = M.parseTime(attrs["from-time"])
    local to = attrs["to-time"]
    if to then
      row.seconds += math.max(0, M.parseTime(to) - from)
    else
      row.active = true
      row.seconds += math.max(0, nowSeconds - from)
    end
  end

  for _, row in ipairs(rows) do
    total += row.seconds
    local task = included[`tasks:{row.taskId}`]
    local projectId = task and relId(task, "project")
    local project = projectId and included[`projects:{projectId}`]
    local customerId = project and relId(project, "customer")
    local customer = customerId and included[`customers:{customerId}`]
    row.task = {
      customerId = customer and customerId or 0,
      customerName = customer and customer.attributes.name or "",
      projectId = projectId or 0,
      projectName = project and project.attributes.name or "",
      taskId = row.taskId,
      taskName = task and task.attributes.name or "",
    }
    local names = {}
    for _, name in ipairs({ row.task.customerName, row.task.projectName, row.task.taskName }) do
      if name ~= "" then
        table.insert(names, name)
      end
    end
    local duration = row.active and "active" or M.formatDuration(row.seconds)
    row.label = `[{duration}] {row.comment ~= "" and row.comment or table.concat(names, " > ")}`
  end
  return rows, total
end

-- Non-archived customers/projects/tasks as { id, name } for the pickers.
-- Customers are sorted by name with "Adfinis" first, like the GNOME extension.
function M.entries(data, sortCustomers)
  local list = {}
  for _, item in ipairs(data or {}) do
    if not item.attributes.archived then
      table.insert(list, { id = item.id, name = item.attributes.name })
    end
  end
  if sortCustomers then
    table.sort(list, function(a, b)
      if (a.name == "Adfinis") ~= (b.name == "Adfinis") then
        return a.name == "Adfinis"
      end
      return a.name < b.name
    end)
  end
  return list
end

-- Appends the task unless one with the same task id is already saved.
function M.addTask(tasks, task)
  for _, saved in ipairs(tasks) do
    if tostring(saved.taskId) == tostring(task.taskId) then
      return false
    end
  end
  table.insert(tasks, task)
  return true
end

return M

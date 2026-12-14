--!nonstrict
-- Timed panel: a thin client of service.luau. It renders the state the service
-- publishes and sends commands back through the `cmd` state key.
--
-- Views: "main" (the activity with its start/stop button, then the saved and
-- frequent tasks, or an overview of today), "comment" (the comment prompt before an activity
-- starts), "manage" (account, ordering saved tasks) and "add" (the customer >
-- project > task drill-down).

local T = require("./lib/timed.luau")

local RADIUS = 12
local RING_SIZE = 44

local view = "main"
local status: any = {}
local tasks = {}
local today: any = { status = "loading" }
local day: any = {} -- today's worked time, target and balance
local frequent = nil -- most reported tasks, nil until first loaded
local selected = nil -- the task the next activity starts on
local tab = "tasks" -- "tasks" | "frequent" | "overview"
local hovered = nil -- key of the list row under the pointer
local filter = ""
local filterKey = 0
local comment = ""
local commentKey = 0

-- Add-task drill-down: customer -> project -> task. Each list is { id, name }
-- entries, or nil while it loads.
local customers, projects, taskOptions = nil, nil, nil
local pickedCustomer, pickedProject = nil, nil
local addFilter = ""
local addKey = 0
local MAX_ROWS = 50 -- keeps renders cheap with hundreds of customers

local render, openAdd

local function send(op, args)
  args = args or {}
  args.op = op
  args.seq = noctalia.nowMs() -- makes repeated commands distinct values
  noctalia.state.set("cmd", args)
end

local function show(name)
  view = name
  hovered = nil
  render()
end

---- building blocks

-- The host keeps a reused control's last `enabled` value when the prop is left
-- out, so a button taking the place of a disabled one would stay grayed out.
local function button(props)
  if props.enabled == nil then
    props.enabled = true
  end
  return ui.button(props)
end

local function sectionTitle(text)
  return ui.label({ text = text, fontWeight = "medium", color = "on_surface_variant" })
end

local function caption(text, color)
  return ui.label({ text = text, fontSize = 12, color = color or "on_surface_variant", maxLines = 1 })
end

-- Title row of a view that replaces the main one, with its back button.
local function pageHeader(text, backTo)
  return ui.row({ align = "center", gap = 4 }, {
    button({
      glyph = "chevron-left",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Back",
      onClick = function()
        show(backTo)
      end,
    }),
    ui.label({ text = text, fontSize = 16, fontWeight = "bold", flexGrow = 1, maxLines = 1 }),
  })
end

local function empty(glyph, text)
  return ui.column({ align = "center", gap = 8, padding = 24 }, {
    ui.glyph({ name = glyph, size = 28, color = "on_surface_variant" }),
    ui.label({ text = text, color = "on_surface_variant", textAlign = "center", maxLines = 3 }),
  })
end

local function chip(text, color)
  return ui.row({ align = "center", paddingH = 8, paddingV = 2, radius = 999, fill = `{color}/0.15` }, {
    ui.label({ text = text, fontSize = 12, color = color }),
  })
end

-- "Customer › Project", with the task appended when asked for.
local function taskPath(task, withTask)
  local names = {}
  for _, name in ipairs({ task.customerName or "", task.projectName or "", withTask and task.taskName or "" }) do
    if name ~= "" then
      table.insert(names, name)
    end
  end
  return table.concat(names, " › ")
end

-- A list entry: a title over an optional subtitle, with trailing nodes.
-- Containers have no hover look of their own, so the hovered key is tracked
-- and the row repainted. props: key, title, subtitle, trailing, selected,
-- enabled, tooltip, onClick.
local function listRow(props)
  local key = props.key
  local clickable = props.onClick ~= nil and props.enabled ~= false
  local text = { ui.label({ text = props.title, fontWeight = "medium", maxLines = 1 }) }
  if props.subtitle and props.subtitle ~= "" then
    table.insert(text, caption(props.subtitle))
  end
  local children = { ui.column({ flexGrow = 1, gap = 1 }, text) }
  for _, node in ipairs(props.trailing or {}) do
    table.insert(children, node)
  end

  local fill = nil
  if props.selected then
    fill = "primary/0.15"
  elseif clickable and hovered == key then
    fill = "surface_container"
  end
  return ui.row({
    key = key,
    align = "center",
    gap = 8,
    paddingH = 10,
    paddingV = 6,
    radius = 8,
    fill = fill,
    opacity = props.enabled == false and 0.5 or 1,
    tooltip = props.tooltip,
    onClick = clickable and props.onClick or nil,
    onHover = clickable and function(state)
      if state == "true" then
        hovered = key
      elseif hovered == key then
        hovered = nil
      else
        return
      end
      render()
    end or nil,
  }, children)
end

---- main view

-- A dot color and a line saying what the service is doing.
local function statusLine()
  if status.login then
    return "secondary", `Confirm the code {status.login.userCode} in your browser`
  elseif status.loggedIn == false then
    return "error", "Not logged in"
  elseif status.running then
    return "primary", `Tracking since {os.date("%H:%M", status.startTs)}`
  end
  return "on_surface_variant", "Not tracking"
end

local function mainHeader()
  local dot, text = statusLine()
  return ui.row({ align = "center", gap = 4 }, {
    ui.column({ flexGrow = 1, gap = 2 }, {
      ui.label({ text = "Timed", fontSize = 16, fontWeight = "bold" }),
      ui.row({ align = "center", gap = 6 }, {
        ui.box({ width = 8, height = 8, radius = 4, fill = dot }),
        caption(text),
      }),
    }),
    button({
      glyph = "settings",
      variant = "ghost",
      tooltip = "Manage tasks and account",
      onClick = function()
        show("manage")
      end,
    }),
  })
end

-- A card asking for the login, or nil.
local function accountNotice()
  local text, label, onClick
  if status.login then
    text, label = "Waiting for the login in your browser.", "Open"
    onClick = function()
      noctalia.runAsync({ "xdg-open", status.login.url })
    end
  elseif status.loggedIn == false then
    text, label = "Log in to track your time.", "Login"
    onClick = function()
      send("login")
    end
  else
    return nil
  end
  return ui.row({ align = "center", gap = 10, paddingH = 12, paddingV = 8, radius = RADIUS, fill = "surface_container" }, {
    ui.glyph({ name = "login", color = status.login and "secondary" or "error" }),
    ui.label({ text = text, flexGrow = 1, maxLines = 2, fontSize = 13 }),
    button({ text = label, variant = "primary", controlSize = "sm", onClick = onClick }),
  })
end

local function promptComment(task)
  selected = task
  comment = ""
  commentKey += 1
  show("comment")
end

-- Today's worked time in a ring toward the target.
local function hero(runningSeconds)
  local fmt = T.formatDuration
  local worked = (day.worked or 0) + runningSeconds
  local target = day.target or 0
  local detail = "today"
  if day.worked then
    detail = target > 0 and `of {fmt(target)} today` or "worked today"
  end
  return ui.row({ align = "center", gap = 12, padding = 12, radius = RADIUS, fill = "surface_container" }, {
    ui.ring({
      progress = target > 0 and math.min(1, worked / target) or 0,
      thickness = 5,
      width = RING_SIZE,
      height = RING_SIZE,
      fill = target > 0 and worked >= target and "tertiary" or "primary",
      track = "on_surface/0.1",
    }),
    ui.column({ flexGrow = 1, gap = 0 }, {
      ui.label({ text = day.worked and fmt(worked) or "–", fontSize = 22, fontWeight = "bold" }),
      caption(detail),
    }),
  })
end

-- The running activity, or what the start button will start, with that button.
local function activityCard(running, runningSeconds)
  local task, kicker, text, trailing = nil, "Nothing to resume", "", nil
  if running then
    task, kicker, text = status.task, "Now tracking", status.comment or ""
    trailing = ui.label({ text = T.formatElapsed(runningSeconds), fontSize = 15, fontWeight = "bold", color = "primary" })
  elseif selected then
    task, kicker = selected, "Selected"
  elseif status.last then
    task, kicker, text = status.last.task, "Latest activity", status.last.comment or ""
  end

  local lines = { caption(kicker, running and "primary" or nil) }
  if task then
    table.insert(lines, ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = task.taskName or status.label or "", fontWeight = "bold", flexGrow = 1, maxLines = 1 }),
      trailing,
    }))
    table.insert(lines, caption(taskPath(task)))
  else
    table.insert(lines, ui.label({ text = "Pick a task below", fontWeight = "bold", maxLines = 1 }))
  end
  if text ~= "" then
    table.insert(lines, ui.row({ align = "center", gap = 6 }, {
      ui.glyph({ name = "message", size = 12, color = "on_surface_variant" }),
      ui.label({ text = text, fontSize = 13, flexGrow = 1, maxLines = 2 }),
    }))
  end

  -- The button spans the card's width under the text: beside it, it squeezed
  -- the task name and floated at mid-height.
  return ui.column({ gap = 10, padding = 12, radius = RADIUS, fill = "surface_container" }, {
    ui.column({ gap = 3 }, lines),
    button({
      text = running and "Stop tracking" or (not selected and status.last) and "Resume" or "Start tracking",
      glyph = running and "player-stop" or "player-play",
      variant = running and "outline" or "primary",
      controlSize = "sm",
      enabled = running or selected ~= nil or status.last ~= nil,
      onClick = function()
        if running then
          send("stop")
        elseif selected then
          promptComment(selected)
        else
          send("toggle") -- resumes the latest activity
        end
      end,
    }),
  })
end

local function tile(label, value, valueColor, extra)
  return ui.column({ flexGrow = 1, gap = 4, padding = 10, radius = RADIUS, fill = "surface_container" }, {
    caption(label),
    ui.label({ text = value, fontSize = 15, fontWeight = "bold", color = valueColor, maxLines = 1 }),
    extra,
  })
end

-- What is left of today's target, and the worktime balance. nil without either.
local function tiles(runningSeconds)
  local nodes = {}
  local target = day.target or 0
  if day.worked and target > 0 then
    local left = target - day.worked - runningSeconds
    if left > 0 then
      table.insert(nodes, tile("Left today", T.formatDuration(left)))
    else
      table.insert(nodes, tile("Overtime today", "+" .. T.formatDuration(-left), "tertiary"))
    end
  end
  if day.balance then
    local color = day.balance < 0 and "error" or "tertiary"
    local asOf = day.balanceDate and caption(`as of {day.balanceDate}`) or nil
    table.insert(nodes, tile("Balance", T.formatSigned(day.balance), color, asOf))
  end
  return #nodes > 0 and ui.row({ gap = 8 }, nodes) or nil
end

-- Saved tasks matching the filter, in saved order.
local function filteredTasks()
  if filter == "" then
    return tasks
  end
  local matches = {}
  for _, task in ipairs(tasks) do
    if noctalia.fuzzyScore(filter, T.taskToString(task)) then
      table.insert(matches, task)
    end
  end
  return matches
end

local function taskList(list, prefix)
  local rows = {}
  for _, task in ipairs(list) do
    local key = `{prefix}-{task.taskId}`
    table.insert(rows, listRow({
      key = key,
      title = task.taskName,
      subtitle = taskPath(task),
      trailing = hovered == key and { ui.glyph({ name = "player-play", size = 14, color = "primary" }) } or nil,
      -- Like the GNOME extension: stop the running activity before picking another task.
      enabled = not status.running,
      selected = selected ~= nil and selected.taskId == task.taskId,
      onClick = function()
        promptComment(task)
      end,
    }))
  end
  return rows
end

local function taskRows()
  if #tasks == 0 then
    return { empty("list-check", "No saved tasks yet. Add some under Manage, or pick one under Frequent.") }
  end
  local matches = filteredTasks()
  if #matches == 0 then
    return { empty("search", "No task matches the filter") }
  end
  return taskList(matches, "task")
end

local function frequentRows()
  if not frequent then
    return { empty("loader", "Loading...") }
  elseif #frequent == 0 then
    return { empty("chart-bar", "No tasks reported in the last 60 days") }
  end
  return taskList(frequent, "frequent")
end

-- Today's activities; click one to resume it.
local function todayRows()
  if today.status == "loading" then
    return { empty("loader", "Loading...") }
  elseif today.status == "error" then
    return { empty("alert-triangle", "Failed to load activities") }
  elseif not today.items or #today.items == 0 then
    return { empty("calendar", "No activities today") }
  end
  local rows = {}
  for index, item in ipairs(today.items) do
    local hasComment = item.comment ~= ""
    local duration = ui.label({ text = T.formatDuration(item.seconds), fontWeight = "bold" })
    table.insert(rows, listRow({
      key = `today-{index}`,
      title = hasComment and item.comment or item.task.taskName,
      subtitle = taskPath(item.task, hasComment),
      trailing = { item.active and chip("running", "primary") or duration },
      tooltip = "Resume this activity",
      onClick = function()
        send("start", { task = item.task, comment = item.comment, resumed = true })
      end,
    }))
  end
  table.insert(rows, ui.separator({}))
  table.insert(rows, ui.row({ align = "center", paddingH = 10, paddingV = 4 }, {
    ui.label({ text = "Total", color = "on_surface_variant", flexGrow = 1 }),
    ui.label({ text = today.total, fontWeight = "bold" }),
  }))
  return rows
end

local function tabBar()
  local function tabButton(name, text)
    return button({
      text = text,
      flexGrow = 1,
      controlSize = "sm",
      variant = tab == name and "secondary" or "ghost",
      onClick = function()
        tab = name
        hovered = nil
        if name == "frequent" then
          send("fetchFrequent")
        end
        render()
      end,
    })
  end
  return ui.row({ gap = 4, padding = 3, radius = RADIUS, fill = "surface_container" }, {
    tabButton("tasks", "Tasks"),
    tabButton("frequent", "Frequent"),
    tabButton("overview", "Overview"),
  })
end

-- Today's progress, the balance and today's activities.
local function overviewRows(runningSeconds)
  local rows = { hero(runningSeconds) }
  table.insert(rows, tiles(runningSeconds))
  table.insert(rows, sectionTitle("Today's activities"))
  for _, row in ipairs(todayRows()) do
    table.insert(rows, row)
  end
  return rows
end

local function mainView()
  local running = status.running == true
  local runningSeconds = running and math.max(0, os.time() - status.startTs) or 0
  local children = { mainHeader() }
  table.insert(children, accountNotice()) -- inserting nil adds nothing
  table.insert(children, activityCard(running, runningSeconds))
  table.insert(children, tabBar())

  if tab == "tasks" and #tasks > 0 then
    table.insert(children, ui.input({
      key = `filter-{filterKey}`,
      placeholder = "Filter tasks...",
      controlSize = "sm",
      focus = true,
      enabled = not running,
      onChange = function(text)
        filter = text
        render()
      end,
      -- Enter picks the first match.
      onSubmit = function()
        local first = filteredTasks()[1]
        if first and not running then
          promptComment(first)
        end
      end,
    }))
  end
  local rows
  if tab == "overview" then
    rows = overviewRows(runningSeconds)
  else
    rows = tab == "frequent" and frequentRows() or taskRows()
  end
  -- Keyed per tab so each list keeps its own scroll position.
  local overview = tab == "overview"
  table.insert(children, ui.scroll({ key = `list-{tab}`, flexGrow = 1, gap = overview and 8 or 2 }, rows))
  return children
end

---- comment view

local function submitComment(text)
  send("start", { task = selected, comment = noctalia.string.trim(text or comment) })
  show("main")
end

local function commentView()
  return {
    pageHeader("New activity", "main"),
    ui.column({ gap = 3, padding = 12, radius = RADIUS, fill = "surface_container" }, {
      caption("Task"),
      ui.label({ text = selected.taskName, fontWeight = "bold", maxLines = 1 }),
      caption(taskPath(selected)),
    }),
    sectionTitle("Comment"),
    ui.input({
      key = `comment-{commentKey}`,
      placeholder = "What are you working on?",
      focus = true,
      onChange = function(text)
        comment = text
      end,
      onSubmit = submitComment,
    }),
    ui.row({ gap = 8, justify = "end" }, {
      button({
        text = "Cancel",
        variant = "ghost",
        onClick = function()
          show("main")
        end,
      }),
      button({
        text = "Start",
        glyph = "player-play",
        variant = "primary",
        onClick = function()
          submitComment()
        end,
      }),
    }),
  }
end

---- manage view

local function accountCard()
  local loggedIn = status.loggedIn == true
  local text = loggedIn and "Logged in" or "Not logged in"
  if status.loggedIn == nil then
    text = "Checking login..."
  end
  return ui.row({ align = "center", gap = 8, paddingH = 12, paddingV = 8, radius = RADIUS, fill = "surface_container" }, {
    ui.glyph({ name = "user", color = loggedIn and "primary" or "on_surface_variant" }),
    ui.label({ text = text, flexGrow = 1 }),
    button({
      glyph = "refresh",
      variant = "ghost",
      controlSize = "sm",
      tooltip = "Check the login and the running activity now",
      onClick = function()
        send("check")
      end,
    }),
    button({
      text = loggedIn and "Logout" or "Login",
      glyph = loggedIn and "logout" or "login",
      controlSize = "sm",
      variant = loggedIn and "outline" or "primary",
      enabled = status.login == nil,
      onClick = function()
        send(loggedIn and "logout" or "login")
      end,
    }),
  })
end

local function savedTaskRows()
  local rows = {}
  for index, task in ipairs(tasks) do
    local function move(delta)
      return function()
        send("moveTask", { index = index, delta = delta })
      end
    end
    table.insert(rows, listRow({
      key = `saved-{task.taskId}`,
      title = task.taskName,
      subtitle = taskPath(task),
      trailing = {
        button({ glyph = "chevron-up", variant = "ghost", controlSize = "sm", enabled = index > 1, onClick = move(-1) }),
        button({ glyph = "chevron-down", variant = "ghost", controlSize = "sm", enabled = index < #tasks, onClick = move(1) }),
        button({
          glyph = "trash",
          variant = "ghost",
          controlSize = "sm",
          tooltip = "Delete task",
          onClick = function()
            send("removeTask", { index = index })
          end,
        }),
      },
    }))
  end
  if #rows == 0 then
    table.insert(rows, empty("list-check", "No saved tasks"))
  end
  return rows
end

local function manageView()
  local body = {
    sectionTitle("Account"),
    accountCard(),
    ui.row({ align = "center" }, {
      ui.label({ text = "Saved tasks", fontWeight = "medium", color = "on_surface_variant", flexGrow = 1 }),
      button({
        text = "Add tasks",
        glyph = "plus",
        variant = "primary",
        controlSize = "sm",
        onClick = function()
          openAdd()
        end,
      }),
    }),
  }
  for _, row in ipairs(savedTaskRows()) do
    table.insert(body, row)
  end
  return {
    pageHeader("Manage", "main"),
    ui.scroll({ flexGrow = 1, gap = 8 }, body),
    ui.separator({}),
    button({
      text = "Plugin settings",
      glyph = "settings",
      variant = "ghost",
      onClick = function()
        noctalia.openSettings()
      end,
    }),
  }
end

---- add view

-- Moves the drill-down to a level and gives it a fresh, focused filter.
local function addLevel(customer, project)
  pickedCustomer, pickedProject = customer, project
  addFilter = ""
  addKey += 1
  hovered = nil
  render()
end

openAdd = function()
  view = "add"
  if not customers then
    send("fetchCustomers")
  end
  addLevel(nil, nil)
end

local function isSaved(taskId)
  for _, task in ipairs(tasks) do
    if tostring(task.taskId) == tostring(taskId) then
      return true
    end
  end
  return false
end

local function pick(entry)
  if not pickedCustomer then
    projects = nil
    send("fetchProjects", { id = entry.id })
    addLevel(entry, nil)
  elseif not pickedProject then
    taskOptions = nil
    send("fetchTasks", { id = entry.id })
    addLevel(pickedCustomer, entry)
  elseif not isSaved(entry.id) then
    send("addTask", {
      task = {
        customerId = pickedCustomer.id,
        customerName = pickedCustomer.name,
        projectId = pickedProject.id,
        projectName = pickedProject.name,
        taskId = entry.id,
        taskName = entry.name,
      },
    })
  end
end

local function addMatches(list)
  local matches = {}
  for _, entry in ipairs(list) do
    if addFilter == "" or noctalia.fuzzyScore(addFilter, entry.name) then
      table.insert(matches, entry)
    end
  end
  return matches
end

local function addView()
  local level = pickedProject and "task" or pickedCustomer and "project" or "customer"
  local list = pickedProject and taskOptions or pickedCustomer and projects or customers
  local matches = list and addMatches(list) or {}

  local rows = {}
  if not list then
    table.insert(rows, empty("loader", "Loading..."))
  elseif #matches == 0 then
    table.insert(rows, empty("search", #list == 0 and `No {level}s found` or `No {level} matches the filter`))
  end
  for index, entry in ipairs(matches) do
    if index > MAX_ROWS then
      table.insert(rows, caption(`{#matches - MAX_ROWS} more, type to narrow down`))
      break
    end
    local saved = level == "task" and isSaved(entry.id)
    local glyph = level ~= "task" and "chevron-right" or saved and "check" or "plus"
    table.insert(rows, listRow({
      key = `{level}-{entry.id}`,
      title = entry.name,
      trailing = { ui.glyph({ name = glyph, size = 16, color = saved and "primary" or "on_surface_variant" }) },
      enabled = not saved,
      onClick = function()
        pick(entry)
      end,
    }))
  end

  -- Breadcrumb: each crumb jumps back to that level.
  local crumbs = {
    button({
      text = "Customers",
      variant = "ghost",
      controlSize = "sm",
      enabled = pickedCustomer ~= nil,
      onClick = function()
        addLevel(nil, nil)
      end,
    }),
  }
  if pickedCustomer then
    table.insert(crumbs, button({
      text = "› " .. pickedCustomer.name,
      variant = "ghost",
      controlSize = "sm",
      enabled = pickedProject ~= nil,
      onClick = function()
        addLevel(pickedCustomer, nil)
      end,
    }))
  end
  if pickedProject then
    table.insert(crumbs, ui.label({ text = "› " .. pickedProject.name, color = "on_surface_variant", maxLines = 1 }))
  end

  return {
    pageHeader("Add tasks", "manage"),
    ui.row({ align = "center", gap = 2 }, crumbs),
    ui.input({
      key = `add-{addKey}`,
      placeholder = `Filter {level}s...`,
      controlSize = "sm",
      focus = true,
      onChange = function(text)
        addFilter = text
        render()
      end,
      -- Enter picks the first match.
      onSubmit = function()
        if matches[1] then
          pick(matches[1])
        end
      end,
    }),
    ui.scroll({ key = `add-list-{addKey}`, flexGrow = 1, gap = 2 }, rows),
  }
end

---- wiring

render = function()
  local children
  if view == "comment" and selected then
    children = commentView()
  elseif view == "manage" then
    children = manageView()
  elseif view == "add" then
    children = addView()
  else
    children = mainView()
  end
  panel.render(ui.column({ flexGrow = 1, gap = 12 }, children))
end

local function sameId(a, b)
  return a ~= nil and tostring(a) == tostring(b)
end

noctalia.state.watch("status", function(value)
  status = value or {}
  render()
end)

noctalia.state.watch("tasks", function(value)
  tasks = value or {}
  render()
end)

noctalia.state.watch("today", function(value)
  today = value or { status = "loading" }
  render()
end)

noctalia.state.watch("day", function(value)
  day = value or {}
  render()
end)

noctalia.state.watch("frequent", function(value)
  frequent = value
  render()
end)

noctalia.state.watch("catalog.customers", function(value)
  customers = value.items
  render()
end)

-- Late answers for a customer or project that is no longer picked are dropped.
noctalia.state.watch("catalog.projects", function(value)
  if pickedCustomer and sameId(value.parent, pickedCustomer.id) then
    projects = value.items
    render()
  end
end)

noctalia.state.watch("catalog.tasks", function(value)
  if pickedProject and sameId(value.parent, pickedProject.id) then
    taskOptions = value.items
    render()
  end
end)

function onOpen(_context)
  status = noctalia.state.get("status") or {}
  tasks = noctalia.state.get("tasks") or {}
  day = noctalia.state.get("day") or {}
  frequent = noctalia.state.get("frequent")
  view = "main"
  tab = status.running and "overview" or "tasks"
  selected = nil
  hovered = nil
  filter = ""
  filterKey += 1 -- a fresh, empty and focused filter on every open
  panel.setWantsSecondTicks(true)
  send("fetchToday")
  render()
end

-- Second ticks keep the elapsed time current while the panel is open.
function update()
  if view == "main" and status.running then
    render()
  end
end

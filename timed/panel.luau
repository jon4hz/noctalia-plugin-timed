--!nonstrict
-- Timed panel: a thin client of service.luau. It renders the state the service
-- publishes and sends commands back through the `cmd` state key.
--
-- Views: "main" (status, saved tasks, today's activities), "comment" (the
-- comment prompt before an activity starts) and "manage" (account, adding and
-- ordering saved tasks).

local T = require("./lib/timed.luau")

local view = "main"
local status = {}
local tasks = {}
local today = { status = "loading" }
local selected = nil -- the task the next activity starts on
local tab = "tasks" -- "tasks" | "today"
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
  render()
end

local function names(list)
  local out = {}
  for i, entry in ipairs(list) do
    out[i] = entry.name
  end
  return out
end

-- The host keeps a reused control's last `enabled` value when the prop is left
-- out, so a button taking the place of a disabled one would stay grayed out.
local function button(props)
  if props.enabled == nil then
    props.enabled = true
  end
  return ui.button(props)
end

local function title(text)
  return ui.label({ text = text, fontWeight = "medium", color = "on_surface_variant" })
end

local function header(text, button)
  return ui.row({ align = "center", gap = 8 }, {
    ui.label({ text = text, fontSize = 16, fontWeight = "bold", flexGrow = 1 }),
    button,
  })
end

local function hint(text)
  return ui.label({ text = text, color = "on_surface_variant" })
end

---- main view

local function accountNotice()
  if status.login then
    return ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = `Confirm the code {status.login.userCode} in your browser.`, flexGrow = 1 }),
      button({
        text = "Open",
        controlSize = "sm",
        onClick = function()
          noctalia.runAsync({ "xdg-open", status.login.url })
        end,
      }),
    })
  elseif status.loggedIn == false then
    return ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = "Not logged in", color = "error", flexGrow = 1 }),
      button({
        text = "Login",
        glyph = "login",
        variant = "primary",
        controlSize = "sm",
        onClick = function()
          send("login")
        end,
      }),
    })
  end
  return nil
end

local function promptComment(task)
  selected = task
  comment = ""
  commentKey += 1
  show("comment")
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

local function taskRows()
  if #tasks == 0 then
    return { hint("No saved tasks yet. Add some under Manage.") }
  end
  local matches = filteredTasks()
  if #matches == 0 then
    return { hint("No task matches the filter") }
  end
  local rows = {}
  for _, task in ipairs(matches) do
    table.insert(rows, button({
      key = `task-{task.taskId}`,
      text = T.taskToString(task),
      variant = "ghost",
      contentAlign = "start",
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

local function todayRows()
  if today.status == "loading" then
    return { hint("Loading...") }
  elseif today.status == "error" then
    return { hint("Failed to load activities") }
  elseif not today.items or #today.items == 0 then
    return { hint("No activities today") }
  end
  local rows = {}
  for index, item in ipairs(today.items) do
    table.insert(rows, button({
      key = `today-{index}`,
      text = item.label,
      variant = "ghost",
      contentAlign = "start",
      tooltip = "Resume this activity",
      onClick = function()
        send("start", { task = item.task, comment = item.comment, resumed = true })
      end,
    }))
  end
  table.insert(rows, ui.separator({}))
  table.insert(rows, ui.label({ text = `Total: {today.total}` }))
  return rows
end

local function mainView()
  local running = status.running == true
  local children = {
    header("Timed", button({
      glyph = "settings",
      variant = "ghost",
      tooltip = "Manage tasks and account",
      onClick = function()
        show("manage")
      end,
    })),
  }
  local notice = accountNotice()
  if notice then
    table.insert(children, notice)
  end

  local elapsed = running and T.formatElapsed(os.time() - status.startTs) or "0s"
  table.insert(children, ui.label({ text = `Elapsed Time: {elapsed}`, fontWeight = "bold" }))
  if running then
    table.insert(children, ui.label({ text = status.label, color = "primary" }))
    if status.comment ~= "" then
      table.insert(children, hint(status.comment))
    end
  end

  table.insert(children, button({
    text = running and "Stop Tracking" or "Start Tracking",
    glyph = running and "player-stop" or "player-play",
    variant = running and "destructive" or "primary",
    enabled = running or selected ~= nil,
    onClick = function()
      if running then
        send("stop")
      else
        promptComment(selected)
      end
    end,
  }))

  local function tabButton(name, text)
    return button({
      text = text,
      flexGrow = 1,
      controlSize = "sm",
      variant = tab == name and "secondary" or "ghost",
      onClick = function()
        tab = name
        render()
      end,
    })
  end
  local todayTitle = today.status == "ok" and `Today ({today.total})` or "Today"
  table.insert(children, ui.row({ gap = 4 }, { tabButton("tasks", "Tasks"), tabButton("today", todayTitle) }))

  if tab == "tasks" then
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
  -- Keyed per tab so each list keeps its own scroll position.
  table.insert(children, ui.scroll({ key = `list-{tab}`, flexGrow = 1, gap = 4 }, tab == "tasks" and taskRows() or todayRows()))
  return children
end

---- comment view

local function submitComment(text)
  send("start", { task = selected, comment = noctalia.string.trim(text or comment) })
  show("main")
end

local function commentView()
  return {
    header("Add Comment"),
    ui.label({ text = T.taskToString(selected), color = "primary" }),
    hint("Enter a comment for this activity"),
    ui.input({
      key = `comment-{commentKey}`,
      placeholder = "Type your comment here...",
      focus = true,
      onChange = function(text)
        comment = text
      end,
      onSubmit = submitComment,
    }),
    ui.row({ gap = 8, justify = "end" }, {
      button({
        text = "Cancel",
        onClick = function()
          show("main")
        end,
      }),
      button({
        text = "Start",
        variant = "primary",
        onClick = function()
          submitComment()
        end,
      }),
    }),
  }
end

---- manage view

local function accountRow()
  local loggedIn = status.loggedIn == true
  local text = loggedIn and "Logged in" or "Not logged in"
  if status.loggedIn == nil then
    text = "Checking login..."
  end
  return ui.row({ align = "center", gap = 8 }, {
    ui.label({ text = text, flexGrow = 1 }),
    button({
      text = "Check",
      glyph = "refresh",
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
      variant = loggedIn and "default" or "primary",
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
    table.insert(rows, ui.row({ key = `saved-{task.taskId}`, align = "center", gap = 4 }, {
      ui.label({ text = T.taskToString(task), flexGrow = 1, maxLines = 2 }),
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
    }))
  end
  if #rows == 0 then
    table.insert(rows, hint("No saved tasks"))
  end
  return rows
end

local function manageView()
  local body = {
    title("Account"),
    accountRow(),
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
    header("Manage Timed", button({
      glyph = "arrow-left",
      variant = "ghost",
      tooltip = "Back",
      onClick = function()
        show("main")
      end,
    })),
    ui.scroll({ flexGrow = 1, gap = 8 }, body),
    button({
      text = "Settings",
      glyph = "settings",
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
    table.insert(rows, hint("Loading..."))
  elseif #matches == 0 then
    table.insert(rows, hint(#list == 0 and `No {level}s found` or `No {level} matches the filter`))
  end
  for index, entry in ipairs(matches) do
    if index > MAX_ROWS then
      table.insert(rows, hint(`{#matches - MAX_ROWS} more, type to narrow down`))
      break
    end
    local saved = level == "task" and isSaved(entry.id)
    table.insert(rows, button({
      key = `{level}-{entry.id}`,
      text = entry.name,
      glyph = level ~= "task" and "chevron-right" or saved and "check" or "plus",
      variant = "ghost",
      contentAlign = "start",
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
      text = "> " .. pickedCustomer.name,
      variant = "ghost",
      controlSize = "sm",
      enabled = pickedProject ~= nil,
      onClick = function()
        addLevel(pickedCustomer, nil)
      end,
    }))
  end
  if pickedProject then
    table.insert(crumbs, ui.label({ text = "> " .. pickedProject.name, color = "on_surface_variant" }))
  end

  return {
    header("Add Tasks", button({
      glyph = "arrow-left",
      variant = "ghost",
      tooltip = "Back to saved tasks",
      onClick = function()
        show("manage")
      end,
    })),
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
  view = "main"
  tab = status.running and "today" or "tasks"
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

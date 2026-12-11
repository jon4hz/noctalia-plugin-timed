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
local comment = ""
local commentKey = 0

-- Task picker: { id, name } lists and the 0-based index selected in each.
local customers, projects, taskOptions = {}, {}, {}
local customerIndex, projectIndex, taskIndex = nil, nil, nil

local render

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
      ui.button({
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
      ui.button({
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

local function taskRows()
  if #tasks == 0 then
    return { hint("No saved tasks yet. Add some under Manage.") }
  end
  local rows = {}
  for _, task in ipairs(tasks) do
    table.insert(rows, ui.button({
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
    table.insert(rows, ui.button({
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
    header("Timed", ui.button({
      glyph = "settings",
      variant = "ghost",
      tooltip = "Manage tasks and account",
      onClick = function()
        if #customers == 0 then
          send("fetchCustomers")
        end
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

  table.insert(children, ui.button({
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

  local lists = { title("Select Task") }
  for _, row in ipairs(taskRows()) do
    table.insert(lists, row)
  end
  table.insert(lists, title("Today's Activities"))
  for _, row in ipairs(todayRows()) do
    table.insert(lists, row)
  end
  table.insert(children, ui.scroll({ flexGrow = 1, gap = 4 }, lists))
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
      ui.button({
        text = "Cancel",
        onClick = function()
          show("main")
        end,
      }),
      ui.button({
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
    ui.button({
      text = "Check",
      glyph = "refresh",
      controlSize = "sm",
      tooltip = "Check the login and the running activity now",
      onClick = function()
        send("check")
      end,
    }),
    ui.button({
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

local function picker(key, placeholder, list, index, onChange)
  return ui.select({
    key = key,
    placeholder = placeholder,
    options = names(list),
    selectedIndex = index,
    enabled = #list > 0,
    onChange = function(value)
      onChange(tonumber(value) or 0)
    end,
  })
end

local function selectProject(index)
  projectIndex = index
  taskOptions, taskIndex = {}, nil
  send("fetchTasks", { id = projects[index + 1].id })
  render()
end

local function selectCustomer(index)
  customerIndex = index
  projects, projectIndex = {}, nil
  taskOptions, taskIndex = {}, nil
  send("fetchProjects", { id = customers[index + 1].id })
  render()
end

local function addSelectedTask()
  local customer, project, task = customers[customerIndex + 1], projects[projectIndex + 1], taskOptions[taskIndex + 1]
  send("addTask", {
    task = {
      customerId = customer.id,
      customerName = customer.name,
      projectId = project.id,
      projectName = project.name,
      taskId = task.id,
      taskName = task.name,
    },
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
      ui.button({ glyph = "chevron-up", variant = "ghost", controlSize = "sm", enabled = index > 1, onClick = move(-1) }),
      ui.button({ glyph = "chevron-down", variant = "ghost", controlSize = "sm", enabled = index < #tasks, onClick = move(1) }),
      ui.button({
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
    title("Add task"),
    picker("customers", "Customer", customers, customerIndex, selectCustomer),
    picker("projects", "Project", projects, projectIndex, selectProject),
    picker("tasks", "Task", taskOptions, taskIndex, function(index)
      taskIndex = index
      render()
    end),
    ui.button({
      text = "Add task",
      glyph = "plus",
      variant = "primary",
      enabled = taskIndex ~= nil,
      onClick = addSelectedTask,
    }),
    title("Saved tasks"),
  }
  for _, row in ipairs(savedTaskRows()) do
    table.insert(body, row)
  end
  return {
    header("Manage Timed", ui.button({
      glyph = "arrow-left",
      variant = "ghost",
      tooltip = "Back",
      onClick = function()
        show("main")
      end,
    })),
    ui.scroll({ flexGrow = 1, gap = 8 }, body),
    ui.button({
      text = "Settings",
      glyph = "settings",
      onClick = function()
        noctalia.openSettings()
      end,
    }),
  }
end

---- wiring

render = function()
  local children
  if view == "comment" and selected then
    children = commentView()
  elseif view == "manage" then
    children = manageView()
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

-- Like GTK dropdowns in the extension's preferences, each list selects its
-- first entry when it arrives, which loads the next list.
noctalia.state.watch("catalog.customers", function(value)
  customers = value.items
  if #customers > 0 then
    selectCustomer(0)
  else
    render()
  end
end)

noctalia.state.watch("catalog.projects", function(value)
  if customerIndex and sameId(value.parent, customers[customerIndex + 1].id) then
    projects = value.items
    if #projects > 0 then
      selectProject(0)
    else
      render()
    end
  end
end)

noctalia.state.watch("catalog.tasks", function(value)
  if projectIndex and sameId(value.parent, projects[projectIndex + 1].id) then
    taskOptions = value.items
    taskIndex = #taskOptions > 0 and 0 or nil
    render()
  end
end)

function onOpen(_context)
  status = noctalia.state.get("status") or {}
  tasks = noctalia.state.get("tasks") or {}
  view = "main"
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

-- Scenarios for service.luau, appended to it by tests/run.sh so the service's
-- locals (T, host, ...) and callbacks (update, onSnooze, ...) are in scope.

local function eq(actual, expected, what)
  if actual ~= expected then
    error(`{what}: expected {tostring(expected)}, got {tostring(actual)}`, 2)
  end
end

local function advance(seconds)
  host.now += seconds
  update()
end

local function cmd(op, args)
  args = args or {}
  args.op = op
  noctalia.state.set("cmd", args)
end

local function lastRequest(method, pattern)
  for i = #host.requests, 1, -1 do
    local req = host.requests[i]
    if req.method == method and string.find(req.url, pattern, 1, true) then
      return req
    end
  end
  error(`no {method} request to {pattern}`, 2)
end

local function countNotes(title)
  local n = 0
  for _, note in ipairs(host.notes) do
    if note.title == title then
      n += 1
    end
  end
  return n
end

---- library

eq(T.parseTime("01:02:03"), 3723, "parseTime")
eq(T.formatDuration(3723), "1h 2m", "formatDuration hours")
eq(T.formatDuration(59), "0m", "formatDuration minutes")
eq(T.formatElapsed(3723), "1h 2m 3s", "formatElapsed")
eq(T.formatElapsed(62), "1m 2s", "formatElapsed minutes")
eq(T.startTs(T.date(host.now), T.time(host.now), host.now), host.now, "startTs today")
eq(T.startTs(T.date(host.now - 86400), T.time(host.now), host.now), host.now - 86400, "startTs yesterday")

local sorted = T.entries({
  { id = 1, attributes = { name = "Zeta" } },
  { id = 2, attributes = { name = "Adfinis" } },
  { id = 3, attributes = { name = "Old", archived = true } },
  { id = 4, attributes = { name = "Beta" } },
}, true)
eq(`{sorted[1].name},{sorted[2].name},{sorted[3].name}`, "Adfinis,Beta,Zeta", "customer order")
eq(#sorted, 3, "archived entries are dropped")

local included = {
  { type = "customers", id = "1", attributes = { name = "Cust" } },
  { type = "projects", id = "2", attributes = { name = "Proj" }, relationships = { customer = { data = { id = "1" } } } },
  { type = "tasks", id = "3", attributes = { name = "Task" }, relationships = { project = { data = { id = "2" } } } },
}
local function activity(id, from, to, comment, date)
  return {
    id = id,
    attributes = { ["from-time"] = from, ["to-time"] = to, comment = comment, date = date or T.date(host.now) },
    relationships = { task = { data = { id = "3", type = "tasks" } } },
  }
end

local rows, total = T.groupToday({
  data = {
    activity("1", "08:00:00", "09:00:00", "standup"),
    activity("2", "09:00:00", "09:30:00", ""),
    activity("3", "10:00:00", "10:30:00", "standup"),
    activity("4", "11:00:00", nil, ""),
  },
  included = included,
}, T.parseTime("11:15:00"))
eq(#rows, 2, "activities are grouped by task and comment")
eq(rows[1].label, "[1h 30m] standup", "grouped label")
eq(rows[2].label, "[active] Cust > Proj > Task", "active label falls back to the task")
eq(total, 5400 + 1800 + 900, "total seconds")
eq(rows[2].task.customerName, "Cust", "resume task is resolved")
eq(select(3, T.groupToday({ data = { activity("1", "08:00:00", "09:00:00", ""), activity("2", "10:00:00", nil, "") } }, 99999)), 3600, "finished seconds leave out the running activity")

eq(T.parseDuration("08:24:00"), 30240, "parseDuration")
eq(T.parseDuration("1 02:00:00"), 93600, "parseDuration with days")
eq(T.parseDuration("-1 23:00:00"), -3600, "parseDuration negative")
eq(T.parseDuration(nil), nil, "parseDuration without a value")
eq(T.formatSigned(-5400), "-1h 30m", "formatSigned")

local function employment(workdays)
  return {
    data = { { attributes = { ["worktime-per-day"] = "08:24:00" } } },
    included = { { type = "locations", id = "1", attributes = { workdays = workdays } } },
  }
end
eq(T.target(employment("1,2,3,4,5"), 5), 30240, "target on a workday")
eq(T.target(employment("1,2,3,4,5"), 6), 0, "no target on a day off")
eq(T.target(employment({ 1, 2, 3 }), 3), 30240, "workdays as a list")
eq(T.target({ data = {} }, 1), nil, "no target without an employment")

local function dayText(day, running)
  local parts = {}
  for _, row in ipairs(T.dayRows(day, running)) do
    table.insert(parts, `{row[1]}={row[2]}`)
  end
  return table.concat(parts, ";")
end
eq(dayText({ worked = 3600, target = 7200, balance = -1800 }, 600), "Today=1h 10m of 2h 0m;Remaining=50m;Balance=-30m", "day rows below the target")
eq(dayText({ worked = 7200, target = 7200 }, 600), "Today=2h 10m of 2h 0m;Overtime=+10m", "day rows above the target")
eq(dayText({ worked = 600, target = 0 }, 0), "Today=10m", "day rows without a target")
eq(dayText({}, 0), "", "day rows before anything loaded")

local frequentTasks = T.tasks({ data = { included[3] }, included = { included[1], included[2] } })
eq(T.taskToString(frequentTasks[1]), "Cust > Proj > Task", "tasks are resolved from a /tasks response")

---- startup: refresh an expired token from the keyring, detect a remote activity

local refreshes = 0
local active = { activity("77", "08:00:00", nil, "remote work") }
local patched, posted = {}, {}

host.secret = { access_token = "old", refresh_token = "r1", expires_at = host.now - 10 }
host.route("GET", "/.well-known/openid-configuration", function()
  return 200, {
    token_endpoint = "https://sso.test/token",
    device_authorization_endpoint = "https://sso.test/device",
  }
end)
host.route("POST", "https://sso.test/token", function()
  refreshes += 1
  return 200, { access_token = "fresh" .. refreshes, expires_in = 300 }
end)
host.route("GET", "/api/v1/users/me", function()
  return 200, { data = { id = "42" } }
end)
host.route("GET", "/api/v1/activities?active=true", function()
  return 200, { data = active, included = included }
end)
host.route("PATCH", "/api/v1/activities/", function(req)
  table.insert(patched, req.body.data)
  return 200, req.body
end)
host.route("POST", "/api/v1/activities", function(req)
  table.insert(posted, req.body.data)
  return 201, { data = { id = tostring(100 + #posted) } }
end)

local finishedToday = { activity("70", "06:00:00", "07:30:00", "early") }
host.route("GET", "/api/v1/activities?day=", function()
  local data = table.clone(finishedToday)
  table.move(active, 1, #active, #data + 1, data)
  return 200, { data = data, included = included }
end)
host.route("GET", "/api/v1/employments", function()
  return 200, employment("1,2,3,4,5,6,7")
end)
host.route("GET", "/api/v1/worktime-balances", function()
  return 200, { data = { { attributes = { balance = "-1 23:00:00", date = "2026-12-11" } } } }
end)
host.route("GET", "/api/v1/tasks?my_most_frequent", function()
  return 200, { data = { included[3] }, included = { included[1], included[2] } }
end)

update()
eq(host.state.day.worked, 5400, "finished time today is published")
eq(host.state.day.target, 30240, "daily target is published")
eq(host.state.day.balance, -3600, "balance is published")
eq(host.state.day.balanceDate, "2026-12-11", "balance date is published")
eq(lastRequest("GET", "/employments").url, `https://timed.test/api/v1/employments?user=42&date={T.date(host.now)}&include=location`, "employment of today")
eq(host.state.today.status, "ok", "today's activities are loaded with the check")
local status = host.state.status
eq(status.running, true, "remote activity is tracked")
eq(status.label, "Cust > Proj > Task", "tracked label")
eq(status.comment, "remote work", "tracked comment")
eq(status.task.taskName, "Task", "tracked task is published")
eq(status.last.comment, "remote work", "the activity to resume is published")
eq(status.loggedIn, true, "logged in")
eq(refreshes, 1, "token refreshed once")
eq(host.secret.access_token, "fresh1", "refreshed token stored in the keyring")
eq(host.secret.refresh_token, "r1", "refresh token kept when the SSO does not rotate it")
eq(host.files["/data/token.tmp"], nil, "temporary token file removed")
eq(lastRequest("GET", "active=true").url, "https://timed.test/api/v1/activities?active=true&" .. INCLUDE, "backend url is trimmed")
eq(lastRequest("GET", "active=true").headers[1], "Authorization: Bearer fresh1", "requests use the fresh token")
eq(countNotes("New activity detected"), 1, "new activity notification")
eq(#host.state.tasks, 1, "detected task is saved")
eq(host.files["/data/tasks.json"][1].taskName, "Task", "saved tasks are persisted")

local employmentRequest = lastRequest("GET", "/employments")
update()
eq(countNotes("New activity detected"), 1, "the same activity is not announced twice")
eq(lastRequest("GET", "/employments"), employmentRequest, "target and balance are fetched once per day")

---- stop

cmd("stop")
eq(host.state.status.running, false, "stopped")
eq(patched[1].id, "77", "stop updates the running activity")
eq(patched[1].attributes["from-time"], "08:00:00", "stop keeps the start time")
eq(patched[1].attributes["to-time"], T.time(host.now), "stop sets the end time")
eq(patched[1].relationships.user.data.id, "42", "stop sends the user")
eq(countNotes("Activity stopped"), 1, "stop notification")
active = {}

---- start with a comment, then switch tasks

local task = host.state.tasks[1]
cmd("start", { task = task, comment = "writing tests" })
eq(host.state.status.running, true, "started")
eq(posted[1].attributes.comment, "writing tests", "start sends the comment")
eq(posted[1].attributes["to-time"], nil, "a new activity has no end time")
eq(posted[1].attributes.date, T.date(host.now), "start date")
eq(posted[1].relationships.task.data.id, "3", "start sends the task")
eq(countNotes("Activity started"), 1, "start notification")
active = { activity("101", posted[1].attributes["from-time"], nil, "writing tests") }

cmd("start", { task = task, comment = "resumed", resumed = true })
eq(patched[2].id, "101", "switching stops the running activity first")
eq(posted[2].attributes.comment, "resumed", "then starts the new one")
active = { activity("102", posted[2].attributes["from-time"], nil, "resumed") }

---- long activity reminder and snooze

advance(61 * 60)
eq(countNotes("Activity running for a long time"), 1, "long activity reminder")
onSnooze("30", "activity")
eq(countNotes("Timed snoozing..."), 1, "snooze notification")
advance(20 * 60)
eq(countNotes("Activity running for a long time"), 1, "snoozed reminder stays quiet")
advance(11 * 60)
eq(countNotes("Activity running for a long time"), 2, "reminder returns after the snooze")

---- midnight split

local startDate = posted[2].attributes.date
local startTime = posted[2].attributes["from-time"]
advance(86400)
local today = T.date(host.now)
local closing, reopening = patched[#patched], posted[#posted]
eq(closing.id, "102", "split closes the running activity")
eq(closing.attributes.date, startDate, "closed on its start date")
eq(closing.attributes["from-time"], startTime, "closed with its start time")
eq(closing.attributes["to-time"], "23:59:59", "closed at the end of the day")
eq(reopening.attributes.date, today, "reopened today")
eq(reopening.attributes["from-time"], "00:00:00", "reopened at midnight")
eq(reopening.attributes.comment, "resumed", "reopened with the same comment")
eq(host.state.status.running, true, "still tracking after the split")
active = { activity("103", "00:00:00", nil, "resumed", today) }

local patches = #patched
advance(5 * 60)
eq(#patched, patches, "no second split on the same day")

---- remote stop and idle reminder

active = {}
advance(5 * 60)
eq(host.state.status.running, false, "remote stop is detected")
advance(16 * 60)
eq(countNotes("No activity running"), 1, "idle reminder")
onSnooze("60", "idle")
advance(30 * 60)
eq(countNotes("No activity running"), 1, "snoozed idle reminder stays quiet")

---- toggle and frequent tasks

eq(host.files["/data/last.json"].comment, "resumed", "the latest activity is persisted")
cmd("toggle")
eq(host.state.status.running, true, "toggle resumes the latest activity")
eq(posted[#posted].attributes.comment, "resumed", "with its comment")
eq(posted[#posted].relationships.task.data.id, "3", "and its task")
patches = #patched
onIpc("toggle")
eq(host.state.status.running, false, "toggle stops the running activity")
eq(#patched, patches + 1, "by ending it on the server")

cmd("fetchFrequent")
eq(host.state.frequent[1].taskName, "Task", "frequent tasks are published")
eq(host.state.frequent[1].customerName, "Cust", "with their customer")

---- expired login and device login

host.route("POST", "https://sso.test/token", function()
  return 400, { error = "invalid_grant" }
end)
advance(5 * 60)
eq(host.secret, nil, "rejected token is removed from the keyring")
eq(host.state.status.loggedIn, false, "logged out")
eq(countNotes("Login expired"), 1, "login expired notification")
advance(5 * 60)
eq(countNotes("Login expired"), 1, "login expired is only announced once")

local polls = 0
host.route("POST", "https://sso.test/device", function(req)
  eq(string.find(req.body, "client_id=timed-client", 1, true) ~= nil, true, "device request sends the client id")
  eq(string.find(req.body, "code_challenge=test-challenge", 1, true) ~= nil, true, "device request sends the PKCE challenge")
  eq(string.find(req.body, "code_challenge_method=S256", 1, true) ~= nil, true, "device request uses S256")
  return 200, {
    device_code = "dev",
    user_code = "ABCD-EFGH",
    verification_uri_complete = "https://sso.test/device?user_code=ABCD-EFGH",
    interval = 1,
    expires_in = 600,
  }
end)
host.route("POST", "https://sso.test/token", function(req)
  polls += 1
  if polls == 1 then
    return 400, { error = "authorization_pending" }
  end
  eq(string.find(req.body, "device_code=dev", 1, true) ~= nil, true, "poll sends the device code")
  eq(string.find(req.body, "code_verifier=test-verifier", 1, true) ~= nil, true, "poll sends the PKCE verifier")
  return 200, { access_token = "device", refresh_token = "r2", expires_in = 300 }
end)

onLoginAction()
eq(host.opened[1], "https://sso.test/device?user_code=ABCD-EFGH", "browser opened")
eq(host.state.status.login.userCode, "ABCD-EFGH", "user code is published")
advance(5)
eq(host.state.status.login.userCode, "ABCD-EFGH", "still waiting while authorization is pending")
advance(5)
eq(host.state.status.login, nil, "login finished")
eq(host.state.status.loggedIn, true, "logged in again")
eq(host.secret.refresh_token, "r2", "new token stored")
eq(countNotes("Login successful"), 1, "login success notification")

cmd("logout")
eq(host.secret, nil, "logout clears the keyring")
eq(host.state.status.loggedIn, false, "logged out after logout")
eq(host.state.day.target, nil, "logout forgets the target")
advance(5 * 60)
eq(countNotes("Login expired"), 1, "logging out on purpose is not announced as expired")

---- saved tasks

cmd("addTask", { task = { taskId = "9", taskName = "Other", projectName = "P", customerName = "C" } })
cmd("addTask", { task = { taskId = "9", taskName = "Other", projectName = "P", customerName = "C" } })
eq(#host.state.tasks, 2, "duplicate tasks are not added")
cmd("moveTask", { index = 2, delta = -1 })
eq(host.state.tasks[1].taskId, "9", "tasks can be reordered")
cmd("removeTask", { index = 1 })
eq(#host.state.tasks, 1, "tasks can be removed")
eq(host.files["/data/tasks.json"][1].taskId, "3", "task changes are persisted")

print("ok")

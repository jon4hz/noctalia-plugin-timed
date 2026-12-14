--!nonstrict
-- Timed service - the headless [[service]] entry and the only one that talks
-- to the network. It owns the tracking state, the OIDC token, the saved tasks
-- and the reminders, and publishes plain snapshots through noctalia.state:
--
--   status     { running, label, task, comment, startTs, last, loggedIn, login = { userCode, url } }
--   tasks      saved tasks, in display order
--   today      { status = "loading" | "ok" | "error", items, total }
--   day        { worked, target, balance, balanceDate }   seconds; worked is finished activities only
--   frequent   the user's most reported tasks, in the saved-task shape
--   catalog.customers / catalog.projects / catalog.tasks   { parent, items }
--
-- The panel sends commands by setting the `cmd` key to { op = ..., seq = ... }.
--
-- IPC: noctalia msg plugin jon4hz/timed:service all check|stop|toggle|login

local T = require("./lib/timed.luau")

local INCLUDE = "include=task%2Ctask.project%2Ctask.project.customer"
-- Same attributes the GNOME extension stores its token under, so a login made
-- there is picked up here and vice versa.
local SECRET = { "token", "timed_access_token", "xdg:schema", "org.gnome.shell.extensions.timed" }
-- Prints "<code_verifier> <S256 code_challenge>" (RFC 7636). The plugin API has
-- no random or hash functions, so openssl does both.
local PKCE_COMMAND = [[
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
verifier=$(openssl rand 48 | b64url)
printf '%s %s' "$verifier" "$(printf %s "$verifier" | openssl dgst -sha256 -binary | b64url)"
]]
local SNOOZE_ACTIONS = {
  { id = "15", label = "Snooze 15min" },
  { id = "30", label = "Snooze 30min" },
  { id = "60", label = "Snooze 1h" },
}

noctalia.setUpdateInterval(5000)

local cfg = noctalia.getConfig

local token = nil -- { access_token, refresh_token, expires_at, ... }
local tokenLoaded = false
local tokenWaiters = nil
local oidc = nil -- { url, conf }
local userId = nil
local loggedIn = nil -- nil until the first request settles
local loginNoticeShown = false
local login = nil -- device login in progress
local current = nil -- { id, task, comment, date, from, startTs }
local last = nil -- { task, comment } of the latest activity, resumed by `toggle`
local day = {} -- { date, target, balance, balanceDate }, fetched once per date
local worked = nil -- seconds in today's finished activities
local todayLoaded = false
local tasks = {}
local checking = false
local nextCheck = 0
local nextReminder = os.time() + 60
local lastStopped = nil
local snoozeIdle = 0
local snoozeActivity = 0

local function baseUrl(key)
  return (string.gsub(cfg(key) or "", "/+$", ""))
end

local function shellQuote(text)
  return "'" .. string.gsub(text, "'", "'\\''") .. "'"
end

---- published state

local function publish()
  noctalia.state.set("status", {
    running = current ~= nil,
    label = T.taskToString(current and current.task),
    task = current and current.task or nil,
    last = last, -- { task, comment }: what `toggle` resumes
    comment = current and current.comment or "",
    startTs = current and current.startTs or 0,
    loggedIn = loggedIn,
    login = login and login.userCode and { userCode = login.userCode, url = login.url } or nil,
  })
end

local function setLoggedIn(value)
  if value then
    loginNoticeShown = false
  end
  if loggedIn ~= value then
    loggedIn = value
    publish()
  end
end

---- saved tasks

local function tasksPath()
  return noctalia.pluginDataDir() .. "/tasks.json"
end

local function saveTasks()
  noctalia.writeFile(tasksPath(), noctalia.json.encode(tasks))
  noctalia.state.set("tasks", tasks)
end

local function loadTasks()
  local raw = noctalia.readFile(tasksPath())
  tasks = raw and noctalia.json.decode(raw) or {}
  noctalia.state.set("tasks", tasks)
end

local function lastPath()
  return noctalia.pluginDataDir() .. "/last.json"
end

local function publishDay()
  noctalia.state.set("day", { worked = worked, target = day.target, balance = day.balance, balanceDate = day.balanceDate })
end

-- Target, balance and worked time belong to one user.
local function resetDay()
  day, worked, todayLoaded = {}, nil, false
  publishDay()
end

---- notifications

local function notify(gate, title, body, options, isError)
  if not cfg(gate) then
    return
  end
  if isError then
    noctalia.notifyError(title, body, options)
  else
    noctalia.notify(title, body, options)
  end
end

local function notifyError(body)
  notify("notify_login", "Upps! Something went wrong", body, nil, true)
end

-- Toasts cannot be tracked like GNOME's persistent notifications, so this
-- fires once per logged-out episode; the bar widget and panel keep showing it.
local function notifyLoginExpired()
  setLoggedIn(false)
  if login or loginNoticeShown then
    return
  end
  loginNoticeShown = true
  notify("notify_login", "Login expired", "Click the button below to login again.", {
    actions = { { id = "login", label = "Login" } },
    onAction = "onLoginAction",
  }, true)
end

-- Reports a failed request: a login problem asks for a new login, anything
-- else shows `message` (when given).
local function report(err, message)
  noctalia.log(`{message or "request failed"}: {err and err.msg or "unknown error"}`)
  if err and err.kind == "login" then
    notifyLoginExpired()
  elseif message then
    notifyError(message)
  end
end

---- HTTP

-- cb(res, json): res.status is 0 when the request never reached the server.
local function request(req, cb)
  local accepted = noctalia.http(req, function(res)
    cb(res, res.body and res.body ~= "" and noctalia.json.decode(res.body) or nil)
  end)
  if not accepted then
    cb({ ok = false, status = 0, body = "" }, nil)
  end
end

local function postForm(url, fields, cb)
  local parts = {}
  for key, value in pairs(fields) do
    table.insert(parts, `{key}={noctalia.string.urlEncode(value)}`)
  end
  request({
    url = url,
    method = "POST",
    body = table.concat(parts, "&"),
    headers = { "Content-Type: application/x-www-form-urlencoded" },
  }, cb)
end

local function oidcConfig(cb)
  local url = baseUrl("sso_url")
  if oidc and oidc.url == url then
    return cb(oidc.conf)
  end
  request({ url = url .. "/.well-known/openid-configuration" }, function(res, conf)
    if res.status ~= 200 or not conf or not conf.token_endpoint then
      return cb(nil, { kind = "http", msg = `OIDC discovery failed (HTTP {res.status})` })
    end
    oidc = { url = url, conf = conf }
    cb(conf)
  end)
end

---- token

local function saveToken(tok)
  tok.expires_at = os.time() + (tok.expires_in or 0)
  token, tokenLoaded = tok, true
  -- secret-tool reads the secret from stdin; hand it over through an
  -- owner-only file so it never shows up in a process command line.
  local tmp = noctalia.pluginDataDir() .. "/token.tmp"
  noctalia.writeFile(tmp, noctalia.json.encode(tok))
  local quoted = shellQuote(tmp)
  noctalia.runAsync(
    `secret-tool store --label='Timed Access Token' {table.concat(SECRET, " ")} < {quoted}; rc=$?; rm -f {quoted}; exit $rc`,
    function(res)
      if res.exitCode ~= 0 then
        noctalia.log(`failed to store token in the keyring: {res.stderr}`)
      end
    end
  )
end

local function clearToken()
  token, tokenLoaded = nil, true
  noctalia.runAsync({ "secret-tool", "clear", table.unpack(SECRET) })
end

local function loadToken(cb)
  if tokenLoaded then
    return cb(token)
  end
  noctalia.runAsync({ "secret-tool", "lookup", table.unpack(SECRET) }, function(res)
    tokenLoaded = true
    if res.exitCode == 0 and res.stdout ~= "" then
      token = noctalia.json.decode(res.stdout)
    end
    cb(token)
  end)
end

-- cb(accessToken) or cb(nil, err). Calls that arrive while a lookup or refresh
-- is in flight share its result, so a refresh token is never used twice.
local function getToken(cb)
  if tokenWaiters then
    table.insert(tokenWaiters, cb)
    return
  end
  tokenWaiters = { cb }
  local function done(access, err)
    local waiters = tokenWaiters
    tokenWaiters = nil
    for _, waiter in ipairs(waiters) do
      waiter(access, err)
    end
  end

  loadToken(function(tok)
    if not tok or not tok.refresh_token then
      return done(nil, { kind = "login", msg = "no token available" })
    end
    if os.time() < (tok.expires_at or 0) then
      return done(tok.access_token)
    end
    oidcConfig(function(conf, err)
      if not conf then
        return done(nil, err)
      end
      postForm(conf.token_endpoint, {
        grant_type = "refresh_token",
        refresh_token = tok.refresh_token,
        client_id = cfg("oidc_client_id"),
      }, function(res, json)
        if res.status == 200 and json and json.access_token then
          json.refresh_token = json.refresh_token or tok.refresh_token
          saveToken(json)
          done(json.access_token)
        elseif res.status >= 400 and res.status < 500 then
          -- The SSO rejected the refresh token. A network error keeps it.
          clearToken()
          done(nil, { kind = "login", msg = "token refresh rejected" })
        else
          done(nil, { kind = "http", msg = `token refresh failed (HTTP {res.status})` })
        end
      end)
    end)
  end)
end

---- Timed API

-- cb(json) or cb(nil, err) with err.kind = "login" | "notfound" | "http".
local function api(method, path, body, cb)
  getToken(function(access, err)
    if not access then
      return cb(nil, err)
    end
    request({
      url = baseUrl("backend_url") .. path,
      method = method,
      body = body and noctalia.json.encode(body) or nil,
      headers = { "Authorization: Bearer " .. access, "Content-Type: application/vnd.api+json" },
    }, function(res, json)
      if res.status >= 200 and res.status < 300 then
        cb(json or {})
      elseif res.status == 401 then
        cb(nil, { kind = "login", msg = "HTTP 401" })
      elseif res.status == 404 then
        cb(nil, { kind = "notfound", msg = "HTTP 404" })
      else
        cb(nil, { kind = "http", msg = `HTTP {res.status}: {res.body}` })
      end
    end)
  end)
end

local function withUser(cb)
  if userId then
    return cb(userId)
  end
  api("GET", "/api/v1/users/me", nil, function(resp, err)
    userId = resp and resp.data and resp.data.id
    cb(userId, err or { kind = "http", msg = "no user id" })
  end)
end

---- tracking

local function setTracking(id, task, comment, date, from)
  current = { id = id, task = task, comment = comment, date = date, from = from, startTs = T.startTs(date, from, os.time()) }
  snoozeActivity = os.time() + cfg("activity_reminder_interval") * 60
  lastStopped = nil
  snoozeIdle = 0
  last = { task = task, comment = comment }
  noctalia.writeFile(lastPath(), noctalia.json.encode(last))
  publish()
end

local function stopInternal()
  local label = T.taskToString(current and current.task)
  current = nil
  lastStopped = os.time()
  publish()
  notify("notify_stop_activity", "Activity stopped", label)
end

-- Timed cannot represent activities spanning midnight (a single date plus
-- from/to times). If the running activity started on a previous day, close it
-- at 23:59:59 on its start date and reopen it from 00:00:00 today. cb(false)
-- means a split was needed but could not be completed: either state is
-- untouched (retried on the next activity check) or tracking was stopped
-- because the reopen failed.
local function splitAtMidnight(cb)
  local c = current
  local today = T.date(os.time())
  if not c or c.date == today then
    return cb(true)
  end
  withUser(function(uid, userErr)
    if not uid then
      report(userErr)
      return cb(false)
    end
    local closing = T.payload(c.id, c.from, "23:59:59", c.comment, c.date, c.task.taskId, uid)
    api("PATCH", `/api/v1/activities/{c.id}`, closing, function(_, closeErr)
      if current ~= c then
        return cb(false)
      end
      if closeErr then
        report(closeErr)
        if closeErr.kind == "notfound" then
          -- The activity no longer exists, so it cannot keep running.
          stopInternal()
        end
        return cb(false)
      end
      local reopening = T.payload(nil, "00:00:00", nil, c.comment, today, c.task.taskId, uid)
      api("POST", "/api/v1/activities", reopening, function(resp, openErr)
        local newId = resp and resp.data and resp.data.id
        if current ~= c then
          return cb(false)
        end
        if not newId then
          -- The old activity is already closed on the server; stop locally
          -- instead of pretending it is still running.
          stopInternal()
          report(openErr, `Failed to restart task after midnight: {T.taskToString(c.task)}`)
          return cb(false)
        end
        c.id, c.date, c.from = newId, today, "00:00:00"
        c.startTs = T.startTs(today, "00:00:00", os.time())
        publish()
        cb(true)
      end)
    end)
  end)
end

local fetchToday

local function stop(cb)
  cb = cb or function() end
  if not current then
    return cb(false)
  end
  splitAtMidnight(function(ok)
    local c = current
    if not ok or not c then
      return cb(false)
    end
    local label = T.taskToString(c.task)
    withUser(function(uid, userErr)
      if not uid then
        report(userErr, `Failed to stop task: {label}`)
        return cb(false)
      end
      local body = T.payload(c.id, c.from, T.time(os.time()), c.comment, c.date, c.task.taskId, uid)
      api("PATCH", `/api/v1/activities/{c.id}`, body, function(_, err)
        -- If the activity is not found, assume it was already stopped.
        if err and err.kind ~= "notfound" then
          report(err, `Failed to stop task: {label}`)
          return cb(false)
        end
        if current == c then
          stopInternal()
        end
        fetchToday()
        cb(true)
      end)
    end)
  end)
end

local function create(task, comment, resumed)
  local label = T.taskToString(task)
  local failure = resumed and `Failed to resume activity: {comment}` or `Failed to start task: {label}`
  local now = os.time()
  local date, from = T.date(now), T.time(now)
  withUser(function(uid, userErr)
    if not uid then
      return report(userErr, failure)
    end
    api("POST", "/api/v1/activities", T.payload(nil, from, nil, comment, date, task.taskId, uid), function(resp, err)
      local id = resp and resp.data and resp.data.id
      if not id then
        return report(err or { kind = "http", msg = "no activity id" }, failure)
      end
      setTracking(id, task, comment, date, from)
      notify("notify_start_activity", "Activity started", (resumed and "Resumed: " or "") .. label)
    end)
  end)
end

-- Starts an activity, stopping the running one first.
local function start(task, comment, resumed)
  if not current then
    return create(task, comment, resumed)
  end
  stop(function(stopped)
    if stopped then
      create(task, comment, resumed)
    end
  end)
end

-- Target and balance only change with the date, so they are fetched once per
-- date; a failed request clears the date so the next activity check retries.
-- The balance is the one at the last reported day, like the Timed frontend's
-- "last valid timesheet", so an unfinished today does not drag it down.
-- ponytail: a public holiday or an absence today still shows the full target;
-- check /public-holidays and /absences if that matters.
local function fetchDay()
  local now = os.time()
  local date = T.date(now)
  if day.date == date then
    return
  end
  local d = { date = date }
  day = d
  local function get(path, apply)
    api("GET", path, nil, function(resp, err)
      if day ~= d then
        return
      end
      if not resp then
        d.date = nil
        return report(err)
      end
      apply(resp)
      publishDay()
    end)
  end
  withUser(function(uid, err)
    if not uid then
      d.date = nil
      return report(err)
    end
    get(`/api/v1/employments?user={uid}&date={date}&include=location`, function(resp)
      local weekday = tonumber(os.date("%w", now))
      d.target = T.target(resp, weekday == 0 and 7 or weekday)
    end)
    get(`/api/v1/worktime-balances?user={uid}&last_reported_date=1`, function(resp)
      local attrs = resp.data and resp.data[1] and resp.data[1].attributes
      if attrs then
        d.balance, d.balanceDate = T.parseDuration(attrs.balance), attrs.date
      end
    end)
  end)
end

local function checkActivity()
  if checking then
    return
  end
  checking = true
  api("GET", "/api/v1/activities?active=true&" .. INCLUDE, nil, function(resp, err)
    checking = false
    if not resp then
      return report(err)
    end
    setLoggedIn(true)
    -- Timed only supports one activity at a time.
    local activity = resp.data and resp.data[1]
    if activity and (not current or tostring(activity.id) ~= tostring(current.id)) then
      local task = T.taskFromIncluded(resp.included)
      if cfg("add_new_activities") and T.addTask(tasks, task) then
        saveTasks()
      end
      local attrs = activity.attributes
      setTracking(activity.id, task, attrs.comment or "", attrs.date, attrs["from-time"] or "00:00:00")
      notify("notify_new_activity", "New activity detected", T.taskToString(task))
    elseif not activity and current then
      stopInternal()
    end
    splitAtMidnight(function() end)
    fetchDay()
    fetchToday()
  end)
end

---- today's activities and the task catalog

-- Also runs on every activity check, so "loading" only shows until the first
-- answer instead of flashing in the open panel.
fetchToday = function()
  if not todayLoaded then
    noctalia.state.set("today", { status = "loading" })
  end
  local now = os.time()
  api("GET", `/api/v1/activities?day={T.date(now)}&{INCLUDE}`, nil, function(resp, err)
    if not resp then
      todayLoaded = false
      noctalia.state.set("today", { status = "error" })
      return report(err)
    end
    local items, total, finished = T.groupToday(resp, T.parseTime(T.time(now)))
    todayLoaded = true
    noctalia.state.set("today", { status = "ok", items = items, total = T.formatDuration(total) })
    worked = finished
    publishDay()
  end)
end

-- The query the Timed frontend uses: the tasks reported most in the last 60 days.
local function fetchFrequent()
  api("GET", "/api/v1/tasks?my_most_frequent=10&include=project%2Cproject.customer", nil, function(resp, err)
    if not resp then
      report(err)
    end
    noctalia.state.set("frequent", T.tasks(resp or {}))
  end)
end

-- Stops the running activity, or resumes the latest one.
local function toggle()
  if current then
    stop()
  elseif last then
    start(last.task, last.comment, true)
  else
    noctalia.notify("Timed", "No previous activity to resume. Pick a task in the panel.")
  end
end

local function fetchCatalog(kind, path, parent)
  api("GET", path, nil, function(resp, err)
    if not resp then
      report(err)
    end
    noctalia.state.set("catalog." .. kind, {
      parent = parent,
      items = T.entries(resp and resp.data, kind == "customers"),
    })
  end)
end

---- device login

local function loginFailed(reason)
  noctalia.log(`login failed: {reason}`)
  login = nil
  publish()
  notify("notify_login", "Login error", "Do you want to try again?", {
    actions = { { id = "login", label = "Retry" } },
    onAction = "onLoginAction",
  }, true)
end

local function requestDeviceCode(conf, verifier, challenge)
    postForm(conf.device_authorization_endpoint, {
      client_id = cfg("oidc_client_id"),
      scope = "openid",
      code_challenge = challenge,
      code_challenge_method = "S256",
    }, function(res, json)
      if res.status ~= 200 or not json or not json.device_code then
        return loginFailed(`device authorization failed (HTTP {res.status})`)
      end
      local interval = math.max(json.interval or 5, 5)
      login = {
        deviceCode = json.device_code,
        userCode = json.user_code,
        url = json.verification_uri_complete or json.verification_uri,
        tokenEndpoint = conf.token_endpoint,
        verifier = verifier,
        interval = interval,
        nextPoll = os.time() + interval,
        expiresAt = os.time() + (json.expires_in or 600),
      }
      publish()
      noctalia.runAsync({ "xdg-open", login.url })
      notify("notify_login", "Login to Timed", `Confirm the code {login.userCode} in your browser.`)
    end)
end

-- OAuth 2.0 device authorization grant with PKCE: the browser confirms a code
-- while the service polls the token endpoint, so no local callback server is
-- needed, and only the holder of the code verifier can redeem the login.
local function startLogin()
  if login then
    return
  end
  login = {}
  oidcConfig(function(conf, err)
    if not conf then
      return loginFailed(err.msg)
    end
    if not conf.device_authorization_endpoint then
      return loginFailed("the SSO does not offer the device authorization grant")
    end
    noctalia.runAsync(PKCE_COMMAND, function(res)
      local verifier, challenge = string.match(res.stdout, "^(%S+) (%S+)$")
      if res.exitCode ~= 0 or not verifier then
        return loginFailed(`could not create the PKCE challenge: {res.stderr}`)
      end
      requestDeviceCode(conf, verifier, challenge)
    end)
  end)
end

local function pollLogin(now)
  local attempt = login
  if not attempt.deviceCode or attempt.polling or now < attempt.nextPoll then
    return
  end
  if now >= attempt.expiresAt then
    return loginFailed("the login code expired")
  end
  attempt.polling = true
  attempt.nextPoll = now + attempt.interval
  postForm(attempt.tokenEndpoint, {
    grant_type = "urn:ietf:params:oauth:grant-type:device_code",
    device_code = attempt.deviceCode,
    code_verifier = attempt.verifier,
    client_id = cfg("oidc_client_id"),
  }, function(res, json)
    attempt.polling = false
    if login ~= attempt then
      return
    end
    local problem = json and json.error
    if res.status == 200 and json and json.access_token then
      login = nil
      saveToken(json)
      userId = nil
      resetDay()
      loggedIn = true
      loginNoticeShown = false
      publish()
      notify("notify_login", "Login successful", "You are now logged in.")
      checkActivity()
    elseif problem == "slow_down" then
      attempt.interval += 5
    elseif problem ~= "authorization_pending" and res.status ~= 0 then
      loginFailed(problem or `HTTP {res.status}`)
    end
  end)
end

local function logout()
  login = nil
  userId = nil
  resetDay()
  clearToken()
  loginNoticeShown = true -- logging out on purpose is not an expired login
  setLoggedIn(false)
  publish()
end

---- reminders

local function checkIdleReminder(now)
  if not cfg("enable_idle_reminder") then
    return
  end
  if current then
    lastStopped = nil
    snoozeIdle = 0
    return
  end
  lastStopped = lastStopped or now
  if now < snoozeIdle then
    return
  end
  if now - lastStopped >= cfg("idle_reminder_interval") * 60 then
    noctalia.notify("No activity running", "You have not started a Timed activity for a while.", {
      actions = SNOOZE_ACTIONS,
      onAction = "onSnooze",
      context = "idle",
    })
    lastStopped = now
    snoozeIdle = 0
  end
end

local function checkActivityReminder(now)
  if not cfg("enable_activity_reminder") then
    return
  end
  if not current then
    snoozeActivity = 0
    return
  end
  if now < snoozeActivity then
    return
  end
  local interval = cfg("activity_reminder_interval") * 60
  if now - current.startTs >= interval then
    noctalia.notify(
      "Activity running for a long time",
      "You've been working for a while! Would you like to stop the activity or extend your focus time?",
      { actions = SNOOZE_ACTIONS, onAction = "onSnooze", context = "activity" }
    )
    snoozeActivity = now + interval
  end
end

---- host callbacks

function onLoginAction()
  startLogin()
end

function onSnooze(id, context)
  local resumeAt = os.time() + (tonumber(id) or 15) * 60
  if context == "idle" then
    snoozeIdle = resumeAt
  else
    snoozeActivity = resumeAt
  end
  notify(
    context == "idle" and "notify_idle_snooze" or "notify_activity_snooze",
    "Timed snoozing...",
    `Timed reminder snoozes until {T.time(resumeAt)}.`
  )
end

function update()
  local now = os.time()
  if login then
    pollLogin(now)
  end
  if now >= nextCheck then
    nextCheck = now + cfg("activity_check_interval") * 60
    checkActivity()
  end
  if now >= nextReminder then
    nextReminder = now + 60
    checkIdleReminder(now)
    checkActivityReminder(now)
  end
end

-- Defined so a settings change keeps the tracking state instead of restarting
-- the service; settings are read where they are used.
function onConfigChanged()
  userId = nil
  day = {}
  nextCheck = 0
end

function onResume()
  nextCheck = 0
end

local commands = {
  start = function(c)
    start(c.task, c.comment or "", c.resumed)
  end,
  stop = function()
    stop()
  end,
  check = function()
    tokenLoaded = false -- pick up a login made outside the plugin
    checkActivity()
  end,
  toggle = toggle,
  login = startLogin,
  logout = logout,
  fetchToday = fetchToday,
  fetchFrequent = fetchFrequent,
  fetchCustomers = function()
    fetchCatalog("customers", "/api/v1/customers")
  end,
  fetchProjects = function(c)
    fetchCatalog("projects", `/api/v1/projects?customer={c.id}`, c.id)
  end,
  fetchTasks = function(c)
    fetchCatalog("tasks", `/api/v1/tasks?project={c.id}`, c.id)
  end,
  addTask = function(c)
    if T.addTask(tasks, c.task) then
      saveTasks()
    end
  end,
  removeTask = function(c)
    if tasks[c.index] then
      table.remove(tasks, c.index)
      saveTasks()
    end
  end,
  moveTask = function(c)
    local to = c.index + c.delta
    if tasks[c.index] and tasks[to] then
      tasks[c.index], tasks[to] = tasks[to], tasks[c.index]
      saveTasks()
    end
  end,
}

noctalia.state.watch("cmd", function(c)
  local handler = type(c) == "table" and commands[c.op]
  if handler then
    handler(c)
  end
end)

function onIpc(event)
  if event == "check" or event == "stop" or event == "toggle" or event == "login" then
    commands[event]({})
  end
end

for _, tool in ipairs({ "secret-tool", "openssl", "xdg-open" }) do
  if not noctalia.commandExists(tool) then
    noctalia.notifyError("Timed", `{tool} is required to log in.`)
  end
end
loadTasks()
local rawLast = noctalia.readFile(lastPath())
last = rawLast and noctalia.json.decode(rawLast) or nil
publish()

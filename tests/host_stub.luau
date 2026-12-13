-- A fake Noctalia host for tests/run.sh: a controllable clock, canned HTTP
-- routes, an in-memory keyring and recorded notifications.

local realOs = os
local host = {
  now = realOs.time(),
  config = {
    backend_url = "https://timed.test/",
    sso_url = "https://sso.test/realms/x",
    oidc_client_id = "timed-client",
    activity_check_interval = 5,
    add_new_activities = true,
    enable_idle_reminder = true,
    idle_reminder_interval = 15,
    enable_activity_reminder = true,
    activity_reminder_interval = 60,
    notify_start_activity = true,
    notify_stop_activity = true,
    notify_new_activity = true,
    notify_login = true,
    notify_idle_snooze = true,
    notify_activity_snooze = true,
  },
  routes = {},
  requests = {},
  notes = {},
  opened = {},
  files = {},
  secret = nil,
  state = {},
  watchers = {},
}

-- Shadows the global for the library and the service bundled below.
local os = {
  time = function(t)
    return t and realOs.time(t) or host.now
  end,
  date = function(format, ts)
    return realOs.date(format, ts or host.now)
  end,
}

local function copy(value)
  if type(value) ~= "table" then
    return value
  end
  local out = {}
  for k, v in pairs(value) do
    out[k] = copy(v)
  end
  return out
end

-- Newest route wins. handler(req) returns status, body.
function host.route(method, pattern, handler)
  table.insert(host.routes, 1, { method = method, pattern = pattern, handler = handler })
end

local function record(isError)
  return function(title, body, options)
    table.insert(host.notes, { title = title, body = body, options = options, isError = isError })
  end
end

noctalia = {
  setUpdateInterval = function() end,
  log = function() end,
  getConfig = function(key)
    return host.config[key]
  end,
  commandExists = function()
    return true
  end,
  pluginDataDir = function()
    return "/data"
  end,
  readFile = function(path)
    return host.files[path]
  end,
  writeFile = function(path, content)
    host.files[path] = content
    return true
  end,
  notify = record(false),
  notifyError = record(true),
  runAsync = function(cmd, cb)
    local result = { exitCode = 0, stdout = "", stderr = "" }
    if type(cmd) == "string" and string.find(cmd, "openssl", 1, true) then
      result.stdout = "test-verifier test-challenge"
    elseif type(cmd) == "string" then
      -- `secret-tool store < token.tmp; rm token.tmp`
      host.secret, host.files["/data/token.tmp"] = host.files["/data/token.tmp"], nil
    elseif cmd[1] == "xdg-open" then
      table.insert(host.opened, cmd[2])
    elseif cmd[2] == "clear" then
      host.secret = nil
    elseif cmd[2] == "lookup" then
      result = { exitCode = host.secret and 0 or 1, stdout = host.secret or "", stderr = "" }
    end
    if cb then
      cb(result)
    end
    return true
  end,
  http = function(req, cb)
    req.method = req.method or "GET"
    table.insert(host.requests, req)
    for _, route in ipairs(host.routes) do
      if route.method == req.method and string.find(req.url, route.pattern, 1, true) then
        local status, body = route.handler(req)
        cb({ ok = true, status = status, body = body or "" })
        return true
      end
    end
    error(`no route for {req.method} {req.url}`)
  end,
  -- "JSON" is a deep copy, so tests can inspect bodies as tables.
  json = { encode = copy, decode = copy },
  string = {
    urlEncode = tostring,
  },
  state = {
    set = function(key, value)
      host.state[key] = copy(value)
      for _, watcher in ipairs(host.watchers[key] or {}) do
        watcher(copy(value))
      end
    end,
    get = function(key)
      return host.state[key]
    end,
    watch = function(key, fn)
      host.watchers[key] = host.watchers[key] or {}
      table.insert(host.watchers[key], fn)
    end,
  },
}

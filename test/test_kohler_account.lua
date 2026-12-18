-- The Kohler Generators account driver against a scripted KOHLER cloud answering with the mock's
-- replies: sign-in from the Email and Password properties and its Login Status, Account Connected
-- and Account Disconnected on real changes only, a binding and a record handed off per generator,
-- Add Generators, a generator that leaves the account and its companion marked, a 429 that pauses the poll, a wrong
-- password that stops, alerts and event logs handed on every 2 minutes, and a faster poll while a generator runs.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_kohler_account.lua

local T = require("testlib")

require("c4_shim")

local root = (debug.getinfo(1, "S").source:match("^@(.*[/\\])") or "./") .. ".."
local DRIVER = root .. "/drivers/kohler_generators/driver.lua"

local constants = require("constants")
constants.CLIENT_ID = "test-client"
constants.CLIENT_SECRET = "test-secret"
constants.API_KEY = "test-api-key"

local JSON = require("JSON")

local FIXTURES = (debug.getinfo(1, "S").source:match("^@(.*[/\\])") or "./") .. "fixtures/kohler/"

--- @param name string
--- @return table
local function fixture(name)
  local file = assert(io.open(FIXTURES .. name, "r"))
  local body = file:read("*a")
  file:close()
  return JSON:decode(body)
end

require("drivers-common-public.global.lib")
require("drivers-common-public.global.url")
require("drivers-common-public.global.timer")

local now = 1790000000
os.time = function(t)
  return t and 0 or now
end

-- ─── Scripted cloud ────────────────────────────────────────────────────────

local homes = fixture("demo-homes.json")
local requests = {}
--- The answers the next token requests get, in order; then a new token.
local tokenAnswers = {}
--- The answers the next API calls get, in order; then the fixtures.
local apiAnswers = {}
local issued = 0
--- When set, the answer every API call gets.
local apiAlways = nil
--- When set, the answer every generator record read gets.
local deviceAlways = nil
--- When set, the answer every alerts read gets.
local alertsAlways = nil
--- When set, every answer waits in it, to be released by calling it.
--- @type function[]|nil
local held = nil
--- A record a generator answers with in place of its fixture, by id.
local deviceAnswers = {}
--- The answers the next commands (POST, PUT) get, in order; then 204.
local writeAnswers = {}

urlDo = function(method, url, data, _headers, callback, context)
  requests[#requests + 1] = { method = method, url = url, data = data }
  -- A runaway loop of requests is left unanswered, so it ends and its count shows.
  if #requests > 100 then
    return
  end
  local code, body, responseHeaders = 404, { message = "Not Found" }, {}
  if url:sub(-#constants.TOKEN_PATH) == constants.TOKEN_PATH then
    local answer = table.remove(tokenAnswers, 1)
    if answer then
      code, body, responseHeaders = answer[1], answer[2], answer[3] or {}
    else
      issued = issued + 1
      code, body = 200, { access_token = "access-" .. issued, refresh_token = "refresh-" .. issued, expires_in = 3600 }
    end
  elseif method ~= "GET" then
    local answer = table.remove(writeAnswers, 1) or { 204, "" }
    code, body, responseHeaders = answer[1], answer[2], answer[3] or {}
  else
    local answer = apiAlways
      or (url:find("/devices/%d+%?") and deviceAlways)
      or (url:find("/alerts%?") and alertsAlways)
      or table.remove(apiAnswers, 1)
    if answer then
      code, body, responseHeaders = answer[1], answer[2], answer[3] or {}
    elseif url:find("/homeowner/homes$") then
      code, body = 200, homes
    elseif url:find("/devices/%d+/alerts%?") or url:find("/devices/%d+/events%?") then
      code, body = 200, {}
    else
      local id = url:match("/devices/(%d+)%?")
      if id then
        code, body = 200, deviceAnswers[id] or fixture("device-" .. id .. ".json")
      end
    end
  end
  if held then
    held[#held + 1] = function()
      callback(nil, code, responseHeaders, body, context, url)
    end
    return
  end
  callback(nil, code, responseHeaders, body, context, url)
end

--- @param pattern string
--- @return integer
local function sent(pattern)
  local n = 0
  for _, r in ipairs(requests) do
    if r.url:find(pattern) then
      n = n + 1
    end
  end
  return n
end

-- ─── What the driver tells Control4 ─────────────────────────────────────────

local props = {}
local realUpdateProperty = C4.UpdateProperty
C4.UpdateProperty = function(self, name, value, ...)
  props[name] = value
  return realUpdateProperty(self, name, value, ...)
end

local events = {}
local EVENT_NAMES = { "Account Connected", "Account Disconnected" }
C4.FireEventByID = function(_, id)
  events[#events + 1] = EVENT_NAMES[id]
end

local toProxy = {}
local realSendToProxy = C4.SendToProxy
C4.SendToProxy = function(self, idBinding, command, tParams, ...)
  toProxy[#toProxy + 1] = { binding = idBinding, command = command, params = tParams }
  return realSendToProxy(self, idBinding, command, tParams, ...)
end

--- @param command string
--- @return table<integer, table> params by binding
local function proxySends(command)
  local out = {}
  for _, s in ipairs(toProxy) do
    if s.command == command then
      out[s.binding] = s.params
    end
  end
  return out
end

--- The wait each poll was set for, in milliseconds, in order.
local polls = {}
local realSetTimer = SetTimer
SetTimer = function(name, ms, ...)
  if name == "KohlerPoll" then
    polls[#polls + 1] = ms
  end
  return realSetTimer(name, ms, ...)
end

-- ─── A project ─────────────────────────────────────────────────────────────

local ME = C4:GetDeviceID()
local UTILITY, GARAGE = 10, 11
ShimSetDevices({
  [UTILITY] = { deviceName = "Utility", driverFileName = "roomdevice.c4i" },
  [GARAGE] = { deviceName = "Garage", driverFileName = "roomdevice.c4i" },
})
ShimSetRoom(UTILITY)
ShimSetDriverFiles({ "kohler_generator.c4z" })

local xmlFile = assert(io.open(root .. "/drivers/kohler_generators/driver.xml", "r"))
local CONFIG = xmlFile:read("*a"):match("<config>(.*)</config>")
xmlFile:close()
C4.GetDriverConfigInfo = function(_, key)
  return ({ minimum_os_version = "3.3.0", version = "20261125", model = "Kohler Generators", config = CONFIG })[key]
end
C4.GetVersionInfo = function()
  return { version = "4.3.0" }
end
Properties["Email"] = ""
Properties["Password"] = ""
Properties["Poll Interval"] = "60 seconds"
Properties["Automatic Updates"] = "Off"
Properties["Log Level"] = "3 - Info"
Properties["Log Mode"] = "Off"
Properties["Cloud Monitoring"] = "Enabled"
Properties["Cloud Status"] = ""
Properties["Login Status"] = ""
Properties["Driver Status"] = ""
package.preload["cloud-client-byte"] = function()
  return {}
end
-- A product id keeps the license gate from stopping the account at its load.
require("lib.drivercentral").PRODUCT_ID = 999

local bindings = require("lib.bindings")

--- @param id integer
--- @return integer|nil
local function bindingOf(id)
  local binding = bindings:getDynamicBinding(constants.BINDING_NAMESPACE, tostring(id))
  return binding and binding.bindingId
end

--- @param name string
--- @param value string
local function setProperty(name, value)
  Properties[name] = value
  OnPropertyChanged(name)
end

dofile(DRIVER)
-- Without luasocket the shim's TCP client can't refresh Navigators.
function RefreshNavs() end
OnDriverInit()
ShimLateInit()

T.section("with no email or password")
T.eq("Login Status asks for them", props["Login Status"], "Enter email and password")
T.eq("nothing is sent", #requests, 0)
T.eq("Account Connected is false", require("lib.values"):getValue("Account Connected").value, false)
T.eq("no event", events, {})

T.section("entering them signs in and reads the account")
setProperty("Email", "demo@example.com")
T.eq("an email alone sends nothing", #requests, 0)
setProperty("Password", "demo-password")
T.eq("one sign-in", sent(constants.TOKEN_PATH .. "$"), 1)
T.eq("Login Status", props["Login Status"], "Logged In")
T.eq("Driver Status starts adding the generators", props["Driver Status"], "Adding generator 1 of 3...")
T.eq("Account Connected fires", events, { "Account Connected" })
T.eq("Account Connected is true", require("lib.values"):getValue("Account Connected").value, true)
T.eq("each generator's record is read, from its host", sent("/devices/%d+%?sourceDeviceHost=Oncue$"), 3)
T.truthy("a binding for 58001", bindingOf(58001))
T.truthy("for 58002", bindingOf(58002))
T.truthy("for 58003", bindingOf(58003))

T.section("signing in gives every generator a companion")
--- Runs a companion setup under way to its end, answering every add and firing every timer as it goes.
local function finishAdds()
  for _ = 1, 20 do
    if ShimPendingAdds() == 0 and not require("lib.companions").running then
      break
    end
    ShimAnswerAdds()
    ShimFireTimers()
  end
end

--- Runs Add Generators to its end.
local function addGenerators()
  EC.Add_Generators()
  finishAdds()
end

toProxy = {}
finishAdds()
local companionOf = {}
for _, id in ipairs({ 58001, 58002, 58003 }) do
  companionOf[id] = next(C4:GetBoundConsumerDevices(ME, bindingOf(id)) or {})
end
T.truthy("58001 has one", companionOf[58001])
T.truthy("58002 has one", companionOf[58002])
T.truthy("58003 has one", companionOf[58003])
T.eq("named after its generator", C4:GetDeviceDisplayName(companionOf[58001] + 1), "Demo Generator")
T.eq(
  "in this driver's room",
  C4:GetDevices({ DeviceIds = tostring(companionOf[58002]) })[companionOf[58002]].roomId,
  UTILITY
)
local handed = proxySends(constants.CMD.UPDATE_GENERATOR)
T.truthy("each is handed its record", handed[bindingOf(58003)])
T.eq("the whole record", JSON:decode(handed[bindingOf(58003)].JSON).device.id, 58003)
T.eq("Driver Status when done", props["Driver Status"], "Connected (3 generators)")

T.section("a companion that starts up is handed its record")
toProxy = {}
RFP.REFRESH_STATE(bindingOf(58001), "REFRESH_STATE", {})
T.truthy("updateGenerator", proxySends(constants.CMD.UPDATE_GENERATOR)[bindingOf(58001)])

T.section("a generator that leaves the account goes offline")
toProxy = {}
local cabin = table.remove(homes[2].devices)
EC.Refresh_Generators()
T.truthy("goOffline to its companion", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58003)])
T.eq("Driver Status counts the rest", props["Driver Status"], "Connected (2 generators)")
T.truthy("its binding stays, so its programming does", bindingOf(58003))
local cabinProxy = companionOf[58003] + 1
addGenerators()
T.eq(
  "Add Generators marks its companion",
  C4:GetDeviceDisplayName(cabinProxy),
  "Demo Cabin Generator - REMOVED FROM KOHLER"
)
T.eq("and leaves the others' names", C4:GetDeviceDisplayName(companionOf[58001] + 1), "Demo Generator")
addGenerators()
T.eq("only once", C4:GetDeviceDisplayName(cabinProxy), "Demo Cabin Generator - REMOVED FROM KOHLER")
table.insert(homes[2].devices, cabin)
EC.Refresh_Generators()
T.eq("it comes back", props["Driver Status"], "Connected (3 generators)")
addGenerators()
T.eq("the next Add Generators restores its name", C4:GetDeviceDisplayName(cabinProxy), "Demo Cabin Generator")
T.eq("and adds no companion", TableLength(C4:GetDevicesByC4iName("kohler_generator.c4z") or {}), 3)

T.section("a companion the integrator takes away isn't added again until Add Generators runs")
C4:Unbind(companionOf[58001], constants.GENERATOR_BINDING)
EC.Refresh_Generators()
finishAdds()
T.eq("the refresh leaves it", next(C4:GetBoundConsumerDevices(ME, bindingOf(58001)) or {}), nil)
addGenerators()
T.truthy("Add Generators gives it one", next(C4:GetBoundConsumerDevices(ME, bindingOf(58001)) or {}))

T.section("a generator new to the account gets a companion on its own, and a deleted one doesn't come back with it")
requests = {}
local barn = next(C4:GetBoundConsumerDevices(ME, bindingOf(58002)) or {})
C4:Unbind(barn, constants.GENERATOR_BINDING)
ShimSetDeviceHidden(barn, true)
local newcomer = JSON:decode(JSON:encode(cabin))
newcomer.id = 58004
newcomer.displayName = "Demo Shop Generator"
table.insert(homes[2].devices, newcomer)
EC.Refresh_Generators()
finishAdds()
T.truthy("58004 has one", next(C4:GetBoundConsumerDevices(ME, bindingOf(58004)) or {}))
T.eq("the deleted one gets none", next(C4:GetBoundConsumerDevices(ME, bindingOf(58002)) or {}), nil)
T.eq("and only the new one was added", TableLength(C4:GetDevicesByC4iName("kohler_generator.c4z") or {}), 3)
addGenerators()
T.truthy("Add Generators gives the deleted one a new one", next(C4:GetBoundConsumerDevices(ME, bindingOf(58002)) or {}))
table.remove(homes[2].devices)
EC.Refresh_Generators()

T.section("a generator found while a setup runs gets one at the next read")
do
  requests = {}
  local first = JSON:decode(JSON:encode(cabin))
  first.id, first.displayName = 58006, "Demo Pool Generator"
  table.insert(homes[2].devices, first)
  EC.Refresh_Generators()
  T.truthy("a setup is under way", require("lib.companions").running)
  local second = JSON:decode(JSON:encode(cabin))
  second.id, second.displayName = 58007, "Demo Dock Generator"
  table.insert(homes[2].devices, second)
  EC.Refresh_Generators()
  finishAdds()
  EC.Refresh_Generators()
  finishAdds()
  T.truthy("the first gets one", next(C4:GetBoundConsumerDevices(ME, bindingOf(58006)) or {}))
  T.truthy("so does the one found while it ran", next(C4:GetBoundConsumerDevices(ME, bindingOf(58007)) or {}))
  table.remove(homes[2].devices)
  table.remove(homes[2].devices)
  EC.Refresh_Generators()
  finishAdds()
end

T.section("a 429 pauses the poll for the wait it names")
apiAnswers = { { 429, { message = "Too Many Requests" }, { ["Retry-After"] = "120" } } }
EC.Refresh_Generators()
T.contains("Driver Status says so", props["Driver Status"], "Rate limited")
requests = {}
ShimFireTimers()
T.eq("the poll sends nothing while paused", #requests, 0)
now = now + 121
ShimFireTimers()
T.eq("then reads again", sent("/homeowner/homes$"), 1)

T.section("an expired sign-in on a read signs in again")
requests = {}
apiAnswers = { { 401, { message = "Unauthorized" } } }
EC.Refresh_Generators()
T.eq("one new sign-in", sent(constants.TOKEN_PATH .. "$"), 1)
T.eq("still connected", props["Driver Status"], "Connected (3 generators)")
T.eq("no event", events, { "Account Connected" })

T.section("a wrong password stops and says so")
toProxy = {}
tokenAnswers = { { 400, { error = "invalid_grant", error_description = "The credentials provided were invalid." } } }
setProperty("Password", "wrong")
T.eq("Login Status", props["Login Status"], "Invalid email or password")
T.eq("Account Disconnected fires", events, { "Account Connected", "Account Disconnected" })
T.eq("Account Connected is false", require("lib.values"):getValue("Account Connected").value, false)
T.truthy("the generators go offline", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58001)])
requests = {}
ShimFireTimers()
T.eq("and nothing is tried again", #requests, 0)
toProxy = {}
RFP.REFRESH_STATE(bindingOf(58002), "REFRESH_STATE", {})
T.truthy("a companion that asks is told it is offline", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58002)])

T.section("a sign-in the service refuses")
tokenAnswers = { { 400, { error = "mfa_required", error_description = "A second factor is required." } } }
EC.Reconnect()
T.eq("Login Status", props["Login Status"], "Sign-in refused")
requests = {}
ShimFireTimers()
T.eq("nothing is tried again", #requests, 0)

T.section("a sign-in that fails for now tries again on its own")
tokenAnswers = { { 503, "Service Unavailable" } }
setProperty("Password", "demo-password")
T.eq("Login Status", props["Login Status"], "Login failed")
T.contains("Driver Status names the wait", props["Driver Status"], "retrying in 5s")
ShimFireTimers()
T.eq("then signs in", props["Login Status"], "Logged In")
T.eq("Account Connected fires again", events[#events], "Account Connected")

T.section("an access token that runs out is refreshed by the next poll")
requests = {}
now = now + 3600
ShimFireTimers()
local grants = {}
for _, r in ipairs(requests) do
  if r.url:sub(-#constants.TOKEN_PATH) == constants.TOKEN_PATH then
    grants[#grants + 1] = r.data:match("grant_type=([%w_]+)")
  end
end
T.eq("one refresh grant", grants, { "refresh_token" })
T.eq("then the account is read", sent("/homeowner/homes$"), 1)
T.eq("and every generator", sent("/devices/%d+%?"), 3)
T.eq("still logged in", props["Login Status"], "Logged In")

T.section("reads refused even with a fresh sign-in wait before signing in again")
requests = {}
apiAlways = { 401, { message = "Unauthorized" } }
EC.Refresh_Generators()
T.eq("the read, a sign-in and the read again, then it stops", #requests, 3)
T.eq("Login Status says so", props["Login Status"], "KOHLER refused access")
T.contains("Driver Status names the wait", props["Driver Status"], "retrying in 5s")
T.eq("Account Connected is false", require("lib.values"):getValue("Account Connected").value, false)
T.eq("Account Disconnected fires", events[#events], "Account Disconnected")
local firedBefore = #events
requests = {}
ShimFireTimers()
T.eq("the retry reads, signs in and reads once more", #requests, 3)
T.contains("and waits longer", props["Driver Status"], "retrying in 10s")
T.eq("a retry that is refused again fires nothing", #events, firedBefore)
apiAlways = nil
ShimFireTimers()
T.eq("once reads work again", props["Login Status"], "Logged In")
T.eq("Account Connected fires once", { #events - firedBefore, events[#events] }, { 1, "Account Connected" })
T.eq("Account Connected is true", require("lib.values"):getValue("Account Connected").value, true)
T.eq("the generators are read", props["Driver Status"], "Connected (3 generators)")

T.section("after refused reads, the account is connected again though a record read fails for another reason")
requests = {}
apiAlways = { 401, { message = "Unauthorized" } }
EC.Refresh_Generators()
T.eq("Account Connected is false", require("lib.values"):getValue("Account Connected").value, false)
local firedAt = #events
apiAlways, deviceAlways = nil, { 503, "Service Unavailable" }
ShimFireTimers()
T.eq("Account Connected is true", require("lib.values"):getValue("Account Connected").value, true)
T.eq("Account Connected fires once", { #events - firedAt, events[#events] }, { 1, "Account Connected" })
deviceAlways = nil
now = now + 3600
ShimFireTimers()
T.eq("the generators are read again", props["Driver Status"], "Connected (3 generators)")

T.section("a read answered after Reset Driver is not taken")
held = {}
EC.Refresh_Generators()
local valuesLib = require("lib.values")
local realReset, resets = valuesLib.reset, 0
valuesLib.reset = function(self)
  resets = resets + 1
  return realReset(self)
end
EC.Reset_Driver({ ["Are You Sure?"] = "Yes" })
valuesLib.reset = realReset
T.eq("Reset Driver resets the variables", resets, 1)
T.eq("and makes Account Connected again", valuesLib:getValue("Account Connected").value, false)
T.eq("the conditional reads it too", TC.ACCOUNT_CONNECTED("", { VALUE = "Connected", LOGIC = "EQUAL" }), false)
local stale = table.remove(held, 1)
local signIn = held
held = nil
stale()
T.falsy("no binding comes back from it", bindingOf(58001))
T.eq("nor a count", props["Driver Status"], "Connecting")
local eventsBeforeSignIn = #events
for _, release in ipairs(signIn) do
  release()
end
T.eq("the new sign-in reads the account", props["Driver Status"], "Connected (3 generators)")
T.eq("and fires Account Connected", events[eventsBeforeSignIn + 1], "Account Connected")
T.truthy("and binds it", bindingOf(58001))

T.section("a read answered after the email changes is not taken")
held = {}
EC.Refresh_Generators()
setProperty("Email", "other@example.com")
stale = table.remove(held, 1)
held = nil
stale()
T.eq("the old account's generators are not shown", props["Driver Status"], "Connecting")

T.section("generators that all fail in one poll pause it once")
setProperty("Email", "demo@example.com")
T.eq("signed in again", props["Login Status"], "Logged In")
local unavailable = { 503, { message = "Service Unavailable" } }
apiAnswers = { { 200, homes }, unavailable, unavailable, unavailable }
EC.Refresh_Generators()
requests = {}
now = now + 29
ShimFireTimers()
T.eq("the poll waits out the first step of the backoff", #requests, 0)
now = now + 2
ShimFireTimers()
T.eq("and no more: it reads again after 30 seconds", sent("/homeowner/homes$"), 1)

T.section("record reads that keep failing with 5xx pause longer each poll, though the account is read")
deviceAlways = { 503, { message = "Service Unavailable" } }
EC.Refresh_Generators()
local function staleCount(key)
  local n = 0
  for _, s in ipairs(toProxy) do
    if s.command == constants.CMD.READS_STALE and s.binding == bindingOf(key) then
      n = n + 1
    end
  end
  return n
end
toProxy = {}
local outageAt = now
for _, wait in ipairs({ 30, 60, 120, 240 }) do
  requests = {}
  now = now + wait - 1
  ShimFireTimers()
  T.eq(string.format("no read before %ds", wait), #requests, 0)
  now = now + 1
  ShimFireTimers()
  T.eq(string.format("a read at %ds", wait), sent("/homeowner/homes$"), 1)
  if now - outageAt <= 120 then
    T.eq(string.format("still online after %ds without a read", now - outageAt), staleCount(58001), 0)
  end
end
T.eq("told once its reads stopped, after two Poll Intervals", staleCount(58001), 1)
toProxy = {}
RFP.REFRESH_STATE(bindingOf(58001), "REFRESH_STATE", {})
T.eq("a companion that asks again in the outage is handed its record", #toProxy, 3)
T.eq("then told again its reads stopped", toProxy[2].command, constants.CMD.READS_STALE)
deviceAlways = nil
now = now + 300
toProxy = {}
EC.Refresh_Generators()
T.eq("a refresh that reads everything", props["Driver Status"], "Connected (3 generators)")
T.truthy("brings the generator back", proxySends(constants.CMD.UPDATE_GENERATOR)[bindingOf(58001)])
T.eq("and isn't told again", staleCount(58001), 0)
toProxy = {}
now = now + 130
ShimFireTimers()
T.eq("a poll late past two Poll Intervals whose read works tells nothing", staleCount(58001), 0)

T.section("record reads refused even after a fresh sign-in wait longer each time")
deviceAlways = { 401, { message = "Unauthorized" } }
requests = {}
EC.Refresh_Generators()
local pollsBefore = #polls
setProperty("Poll Interval", "120 seconds")
setProperty("Poll Interval", "60 seconds")
T.eq("a Poll Interval change in the wait starts no polling", #polls, pollsBefore)
for _, wait in ipairs({ 5, 10, 20, 40 }) do
  T.eq(string.format("waits %ds", wait), props["Driver Status"], string.format("Not connected; retrying in %ds", wait))
  T.eq(string.format("one sign-in before the %ds wait", wait), sent(constants.TOKEN_PATH .. "$"), 1)
  requests = {}
  ShimFireTimers()
end
deviceAlways = nil
ShimFireTimers()
T.eq("signs in once reads work", props["Login Status"], "Logged In")
T.eq("and reads the account", props["Driver Status"], "Connected (3 generators)")

T.section("each generator's alerts and event log are read and handed on every 2 minutes")
requests, toProxy = {}, {}
EC.Refresh_Generators()
T.eq("each one's alerts", sent("/devices/%d+/alerts%?sourceDeviceHost=Oncue$"), 3)
T.eq("and events", sent("/devices/%d+/events%?sourceDeviceHost=Oncue$"), 3)
T.truthy("handed to its companion", proxySends(constants.CMD.UPDATE_FEEDS)[bindingOf(58001)])
T.eq("as JSON", proxySends(constants.CMD.UPDATE_FEEDS)[bindingOf(58001)].ALERTS, "[]")
requests = {}
now = now + 60
ShimFireTimers()
T.eq("not again a minute later", sent("/alerts%?"), 0)
now = now + 60
ShimFireTimers()
T.eq("again after two", sent("/alerts%?"), 3)
requests = {}
local warned = fixture("device-58001.json")
warned.device.alertCount = warned.device.alertCount + 1
deviceAnswers["58001"] = warned
ShimFireTimers()
T.eq("at once when a generator's alert count changes", sent("/alerts%?"), 1)
deviceAnswers["58001"] = nil
toProxy = {}
RFP.REFRESH_STATE(bindingOf(58001), "REFRESH_STATE", {})
T.truthy("a companion that starts up is handed them too", proxySends(constants.CMD.UPDATE_FEEDS)[bindingOf(58001)])

T.section("alerts answered after the sign-in ends are not handed on")
now = now + 120
held = {}
EC.Refresh_Generators()
table.remove(held, 1)()
table.remove(held, 1)()
local alerts = table.remove(held)
apiAlways = { 401, { message = "Unauthorized" } }
EC.Refresh_Generators()
while #held > 0 do
  table.remove(held, 1)()
end
T.eq("the sign-in ended and waits", props["Login Status"], "KOHLER refused access")
apiAlways = nil
toProxy = {}
alerts()
table.remove(held, 1)()
held = nil
T.eq("nothing handed from it", next(proxySends(constants.CMD.UPDATE_FEEDS)), nil)
ShimFireTimers()
T.eq("signed in again", props["Login Status"], "Logged In")

T.section("an older alerts read answered after a newer one is not handed on")
now = now + 120
held = {}
EC.Refresh_Generators()
table.remove(held, 1)()
table.remove(held, 1)()
local older = table.remove(held)
while #held > 0 do
  table.remove(held, 1)()
end
local raised = fixture("device-58001.json")
raised.device.alertCount = raised.device.alertCount + 1
deviceAnswers["58001"] = raised
EC.Refresh_Generators()
while #held > 0 do
  table.remove(held, 1)()
end
held = nil
deviceAnswers["58001"] = nil
toProxy = {}
older()
local handed = 0
for _, s in ipairs(toProxy) do
  if s.command == constants.CMD.UPDATE_FEEDS then
    handed = handed + 1
  end
end
T.eq("nothing handed from the older read", handed, 0)

T.section("a generator that runs is polled every 15 seconds, until it stops")
T.eq("polling at the Poll Interval", polls[#polls], 60000)
deviceAnswers["58001"] = fixture("state-outage.json")
EC.Refresh_Generators()
T.eq("every 15 seconds while it runs", polls[#polls], 15000)
ShimFireTimers()
T.eq("and stays there", polls[#polls], 15000)
deviceAnswers["58001"] = fixture("state-standby.json")
ShimFireTimers()
T.eq("back to the Poll Interval when it stops", polls[#polls], 60000)

T.section("a Poll Interval change applies from the next poll")
setProperty("Poll Interval", "120 seconds")
T.eq("the next poll waits the new interval", polls[#polls], 120000)
ShimFireTimers()
T.eq("and so does the one after", polls[#polls], 120000)
setProperty("Poll Interval", "60 seconds")

T.section("alerts reads that fail wait longer each time, and leave the account's status alone")
now = now + 120
alertsAlways = { 503, { message = "Service Unavailable" } }
ShimFireTimers()
T.eq("the account still reads as connected", props["Driver Status"], "Connected (3 generators)")
for _, wait in ipairs({ 120, 240 }) do
  requests = {}
  now = now + wait - 60
  ShimFireTimers()
  T.eq(string.format("no alerts read before %ds", wait), sent("/alerts%?"), 0)
  T.eq("though the generators are", sent("/devices/%d+%?"), 3)
  now = now + 60
  ShimFireTimers()
  T.eq(string.format("read again at %ds", wait), sent("/alerts%?"), 3)
end
alertsAlways = nil
requests = {}
now = now + 480
ShimFireTimers()
T.eq("read once they work", sent("/alerts%?"), 3)
requests = {}
now = now + 120
ShimFireTimers()
T.eq("then every 2 minutes again", sent("/alerts%?"), 3)

T.section("a command a generator's last reading refuses is never sent")
--- @param id integer
--- @param command table
local function command(id, command_)
  RFP.generatorCommand(bindingOf(id), constants.CMD.GENERATOR_COMMAND, { JSON = JSON:encode(command_) })
end
--- @param command string
--- @return integer
local function sentMethod(method)
  local n = 0
  for _, r in ipairs(requests) do
    if r.method == method then
      n = n + 1
    end
  end
  return n
end
deviceAnswers["58001"] = fixture("state-outage.json")
EC.Refresh_Generators()
requests, toProxy = {}, {}
command(58001, { action = "start", mode = "Unloaded" })
T.eq("nothing sent", #requests, 0)
local result = proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)]
T.eq("the companion is told why", result, { ACTION = "start", OK = "false", MESSAGE = "Utility power is out" })

T.section("a command is sent once, answered, and the generator read again")
deviceAnswers["58001"] = fixture("state-standby.json")
EC.Refresh_Generators()
requests, toProxy = {}, {}
command(58001, { action = "start", mode = "Unloaded" })
T.eq("one POST", sentMethod("POST"), 1)
T.eq(
  "to exercise/start",
  requests[1].url,
  constants.API_ORIGIN .. constants.API_PATH .. "/devices/58001/exercise/start?sourceDeviceHost=Oncue"
)
T.eq("with the mode", requests[1].data, { mode = "Unloaded" })
T.eq(
  "answered",
  proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)],
  { ACTION = "start", OK = "true", MESSAGE = "Sent" }
)
T.eq("then the generator is read", sent("/devices/58001%?"), 1)
T.truthy("and handed to its companion", proxySends(constants.CMD.UPDATE_GENERATOR)[bindingOf(58001)])

T.section("a command from the generator page is answered with its request id")
toProxy = {}
command(58001, { action = "stop", request = "p1-1" })
T.eq("the request comes back", proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)].REQUEST, "p1-1")

T.section("a read sent before a command can't hand the companion the state from before it")
deviceAnswers["58001"] = fixture("state-exercise.json")
EC.Refresh_Generators()
held = {}
EC.Refresh_Generators()
table.remove(held, 1)()
local before = {}
while #held > 0 do
  before[#before + 1] = table.remove(held, 1)
end
held = nil
deviceAnswers["58001"] = fixture("state-standby.json")
requests, toProxy = {}, {}
command(58001, { action = "stop" })
T.eq("the stop is sent", sentMethod("POST"), 1)
local after = proxySends(constants.CMD.UPDATE_GENERATOR)[bindingOf(58001)]
T.eq("the read after it hands the stopped generator", JSON:decode(after.JSON).engineState, "Standby")
toProxy = {}
for _, answer in ipairs(before) do
  answer()
end
T.eq("the reads sent before it hand nothing", proxySends(constants.CMD.UPDATE_GENERATOR)[bindingOf(58001)], nil)

T.section("one command at a time per generator")
deviceAnswers["58001"] = fixture("state-exercise.json")
EC.Refresh_Generators()
held = {}
requests, toProxy = {}, {}
command(58001, { action = "stop" })
command(58001, { action = "stop" })
T.eq(
  "the second is refused while the first is on its way",
  proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)],
  { ACTION = "stop", OK = "false", MESSAGE = "Another command is still on its way" }
)
T.eq("one POST", sentMethod("POST"), 1)
while #held > 0 do
  table.remove(held, 1)()
end
held = nil
toProxy = {}
command(58001, { action = "stop" })
T.eq("and one is taken once it lands", proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)].OK, "true")

T.section("a command that fails with a 5xx is not sent again")
deviceAnswers["58001"] = fixture("state-exercise.json")
EC.Refresh_Generators()
requests, toProxy = {}, {}
writeAnswers = { { 503, { message = "Service Unavailable" } } }
command(58001, { action = "stop" })
ShimFireTimers()
T.eq("one POST", sentMethod("POST"), 1)
T.eq(
  "the companion is told to check the generator",
  proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)],
  { ACTION = "stop", OK = "false", MESSAGE = "KOHLER did not answer; check the generator before trying again" }
)
T.eq("the poll is not paused by it", props["Driver Status"]:find("not answering"), nil)

T.section("Refresh reads the generator now")
now = now + 5
requests = {}
command(58001, { action = "refresh" })
T.eq("its record is read", sent("/devices/58001%?"), 1)
T.eq("nothing else", #requests, 1)
deviceAnswers["58001"] = fixture("state-standby.json")

T.section("a command's read of one generator leaves the poll's reads of the others")
EC.Refresh_Generators()
now = now + 10
held = {}
requests, toProxy = {}, {}
EC.Refresh_Generators()
table.remove(held, 1)()
local pollReads = {}
while #held > 0 do
  pollReads[#pollReads + 1] = table.remove(held, 1)
end
held = nil
command(58001, { action = "refresh" })
toProxy = {}
for _, answer in ipairs(pollReads) do
  answer()
end
local handed = proxySends(constants.CMD.UPDATE_GENERATOR)
T.eq("58002 is handed its record", handed[bindingOf(58002)] ~= nil, true)
T.eq("58003 is handed its record", handed[bindingOf(58003)] ~= nil, true)

T.section("a second command waits for the read after the first")
deviceAnswers["58001"] = fixture("state-standby.json")
EC.Refresh_Generators()
held = {}
requests, toProxy = {}, {}
command(58001, { action = "start", mode = "Unloaded" })
deviceAnswers["58001"] = fixture("state-exercise.json")
table.remove(held, 1)()
command(58001, { action = "start", mode = "Unloaded" })
T.eq(
  "refused before the read lands",
  proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)].MESSAGE,
  "Another command is still on its way"
)
T.eq("one POST", sentMethod("POST"), 1)
while #held > 0 do
  table.remove(held, 1)()
end
held = nil
toProxy = {}
command(58001, { action = "start", mode = "Unloaded" })
T.eq(
  "then checked against the state it left",
  proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)].MESSAGE,
  "The generator is already running"
)

T.section("a command that fails is followed by a read too")
requests, toProxy = {}, {}
writeAnswers = { { 503, { message = "Service Unavailable" } } }
command(58001, { action = "stop" })
T.eq("the generator is read", sent("/devices/58001%?"), 1)

T.section("no command is checked against a reading that may be out of date")
deviceAnswers["58001"] = fixture("state-standby.json")
EC.Refresh_Generators()
deviceAlways = { 503, { message = "Service Unavailable" } }
EC.Refresh_Generators()
deviceAlways = nil
requests, toProxy = {}, {}
command(58001, { action = "start", mode = "Unloaded" })
T.contains(
  "while reads are paused",
  proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)].MESSAGE,
  "Reads from KOHLER are paused"
)
T.eq("nothing sent", sentMethod("POST"), 0)
EC.Refresh_Generators()
now = now + 121
toProxy = {}
command(58001, { action = "start", mode = "Unloaded" })
T.eq(
  "when older than two Poll Intervals",
  proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)].MESSAGE,
  "The generator's last reading is out of date; try again after the next one"
)
T.eq("nothing sent", sentMethod("POST"), 0)
apiAlways = { 401, { message = "Unauthorized" } }
EC.Refresh_Generators()
apiAlways = nil
requests, toProxy = {}, {}
command(58001, { action = "start", mode = "Unloaded" })
T.eq(
  "while the sign-in retries",
  proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)].MESSAGE,
  "The Kohler Generators driver is reconnecting to KOHLER"
)
T.eq("nothing sent", sentMethod("POST"), 0)
ShimFireTimers()
T.eq("signed in again", props["Login Status"], "Logged In")

T.section("Refresh skips a generator read in the last 5 seconds, or while reads are paused")
EC.Refresh_Generators()
requests = {}
now = now + 4
command(58001, { action = "refresh" })
T.eq("not read 4 seconds after the last", #requests, 0)
deviceAlways = { 503, { message = "Service Unavailable" } }
now = now + 1
EC.Refresh_Generators()
deviceAlways = nil
now = now + 10
requests = {}
command(58001, { action = "refresh" })
T.eq("nor while paused", #requests, 0)
EC.Refresh_Generators()
now = now + 5
requests = {}
command(58001, { action = "refresh" })
T.eq("read 5 seconds after", sent("/devices/58001%?"), 1)

T.section("a command's read is taken though a poll's account read lands while the command is out")
deviceAnswers["58001"] = fixture("state-standby.json")
now = now + 5
EC.Refresh_Generators()
held = {}
requests, toProxy = {}, {}
EC.Refresh_Generators()
command(58001, { action = "start", mode = "Unloaded" })
deviceAnswers["58001"] = fixture("state-exercise.json")
table.remove(held, 2)()
table.remove(held, 1)()
table.remove(held, 1)()
toProxy = {}
command(58001, { action = "start", mode = "Unloaded" })
T.eq(
  "the second Start is checked against the exercise",
  (proxySends(constants.CMD.COMMAND_RESULT)[bindingOf(58001)] or {}).MESSAGE,
  "The generator is already running"
)
T.eq("one POST", sentMethod("POST"), 1)
while #held > 0 do
  table.remove(held, 1)()
end
held = nil

T.section("Reset Driver returns the settings to a fresh install's, and keeps the sign-in")
setProperty("Poll Interval", "300 seconds")
setProperty("Log Level", "5 - Trace")
setProperty("Log Mode", "Print")
require("lib.persist"):set("UtilitySensed", { ["58001"] = true })
Properties["Cloud Status"], props["Cloud Status"] = "Connected", "Connected"
props["Cloud Status"] = nil
local email = Properties["Email"]
held = {}
EC.Reset_Driver({ ["Are You Sure?"] = "Yes" })
T.eq("Poll Interval", props["Poll Interval"], "60 seconds")
T.eq("Log Level", props["Log Level"], "3 - Info")
T.eq("Log Mode", props["Log Mode"], "Off")
T.eq("Cloud Status is the cloud client's, and left alone", props["Cloud Status"], nil)
T.eq("which generators sense utility voltage is forgotten", require("lib.persist"):get("UtilitySensed"), nil)
T.eq("the email is kept", Properties["Email"], email)
T.eq("and signed in with again", props["Login Status"], "Logging in...")
T.falsy("the password is kept", IsEmpty(Properties["Password"]))
T.falsy("Automatic Updates is left alone", props["Automatic Updates"])
held = nil

T.section("after Reset Driver, the next read sets the generators up as on a new install")
requests = {}
EC.Reconnect()
finishAdds()
T.truthy("58001's companion is connected again", next(C4:GetBoundConsumerDevices(ME, bindingOf(58001)) or {}))

T.section("after a restart, a companion that asks during the sign-in waits for its record")
EC.Reconnect()
EC.Add_Generators()
T.truthy("58001 has its binding", bindingOf(58001))
ShimRestartDirector()
held, events, toProxy = {}, {}, {}
dofile(DRIVER)
OnDriverInit()
ShimLateInit()
T.eq("signing in", props["Login Status"], "Logging in...")
RFP.REFRESH_STATE(bindingOf(58001), "REFRESH_STATE", {})
T.falsy("no goOffline", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58001)])
while held and #held > 0 do
  local waiting = held
  held = {}
  for _, answer in ipairs(waiting) do
    answer()
  end
end
held = nil
T.eq("signed in", props["Login Status"], "Logged In")
T.eq("Account Connected fires at the start too", events, { "Account Connected" })
T.truthy("the record follows", proxySends(constants.CMD.UPDATE_GENERATOR)[bindingOf(58001)])
T.falsy("and still no goOffline", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58001)])

T.section("an item updated from a version that kept its own list adds nothing for the generators in it")
do
  requests = {}
  local persist = require("lib.persist")
  persist:delete("CompanionsSetUp")
  persist:set("GeneratorsAdded", { ["58001"] = true, ["58002"] = true, ["58003"] = true })
  local cabinCompanion = next(C4:GetBoundConsumerDevices(ME, bindingOf(58003)) or {})
  C4:Unbind(cabinCompanion, constants.GENERATOR_BINDING)
  ShimSetDeviceHidden(cabinCompanion, true)
  ShimRestartDirector()
  dofile(DRIVER)
  OnDriverInit()
  ShimLateInit()
  EC.Refresh_Generators()
  finishAdds()
  T.eq(
    "a generator in the old list, its companion deleted, gets none",
    next(C4:GetBoundConsumerDevices(ME, bindingOf(58003)) or {}),
    nil
  )
  T.eq("the old list is gone", persist:get("GeneratorsAdded"), nil)
  addGenerators()
  T.truthy("Add Generators still gives it one", next(C4:GetBoundConsumerDevices(ME, bindingOf(58003)) or {}))
end

local function restart()
  ShimRestartDirector()
  dofile(DRIVER)
  OnDriverInit()
  ShimLateInit()
end

T.section("after a restart, a sign-in that fails takes the companions offline")
toProxy = {}
tokenAnswers = { { 400, { error = "invalid_grant", error_description = "The credentials provided were invalid." } } }
restart()
T.eq("Login Status", props["Login Status"], "Invalid email or password")
T.truthy("goOffline to the companions", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58001)])

T.section("after a restart, a sign-in that fails for now takes the companions offline while it waits")
toProxy = {}
tokenAnswers = { { 503, "Service Unavailable" } }
restart()
T.eq("Login Status", props["Login Status"], "Login failed")
T.truthy("goOffline to the companions", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58001)])
ShimFireTimers()
T.eq("then signs in", props["Login Status"], "Logged In")

T.section("after a restart, a generator the account no longer lists goes offline")
T.truthy("58003 has its binding", bindingOf(58003))
local gone = table.remove(homes[2].devices)
T.eq("the cabin generator is gone", gone.id, 58003)
toProxy = {}
restart()
T.eq("signed in", props["Login Status"], "Logged In")
T.truthy("goOffline to its companion", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58003)])
T.falsy("not to the others", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58001)])
table.insert(homes[2].devices, gone)

T.section("after a restart, a build with no KOHLER client takes the companions offline")
local clientId = constants.CLIENT_ID
constants.CLIENT_ID = nil
toProxy = {}
restart()
T.eq("Login Status", props["Login Status"], "This build has no KOHLER client")
T.truthy("goOffline to the companions", proxySends(constants.CMD.GO_OFFLINE)[bindingOf(58001)])
constants.CLIENT_ID = clientId
restart()
T.eq("signed in again", props["Login Status"], "Logged In")

T.section("Reset Driver with no license keeps the account stopped and says so")
local drivercentral = require("lib.drivercentral")
local wasLicensed = drivercentral._licensed
drivercentral._licensed = false
props["Login Status"], props["Driver Status"] = nil, nil
EC.Reset_Driver({ ["Are You Sure?"] = "Yes" })
T.eq("Login Status", props["Login Status"], drivercentral.UNLICENSED_STATUS)
T.eq("Driver Status", props["Driver Status"], drivercentral.UNLICENSED_STATUS)
drivercentral._licensed = wasLicensed

T.finish()

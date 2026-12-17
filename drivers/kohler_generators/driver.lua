-- Kohler Generators: the KOHLER Energy Management account.
--
-- Signs in with the homeowner's email and password, reads the account's generators on the poll
-- interval, and exposes a dynamic PROXY binding per generator that the kohler_generator companion
-- drivers bind to. Each companion receives its generator's full record over the binding
-- (updateGenerator) and sends its commands back over it (generatorCommand), which this driver
-- checks, sends to KOHLER and answers (commandResult). Add Generators gives every generator a
-- companion.

--#ifndef DRIVERCENTRAL
DRIVER_GITHUB_REPO = "finitelabs/control4-kohler-generators"
--#endif

require("lib.utils")
require("drivers-common-public.global.handlers")
require("drivers-common-public.global.lib")
require("drivers-common-public.global.timer")

JSON = require("JSON")
local deferred = require("deferred")

local log = require("lib.logging")
local bindings = require("lib.bindings")
local companions = require("lib.companions")
local embedded = require("lib.embedded")
local persist = require("lib.persist")
local values = require("lib.values")
local updateSettings = require("lib.update-settings")
--#ifdef DRIVERCENTRAL
local drivercentral = require("lib.drivercentral")
local supportCode = require("lib.support-code")
local diagnostics = require("lib.diagnostics")
--#endif
--#ifndef DRIVERCENTRAL
local driverFilenames = require("lib.driver-filenames")
local githubUpdater = require("lib.github-updater")
--#endif

local Client = require("kohler.client")
local Controls = require("kohler.controls")
local Generator = require("kohler.generator")
local Status = require("kohler.status")
local constants = require("constants")

local NS = constants.BINDING_NAMESPACE
local CMD = constants.CMD

--- driver.xml event ids.
local EVENT = { ACCOUNT_CONNECTED = 1, ACCOUNT_DISCONNECTED = 2 }

--- Poll interval when the property holds nothing usable.
local DEFAULT_POLL_S = 60
--- Poll interval while a generator runs or the utility is out.
local BUSY_POLL_S = 15
--- How often each generator's alerts and event log are read, unless its record shows a change.
local FEED_INTERVAL_S = 120
--- The longest wait before reading a generator's alerts and event log again after the reads fail.
local FEED_RETRY_MAX_S = 900
--- The wait before signing in again after a sign-in that may work later, and its ceiling.
local LOGIN_RETRY_S = 5
local LOGIN_RETRY_MAX_S = 300
--- The pause after a 5xx or no answer, doubling to its ceiling while they continue.
local UNAVAILABLE_BACKOFF_S = 30
local UNAVAILABLE_BACKOFF_MAX_S = 300

local COMPANION_DRIVER = "kohler_generator.c4z"
--- Added to the name of a companion whose generator is no longer on the account.
local REMOVED_SUFFIX = " - REMOVED FROM KOHLER"
--- The least time between a generator's last read and a Refresh that reads it again, in seconds.
local REFRESH_MIN_S = 5
--- The generators given a companion, by key, so a companion the integrator deletes isn't added again on its
--- own. Add Generators still adds one.
local ADDED_PERSIST_KEY = "GeneratorsAdded"
--- Settable properties a reset returns to their defaults; the sign-in and update settings are kept.
--- @type table<string, string>
local RESET_PROPERTY_VALUES = {
  ["Poll Interval"] = "60 seconds",
  ["Log Level"] = "3 - Info",
  ["Log Mode"] = "Off",
  --#ifdef DRIVERCENTRAL
  ["Cloud Monitoring"] = "Enabled",
  --#endif
}

--- Whether the license gate lets the account reach KOHLER. An OSS build has no gate.
--- @return boolean
local function licensed()
  --#ifdef DRIVERCENTRAL
  if not drivercentral:licensed() then
    return false
  end
  --#endif
  return true
end

--- Whether the license gate holds the account stopped, logged for an action it refuses.
--- @return boolean
local function stopped()
  if licensed() then
    return false
  end
  log:print("No active license: the KOHLER account stays stopped")
  return true
end

local client = Client:new({ allowed = licensed })

--- Runtime state (not persisted; rebuilt from the cloud).
local gState = {
  --- @type table<string, table> generator id -> its latest record
  records = {},
  --- @type table<string, KohlerIdentity> generator id -> its identity, from homeowner/homes
  generators = {},
  --- @type table<string, { alerts: table, events: table }> generator id -> its latest alerts and events
  feeds = {},
  --- @type table<string, { at: integer, alertCount: any, status: any, id: integer, wait?: integer, retryAt?: integer }>
  --- generator id -> when, on what record and by which read its feeds were last read, and after a
  --- failed read, the wait and when to read again
  feedReads = {},
}

--- Set true once OnDriverLateInit finishes; guards the property handlers from firing while
--- Composer replays the initial property values.
local gInitialized = false

--- Monotonic ids for refreshes, so a slow one that started before a newer one can't overwrite it.
local gRefreshIssued = 0
local gRefreshAccepted = 0

--- os.time() before which no poll is sent, after a 429 or a run of 5xx answers.
local gPausedUntil = 0
--- The next pause after a 5xx; nil once a refresh has worked.
--- @type number|nil
local gUnavailableBackoffS = nil

--- Set once a refresh has listed the account's generators, so Add Generators knows them.
local gListed = false

--- Generators an automatic add left without a companion since start-up, so a failing add isn't tried every
--- poll.
--- @type table<string, boolean>
local gAutoTried = {}

--- Whether the account is connected, as the Account Connected variable says.
local gConnected = false
--- Whether the account was connected at the last change: nil until the first change after
--- start-up, so a start-up that can't sign in fires no Account Disconnected.
--- @type boolean|nil
local gWasConnected = nil

--- Bumped on every sign-in and stop, so a retry armed, or a read sent, under an earlier one
--- retires itself.
local gLoginGeneration = 0
--- The login generation whose sign-in is on its way, so a companion asking meanwhile waits for it.
--- It starts at the generation before the first login, so a companion asking first waits too.
--- @type integer|nil
local gSigningIn = 0

--- All Kohler Generators instances on this controller, sorted by device id. Used for leader
--- election (lowest id is the leader that runs updates).
--- @return integer[]
local function getAccountDriverIds()
  local drivers = C4:GetDevicesByC4iName(C4:GetDriverFileName()) or {}
  local ids = {}
  for id in pairs(drivers) do
    ids[#ids + 1] = tonumber(id)
  end
  table.sort(ids)
  return ids
end

-- ─── Companion handoff ─────────────────────────────────────────────────────

--- By generator id, whether its companion was told its reads stopped.
--- @type table<string, boolean>
local gStaleTold = {}

--- Push a generator's record to its bound companion (if any). A cached record handed while its
--- reads have stopped is followed by the stale tell again, so the companion doesn't show it Online.
--- @param key string The generator's id.
local function handoff(key)
  local record = gState.records[key]
  local binding = bindings:getDynamicBinding(NS, key)
  if not record or not binding then
    return
  end
  SendToProxy(binding.bindingId, CMD.UPDATE_GENERATOR, { JSON = JSON:encode(record) })
  if gStaleTold[key] then
    SendToProxy(binding.bindingId, CMD.READS_STALE, {})
  end
end

--- Push a generator's alerts and event log to its bound companion (if any).
--- @param key string The generator's id.
local function handoffFeeds(key)
  local feeds = gState.feeds[key]
  local binding = bindings:getDynamicBinding(NS, key)
  if not feeds or not binding then
    return
  end
  SendToProxy(
    binding.bindingId,
    CMD.UPDATE_FEEDS,
    { ALERTS = JSON:encode(feeds.alerts), EVENTS = JSON:encode(feeds.events) }
  )
end

--- Tell a generator's companion it is gone.
--- @param key string
local function goOffline(key)
  gStaleTold[key] = nil
  local binding = bindings:getDynamicBinding(NS, key)
  if binding then
    SendToProxy(binding.bindingId, CMD.GO_OFFLINE, {})
  end
end

--- Resolve the generator behind a dynamic binding id.
--- @param idBinding integer
--- @return string|nil key
local function keyForBinding(idBinding)
  for key, binding in pairs(bindings:getDynamicBindings(NS)) do
    if binding.bindingId == idBinding then
      return key
    end
  end
  return nil
end

--- Hand a generator's record to a companion as soon as it connects to the generator's binding.
--- @param key string The generator's id.
--- @param bindingId integer
local function handOffOnBind(key, bindingId)
  OBC[bindingId] = function(_idBinding, _strClass, bIsBound)
    if bIsBound then
      handoff(key)
      handoffFeeds(key)
    end
  end
end

--- Make sure a generator has its provider binding, with its bind handler.
--- @param identity KohlerIdentity
--- @return table|nil binding
local function ensureBinding(identity)
  local key = tostring(identity.id)
  local binding = bindings:getOrAddDynamicBinding(NS, key, "PROXY", true, identity.name, constants.GENERATOR_CLASS)
  if binding then
    handOffOnBind(key, binding.bindingId)
  end
  return binding
end

--- @param count integer
--- @return string
local function connectedStatus(count)
  return string.format("Connected (%d generator%s)", count, count == 1 and "" or "s")
end

-- ─── Companions ────────────────────────────────────────────────────────────

--- @param deviceId integer
--- @return integer|nil
local function proxyOf(deviceId)
  return tonumber((tostring(C4:GetProxyDevicesById(deviceId) or "")):match("^(%d+)"))
end

--- Rename the companions of generators that are no longer on the account, so the integrator can
--- find and remove them, and restore the name of one whose generator is back.
local function markRemovedCompanions()
  for key, binding in pairs(bindings:getDynamicBindings(NS)) do
    local listed = gState.generators[key] ~= nil
    for deviceId in pairs(C4:GetBoundConsumerDevices(C4:GetDeviceID(), binding.bindingId) or {}) do
      local proxyId = proxyOf(tonumber(deviceId))
      local name = proxyId and C4:GetDeviceDisplayName(proxyId)
      local marked = name and name:find(REMOVED_SUFFIX, 1, true) ~= nil
      if name and not listed and not marked then
        log:info("Generator %s left the account; renaming %s", key, name)
        RenameDevice(proxyId, name .. REMOVED_SUFFIX)
      elseif name and listed and marked then
        log:info("Generator %s is back on the account; renaming %s", key, name)
        RenameDevice(proxyId, (name:gsub(REMOVED_SUFFIX:gsub("%p", "%%%0"), "")))
      end
    end
  end
end

--- Give every generator on the account a companion driver: the one it had, a spare in this
--- driver's room, or a new one named after the generator.
--- @param auto? boolean Whether this driver started it, not the Add Generators action.
local function addGenerators(auto)
  if companions.running then
    if not auto then
      log:info("Add Generators is already running")
    end
    return
  end
  if not client:hasSession() or not gListed then
    C4:UpdateProperty("Driver Status", "Sign in before adding generators")
    return
  end
  markRemovedCompanions()
  local needs = {}
  for key, identity in pairs(gState.generators) do
    local binding = ensureBinding(identity)
    if binding then
      needs[#needs + 1] = {
        binding = binding.bindingId,
        file = COMPANION_DRIVER,
        consumer = constants.GENERATOR_BINDING,
        class = constants.GENERATOR_CLASS,
        name = identity.name,
        key = key,
      }
    end
  end
  table.sort(needs, function(a, b)
    return a.name < b.name
  end)
  if #needs == 0 then
    C4:UpdateProperty("Driver Status", "The account has no generators")
    return
  end
  companions
    :setup(needs, {
      spares = "room",
      progress = function(done, total)
        C4:UpdateProperty("Driver Status", string.format("Adding generator %d of %d...", done, total))
      end,
    })
    :next(function(result)
      log:info(
        "Add Generators: %d kept, %d bound again, %d spares, %d added, %d failed",
        result.kept,
        result.rebound,
        result.spares,
        result.added,
        result.failed
      )
      local added = persist:get(ADDED_PERSIST_KEY, {}) or {}
      for _, need in ipairs(needs) do
        handoff(need.key)
        if next(C4:GetBoundConsumerDevices(C4:GetDeviceID(), need.binding) or {}) ~= nil then
          added[need.key] = true
        elseif auto then
          gAutoTried[need.key] = true
        end
      end
      persist:set(ADDED_PERSIST_KEY, added)
      if #result.missing > 0 then
        C4:UpdateProperty("Driver Status", "Load the Kohler Generator driver on the controller first")
      elseif result.failed > 0 then
        C4:UpdateProperty("Driver Status", string.format("%d generator(s) got no driver", result.failed))
      else
        C4:UpdateProperty("Driver Status", connectedStatus(TableLength(gState.generators)))
      end
    end, function(err)
      log:warn("Add Generators failed: %s", err)
    end)
end

--- Adds the generators no add has given a companion yet.
local function autoAddGenerators()
  local added = persist:get(ADDED_PERSIST_KEY, {}) or {}
  for key in pairs(gState.generators) do
    if not added[key] and not gAutoTried[key] then
      log:info("Adding the account's generators that have no driver yet")
      return addGenerators(true)
    end
  end
end

-- ─── Reading the account ───────────────────────────────────────────────────

--- Record whether the account is connected, firing Account Connected on every sign-in, the one at
--- start-up included, and Account Disconnected when a sign-in is lost.
--- @param connected boolean
local function setConnected(connected)
  gConnected = connected
  values:update("Account Connected", connected, "BOOL")
  if connected and gWasConnected ~= true then
    C4:FireEventByID(EVENT.ACCOUNT_CONNECTED)
  elseif not connected and gWasConnected == true then
    C4:FireEventByID(EVENT.ACCOUNT_DISCONNECTED)
  end
  gWasConnected = connected
end

--- A failed read can sign in again and a sign-in reads the account, so the two call each other and
--- both live on this table.
local Account = {}

--- The refresh whose failed reads last grew the 5xx backoff, so one poll grows it once.
local gUnavailableRefreshId = nil

--- The wait before signing in again after reads are refused with a fresh token, growing while
--- they keep being refused; nil once a read works.
--- @type number|nil
local gUnauthorizedBackoffS = nil

--- Whether reads were refused with a fresh sign-in, so the account counts as connected again only
--- once a refresh is read without a refusal.
local gReadsRefused = false

--- A failed read: a 429 or 5xx pauses the poll; a refused sign-in signs in again, and a read
--- refused even after a fresh sign-in waits before trying again.
--- @param err KohlerError
--- @param what string
--- @param refreshId integer The refresh the read belonged to.
function Account.readFailed(err, what, refreshId)
  log:warn("Reading %s failed: %s", what, err.message)
  if err.kind == "rateLimited" then
    gPausedUntil = os.time() + err.retryAfter
    C4:UpdateProperty("Driver Status", string.format("Rate limited by KOHLER; retrying in %ds", err.retryAfter))
  elseif err.kind == "unavailable" then
    if refreshId == gUnavailableRefreshId then
      return
    end
    gUnavailableRefreshId = refreshId
    local wait = gUnavailableBackoffS or UNAVAILABLE_BACKOFF_S
    gUnavailableBackoffS = math.min(wait * 2, UNAVAILABLE_BACKOFF_MAX_S)
    gPausedUntil = os.time() + wait
    C4:UpdateProperty("Driver Status", string.format("KOHLER is not answering; retrying in %ds", wait))
  elseif err.kind == "unauthorized" then
    local wait = gUnauthorizedBackoffS or LOGIN_RETRY_S
    gUnauthorizedBackoffS = math.min(wait * 2, LOGIN_RETRY_MAX_S)
    gReadsRefused = true
    Account.login(nil, wait, "KOHLER refused access")
  elseif err.kind == "credentials" or err.kind == "refused" then
    Account.login()
  else
    C4:UpdateProperty("Driver Status", "Error reading generators: " .. tostring(err.message))
  end
end

--- Whether a read sent under a refresh is out of date: a newer refresh was taken, or the
--- sign-in it was sent under has ended.
--- @param refreshId integer
--- @param generation integer gLoginGeneration when it was sent.
--- @return boolean
local function stale(refreshId, generation)
  return refreshId < gRefreshAccepted or generation ~= gLoginGeneration
end

--- The alerts and event log reads sent so far, numbering each so only a generator's latest is taken.
local gFeedReadsIssued = 0

--- Read a generator's alerts and event log and hand them to its companion. A newer refresh does
--- not outdate them; a newer read of the same generator or an ended sign-in does.
--- @param identity KohlerIdentity
--- @param record table The record that asked for them.
--- @param generation integer gLoginGeneration when it was sent.
local function readFeeds(identity, record, generation)
  local key = tostring(identity.id)
  local device = type(record.device) == "table" and record.device or {}
  gFeedReadsIssued = gFeedReadsIssued + 1
  local readId = gFeedReadsIssued
  local prior = gState.feedReads[key]
  gState.feedReads[key] = {
    at = os.time(),
    alertCount = device.alertCount,
    status = device.status,
    id = readId,
    wait = prior and prior.wait,
  }
  local function current()
    return generation == gLoginGeneration and Select(gState.feedReads, key, "id") == readId
  end
  client
    :getAlerts(identity.id, identity.host)
    :next(function(alerts)
      return client:getEvents(identity.id, identity.host):next(function(events)
        if not current() or gState.generators[key] == nil then
          return
        end
        gState.feedReads[key].wait = nil
        gState.feeds[key] = { alerts = alerts, events = events }
        handoffFeeds(key)
      end)
    end)
    :next(nil, function(err)
      if current() then
        local entry = gState.feedReads[key]
        local wait = entry.wait and math.min(entry.wait * 2, FEED_RETRY_MAX_S) or FEED_INTERVAL_S
        wait = math.max(wait, err.retryAfter or 0)
        entry.wait, entry.retryAt = wait, os.time() + wait
        log:warn("Reading %s's alerts and events failed: %s; trying again in %ds", identity.name, err.message, wait)
      end
    end)
end

--- Whether a generator's alerts and event log are due a read: every FEED_INTERVAL_S, and at once
--- when its alert count or status changes; after a failed read, once its wait is over.
--- @param key string
--- @param record table
--- @return boolean
local function feedsDue(key, record)
  local last = gState.feedReads[key]
  if last == nil then
    return true
  end
  if last.retryAt then
    return os.time() >= last.retryAt
  end
  local device = type(record.device) == "table" and record.device or {}
  return os.time() - last.at >= FEED_INTERVAL_S or device.alertCount ~= last.alertCount or device.status ~= last.status
end

--- Record reads sent so far, numbering each.
local gRecordReadsIssued = 0
--- By generator id, the number below which a read of that generator is out of date: the last one
--- taken, or one sent after a command.
--- @type table<string, integer>
local gRecordReadFloor = {}
--- By generator id, when its record was last taken.
--- @type table<string, integer>
local gRecordReadAt = {}

--- Read one generator's record and hand it to its companion.
--- @param identity KohlerIdentity
--- @param refreshId integer
--- @param generation integer
--- @param afterCommand? boolean Sent after a command: reads of the generator sent before it are out
--- of date, and a newer refresh does not outdate it; only an ended sign-in or the generator leaving
--- the account does.
--- @return Deferred<boolean|nil> read Resolves true when the record was read, false when the read
--- failed, nil when it was out of date.
local function readGenerator(identity, refreshId, generation, afterCommand)
  local key = tostring(identity.id)
  gRecordReadsIssued = gRecordReadsIssued + 1
  local readId = gRecordReadsIssued
  if afterCommand then
    gRecordReadFloor[key] = readId
  end
  local function outdated()
    if afterCommand then
      return generation ~= gLoginGeneration or gState.generators[key] == nil
    end
    return stale(refreshId, generation)
  end
  return client:getDevice(identity.id, identity.host):next(function(record)
    if outdated() then
      return nil
    end
    if readId < (gRecordReadFloor[key] or 0) then
      return true
    end
    gRecordReadFloor[key] = readId
    gRecordReadAt[key] = os.time()
    gStaleTold[key] = nil
    gState.records[key] = record
    handoff(key)
    if feedsDue(key, record) then
      readFeeds(identity, record, generation)
    end
    return true
  end, function(err)
    if not outdated() then
      Account.readFailed(err, identity.name, refreshId)
    end
    return false
  end)
end

--- Read the account's generators and each one's record. Responses are accepted in issue order
--- only, and a generator the account no longer lists is taken offline.
--- @return Deferred|nil refresh Settles once the homes read and its record reads do; nil when none was sent.
local function refreshGenerators()
  if not client:hasSession() or not licensed() then
    return nil
  end
  if os.time() < gPausedUntil then
    log:debug("Skipping a refresh: paused for %ds more", gPausedUntil - os.time())
    return nil
  end
  gRefreshIssued = gRefreshIssued + 1
  local refreshId, generation = gRefreshIssued, gLoginGeneration
  return client:getHomes():next(function(homes)
    if stale(refreshId, generation) then
      log:trace("Discarding stale refresh %d (accepted %d)", refreshId, gRefreshAccepted)
      return
    end
    gRefreshAccepted = refreshId
    local firstListing = not gListed
    gListed = true
    local listed = {}
    local list = Generator.fromHomes(homes)
    -- The backoffs clear only once the homes read and every record read of a refresh work.
    local unread, allRead = #list, true
    local function settled(ok)
      unread = unread - 1
      allRead = allRead and ok
      if unread <= 0 and not stale(refreshId, generation) then
        -- A refused read signs in again, which makes its refresh stale, so this one had none.
        if gReadsRefused then
          gReadsRefused = false
          setConnected(true)
        end
        if allRead then
          gUnavailableBackoffS, gUnauthorizedBackoffS = nil, nil
        end
      end
    end
    if unread == 0 then
      settled(true)
    end
    local reads = {}
    for _, identity in ipairs(list) do
      local key = tostring(identity.id)
      listed[key] = true
      gState.generators[key] = identity
      ensureBinding(identity)
      if not stale(refreshId, generation) then
        reads[#reads + 1] = readGenerator(identity, refreshId, generation):next(settled)
      end
    end
    for key in pairs(gState.generators) do
      if not listed[key] then
        log:info("Generator %s is no longer on the account", key)
        gState.generators[key] = nil
        gState.records[key] = nil
        gState.feeds[key] = nil
        gState.feedReads[key] = nil
        goOffline(key)
      end
    end
    if firstListing then
      -- A generator that left the account while this driver was stopped has a binding but no identity.
      for key in pairs(bindings:getDynamicBindings(NS)) do
        if not listed[key] then
          goOffline(key)
        end
      end
    end
    if not stale(refreshId, generation) then
      C4:UpdateProperty("Driver Status", connectedStatus(#list))
      autoAddGenerators()
    end
    return deferred.all(reads)
  end, function(err)
    if not stale(refreshId, generation) then
      Account.readFailed(err, "the account's generators", refreshId)
    end
  end)
end

--- The interval the next poll was set for; nil while polling is stopped.
--- @type integer|nil
local gPollingS = nil

--- Counts the polls started, so a poll that settles after polling stopped or restarted sets no next one.
local gPollGeneration = 0

--- The Poll Interval property, in seconds.
--- @return integer
local function configuredPollS()
  return tonumber((Properties["Poll Interval"] or ""):match("^(%d+)")) or DEFAULT_POLL_S
end

--- The poll interval in seconds: the Poll Interval property, or BUSY_POLL_S while a generator
--- runs or the utility is out.
--- @return integer
local function pollIntervalS()
  for _, record in pairs(gState.records) do
    if Status.busy(record) then
      return BUSY_POLL_S
    end
  end
  return configuredPollS()
end

--- Tell each generator's companion, once, when its record has not been read for two Poll Intervals:
--- KOHLER is not answering, so its readings are out of date. Its next read brings it back. Only a
--- generator whose record was handed over this sign-in has readings to go out of date. Run after a
--- poll's reads settle, so a read that just worked counts.
local function goOfflineIfStale()
  for key in pairs(gState.records) do
    local readAt = gRecordReadAt[key]
    if readAt ~= nil and not gStaleTold[key] and os.time() - readAt > 2 * configuredPollS() then
      gStaleTold[key] = true
      log:warn("Generator %s has not been read for %ds; showing it offline", key, os.time() - readAt)
      local binding = bindings:getDynamicBinding(NS, key)
      if binding then
        SendToProxy(binding.bindingId, CMD.READS_STALE, {})
      end
    end
  end
end

--- Sets the next poll at the rate the generators need. Each poll sets the one after it once its
--- reads settle, so polls never pile up behind a slow cloud and a new rate applies from the next one.
--- Refresh Generators is not held back by this.
local function startPolling()
  if not licensed() then
    return
  end
  gPollGeneration = gPollGeneration + 1
  local generation = gPollGeneration
  gPollingS = pollIntervalS()
  SetTimer("KohlerPoll", gPollingS * ONE_SECOND, function()
    local function again()
      if generation == gPollGeneration then
        goOfflineIfStale()
        startPolling()
      end
    end
    local refresh = refreshGenerators()
    if refresh == nil then
      return again()
    end
    refresh:next(again, again)
  end)
end

local function stopPolling()
  CancelTimer("KohlerPoll")
  gPollGeneration = gPollGeneration + 1
  gPollingS = nil
end

--- Move the next poll to the rate the generators now need, after a read outside the poll.
local function adjustPolling()
  if gPollingS ~= nil and gPollingS ~= pollIntervalS() then
    log:debug("Polling every %ds", pollIntervalS())
    startPolling()
  end
end

-- ─── Sign-in ───────────────────────────────────────────────────────────────

--- Tests whether the account is connected to KOHLER.
--- @param strConditionName string
--- @param tParams table VALUE ("Connected" or "Not Connected") and LOGIC.
--- @return boolean result
function TC.ACCOUNT_CONNECTED(strConditionName, tParams)
  log:trace("TC.ACCOUNT_CONNECTED(%s, %s)", strConditionName, tParams)
  local test = Select(tParams, "VALUE") == "Connected"
  if Select(tParams, "LOGIC") == "NOT_EQUAL" then
    return test ~= gConnected
  end
  return test == gConnected
end

--- Take every generator offline and forget what was read.
local function dropGenerators()
  for key in pairs(bindings:getDynamicBindings(NS)) do
    goOffline(key)
  end
  gState.generators, gState.records, gState.feeds, gState.feedReads = {}, {}, {}, {}
  gListed = false
end

--- Sign in with the Email and Password properties, then read the account and poll. A wrong
--- email or password, or a sign-in the service refuses, stops until they change or Reconnect;
--- anything else tries again with a growing wait. With a wait, the generators go offline and the
--- sign-in comes after it.
--- @param retryBackoffS? number The wait before the next try, when this one is a retry.
--- @param waitS? number Seconds to wait before signing in.
--- @param waitStatus? string The Login Status while waiting.
function Account.login(retryBackoffS, waitS, waitStatus)
  gLoginGeneration = gLoginGeneration + 1
  local generation = gLoginGeneration
  CancelTimer("KohlerLoginRetry")
  stopPolling()
  if waitS ~= nil then
    C4:UpdateProperty("Login Status", waitStatus)
    C4:UpdateProperty("Driver Status", string.format("Not connected; retrying in %ds", waitS))
    setConnected(false)
    for key in pairs(bindings:getDynamicBindings(NS)) do
      goOffline(key)
    end
    SetTimer("KohlerLoginRetry", waitS * ONE_SECOND, function()
      if generation == gLoginGeneration then
        Account.login(math.min(waitS * 2, LOGIN_RETRY_MAX_S))
      end
    end)
    return
  end
  if not licensed() then
    return
  end
  local email, password = Properties["Email"], Properties["Password"]
  client:setCredentials(email, password)
  if IsEmpty(email) or IsEmpty(password) then
    client:signOut()
    C4:UpdateProperty("Login Status", "Enter email and password")
    C4:UpdateProperty("Driver Status", "Awaiting credentials")
    setConnected(false)
    dropGenerators()
    return
  end
  if not client:isConfigured() then
    C4:UpdateProperty("Login Status", "This build has no KOHLER client")
    C4:UpdateProperty("Driver Status", "Not configured")
    dropGenerators()
    return
  end
  C4:UpdateProperty("Login Status", "Logging in...")
  C4:UpdateProperty("Driver Status", "Connecting")
  gSigningIn = generation
  client:signIn():next(function()
    if generation ~= gLoginGeneration then
      return
    end
    gSigningIn = nil
    C4:UpdateProperty("Login Status", "Logged In")
    if not gReadsRefused then
      setConnected(true)
    end
    gPausedUntil, gUnavailableBackoffS = 0, nil
    local refresh = refreshGenerators()
    startPolling()
    if refresh ~= nil then
      refresh:next(adjustPolling)
    end
  end, function(err)
    if generation ~= gLoginGeneration then
      return
    end
    gSigningIn = nil
    log:warn("Signing in to KOHLER failed: %s", err.message)
    setConnected(false)
    if err.kind == "credentials" then
      C4:UpdateProperty("Login Status", err.message)
      C4:UpdateProperty("Driver Status", "Not connected")
      dropGenerators()
      return
    end
    if err.kind == "refused" then
      C4:UpdateProperty("Login Status", "Sign-in refused")
      C4:UpdateProperty("Driver Status", "Not connected")
      dropGenerators()
      return
    end
    Account.login(nil, err.retryAfter or retryBackoffS or LOGIN_RETRY_S, "Login failed")
  end)
end

--#ifdef DRIVERCENTRAL
--- The license gate stopped the account: nothing reaches KOHLER and the generators go offline
--- until a license is back.
local function stopAccount()
  gLoginGeneration = gLoginGeneration + 1
  stopPolling()
  CancelTimer("KohlerLoginRetry")
  client:signOut()
  dropGenerators()
  setConnected(false)
  C4:UpdateProperty("Login Status", drivercentral.UNLICENSED_STATUS)
  C4:UpdateProperty("Driver Status", drivercentral.UNLICENSED_STATUS)
end
--#endif

--- For development, from the Lua window: points this run of the driver at a test cloud such as
--- test/mock-kohler instead of KOHLER's, and signs in there. Never stored: a driver restart,
--- Reset Driver and a call with no server go back to KOHLER's. A DriverCentral build runs it only
--- while the Support Code has the Lua window open.
--- @param server string|nil The test cloud's origin, such as "http://host:18400".
--- @param clientId string|nil Its client id.
--- @param clientSecret string|nil Its client secret.
--- @param apiKey string|nil Its API key.
function UseTestCloud(server, clientId, clientSecret, apiKey)
  if not gInitialized then
    return
  end
  client:setServer(server, clientId, clientSecret, apiKey)
  dropGenerators()
  log:info(client:usesTestCloud() and "Using a test cloud" or "Using KOHLER's cloud")
  Account.login()
end

--#ifndef DRIVERCENTRAL
--- Update the driver(s) from the GitHub repository.
--- @param forceUpdate? boolean Force the update even if already up to date.
function UpdateDrivers(forceUpdate)
  log:trace("UpdateDrivers(%s)", forceUpdate)
  githubUpdater
    :updateAll(DRIVER_GITHUB_REPO, driverFilenames, Properties["Update Channel"] == "Prerelease", forceUpdate)
    :next(function(updatedDrivers)
      if updatedDrivers and #updatedDrivers > 0 then
        log:info("Updated driver(s): %s", table.concat(updatedDrivers, ","))
      end
    end, function(err)
      log:warn("Driver update failed: %s", err)
    end)
end
--#endif

-- ─── Lifecycle ─────────────────────────────────────────────────────────────

function OnDriverInit()
  --#ifdef DRIVERCENTRAL
  drivercentral:startClient()
  --#else
  C4:AllowExecute(true)
  --#endif
  gInitialized = false
  log:setLogName(C4:GetDeviceData(C4:GetDeviceID(), "name"))
  log:setLogLevel(Properties["Log Level"])
  log:setLogMode(Properties["Log Mode"])
  log:trace("OnDriverInit()")

  -- Before OnDriverLateInit: Director resolves stored connections and variables' programming
  -- before then (src/lib/bindings.lua, src/lib/values.lua).
  bindings:restoreBindings()
  values:restoreValues()
  local stored = values:getValue("Account Connected")
  if stored == nil or stored.deleted then
    values:update("Account Connected", false, "BOOL")
  end
end

function OnDriverLateInit()
  log:trace("OnDriverLateInit()")
  if not CheckMinimumVersion("Driver Status") then
    return
  end
  embedded:install()
  local known = {}
  for key in pairs(persist:get(ADDED_PERSIST_KEY, {}) or {}) do
    known[#known + 1] = key
  end
  companions:begin(known)

  -- The router runs each handler in its own xpcall and reports its error, so the rest still run.
  for p, _ in pairs(Properties) do
    OnPropertyChanged(p)
  end

  -- Each binding's bind handler, so a companion that connects is handed its record.
  for key, binding in pairs(bindings:getDynamicBindings(NS)) do
    handOffOnBind(key, binding.bindingId)
  end

  --#ifndef DRIVERCENTRAL
  -- Auto-update: only the leader account instance checks, at most every 30 min, and only when
  -- Automatic Updates is On. The DriverCentral build lets cloud-client-byte own updates instead.
  SetTimer("UpdateCheck", 30 * ONE_MINUTE, function()
    local isLeader = Select(getAccountDriverIds(), 1) == C4:GetDeviceID()
    if isLeader and toboolean(Properties["Automatic Updates"]) then
      log:info("Checking for driver update (leader instance)")
      UpdateDrivers()
    end
  end, true)
  --#endif

  gInitialized = true
  --#ifdef DRIVERCENTRAL
  drivercentral:startGate(diagnostics:wrap(function(isLicensed)
    if isLicensed then
      Account.login()
    else
      stopAccount()
    end
  end, "LicenseGate"))
  if not licensed() then
    return
  end
  --#endif
  Account.login()
end

--#ifdef DRIVERCENTRAL
OnDriverLateInit = diagnostics:wrapLateInit(OnDriverLateInit)
--#endif

function OnDriverDestroyed()
  gLoginGeneration = gLoginGeneration + 1
  stopPolling()
  CancelTimer("KohlerLoginRetry")
  CancelTimer("UpdateCheck")
end

-- ─── Property handlers (OPC dispatch) ──────────────────────────────────────

OPC.suppressDebug["Password"] = true

function OPC.Driver_Status(_v)
  if not gInitialized then
    UpdateProperty("Driver Status", "Initializing", false)
  end
end

function OPC.Driver_Version(_v)
  C4:UpdateProperty("Driver Version", C4:GetDriverConfigInfo("version"))
end

function OPC.Log_Level(propertyValue)
  log:setLogLevel(propertyValue)
end

function OPC.Log_Mode(propertyValue)
  log:setLogMode(propertyValue)
  CancelTimer("LogMode")
  if not log:isEnabled() then
    return
  end
  SetTimer("LogMode", 3 * ONE_HOUR, function()
    UpdateProperty("Log Mode", "Off", true)
  end)
end

function OPC.Email(_v)
  if gInitialized then
    Account.login()
  end
end

--- Not logged: the value is the password.
function OPC.Password(_v)
  if gInitialized then
    Account.login()
  end
end

function OPC.Poll_Interval(_v)
  if gInitialized and gPollingS ~= nil then
    startPolling()
  end
end

function OPC.Automatic_Updates(propertyValue)
  if gInitialized then
    updateSettings:share("Automatic Updates", propertyValue)
  end
end

--#ifndef DRIVERCENTRAL
function OPC.Update_Channel(propertyValue)
  if gInitialized then
    updateSettings:share("Update Channel", propertyValue)
  end
end
--#endif

-- ─── Messages from a companion (RFP dispatch) ──────────────────────────────

--- A companion that started up asks for its generator's record.
--- @param idBinding integer
function RFP.REFRESH_STATE(idBinding)
  log:trace("RFP.REFRESH_STATE(%s)", idBinding)
  local key = keyForBinding(idBinding)
  if not key then
    return
  end
  if gState.records[key] then
    handoff(key)
    handoffFeeds(key)
  elseif not client:hasSession() and gSigningIn ~= gLoginGeneration then
    SendToProxy(idBinding, CMD.GO_OFFLINE, {})
  end
end

--- Generators with a command on its way to KOHLER, by generator id: the sign-in it was sent under,
--- so a lock from an earlier one is ignored.
--- @type table<string, integer>
local gCommandInFlight = {}

--- Tell a companion how its command went, with the request id its command carried, if any.
--- @param idBinding integer
--- @param command table
--- @param ok boolean
--- @param message string
local function commandResult(idBinding, command, ok, message)
  local params = { ACTION = command.action, OK = tostring(ok), MESSAGE = message }
  if type(command.request) == "string" then
    params.REQUEST = command.request
  end
  SendToProxy(idBinding, CMD.COMMAND_RESULT, params)
end

--- Read one generator now. After a command, a read of it sent before can't hand the companion the
--- state from before the command. The poll's reads of the other generators are not touched.
--- @param key string
--- @param afterCommand boolean
--- @return Deferred<boolean|nil>|nil read Nil when none was sent.
local function readNow(key, afterCommand)
  local identity = gState.generators[key]
  if not identity or not client:hasSession() then
    return nil
  end
  return readGenerator(identity, gRefreshAccepted, gLoginGeneration, afterCommand):next(function(read)
    adjustPolling()
    return read
  end)
end

--- Why a generator's last record can't be trusted to check a command against, or nil: reads are
--- stopped while the sign-in retries, paused after a 429 or 5xx, or the record is older than two
--- Poll Intervals.
--- @param key string
--- @return string|nil
local function recordUnfit(key)
  if gPollingS == nil then
    return "The Kohler Generators driver is reconnecting to KOHLER"
  end
  if os.time() < gPausedUntil then
    return string.format("Reads from KOHLER are paused; try again in %ds", gPausedUntil - os.time())
  end
  local readAt = gRecordReadAt[key]
  if readAt ~= nil and os.time() - readAt > 2 * configuredPollS() then
    return "The generator's last reading is out of date; try again after the next one"
  end
  return nil
end

--- What a failed command tells the companion.
--- @param err KohlerError
--- @return string
local function commandFailure(err)
  if err.kind == "rateLimited" then
    return string.format("KOHLER is busy; try again in %ds", err.retryAfter)
  elseif err.kind == "unavailable" then
    return "KOHLER did not answer; check the generator before trying again"
  elseif err.kind == "unauthorized" or err.kind == "credentials" or err.kind == "refused" then
    return "KOHLER refused the command: sign-in problem"
  end
  return "KOHLER refused the command: " .. tostring(err.message)
end

--- A companion's command for its generator: checked against the generator's last record, sent
--- once, answered with commandResult, then the generator is read again, whether it worked or not.
--- One at a time per generator, until that read settles, so the next is checked against the state
--- the command left; a command that arrives before then is refused.
--- @param idBinding integer
--- @param _strCommand string
--- @param tParams table { JSON = a KohlerCommand }
function RFP.generatorCommand(idBinding, _strCommand, tParams)
  log:trace("RFP.generatorCommand(%s, %s)", idBinding, tParams)
  local key = keyForBinding(idBinding)
  local ok, command = pcall(JSON.decode, JSON, (tParams or {}).JSON or "")
  if not key or not ok or type(command) ~= "table" or type(command.action) ~= "string" then
    return
  end
  local action = command.action
  if not licensed() then
    return commandResult(idBinding, command, false, "No active license")
  end
  if not client:hasSession() then
    return commandResult(idBinding, command, false, "The Kohler Generators driver is not signed in")
  end
  if action == "refresh" then
    local readAt = gRecordReadAt[key]
    if os.time() < gPausedUntil then
      log:info("Not refreshing generator %s: reads are paused for %ds more", key, gPausedUntil - os.time())
    elseif readAt ~= nil and os.time() - readAt < REFRESH_MIN_S then
      log:info("Not refreshing generator %s: read %ds ago", key, os.time() - readAt)
    else
      readNow(key, false)
    end
    return
  end
  if gCommandInFlight[key] == gLoginGeneration then
    return commandResult(idBinding, command, false, "Another command is still on its way")
  end
  local unfit = recordUnfit(key)
  if unfit then
    log:info("Not sending %s to generator %s: %s", action, key, unfit)
    return commandResult(idBinding, command, false, unfit)
  end
  local record = gState.records[key]
  local request, refusal = Controls.request(command, record, os.time())
  if not request then
    log:info("Not sending %s to generator %s: %s", action, key, refusal)
    return commandResult(idBinding, command, false, refusal)
  end
  local identity = gState.generators[key]
  log:info("Sending %s to generator %s", action, key)
  local generation = gLoginGeneration
  gCommandInFlight[key] = generation
  local function release()
    if gCommandInFlight[key] == generation then
      gCommandInFlight[key] = nil
    end
  end
  local function readAgain()
    local read = generation == gLoginGeneration and readNow(key, true) or nil
    if read == nil then
      return release()
    end
    -- A read out of date leaves the lock, unless the generator has left the account.
    read:next(function(result)
      if result ~= nil or gState.generators[key] == nil then
        release()
      end
    end, release)
  end
  client:send(request, identity.host):next(function()
    commandResult(idBinding, command, true, "Sent")
    readAgain()
  end, function(err)
    log:warn("%s for generator %s failed: %s", action, key, err.message)
    commandResult(idBinding, command, false, commandFailure(err))
    readAgain()
  end)
end

-- ─── Actions (EC dispatch) ─────────────────────────────────────────────────

function EC.Add_Generators()
  log:trace("EC.Add_Generators()")
  if stopped() then
    return
  end
  addGenerators()
end

function EC.Refresh_Generators()
  log:trace("EC.Refresh_Generators()")
  if stopped() then
    return
  end
  gPausedUntil = 0
  gState.feedReads = {}
  local refresh = refreshGenerators()
  if refresh ~= nil then
    refresh:next(adjustPolling)
  end
end

function EC.Reconnect()
  log:trace("EC.Reconnect()")
  if stopped() then
    return
  end
  client:signOut()
  Account.login()
end

function EC.Reset_Driver(tParams)
  log:trace("EC.Reset_Driver()")
  if (tParams or {})["Are You Sure?"] == "Yes" then
    dropGenerators()
    bindings:reset()
    values:reset()
    values:update("Account Connected", false, "BOOL")
    gConnected, gWasConnected = false, nil
    companions:reset()
    persist:set(ADDED_PERSIST_KEY, nil)
    Status.reset()
    gAutoTried = {}
    client:setServer(nil)
    for name, value in pairs(RESET_PROPERTY_VALUES) do
      UpdateProperty(name, value, true)
    end
    for name, value in pairs(GetPropertyResetValues({ "Driver Version", "Cloud Status" })) do
      UpdateProperty(name, value, true)
    end
    --#ifdef DRIVERCENTRAL
    if not licensed() then
      stopAccount()
      return
    end
    --#endif
    Account.login()
  end
end

--- An update setting changed on another item.
function EC.SET_UPDATE_SETTING(params)
  log:trace("EC.SET_UPDATE_SETTING(%s)", params)
  updateSettings:take(params)
end

--#ifdef DRIVERCENTRAL
--- Not logged: the value is the code.
function OPC.Support_Code(propertyValue)
  supportCode:enter(propertyValue)
end

--- Turns Cloud Monitoring on or off.
--- @param propertyValue string
function OPC.Cloud_Monitoring(propertyValue)
  diagnostics:setEnabled(propertyValue == "Enabled")
end

--- Prints a diagnostics report, and sends it while Cloud Monitoring is on.
function EC.DiagnosticsSnapshot()
  diagnostics:dumpSnapshot()
end
--#endif

--#ifndef DRIVERCENTRAL
function EC.Update_Drivers()
  log:trace("EC.Update_Drivers()")
  UpdateDrivers(true)
end
--#endif

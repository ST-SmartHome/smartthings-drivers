--- Tuya WiFi power strip (switched outlets + USB) over the local Tuya LAN
--- protocol (3.1, 3.3, 3.4 or 3.5, learned per strip). The strip device holds
--- the settings and an "all outlets" switch; each outlet and the USB ports
--- get their own device (created after the first good poll), so Alexa and
--- routines can control them one by one.

local Driver = require "st.driver"
local capabilities = require "st.capabilities"
local log = require "log"
local socket = require "cosock.socket"
local json = require "dkjson"

local TuyaClient = require "tuya_client"
local discovery = require "discovery"

-- "device22" modules only report the data points they are asked for: ask
-- for every one the settings allow (outlets 1-8, USB up to 20).
TuyaClient.device22_dps = {}
for i = 1, 20 do
  TuyaClient.device22_dps[i] = tostring(i)
end

local ADD_ANOTHER_CAP = capabilities["aboutisland47519.addAnotherDevice"]
local OUTLET_PROFILE = "tuya-powerstrip-outlet.v1"
-- v2: the strip's own screen also has one switch section per outlet and
-- the USB ports (the separate outlet devices stay, for Alexa and routines).
-- v3: adds the "Separate Outlet Devices" setting.
-- These two show 4 outlets and USB (the default settings); every other
-- combination has its own layout, see strip_profile().
local STRIP_PROFILE = "tuya-powerstrip.v3"
local STRIP_NOADD_PROFILE = "tuya-powerstrip-noadd.v3"
-- Outlet/USB devices the user deleted (persisted on the strip): never
-- created again, until "Separate Outlet Devices" is turned off and on.
local REMOVED_DPS_FIELD = "removed_dps"

-- Configured data points the strip doesn't report (persisted on the
-- strip): their rows are hidden. Only after several good polls in a row
-- AND some minutes without them, as replies can be incomplete for a while
-- (and Refresh polls too).
local HIDDEN_DPS_FIELD = "hidden_dps"
local MISSING_FIELD = "missing_dps"
local HIDE_AFTER_POLLS = 5
local NOT_SWITCHES_FIELD = "not_switches"
local HIDE_AFTER_SECONDS = 300

-- Power readings ("Power Monitoring" setting), whole device only. Known
-- numberings: 18/19/20 (seen on a real plug: 487, 404, 1195 = 0.487 A,
-- 40.4 W, 119.5 V), 4/5/6 on older plugs, and 7/8/9 on some double plugs.
-- Those are described as whole watts and volts, but with ranges that suit
-- tenths, so the voltage decides (`whole`). Which one a device uses is
-- remembered (persisted, by its place here) once it has reported it.
local READINGS = {
  { current = "18", power = "19", voltage = "20" },
  { current = "4", power = "5", voltage = "6" },
  { current = "7", power = "8", voltage = "9" },
  { current = "7", power = "8", voltage = "9", whole = true },
}
local READINGS_FIELD = "readings_kind"
local NO_READINGS_LOGGED_FIELD = "no_readings_logged"

local POLL_TIMER_FIELD = "poll_timer"
local FAILURES_FIELD = "consecutive_poll_failures"
local OFFLINE_FIELD = "marked_offline"
local KEY_BACKOFF_UNTIL_FIELD = "key_backoff_until"
local CHILD_REQUESTED_FIELD = "child_requested_at"
local APPLIED_PROFILE_FIELD = "applied_profile"
local PROFILE_REQUESTED_FIELD = "profile_requested_at"
local PROFILE_RETRY_SECONDS = 600
local KEY_BACKOFF_SECONDS = 300
local OFFLINE_AFTER_FAILURES = 3
local WRITE_MAX_ATTEMPTS = 4
local VERIFY_DELAY_SECONDS = 0.5

-- Only replies that can't be decrypted or that the strip rejects point at
-- the settings; anything else is retried like a network failure.
local KEY_ERROR_PATTERNS = { "decrypt failed", "HMAC", "wrong local key", "wrong Device ID" }

local function is_key_error(err)
  local text = tostring(err)
  for _, pattern in ipairs(KEY_ERROR_PATTERNS) do
    if text:find(pattern, 1, true) then
      return true
    end
  end
  return false
end

-- ===== Devices =====

local function is_child(device)
  return (device.device_network_id or ""):find("-dp%d+$") ~= nil
end

local function child_dp(device)
  return (device.device_network_id or ""):match("-dp(%d+)$")
end

local function child_dni(strip, dp)
  return strip.device_network_id .. "-dp" .. dp
end

--- Every outlet/USB device of this strip, configured or not (a changed
--- outlet count or USB data point can leave old ones).
local function strip_children(driver, strip)
  local prefix = strip.device_network_id .. "-dp"
  local out = {}
  for _, d in ipairs(driver:get_devices()) do
    if d.device_network_id and d.device_network_id:sub(1, #prefix) == prefix then
      out[#out + 1] = d
    end
  end
  return out
end

local function find_child(driver, strip, dp)
  local dni = child_dni(strip, dp)
  for _, d in ipairs(driver:get_devices()) do
    if d.device_network_id == dni then
      return d
    end
  end
  return nil
end

--- The strip's settings (a child resolves them through its strip).
local function settings(strip)
  local p = strip.preferences or {}
  local outlets = math.floor(tonumber(p.outlets) or 4)
  local usb = math.floor(tonumber(p.usbDp) or 5)
  local dps = {}
  for i = 1, math.max(1, math.min(8, outlets)) do
    dps[#dps + 1] = tostring(i)
  end
  -- A USB data point within the outlets counts as an outlet (no USB row),
  -- e.g. more outlets set while USB is still on its default.
  local overlap = usb > 0 and usb <= #dps
  if usb > 0 and not overlap then
    dps[#dps + 1] = tostring(usb)
  end
  local function trimmed(v)
    return type(v) == "string" and v:match("^%s*(.-)%s*$") or nil
  end
  return {
    ip = trimmed(p.ipAddress),
    local_key = trimmed(p.localKey),
    device_id = trimmed(p.deviceId),
    poll_interval = math.max(10, tonumber(p.pollInterval) or 30),
    usb_dp = (usb > 0 and not overlap) and tostring(usb) or nil,
    usb_overlap = overlap and usb or nil,
    dps = dps,
    hidden = strip:get_field(HIDDEN_DPS_FIELD) or {},
  }
end

--- Returns a description of an obviously bad setting, or nil.
local function settings_problem(s)
  if not s.ip or not s.local_key or not s.device_id then
    return "IP Address, Local Key or Device ID not set"
  end
  if s.local_key == "0000000000000000" or s.device_id == "00000000000000000000" then
    return "Local Key or Device ID is still the placeholder"
  end
  if s.local_key:find("[\128-\255]") then
    return "Local Key contains a non-ASCII character (often a curly quote or dash inserted by the phone keyboard); paste it again"
  end
  if #s.local_key ~= 16 then
    return "Local Key is " .. #s.local_key .. " bytes, not 16"
  end
  return nil
end

--- The strip-screen section for a DP: "outlet1".."outlet8" or "usb".
local function component_for(s, dp)
  if dp == s.usb_dp then
    return "usb"
  end
  return "outlet" .. dp
end

local function child_label(strip, s, dp)
  if dp == s.usb_dp then
    return (strip.label or "Power Strip") .. " USB"
  end
  return (strip.label or "Power Strip") .. " Outlet " .. dp
end

-- ===== Health =====

local function mark_offline(driver, strip, reason)
  if strip:get_field(OFFLINE_FIELD) ~= true then
    strip:offline()
    strip:set_field(OFFLINE_FIELD, true)
    for _, child in ipairs(strip_children(driver, strip)) do
      child:offline()
      child:set_field(OFFLINE_FIELD, true)
    end
  end
  log.error("Tuya strip " .. tostring(strip.label) .. " offline: " .. reason)
end

local function mark_online(driver, strip)
  strip:set_field(FAILURES_FIELD, 0)
  strip:set_field(KEY_BACKOFF_UNTIL_FIELD, nil)
  if strip:get_field(OFFLINE_FIELD) ~= false then
    strip:online()
    for _, child in ipairs(strip_children(driver, strip)) do
      child:online()
      child:set_field(OFFLINE_FIELD, false)
    end
    if strip:get_field(OFFLINE_FIELD) then
      log.info("Tuya strip " .. tostring(strip.label) .. " back online")
    end
    strip:set_field(OFFLINE_FIELD, false)
  end
end

local function record_failure(driver, strip, err)
  if is_key_error(err) then
    strip:set_field(KEY_BACKOFF_UNTIL_FIELD, os.time() + KEY_BACKOFF_SECONDS)
    mark_offline(driver, strip, "the strip answered but its reply can't be decoded. Check the Local Key and Device ID ("
      .. tostring(err) .. "). Retrying every " .. KEY_BACKOFF_SECONDS .. " s until the settings change")
    return
  end
  local failures = (strip:get_field(FAILURES_FIELD) or 0) + 1
  strip:set_field(FAILURES_FIELD, failures)
  -- Every OFFLINE_AFTER_FAILURES failures in a row, forget the learned
  -- protocol so the next poll learns it again: a firmware update can move
  -- a strip to another protocol (e.g. 3.1 -> 3.3).
  if failures % OFFLINE_AFTER_FAILURES == 0 then
    local s = settings(strip)
    if TuyaClient.protocol and TuyaClient.protocol(s.ip, s.device_id) then
      log.info("Tuya strip " .. tostring(strip.label) .. ": " .. failures
        .. " failed polls, learning its protocol again (" .. tostring(TuyaClient.protocol(s.ip, s.device_id)) .. " before)")
      TuyaClient.forget(s.ip, s.device_id)
    end
  end
  if failures >= OFFLINE_AFTER_FAILURES then
    mark_offline(driver, strip, failures .. " polls in a row failed: " .. tostring(err)
      .. ". Check the IP address, the Local Key and that the strip has power")
  end
end

-- ===== State =====

--- Only the on/off data points of a status reply. Others (timers, power
--- readings...) are remembered, so they are never switched.
local function switches_only(strip, dps)
  local out, others = {}, {}
  for dp, value in pairs(dps) do
    if type(value) == "boolean" then
      out[dp] = value
    else
      others[dp] = true
    end
  end
  strip:set_field(NOT_SWITCHES_FIELD, others)
  return out
end

local function apply_status(driver, strip, dps)
  local s = settings(strip)
  local any_on, any = false, false
  for _, dp in ipairs(s.dps) do
    local value = dps[dp]
    if value ~= nil then
      any = true
      any_on = any_on or value == true
      local comp = strip.profile and strip.profile.components and strip.profile.components[component_for(s, dp)]
      if comp then
        strip:emit_component_event(comp, capabilities.switch.switch(value and "on" or "off"))
      end
      local child = find_child(driver, strip, dp)
      if child then
        -- A device created after the strip came online hasn't been told.
        if child:get_field(OFFLINE_FIELD) ~= false then
          child:online()
          child:set_field(OFFLINE_FIELD, false)
        end
        child:emit_event(capabilities.switch.switch(value and "on" or "off"))
      end
    end
  end
  if any then
    strip:emit_event(capabilities.switch.switch(any_on and "on" or "off"))
  end
end

-- ===== Power readings =====

local function monitoring_wanted(strip)
  return strip.preferences ~= nil and strip.preferences.powerMonitoring == true
end

--- The numbering of this reply's readings (index in READINGS), or nil. The
--- voltage must look like mains (80-280 V), so timers on the same
--- data points are never taken for readings.
local function readings_kind(dps)
  for kind, r in ipairs(READINGS) do
    local volts = dps[r.voltage]
    local scale = r.whole and 1 or 10
    if type(dps[r.current]) == "number" and type(dps[r.power]) == "number"
      and type(volts) == "number" and volts >= 80 * scale and volts <= 280 * scale then
      return kind
    end
  end
  return nil
end

--- `dps`: a whole status reply, before switches_only().
local function apply_readings(strip, dps)
  if not monitoring_wanted(strip) then
    return
  end
  local kind = strip:get_field(READINGS_FIELD)
  if not kind then
    kind = readings_kind(dps)
    if not kind then
      if not strip:get_field(NO_READINGS_LOGGED_FIELD) then
        strip:set_field(NO_READINGS_LOGGED_FIELD, true)
        log.warn("Tuya strip " .. tostring(strip.label) .. ": Power Monitoring is on, but no power readings were found in its status")
      end
      return
    end
    strip:set_field(READINGS_FIELD, kind, { persist = true })
    log.info("Tuya strip " .. tostring(strip.label) .. ": power readings found on data points "
      .. READINGS[kind].current .. ", " .. READINGS[kind].power .. " and " .. READINGS[kind].voltage)
  end
  if not strip:supports_capability_by_id("powerMeter") then
    return -- the layout with the readings hasn't arrived yet
  end
  local r = READINGS[kind]
  local current, power, voltage = dps[r.current], dps[r.power], dps[r.voltage]
  local scale = r.whole and 1 or 10
  if type(power) == "number" then
    strip:emit_event(capabilities.powerMeter.power({ value = power / scale, unit = "W" }))
  end
  if type(voltage) == "number" then
    strip:emit_event(capabilities.voltageMeasurement.voltage({ value = voltage / scale, unit = "V" }))
  end
  if type(current) == "number" then
    strip:emit_event(capabilities.currentMeasurement.current({ value = current / 1000, unit = "A" }))
  end
end

--- Many modules only measure again when asked to (or while the app is
--- open): ask after each poll, so the next one reads fresh values.
local function request_readings(strip, s)
  local kind = monitoring_wanted(strip) and strip:get_field(READINGS_FIELD)
  if kind then
    local r = READINGS[kind]
    TuyaClient.request_update(s.ip, s.local_key, s.device_id,
      { tonumber(r.current), tonumber(r.power), tonumber(r.voltage) })
  end
end

--- Creates the outlet/USB devices the strip reports and doesn't have yet.
--- Creation is asynchronous: re-requested at most every 5 minutes.
local PRUNING_FIELD = "pruning_at"

--- Deletes this strip's outlet/USB devices: all of them, or (only_unused)
--- just those whose data point is no longer configured. Not recorded as the
--- user's deletions.
local function delete_children(driver, strip, only_unused, why)
  if type(driver.try_delete_device) ~= "function" then
    return
  end
  local wanted = {}
  for _, dp in ipairs(settings(strip).dps) do
    wanted[dp] = true
  end
  strip:set_field(PRUNING_FIELD, os.time())
  for _, child in ipairs(strip_children(driver, strip)) do
    if not only_unused or not wanted[child_dp(child)] then
      local ok, res, err = pcall(driver.try_delete_device, driver, child.id)
      log.info("Tuya strip: " .. why .. ", removing " .. tostring(child.label)
        .. ((not ok or err ~= nil) and (" failed: " .. tostring(err or res)) or " (requested)"))
    end
  end
end

local function children_wanted(strip)
  return not (strip.preferences and strip.preferences.childDevices == false)
end

local function ensure_children(driver, strip, dps)
  if not children_wanted(strip) then
    return
  end
  local s = settings(strip)
  local removed = strip:get_field(REMOVED_DPS_FIELD) or {}
  local last = strip:get_field(CHILD_REQUESTED_FIELD)
  if last and os.time() - last < 300 then
    return
  end
  local requested = false
  for _, dp in ipairs(s.dps) do
    if dps[dp] ~= nil and not removed[dp] and not find_child(driver, strip, dp) then
      local label = child_label(strip, s, dp)
      local ok, err = driver:try_create_device({
        type = "LAN",
        device_network_id = child_dni(strip, dp),
        label = label,
        profile = OUTLET_PROFILE,
        manufacturer = "Tuya",
        model = dp == s.usb_dp and "Power Strip USB" or "Power Strip Outlet",
        vendor_provided_label = label,
        parent_device_id = strip.id,
      })
      if not ok and not tostring(err):find("DNI already exists") then
        log.error("Tuya strip: creating " .. label .. " failed: " .. tostring(err))
      else
        log.info("Tuya strip: requested device " .. label)
      end
      requested = true
    end
  end
  if requested then
    strip:set_field(CHILD_REQUESTED_FIELD, os.time())
  end
end

--- The layout with exactly the configured outlets (and USB, if any).
local function strip_profile(outlets, usb, add_button, energy)
  if outlets == 4 and usb and not energy then
    return add_button and STRIP_PROFILE or STRIP_NOADD_PROFILE
  end
  return "tuya-powerstrip-" .. outlets .. (usb and "-usb" or "") .. (energy and "-energy" or "") .. (add_button and "" or "-noadd") .. ".v1"
end

local function ensure_profile(strip)
  local s = settings(strip)
  local comps = strip.profile and strip.profile.components or {}
  local outlets = #s.dps - (s.usb_dp and 1 or 0)
  -- The layouts are numbered 1 to n, so only the last outlets can be hidden.
  while outlets > 1 and s.hidden[tostring(outlets)] do
    outlets = outlets - 1
  end
  local usb = s.usb_dp ~= nil and not s.hidden[s.usb_dp]
  local add_button = not (strip.preferences and strip.preferences.hideAddDevice)
  -- Only once the device has reported readings: no empty rows.
  local energy = monitoring_wanted(strip) and strip:get_field(READINGS_FIELD) ~= nil
  local target = strip_profile(outlets, usb, add_button, energy)
  -- v2 has the sections but lacks the childDevices setting.
  local matches = strip.preferences ~= nil and strip.preferences.childDevices ~= nil
    and (comps.usb ~= nil) == usb and (comps.management ~= nil) == add_button
    and (strip:supports_capability_by_id("powerMeter") == true) == energy
  for i = 1, 8 do
    matches = matches and (comps["outlet" .. i] ~= nil) == (i <= outlets)
  end
  local applied = strip:get_field(APPLIED_PROFILE_FIELD)
  if applied == nil and matches then
    strip:set_field(APPLIED_PROFILE_FIELD, target)
    return
  end
  -- Already requested: done, or still under way (asked again if it never
  -- arrives). A match with another request under way isn't trusted.
  if applied == target and (matches
    or os.time() - (strip:get_field(PROFILE_REQUESTED_FIELD) or 0) < PROFILE_RETRY_SECONDS) then
    return
  end
  log.info("Tuya strip " .. tostring(strip.label) .. ": switching to profile " .. target)
  strip:set_field(APPLIED_PROFILE_FIELD, target)
  strip:set_field(PROFILE_REQUESTED_FIELD, os.time())
  local ok, err = pcall(strip.try_update_metadata, strip, { profile = target })
  if not ok then
    log.error("Tuya strip " .. tostring(strip.label) .. ": switching the profile failed: " .. tostring(err))
  end
end

--- Hides the rows of configured data points the strip doesn't have, and
--- shows them again as soon as it reports them.
local function track_reported(strip, dps)
  local s = settings(strip)
  local any = false
  for _, dp in ipairs(s.dps) do
    any = any or dps[dp] ~= nil
  end
  if not any then
    return -- says nothing about the strip's outlets
  end
  local missing = strip:get_field(MISSING_FIELD) or {}
  local hidden, changed = {}, false
  for _, dp in ipairs(s.dps) do
    if dps[dp] ~= nil then
      missing[dp] = nil
      changed = changed or s.hidden[dp] == true
    else
      local m = missing[dp] or { polls = 0, since = os.time() }
      m.polls = m.polls + 1
      missing[dp] = m
      if s.hidden[dp] or (m.polls >= HIDE_AFTER_POLLS and os.time() - m.since >= HIDE_AFTER_SECONDS) then
        hidden[dp] = true
        changed = changed or not s.hidden[dp]
      end
    end
  end
  strip:set_field(MISSING_FIELD, missing)
  if changed then
    local list = {}
    for _, dp in ipairs(s.dps) do
      if hidden[dp] then
        list[#list + 1] = dp
      end
    end
    log.info("Tuya strip " .. tostring(strip.label) .. ": data points set but not reported by the strip: "
      .. (#list > 0 and table.concat(list, ", ") or "none"))
    strip:set_field(HIDDEN_DPS_FIELD, hidden, { persist = true })
  end
end

-- ===== Polling =====

local function poll_once(driver, strip)
  local ok, err = pcall(function()
    local s = settings(strip)
    local problem = settings_problem(s)
    if problem then
      mark_offline(driver, strip, problem)
      return
    end
    local backoff_until = strip:get_field(KEY_BACKOFF_UNTIL_FIELD)
    if backoff_until and os.time() < backoff_until then
      return
    end
    local dps, query_err = TuyaClient.query_status(s.ip, s.local_key, s.device_id, 5)
    -- One retry: these modules often reset the first connection after an
    -- idle gap; a single rejected reply is retried too.
    if not dps and (not is_key_error(query_err) or tostring(query_err):find("rejected", 1, true)) then
      log.warn("Tuya strip poll attempt 1 failed (" .. tostring(strip.label) .. "): " .. tostring(query_err))
      socket.sleep(0.75)
      dps, query_err = TuyaClient.query_status(s.ip, s.local_key, s.device_id, 5)
    end
    if not dps then
      record_failure(driver, strip, query_err)
      return
    end
    mark_online(driver, strip)
    log.info("Tuya strip status (" .. tostring(strip.label) .. "): " .. json.encode(dps))
    apply_readings(strip, dps)
    dps = switches_only(strip, dps)
    apply_status(driver, strip, dps)
    ensure_children(driver, strip, dps)
    track_reported(strip, dps)
    ensure_profile(strip)
    request_readings(strip, s)
  end)
  if not ok then
    log.error("Tuya strip poll crashed: " .. tostring(err))
  end
end

local function start_polling(driver, strip)
  local timer = strip:get_field(POLL_TIMER_FIELD)
  if timer then
    strip.thread:cancel_timer(timer)
    strip:set_field(POLL_TIMER_FIELD, nil)
  end
  local s = settings(strip)
  if s.usb_overlap then
    log.warn("Tuya strip " .. tostring(strip.label) .. ": USB Data Point " .. s.usb_overlap
      .. " is one of the outlets, so it's shown as Outlet " .. s.usb_overlap .. "; set it above Number of Outlets for a USB row, or to 0")
  end
  timer = strip.thread:call_on_schedule(s.poll_interval, function()
    poll_once(driver, strip)
  end, "tuyastrip_poll")
  strip:set_field(POLL_TIMER_FIELD, timer)
  log.info(string.format("Tuya strip polling started (%s): %s every %ds", tostring(strip.label), tostring(s.ip), s.poll_interval))
  strip.thread:queue_event(function() poll_once(driver, strip) end)
end

-- ===== Commands =====

-- desired[strip.id][dp] = sequence of the newest command for that DP; an
-- older queued write drops the DPs a newer command has replaced.
local desired = {}
local sequence = 0

local function send_dps(driver, strip, dps)
  local s = settings(strip)
  local label = tostring(strip.label)
  sequence = sequence + 1
  local seq = sequence
  desired[strip.id] = desired[strip.id] or {}
  for dp in pairs(dps) do
    desired[strip.id][dp] = seq
  end
  local problem = settings_problem(s)
  if problem then
    log.warn("Tuya strip command not sent (" .. label .. "): " .. problem)
    return
  end
  local backoff_until = strip:get_field(KEY_BACKOFF_UNTIL_FIELD)
  if backoff_until and os.time() < backoff_until then
    log.warn("Tuya strip command not sent (" .. label .. "): the Local Key or Device ID looks wrong; check Settings")
    return
  end
  local function current()
    local now, any = {}, false
    for dp, value in pairs(dps) do
      if desired[strip.id][dp] == seq then
        now[dp], any = value, true
      end
    end
    return any and now or nil
  end
  strip.thread:queue_event(function()
    local ok, err = pcall(function()
      local tried = 0
      local not_applied = 0
      for attempt = 1, WRITE_MAX_ATTEMPTS do
        tried = attempt
        local now = current()
        if not now then
          log.info("Tuya strip write superseded by a newer command (" .. label .. ")")
          return
        end
        local wanted = json.encode(now)
        local sent, send_err = TuyaClient.set_dps(s.ip, s.local_key, s.device_id, now, 5)
        if sent then
          socket.sleep(VERIFY_DELAY_SECONDS)
          local status, query_err = TuyaClient.query_status(s.ip, s.local_key, s.device_id, 5)
          if status then
            mark_online(driver, strip)
            apply_readings(strip, status)
            status = switches_only(strip, status)
            apply_status(driver, strip, status)
            local all, wrong = true, false
            for dp, value in pairs(now) do
              if status[dp] ~= value then
                all = false
                wrong = wrong or status[dp] ~= nil
              end
            end
            if all then
              log.info(string.format("Tuya strip write %s verified on attempt %d (%s)", wanted, attempt, label))
              return
            end
            -- A data point missing from the reply says nothing about the key.
            if wrong then
              not_applied = not_applied + 1
            end
            log.warn(string.format("Tuya strip write %s not applied (read back %s), attempt %d/%d (%s)",
              wanted, json.encode(status), attempt, WRITE_MAX_ATTEMPTS, label))
          else
            log.warn(string.format("Tuya strip write %s sent but not verified (%s): %s", wanted, label, tostring(query_err)))
          end
        else
          log.warn(string.format("Tuya strip write %s attempt %d/%d failed (%s): %s",
            wanted, attempt, WRITE_MAX_ATTEMPTS, label, tostring(send_err)))
          if is_key_error(send_err) then
            record_failure(driver, strip, send_err)
            return
          end
        end
        if attempt < WRITE_MAX_ATTEMPTS then
          socket.sleep(attempt * 0.8 + math.random() * 0.6)
        end
      end
      log.error(string.format("Tuya strip write gave up after %d attempt(s) (%s)", tried, label))
      -- Protocol 3.1 status reads aren't encrypted, so a wrong Local Key
      -- only shows as commands the strip accepts but never applies.
      if not_applied == tried and TuyaClient.protocol(s.ip, s.device_id) == "3.1" then
        record_failure(driver, strip, "decrypt failed: commands sent but never applied (wrong local key?)")
      end
    end)
    if not ok then
      log.error("Tuya strip write crashed (" .. label .. "): " .. tostring(err))
    end
  end)
end

local function strip_of(device)
  if is_child(device) then
    return device:get_parent_device()
  end
  return device
end

local function switch_to(driver, device, on, component)
  local strip = strip_of(device)
  if not strip then
    log.warn("Tuya strip: " .. tostring(device.label) .. " has no strip device")
    return
  end
  local dps = {}
  local s = settings(strip)
  local not_switches = strip:get_field(NOT_SWITCHES_FIELD) or {}
  if is_child(device) then
    dps[child_dp(device)] = on
  elseif component == "usb" then
    if not s.usb_dp then
      log.warn("Tuya strip (" .. tostring(strip.label) .. "): USB pressed, but no USB Data Point is set; nothing switched")
      return
    end
    dps[s.usb_dp] = on
  elseif component and component:match("^outlet%d+$") then
    local dp = component:match("%d+")
    if tonumber(dp) > #s.dps - (s.usb_dp and 1 or 0) then
      log.warn("Tuya strip (" .. tostring(strip.label) .. "): Outlet " .. dp .. " isn't configured; nothing switched")
      return
    end
    dps[dp] = on
  else
    -- The strip's own switch: every outlet and the USB ports, like the
    -- app's All on / All off (not the ones the strip doesn't have: those
    -- could never be verified).
    for _, dp in ipairs(s.dps) do
      if not s.hidden[dp] and not not_switches[dp] then
        dps[dp] = on
      end
    end
  end
  if component ~= "main" or is_child(device) then
    for dp in pairs(dps) do
      if s.hidden[dp] or not_switches[dp] then
        log.warn("Tuya strip (" .. tostring(strip.label) .. "): the strip has no switch on data point " .. dp .. "; nothing switched")
        return
      end
    end
  end
  if next(dps) == nil then
    return
  end
  send_dps(driver, strip, dps)
end

local function refresh(driver, device)
  local strip = strip_of(device)
  if strip then
    strip.thread:queue_event(function() poll_once(driver, strip) end)
  end
end

-- ===== Lifecycle =====

local function device_init(driver, device)
  if is_child(device) then
    return
  end
  ensure_profile(device)
  start_polling(driver, device)
end

local function device_added(driver, device)
  log.info("Tuya strip device added: " .. tostring(device.label))
end

local function info_changed(driver, device, event, args)
  if is_child(device) then
    return
  end
  local old = args and args.old_st_store and args.old_st_store.preferences or {}
  local new = device.preferences or {}
  -- Another strip or other outlet settings: check again what it reports.
  if old.outlets ~= new.outlets or old.usbDp ~= new.usbDp or old.deviceId ~= new.deviceId
    or old.ipAddress ~= new.ipAddress then
    device:set_field(HIDDEN_DPS_FIELD, nil, { persist = true })
    device:set_field(MISSING_FIELD, nil)
    ensure_profile(device)
  end
  if old.deviceId ~= new.deviceId or old.ipAddress ~= new.ipAddress then
    device:set_field(READINGS_FIELD, nil, { persist = true })
  end
  if old.hideAddDevice ~= new.hideAddDevice then
    ensure_profile(device)
  end
  -- Not a change when the setting first appears (nil to off).
  if (old.powerMonitoring == true) ~= (new.powerMonitoring == true) then
    device:set_field(NO_READINGS_LOGGED_FIELD, nil)
    ensure_profile(device)
    device.thread:queue_event(function() poll_once(driver, device) end)
  end
  -- A new layout starts with empty rows: fill them now.
  local old_profile = args and args.old_st_store and args.old_st_store.profile
  if old_profile and device.profile and old_profile.id ~= device.profile.id then
    device.thread:queue_event(function() poll_once(driver, device) end)
  end
  if old.childDevices ~= new.childDevices and new.childDevices ~= nil then
    if new.childDevices == false then
      delete_children(driver, device, false, "Separate Outlet Devices is off")
    else
      -- On again: every outlet device comes back, deleted ones included.
      device:set_field(REMOVED_DPS_FIELD, nil, { persist = true })
      device:set_field(CHILD_REQUESTED_FIELD, nil)
      device.thread:queue_event(function() poll_once(driver, device) end)
    end
  end
  local changed = false
  for _, key in ipairs({ "ipAddress", "localKey", "deviceId", "pollInterval", "outlets", "usbDp" }) do
    if old[key] ~= new[key] then
      changed = true
    end
  end
  if not changed then
    return
  end
  -- Outlet devices whose data point is no longer configured (fewer
  -- outlets, another USB data point) are removed.
  if old.outlets ~= new.outlets or old.usbDp ~= new.usbDp then
    delete_children(driver, device, true, "no longer configured")
  end
  -- New settings: an immediate try, the protocol learned again.
  device:set_field(KEY_BACKOFF_UNTIL_FIELD, nil)
  device:set_field(FAILURES_FIELD, 0)
  device:set_field(CHILD_REQUESTED_FIELD, nil)
  TuyaClient.forget(old.ipAddress, old.deviceId)
  TuyaClient.forget(new.ipAddress, new.deviceId)
  start_polling(driver, device)
end

local function device_removed(driver, device)
  if is_child(device) then
    -- Deleted by the user (or by turning Separate Outlet Devices off):
    -- not created again.
    local ok, strip = pcall(driver.get_device_info, driver, device.parent_device_id)
    local dp = child_dp(device)
    local pruning = ok and strip and strip:get_field(PRUNING_FIELD)
    if ok and strip and dp and children_wanted(strip) and not (pruning and os.time() - pruning < 120) then
      local removed = strip:get_field(REMOVED_DPS_FIELD) or {}
      removed[dp] = true
      strip:set_field(REMOVED_DPS_FIELD, removed, { persist = true })
      log.info("Tuya strip: " .. tostring(device.label) .. " was deleted; it won't be created again")
    end
    return
  end
  local timer = device:get_field(POLL_TIMER_FIELD)
  if timer then
    device.thread:cancel_timer(timer)
  end
  -- A removed strip takes its outlet and USB devices with it.
  if type(driver.try_delete_device) == "function" then
    for _, d in ipairs(driver:get_devices()) do
      if d.device_network_id and d.device_network_id:sub(1, #device.device_network_id + 3) == device.device_network_id .. "-dp" then
        local ok, res, err = pcall(driver.try_delete_device, driver, d.id)
        log.info("Tuya strip removed: deleting " .. tostring(d.label)
          .. ((not ok or err ~= nil) and (" failed: " .. tostring(err or res)) or " (requested)"))
      end
    end
  end
end

local strip_driver = Driver("tuya-powerstrip-lan", {
  discovery = discovery.discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    infoChanged = info_changed,
    removed = device_removed,
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = function(driver, device, command) switch_to(driver, device, true, command.component) end,
      [capabilities.switch.commands.off.NAME] = function(driver, device, command) switch_to(driver, device, false, command.component) end,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = refresh,
    },
    [ADD_ANOTHER_CAP.ID] = {
      [ADD_ANOTHER_CAP.commands.push.NAME] = function(driver) discovery.create_another(driver) end,
    },
  },
})

strip_driver:run()

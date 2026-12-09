local Driver = require "st.driver"
local capabilities = require "st.capabilities"
local log = require "log"

local discovery = require "discovery"
local TuyaClient = require "tuya_client"
-- DPs listed in the status query of a "device22" Tuya module.
TuyaClient.device22_dps = { "1", "2", "3", "8", "15", "16", "19", "22" }
local socket = require "cosock.socket"

local POLL_TIMER_FIELD = "poll_timer"

local MODE_CAP = capabilities["aboutisland47519.skyfanMode"]
local DIRECTION_CAP = capabilities["aboutisland47519.skyfanDirection"]
local SLEEP_TIMER_CAP = capabilities["aboutisland47519.skyfanSleepTimer"]
local ADD_ANOTHER_CAP = capabilities["aboutisland47519.addAnotherFan"]
local COLOR_TEMP_CAP = capabilities["aboutisland47519.skyfanColorTemp"]

-- work_mode (DP 19) is a genuine 3-value enum on the device, not a
-- continuous Kelvin range — the physical remote controls it as a push
-- button cycling Warmwhite/Naturalwhite/Coolwhite, not a dial. Modeled as
-- a custom enum capability (matching how skyfanMode/skyfanDirection
-- already model this hardware's other discrete-state controls) instead of
-- the standard colorTemperature capability, which forced a continuous
-- slider onto hardware that doesn't have one. dps["19"] is already one of
-- these exact three strings, so no conversion is needed either direction.
local VALID_WORK_MODES = {Warmwhite = true, Naturalwhite = true, Coolwhite = true}

-- ===== Light child devices (2026-08-25) =====
--
-- Ported from bigassfans-driver, where this is already confirmed working
-- end-to-end (Alexa's SmartThings integration discovers by *device*, not
-- by component — a fan's `light` component never showed up as its own
-- Alexa entity, only `main` did). Same design, adapted to this driver's
-- Tuya DPS protocol instead of BAF's i6 protocol:
--
-- Identity is a plain device_network_id suffix, NOT device.profile.id —
-- a profile-id check would misidentify every device as "not a child" on
-- first boot (the profile UUID isn't known/hardcoded yet). Real fan DNIs
-- here (`skyfan-dc-tuya-1`, `skyfan-dc-tuya-<timestamp>-<random>` from
-- "Add another fan") never end in "-light", so there's no collision risk.
--
-- Piloted on one fan first before being made
-- automatic here for every fan with a physical light, including ones
-- added in the future — confirmed working end-to-end on this driver's
-- own Tuya/DPS write path specifically, not just carried over from
-- bigassfans-driver's confirmation.
local LIGHT_CHILD_DNI_SUFFIX = "-light"
local LIGHT_CHILD_PROFILE = "skyfan-light-child.v1"

local function light_child_dni(parent)
  return parent.device_network_id .. LIGHT_CHILD_DNI_SUFFIX
end

--- True only for a light-child device this driver itself created.
local function is_light_child(device)
  return device.device_network_id ~= nil
    and device.device_network_id:sub(-#LIGHT_CHILD_DNI_SUFFIX) == LIGHT_CHILD_DNI_SUFFIX
end

--- Finds a parent's already-created light-child device by scanning the
--- driver's known devices for the expected DNI — observed live state,
--- not a persisted "we already did this" flag (this project's own
--- history: install/redeploy reporting success is not proof the driver
--- process actually restarted, let alone that a requested device
--- creation landed).
local function find_light_child(driver, parent)
  local expected_dni = light_child_dni(parent)
  for _, d in pairs(driver:get_devices()) do
    if d.device_network_id == expected_dni
        and (d.parent_device_id == nil or d.parent_device_id == parent.id) then
      return d
    end
  end
  return nil
end

--- A light device with this fan's light DNI that belongs to another
--- (deleted) fan: left over when a fan is removed and found again by
--- discovery under the same DNI. It can't be controlled (no parent), so it
--- is replaced rather than adopted.
local function find_orphan_light(driver, parent)
  local expected_dni = light_child_dni(parent)
  for _, d in pairs(driver:get_devices()) do
    if d.device_network_id == expected_dni and d.parent_device_id ~= nil
        and d.parent_device_id ~= parent.id then
      return d
    end
  end
  return nil
end

--- A light-child device has no ipAddress/localKey/deviceId preferences of
--- its own (its profile doesn't declare them) — falls back to whatever
--- its parent resolves to, recursively (one level in practice, since a
--- child never spawns its own child). Safe to call device:get_parent_device()
--- here: unlike the added/init lifecycle events the SDK docs warn about,
--- this only ever runs from a capability command handler or the poll
--- path, neither of which is added/init.
local function get_settings(device)
  if is_light_child(device) then
    local parent = device:get_parent_device()
    if not parent then
      return {}
    end
    return get_settings(parent)
  end
  local prefs = device.preferences or {}
  return {
    ip = prefs.ipAddress,
    local_key = prefs.localKey,
    device_id = prefs.deviceId,
    poll_interval = tonumber(prefs.pollInterval) or 30,
  }
end

-- Some physical units are sold as "Skyfan DC-no light" (confirmed via the
-- Tuya Cloud API's product_name field) — no light hardware at all, so the
-- standard profile's Light tile would just show dead controls on those.
-- User-facing preference toggle rather than a hardcoded device-ID list:
-- generalizes to any installation, not just whichever units happened to
-- be no-light ones on the driver author's own network.

local function apply_fan_status(device, dps)
  if dps["1"] ~= nil then
    device:emit_event(capabilities.switch.switch(dps["1"] and "on" or "off"))
  end
  if dps["3"] ~= nil then
    device:emit_event(capabilities.fanSpeed.fanSpeed(dps["3"]))
  end
  if dps["2"] ~= nil then
    device:emit_event(MODE_CAP.mode({value = dps["2"]}))
  end
  if dps["8"] ~= nil then
    device:emit_event(DIRECTION_CAP.direction({value = dps["8"]}))
  end
  if dps["22"] ~= nil then
    device:emit_event(SLEEP_TIMER_CAP.countdown({value = tostring(dps["22"])}))
  end
end

--- Handles three cases uniformly, same pattern as bigassfans-driver's
--- equivalent function: (1) a light-child device — emits directly on its
--- own (only) "main" component; (2) a not-yet-split device that still has
--- a `light` component in its active profile — emits there, unchanged
--- from before; (3) a split/no-light device with neither — safely
--- no-ops. Reused for both the parent (called from poll_once with its
--- own light component) and a light child (called from poll_once with
--- the same fresh dps).
-- Set on a light child once online() has been sent this driver run.
local LIGHT_ONLINE_FIELD = "light_marked_online"

local function apply_light_status(device, dps)
  if is_light_child(device) then
    -- Fresh light data means the light device is reachable: say so
    -- explicitly. Only the fan used to call online(), so after a platform
    -- health re-check (2026-10-11) every light child sat OFFLINE while
    -- still updating. Repeated after each driver start (non-persisted field).
    if device:get_field(LIGHT_ONLINE_FIELD) ~= true then
      device:online()
      device:set_field(LIGHT_ONLINE_FIELD, true)
    end
    if dps["15"] ~= nil then
      device:emit_event(capabilities.switch.switch(dps["15"] and "on" or "off"))
    end
    if dps["16"] ~= nil then
      local percent = math.floor((dps["16"] / 5) * 100 + 0.5)
      device:emit_event(capabilities.switchLevel.level(percent))
    end
    if dps["19"] ~= nil then
      local preset = VALID_WORK_MODES[dps["19"]] and dps["19"] or "Naturalwhite"
      device:emit_event(COLOR_TEMP_CAP.colorTempPreset(preset))
    end
    return
  end

  local light = device.profile.components.light
  if not light then
    return
  end
  if dps["15"] ~= nil then
    device:emit_component_event(light, capabilities.switch.switch(dps["15"] and "on" or "off"))
  end
  if dps["16"] ~= nil then
    local percent = math.floor((dps["16"] / 5) * 100 + 0.5)
    device:emit_component_event(light, capabilities.switchLevel.level(percent))
  end
  if dps["19"] ~= nil then
    local preset = VALID_WORK_MODES[dps["19"]] and dps["19"] or "Naturalwhite"
    device:emit_component_event(light, COLOR_TEMP_CAP.colorTempPreset(preset))
  end
end

--- Wrapped in pcall: an uncaught Lua error here (protocol bug, bad response
--- shape, anything) must not propagate past this function. start_polling
--- calls this synchronously before registering the recurring timer — if it
--- throws instead of returning, the timer registration line never runs and
--- polling silently never starts, permanently, until the driver restarts.
--- Only ever called on a parent (fan) device — a light-child has no
--- polling timer of its own (see start_polling/device_init) and gets its
--- state exclusively from the parent's own poll cycle below, so this
--- stays one TCP connection per cycle per physical fan either way.
-- Assigned further down, after ensure_light_child exists.
local after_successful_poll

-- ===== Connection health (2026-10-10) =====
-- A wrong local key still reaches the fan, but its reply can't be decoded.
-- That case marks the device offline at once and backs off to one try every
-- KEY_BACKOFF_SECONDS until the user saves new settings (info_changed clears
-- the backoff). Plain network failures mark it offline only after
-- OFFLINE_AFTER_FAILURES polls in a row, since single resets are routine.
local KEY_BACKOFF_SECONDS = 300
local OFFLINE_AFTER_FAILURES = 3
local KEY_BACKOFF_UNTIL_FIELD = "key_backoff_until"
local FAILURES_FIELD = "consecutive_poll_failures"
local OFFLINE_FIELD = "marked_offline"

-- Only replies that can't be decrypted or verified, or that the fan
-- rejects, point at the settings; an ACK, an empty reply or a status push
-- is retried like a network failure.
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

--- Returns a description of an obviously bad setting, or nil.
local function settings_problem(s)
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

local function mark_offline(device, reason, driver)
  if not device:get_field(OFFLINE_FIELD) then
    device:offline()
    device:set_field(OFFLINE_FIELD, true)
    -- Its light device can't be reached either; online() is sent again with
    -- the next light data (LIGHT_ONLINE_FIELD cleared).
    -- The fan's light device goes with it.
    local child = driver and find_light_child(driver, device) or nil
    if child then
      child:offline()
      child:set_field(LIGHT_ONLINE_FIELD, nil)
      log.info("Skyfan DC " .. tostring(child.label) .. " marked offline with its fan")
    end
  end
  log.error("Skyfan DC " .. tostring(device.label) .. " offline: " .. reason)
end

local function mark_online(device)
  device:set_field(FAILURES_FIELD, 0)
  device:set_field(KEY_BACKOFF_UNTIL_FIELD, nil)
  -- nil (just after a driver restart) also calls online(): the platform
  -- may still have the device offline from before the restart.
  if device:get_field(OFFLINE_FIELD) ~= false then
    device:online()
    if device:get_field(OFFLINE_FIELD) then
      log.info("Skyfan DC " .. tostring(device.label) .. " back online")
    end
    device:set_field(OFFLINE_FIELD, false)
  end
end

local function record_failure(device, err, driver)
  if is_key_error(err) then
    device:set_field(KEY_BACKOFF_UNTIL_FIELD, os.time() + KEY_BACKOFF_SECONDS)
    mark_offline(device, "the fan answered but its reply can't be decoded. Check the Local Key and Device ID ("
      .. tostring(err) .. "). Retrying every " .. KEY_BACKOFF_SECONDS .. " s until the settings change", driver)
    return
  end
  local failures = (device:get_field(FAILURES_FIELD) or 0) + 1
  device:set_field(FAILURES_FIELD, failures)
  -- Every OFFLINE_AFTER_FAILURES failures in a row, forget the learned
  -- protocol so the next poll learns it again: a firmware update can move
  -- a module to another protocol (e.g. 3.3 -> 3.5).
  if failures % OFFLINE_AFTER_FAILURES == 0 then
    local s = get_settings(device)
    local learned = TuyaClient.protocol and TuyaClient.protocol(s.ip, s.device_id)
    if learned then
      log.info("Skyfan DC " .. tostring(device.label) .. ": " .. failures
        .. " failed polls, learning its protocol again (" .. learned .. " before)")
      TuyaClient.forget(s.ip, s.device_id)
    end
  end
  if failures >= OFFLINE_AFTER_FAILURES then
    mark_offline(device, failures .. " polls in a row failed: " .. tostring(err) .. ". Check the IP address and that the fan has power", driver)
  end
end

local function poll_once(driver, device)
  local ok, err = pcall(function()
    if is_light_child(device) then
      return
    end
    local s = get_settings(device)
    if not s.ip or not s.local_key or not s.device_id then
      log.warn("Skyfan DC device missing IP/local_key/device_id — skipping poll")
      return
    end
    local problem = settings_problem(s)
    if problem then
      mark_offline(device, problem, driver)
      return
    end
    local backoff_until = device:get_field(KEY_BACKOFF_UNTIL_FIELD)
    if backoff_until and os.time() < backoff_until then
      return
    end

    local dps, query_err = TuyaClient.query_status(s.ip, s.local_key, s.device_id, 5)
    -- A plain-text rejection is retried once too: only a repeated one
    -- points at the settings (a single odd reply shouldn't take the fan
    -- offline for 5 minutes).
    if not dps and (not is_key_error(query_err) or tostring(query_err):find("fan rejected", 1, true)) then
      -- 2026-09-25: some fans reset the first connection after an idle
      -- gap but accept one made moments later (reproduced off-hub: RST,
      -- then OK 0.5s later), so retry once.
      log.warn("Skyfan DC poll attempt 1 failed (" .. tostring(device.label) .. "): " .. tostring(query_err))
      socket.sleep(0.75)
      dps, query_err = TuyaClient.query_status(s.ip, s.local_key, s.device_id, 5)
    end
    if not dps then
      record_failure(device, query_err, driver)
      return
    end
    mark_online(device)

    log.info("Skyfan DC status: " .. (require "dkjson").encode(dps))
    apply_fan_status(device, dps)
    apply_light_status(device, dps)

    -- If a light-child has been created for this fan, push the same
    -- fresh dps to it too — one query, two devices updated.
    local child = find_light_child(driver, device)
    if child then
      apply_light_status(child, dps)
    end

    if after_successful_poll then
      after_successful_poll(driver, device, dps)
    end
  end)
  if not ok then
    log.error("Skyfan DC poll crashed: " .. tostring(err))
  end
end

--- Never called for a light-child device (device_init routes those away
--- before reaching this) — defensive check kept here too since a stray
--- call would otherwise start a redundant second poll loop against the
--- same fan.
local function start_polling(driver, device)
  if is_light_child(device) then
    return
  end
  local existing_timer = device:get_field(POLL_TIMER_FIELD)
  if existing_timer then
    device.thread:cancel_timer(existing_timer)
    device:set_field(POLL_TIMER_FIELD, nil)
  end

  local s = get_settings(device)
  if not s.ip or not s.local_key or not s.device_id then
    log.info("Skyfan DC device not fully configured yet — not starting poll timer")
    return
  end

  poll_once(driver, device)
  local timer = device.thread:call_on_schedule(s.poll_interval, function()
    poll_once(driver, device)
  end, "skyfan_poll")
  device:set_field(POLL_TIMER_FIELD, timer)
  log.info(string.format("Skyfan DC polling started (%s): %s every %ds", tostring(device.label), s.ip, s.poll_interval))
end

--- poll_once is a no-op when called directly on a light-child (it has no
--- polling loop of its own — see poll_once/start_polling above), so a
--- command's post-write refresh needs redirecting to the parent's
--- poll_once instead, or a command sent to the child would silently
--- never show its own result. get_parent_device() is safe here: this
--- only ever runs from a capability command handler, not added/init.
local function refresh_after_command(driver, device)
  if is_light_child(device) then
    local parent = device:get_parent_device()
    if parent then
      -- On the fan's own thread, like writes: the fan takes one connection
      -- at a time, so this mustn't overlap its scheduled poll.
      parent.thread:queue_event(function()
        poll_once(driver, parent)
      end)
    end
    return
  end
  poll_once(driver, device)
end

-- ===== Resilient writes (2026-09-25) =====
--
-- Measured 2026-09-25: with no commands being sent at all, roughly a
-- quarter of status queries on a lossy 2.4 GHz link failed with
-- "Connection reset by peer", across several fans. A write
-- goes over the same one-shot connection, and send_dp used to send once
-- and give up, so roughly one command in four could be silently lost --
-- e.g. an Alexa group "turn off the lights" reaching only one of two fans.
--
-- Every write now:
--   * runs on the physical fan's (parent's) device thread, so a light
--     child's command can't open a second connection to the same fan
--     while the parent's poll or another command is using it (these Tuya
--     modules only handle one local connection at a time);
--   * retries transport failures with jittered backoff;
--   * reads the state back and resends only if a successful read shows
--     the wrong value (a failed read is retried, never treated as a
--     mismatch);
--   * gives up early if a newer command for the same DP has been issued
--     since ("latest value wins"), so a retry can never undo a newer
--     command such as an Alexa "off" arriving during an "on" retry;
--   * emits state from the verification read, so no extra refresh
--     connection is opened.
local WRITE_MAX_ATTEMPTS = 4
local WRITE_DEADLINE_SECONDS = 25
local VERIFY_DELAY_SECONDS = 0.7
local QUERY_MAX_ATTEMPTS = 3

-- desired_dps[parent_device_id][dp] = sequence number of the newest
-- command for that DP. Recorded when the command arrives, before it is
-- queued, so a queued or in-flight older write can see it is stale.
local desired_dps = {}
local write_sequence = 0

local function backoff(attempt)
  socket.sleep(attempt * 0.8 + math.random() * 0.6)
end

--- Normalizes a DP value for comparison: booleans stay booleans, numbers
--- stay numbers, everything else (enum strings like "forward"/"2h")
--- compares as a string.
local function normalize_dp(value)
  if type(value) == "boolean" or type(value) == "number" then
    return value
  end
  return tostring(value)
end

local function dps_match(wanted, actual)
  for dp, value in pairs(wanted) do
    if actual[dp] == nil or normalize_dp(actual[dp]) ~= normalize_dp(value) then
      return false
    end
  end
  return true
end

--- Status query with retries on transport failure. `is_current` (optional)
--- aborts early when the caller has been superseded. Returns dps or nil, err.
local function query_with_retry(s, label, is_current)
  local last_err
  for attempt = 1, QUERY_MAX_ATTEMPTS do
    if is_current and not is_current() then
      return nil, "superseded"
    end
    local dps, err = TuyaClient.query_status(s.ip, s.local_key, s.device_id, 5)
    if dps then
      return dps
    end
    last_err = err
    log.warn(string.format("Skyfan DC query attempt %d/%d failed (%s): %s",
      attempt, QUERY_MAX_ATTEMPTS, tostring(label), tostring(err)))
    if attempt < QUERY_MAX_ATTEMPTS then
      backoff(attempt)
    end
  end
  return nil, last_err
end

--- Write with retries on transport failure only (no read-back); used by the
--- direction interlock, which does its own state verification.
local function set_dps_with_retry(s, dps, label, is_current)
  local last_err
  for attempt = 1, WRITE_MAX_ATTEMPTS do
    if is_current and not is_current() then
      return nil, "superseded"
    end
    local ok, err = TuyaClient.set_dps(s.ip, s.local_key, s.device_id, dps, 5)
    if ok then
      return true
    end
    last_err = err
    log.warn(string.format("Skyfan DC write attempt %d/%d failed (%s): %s",
      attempt, WRITE_MAX_ATTEMPTS, tostring(label), tostring(err)))
    if attempt < WRITE_MAX_ATTEMPTS then
      backoff(attempt)
    end
  end
  return nil, last_err
end

--- Pushes one query's dps to the fan, its light component and its light
--- child -- the same fan-out poll_once does.
local function apply_all_status(driver, parent, dps)
  apply_fan_status(parent, dps)
  apply_light_status(parent, dps)
  local child = find_light_child(driver, parent)
  if child then
    apply_light_status(child, dps)
  end
end

local function send_dp(driver, device, dps, refresh_after)
  local s = get_settings(device)
  if not s.ip or not s.local_key or not s.device_id then
    log.warn("Skyfan DC command attempted before device is fully configured (" .. tostring(device.label) .. ")")
    return
  end
  local parent = device
  if is_light_child(device) then
    parent = device:get_parent_device()
    if not parent then
      log.warn("Skyfan DC light command has no parent fan (" .. tostring(device.label) .. ")")
      return
    end
  end
  local label = tostring(parent.label)

  -- Recorded before the guard below, so even a refused command supersedes
  -- an older queued write for the same DP (the last command wins).
  write_sequence = write_sequence + 1
  local seq = write_sequence
  local desired = desired_dps[parent.id] or {}
  desired_dps[parent.id] = desired
  for dp, _ in pairs(dps) do
    desired[dp] = seq
  end
  -- The DPs of this command no newer command has replaced. A newer command
  -- for one DP (a plain "on" after a speed change) only drops that DP; the
  -- rest (the new speed) is still sent.
  local function current_dps()
    local now, any = {}, false
    for dp, value in pairs(dps) do
      if desired[dp] == seq then
        now[dp] = value
        any = true
      end
    end
    return any and now or nil
  end
  local function is_current()
    return current_dps() ~= nil
  end

  -- Not sent while the settings are clearly wrong or a wrong key is backing
  -- off (it would retry for up to 25 s against a fan that can't answer).
  local problem = settings_problem(s)
  if problem then
    log.warn("Skyfan DC command not sent (" .. label .. "): " .. problem)
    return
  end
  local backoff_until = parent:get_field(KEY_BACKOFF_UNTIL_FIELD)
  if backoff_until and os.time() < backoff_until then
    log.warn("Skyfan DC command not sent (" .. label .. "): the Local Key or Device ID looks wrong; check Settings")
    return
  end

  local json = require "dkjson"

  parent.thread:queue_event(function()
    local ok, err = pcall(function()
      local deadline = os.time() + WRITE_DEADLINE_SECONDS
      local wanted = json.encode(dps)
      local tried = 0
      for attempt = 1, WRITE_MAX_ATTEMPTS do
        tried = attempt
        local now = current_dps()
        if not now then
          log.info(string.format("Skyfan DC write %s superseded by a newer command (%s)", wanted, label))
          return
        end
        wanted = json.encode(now)
        local sent, send_err = TuyaClient.set_dps(s.ip, s.local_key, s.device_id, now, 5)
        if sent then
          socket.sleep(VERIFY_DELAY_SECONDS)
          local status, query_err = query_with_retry(s, label, is_current)
          if status then
            -- The read proves the fan is reachable: online again, so its
            -- light device isn't left online while the fan shows offline.
            mark_online(parent)
            apply_all_status(driver, parent, status)
            if dps_match(now, status) then
              log.info(string.format("Skyfan DC write %s verified on attempt %d (%s)", wanted, attempt, label))
              return
            end
            log.warn(string.format("Skyfan DC write %s not applied (read back %s), attempt %d/%d (%s)",
              wanted, json.encode(status), attempt, WRITE_MAX_ATTEMPTS, label))
          elseif query_err == "superseded" then
            log.info(string.format("Skyfan DC write %s superseded during verification (%s)", wanted, label))
            return
          else
            log.warn(string.format("Skyfan DC write %s sent but could not be verified (%s): %s",
              wanted, label, tostring(query_err)))
            return
          end
        else
          log.warn(string.format("Skyfan DC write %s attempt %d/%d failed (%s): %s",
            wanted, attempt, WRITE_MAX_ATTEMPTS, label, tostring(send_err)))
        end
        if attempt < WRITE_MAX_ATTEMPTS then
          if os.time() >= deadline then
            break
          end
          backoff(attempt)
        end
      end
      log.error(string.format("Skyfan DC write %s gave up after %d attempt(s) (%s)", wanted, tried, label))
    end)
    if not ok then
      log.error("Skyfan DC write crashed (" .. label .. "): " .. tostring(err))
    end
  end)
end

-- ===== Lifecycle =====

-- Four profiles now, one per (light x add-fan-button) combination — the
-- with-light/with-addfan and no-light/with-addfan names are unchanged
-- from before this feature existed, so no already-deployed device moves
-- unless its preferences actually change.
local WITH_LIGHT_PROFILE = "skyfan-dc.v6"
local NO_LIGHT_PROFILE = "skyfan-dc-no-light.v2"
local NO_ADDFAN_PROFILE = "skyfan-dc-no-addfan.v1"
local NO_LIGHT_NO_ADDFAN_PROFILE = "skyfan-dc-no-light-no-addfan.v2"

-- 2026-09-02: persisted once ensure_light_child's live DP probe (see below)
-- positively confirms a fan has no light hardware, so profile_for treats
-- it as no_light on every subsequent device_init too -- there's no
-- preference-write path to set `noLight` itself (drivers can't write
-- preferences), so this field is the only way
-- an automatic detection can actually stick.
local PROBED_NO_LIGHT_FIELD = "probed_no_light"
-- Set when the user turns No Physical Light on (not a profile default).
local USER_NO_LIGHT_FIELD = "user_no_light"
-- Set once the fan has shown it has a light (DP 15 after a no-light verdict,
-- or a light device existing) while the user hasn't turned No Physical
-- Light on. On a no-light profile an unsaved noLight reads that profile's
-- default (true), so without this a misread fan, or one whose light device
-- was deleted by hand, could never get its light back.
local LIGHT_CONFIRMED_FIELD = "light_confirmed"
-- When the driver last switched the profile: a noLight change arriving
-- shortly after it in its own infoChanged is the new profile's default,
-- not the user's.
local PROFILE_SWITCH_AT_FIELD = "profile_switch_at"

--- noLight as the user meant it: a value they turned on (USER_NO_LIGHT),
--- or a saved true on a fan not proven to have a light.
local function no_light_wanted(device)
  if device:get_field(USER_NO_LIGHT_FIELD) == true then
    return true
  end
  local prefs = device.preferences or {}
  return prefs.noLight == true and device:get_field(LIGHT_CONFIRMED_FIELD) ~= true
end

--- Which profile a device should be on right now, given its currently-saved
--- noLight/hideAddFan preferences. Defaults to the original with-light,
--- with-add-fan-button profile — the same default this driver has always
--- used — unless the user has explicitly opted a given tile away.
--- has_light_child is computed by the caller via find_light_child
--- (observed live state) — once a light-child device is confirmed to
--- actually exist, this device is treated as noLight regardless of that
--- preference's raw value, since its light is now controlled through the
--- child instead. Also treated as no_light if a live DP probe (see
--- ensure_light_child below) has already positively confirmed the fan has
--- no light hardware, persisted via PROBED_NO_LIGHT_FIELD since there's no
--- way to actually write the noLight preference itself. Deliberately does
--- NOT write the noLight preference itself (no preference-write path
--- exists for drivers); this only
--- affects which profile ensure_correct_profile picks.
local function profile_for(device, has_light_child)
  local prefs = device.preferences or {}
  local no_light = no_light_wanted(device) or has_light_child or device:get_field(PROBED_NO_LIGHT_FIELD) == true
  if no_light and prefs.hideAddFan then
    return NO_LIGHT_NO_ADDFAN_PROFILE
  elseif no_light then
    return NO_LIGHT_PROFILE
  elseif prefs.hideAddFan then
    return NO_ADDFAN_PROFILE
  end
  return WITH_LIGHT_PROFILE
end

local ACTIVE_PROFILE_FIELD = "active_profile"

-- device.profile.id IS a real, comparable UUID (not the profile name
-- string) — these are this driver's actual current deviceIntegrationProfile
-- UUIDs, confirmed directly via the REST API. Comparing device.profile.id
-- against a NAME string is always true and unsafe — but comparing it against its
-- own real UUID is meaningful and is the only reliable source of truth for
-- what profile a device is *actually* on right now.
-- A renamed profile gets a new UUID: update these with every rename,
-- or ensure_correct_profile compares against a stale ID. device.profile.id
-- is the DeviceProfile's own ID, not the presentation vid in the YAML's
-- metadata. All four confirmed against live devices 2026-10-09.
local WITH_LIGHT_PROFILE_ID = "4d1b089c-3a48-3842-8480-ee15fb347a01"
local NO_LIGHT_PROFILE_ID = "cef8b209-c1eb-394a-b1b6-7eaf8d0c26bb"
local NO_ADDFAN_PROFILE_ID = "13d30ff3-d727-3988-b1ef-e761a6744bbf"
local NO_LIGHT_NO_ADDFAN_PROFILE_ID = "eb4dc99c-d551-3e10-ad7d-32a214f98d69"

local PROFILE_TO_ID = {
  [WITH_LIGHT_PROFILE] = WITH_LIGHT_PROFILE_ID,
  [NO_LIGHT_PROFILE] = NO_LIGHT_PROFILE_ID,
  [NO_ADDFAN_PROFILE] = NO_ADDFAN_PROFILE_ID,
  [NO_LIGHT_NO_ADDFAN_PROFILE] = NO_LIGHT_NO_ADDFAN_PROFILE_ID,
}

-- 2026-08-20: found live that a device's persisted ACTIVE_PROFILE_FIELD
-- can silently desync from its actual cloud-side profile — a driver
-- repackage/reinstall reverted a device's real assigned profile back to
-- the package's default (with-light) even though this driver's own
-- persisted field still said "already switched to no-light", so the
-- old field-only check saw no mismatch and never re-asserted. Now
-- checks device.profile.id (the live, real UUID) directly instead of
-- trusting the persisted field alone — that field is still used to
-- avoid a redundant identical call to try_update_metadata within the
-- same restart, but it is never the sole reason to skip a switch.
-- Still only ever called from device_init (fires once per driver
-- restart) — see the info_changed history below for why that matters.
--
-- Historical note, still true: comparing device.profile.id against a
-- profile NAME string (not a UUID) is always true and was harmless only
-- because this whole function used to run infrequently — it stopped
-- being harmless once it also ran on every info_changed (every single
-- preference save): it re-requested the same already-correct profile
-- switch on every save, and the app surfaced that as a repeating
-- "capabilities changed, leave and come back" dialog. A second, worse
-- failure mode followed: try_update_metadata itself appears to trigger
-- a new info_changed as a side effect of a genuine profile change,
-- causing an infinite ~5s oscillation between the two profiles. Real
-- fix: this function must only ever be called from device_init.
-- 2026-08-21 CORRECTION: the previous version of this function added an
-- "already_requested == target -> skip" guard, reasoning it would avoid a
-- redundant try_update_metadata call "within one device_init". That
-- reasoning was wrong: ACTIVE_PROFILE_FIELD is a *persisted* field, so it
-- survives across restarts — and this function has exactly one call site
-- (device_init, which itself fires exactly once per restart), so there
-- was never a real risk of a same-restart double-call to guard against in
-- the first place. What that guard actually did in practice: the first
-- time a switch attempt didn't visibly take effect (confirmed happening —
-- device.profile.id stayed on the old profile across three separate
-- redeploys), every subsequent restart saw already_requested == target and
-- silently gave up retrying forever, only logging a warning. Removed
-- entirely — now always retries try_update_metadata on every device_init
-- where the live profile doesn't match, which is safe precisely because
-- device_init can't fire more than once per restart.
--- Only ever called for a parent (fan) device — a light-child always has
--- exactly one profile (LIGHT_CHILD_PROFILE) and never switches, so it's
--- routed away from this in device_init before it would get here.
local function ensure_correct_profile(driver, device)
  local has_light_child = find_light_child(driver, device) ~= nil
  local target = profile_for(device, has_light_child)
  local target_id = PROFILE_TO_ID[target]

  if device.profile.id == target_id then
    -- Live cloud-side profile already matches — nothing to do, and
    -- resync the persisted field in case it was the stale one.
    if device:get_field(ACTIVE_PROFILE_FIELD) ~= target then
      device:set_field(ACTIVE_PROFILE_FIELD, target, { persist = true })
    end
    return
  end

  log.info("Skyfan DC switching device to profile " .. target
    .. " (live profile.id " .. tostring(device.profile.id)
    .. " expected " .. tostring(target_id) .. ")")
  device:try_update_metadata({ profile = target })
  device:set_field(ACTIVE_PROFILE_FIELD, target, { persist = true })
  device:set_field(PROFILE_SWITCH_AT_FIELD, os.time())
end

-- 2026-10-09: light-device lifecycle.
-- Creation: only after a successful poll proves the fan has a light (DP 15
-- present; a no-light fan omits it entirely, a light fan sends "15":false
-- when off). The old probe ran at device creation, before the user had
-- entered an IP, failed, and "failed open" into creating a light device for
-- every new fan, including no-light ones.
-- Deletion: when the user turns on No Physical Light, and a leftover light
-- device of a deleted fan (it can't be controlled). Detection never deletes
-- a working light device, because it may be used in Alexa routines.
local LIGHT_CHILD_REQUESTED_FIELD = "light_child_requested_at"
local ORPHAN_DELETE_REQUESTED_FIELD = "orphan_delete_requested_at"
local LIGHT_DELETE_REQUESTED_FIELD = "light_delete_requested_at"

--- Removes a leftover light device of a deleted fan that holds this fan's
--- light DNI. Rate-limited (the platform deletes asynchronously); a hub
--- without the delete API gets one warning. Returns true if there is one.
local function remove_orphan_light(driver, device)
  local orphan = find_orphan_light(driver, device)
  if not orphan then
    return false
  end
  local last = device:get_field(ORPHAN_DELETE_REQUESTED_FIELD)
  if last and os.time() - last < 300 then
    return true
  end
  device:set_field(ORPHAN_DELETE_REQUESTED_FIELD, os.time())
  if type(driver.try_delete_device) == "function" then
    local ok, res, err = pcall(driver.try_delete_device, driver, orphan.id)
    log.info("Skyfan DC removing a leftover light device of a deleted fan: " .. tostring(orphan.label)
      .. ((not ok or err ~= nil) and (" failed: " .. tostring(err or res)) or " (requested)"))
  else
    log.warn("Skyfan DC: " .. tostring(orphan.label) .. " is a leftover light device of a deleted fan; delete it in the app")
  end
  return true
end

local function ensure_light_child(driver, device, dps)
  if is_light_child(device) then
    return
  end
  -- A leftover light device of a deleted fan holds this DNI: remove it
  -- first (creation would fail with "DNI already exists"); a later poll
  -- creates a proper one. Runs whatever No Physical Light says.
  if remove_orphan_light(driver, device) then
    return
  end
  -- A light seen after all (an earlier reply was partial, e.g. a status
  -- push): undo the "no light" verdict so the light device is created.
  -- Runs before the No Physical Light check: that verdict put the fan on a
  -- no-light profile, where an unsaved noLight reads true.
  if dps["15"] ~= nil and device:get_field(PROBED_NO_LIGHT_FIELD) == true then
    log.info("Skyfan DC " .. tostring(device.label) .. " reports a light after all (DP 15); creating its light device")
    device:set_field(PROBED_NO_LIGHT_FIELD, nil, { persist = true })
    if device:get_field(USER_NO_LIGHT_FIELD) ~= true then
      device:set_field(LIGHT_CONFIRMED_FIELD, true, { persist = true })
    end
    ensure_correct_profile(driver, device)
  end
  local child = find_light_child(driver, device)
  if child then
    -- The fan has a light: remembered, so a deleted light device comes back.
    if device:get_field(USER_NO_LIGHT_FIELD) ~= true and device:get_field(LIGHT_CONFIRMED_FIELD) ~= true then
      device:set_field(LIGHT_CONFIRMED_FIELD, true, { persist = true })
    end
    return
  end
  if no_light_wanted(device) then
    return
  end
  if dps["15"] == nil then
    if device:get_field(PROBED_NO_LIGHT_FIELD) ~= true then
      log.info("Skyfan DC " .. tostring(device.label) .. " reports no light (no DP 15); not creating a light device")
      device:set_field(PROBED_NO_LIGHT_FIELD, true, { persist = true })
      ensure_correct_profile(driver, device)
    end
    return
  end
  -- Creation is asynchronous; don't re-request on every poll meanwhile.
  local last = device:get_field(LIGHT_CHILD_REQUESTED_FIELD)
  if last and os.time() - last < 300 then
    return
  end
  device:set_field(LIGHT_CHILD_REQUESTED_FIELD, os.time())
  -- A new light device: an earlier deletion's rate limit mustn't hold off
  -- deleting this one if No Physical Light goes on again.
  device:set_field(LIGHT_DELETE_REQUESTED_FIELD, nil)
  local label = (device.label or device.id) .. " Light"
  local ok, err = driver:try_create_device({
    type = "LAN",
    device_network_id = light_child_dni(device),
    label = label,
    profile = LIGHT_CHILD_PROFILE,
    manufacturer = "Ventair",
    model = "Skyfan DC (light)",
    vendor_provided_label = label,
    parent_device_id = device.id,
  })
  if not ok and not tostring(err):find("DNI already exists") then
    log.error("Skyfan DC failed to create light-child device for " .. device.id .. ": " .. tostring(err))
  else
    log.info("Skyfan DC requested light-child device creation for " .. device.id)
  end
end


--- Removes this fan's light device (and a leftover one of a deleted fan
--- with the same DNI). Called when the user turns No Physical Light on.
local no_delete_api_logged = false

local function delete_light_child(driver, device)
  local child = find_light_child(driver, device) or find_orphan_light(driver, device)
  if not child then
    return
  end
  device:set_field(LIGHT_DELETE_REQUESTED_FIELD, os.time())
  if type(driver.try_delete_device) == "function" then
    local ok, res, err = pcall(driver.try_delete_device, driver, child.id)
    log.info("Skyfan DC No Physical Light is on: deleting " .. tostring(child.label)
      .. ((not ok or err ~= nil) and (" failed: " .. tostring(err or res)) or " (requested)"))
  elseif not no_delete_api_logged then
    no_delete_api_logged = true
    local names = {}
    for _, t in ipairs({ driver, getmetatable(driver) and getmetatable(driver).__index or {} }) do
      if type(t) == "table" then
        for k in pairs(t) do
          if tostring(k):lower():find("delete") or tostring(k):lower():find("remove") then
            names[#names + 1] = tostring(k)
          end
        end
      end
    end
    log.warn("Skyfan DC No Physical Light is on, but this hub has no try_delete_device; delete "
      .. tostring(child.label) .. " manually. Delete/remove functions available: " .. table.concat(names, ", "))
  end
end

local delete_api_logged = false
-- After every successful poll: a light device that turned up after the
-- user switched No Physical Light on (creation is asynchronous, so a
-- request just before the switch can land after it) is removed; otherwise
-- create one if needed. Only after a USER change (USER_NO_LIGHT_FIELD):
-- noLight can also read true from a profile default (see info_changed).
after_successful_poll = function(driver, device, dps)
  if not is_light_child(device) and device:get_field(USER_NO_LIGHT_FIELD) == true
      and device.preferences and device.preferences.noLight and find_light_child(driver, device) then
    -- Rate-limited: the platform deletes asynchronously.
    local last = device:get_field(LIGHT_DELETE_REQUESTED_FIELD)
    if not last or os.time() - last >= 300 then
      delete_light_child(driver, device)
    end
    return
  end
  ensure_light_child(driver, device, dps)
end

local function device_init(driver, device)
  log.info("Skyfan DC device init: " .. device.id)
  if not delete_api_logged then
    delete_api_logged = true
    log.info("Skyfan DC driver:try_delete_device available: " .. tostring(type(driver.try_delete_device) == "function"))
  end
  if is_light_child(device) then
    -- No profile-switch logic (always LIGHT_CHILD_PROFILE, never
    -- changes) and no polling timer of its own — state comes entirely
    -- from the parent's own poll cycle. See start_polling/poll_once.
    return
  end
  -- Also covers migrating devices provisioned under an older with-light
  -- profile name — same
  -- pattern/reasoning as the SolarEdge driver's migration.
  ensure_correct_profile(driver, device)
  -- Never delete at init: a noLight left on from older builds (where it
  -- was harmless alongside a light child) would silently delete real
  -- lights. Deletion happens only when the user turns noLight on.
  log.info("Skyfan DC prefs for " .. tostring(device.label) .. ": noLight=" .. tostring(device.preferences and device.preferences.noLight)
    .. " hideAddFan=" .. tostring(device.preferences and device.preferences.hideAddFan)
    .. " light child=" .. tostring(find_light_child(driver, device) ~= nil))
  start_polling(driver, device)
end

local function device_added(driver, device)
  log.info("Skyfan DC device added: " .. device.id)
  -- A new light child moves its fan onto a no-light profile; without
  -- this the fan keeps its own light tile until the next restart.
  if is_light_child(device) then
    local parent = device:get_parent_device()
    if parent then
      ensure_correct_profile(driver, parent)
    end
  end
end

local function info_changed(driver, device, event, args)
  log.info("Skyfan DC preferences changed")
  -- New settings get an immediate try, even during a wrong-key backoff.
  device:set_field(KEY_BACKOFF_UNTIL_FIELD, nil)
  device:set_field(FAILURES_FIELD, 0)
  -- Saved connection settings: what was learned about the fan (protocol,
  -- query variant) is learned again, e.g. after a module update to 3.5.
  local prev = args and args.old_st_store and args.old_st_store.preferences
  if prev and not is_light_child(device) then
    local now = device.preferences or {}
    if prev.ipAddress ~= now.ipAddress or prev.localKey ~= now.localKey or prev.deviceId ~= now.deviceId then
      TuyaClient.forget(prev.ipAddress, prev.deviceId)
      TuyaClient.forget(now.ipAddress, now.deviceId)
    end
  end
  -- EMERGENCY FIX, 2026-08-19: do NOT call ensure_correct_profile here.
  -- device:try_update_metadata appears to itself trigger a new infoChanged
  -- lifecycle event as a side effect of the profile actually changing —
  -- confirmed live via logcat: a device oscillated between the two
  -- profiles every ~5 seconds, switch -> new infoChanged -> re-evaluate
  -- -> switch back -> new infoChanged -> forever, once this ran from here.
  -- The persisted-field fix from earlier today only prevented *identical*
  -- repeated requests; it did nothing against a genuine alternating loop
  -- like this one, because each evaluation was a real, different target.
  -- Profile correctness is now checked ONLY in device_init (fires once
  -- per driver restart, not as a side effect of anything this function
  -- does) — same frequency the pre-existing one-way migration check
  -- always used before today's no-light feature existed, which never hit
  -- this failure mode. Tradeoff: a noLight preference change now needs a
  -- driver restart to take effect, not an instant switch on save. Don't
  -- re-add this call without a real mechanism to detect "was this
  -- infoChanged caused by our own try_update_metadata" first.
  --
  -- 2026-10-09: that mechanism is the preferences diff. Our own
  -- try_update_metadata never changes a preference, so its infoChanged
  -- shows identical old/new values and can't loop. Only a real user edit
  -- of noLight/hideAddFan triggers a switch here.
  local old = args and args.old_st_store and args.old_st_store.preferences
  if old and not is_light_child(device)
    and (old.noLight ~= device.preferences.noLight or old.hideAddFan ~= device.preferences.hideAddFan) then
    log.info("Skyfan DC noLight/hideAddFan changed on " .. tostring(device.label) .. ", re-checking profile")
    ensure_correct_profile(driver, device)
    -- The no-light profiles default noLight to true and the light ones to
    -- false, so an unset noLight flips false->true when our own profile
    -- switch lands (e.g. after a light child is created). Only a change made
    -- while the profile stayed the same is the user's: delete only then.
    local old_profile = args.old_st_store.profile and args.old_st_store.profile.id
    -- The new profile's default can also arrive in a later infoChanged of
    -- its own: a change within a minute of our own switch counts too.
    local switched_at = device:get_field(PROFILE_SWITCH_AT_FIELD)
    local profile_switched = (old_profile ~= nil and old_profile ~= device.profile.id)
      or (switched_at ~= nil and os.time() - switched_at < 60)
    if device.preferences.noLight and not old.noLight then
      if profile_switched then
        log.info("Skyfan DC noLight on " .. tostring(device.label)
          .. " changed with a profile switch (a profile default, not the user): light kept")
      else
        device:set_field(USER_NO_LIGHT_FIELD, true, { persist = true })
        device:set_field(LIGHT_CONFIRMED_FIELD, nil, { persist = true })
        delete_light_child(driver, device)
      end
    elseif old.noLight and not device.preferences.noLight then
      device:set_field(USER_NO_LIGHT_FIELD, nil, { persist = true })
    end
  end
  start_polling(driver, device)
end

local function device_removed(driver, device)
  local existing_timer = device:get_field(POLL_TIMER_FIELD)
  if existing_timer then
    device.thread:cancel_timer(existing_timer)
  end
  -- A removed fan takes its light device with it (a leftover light would
  -- also stop discovery from adding the fan back).
  if not is_light_child(device) then
    local child = find_light_child(driver, device) or find_orphan_light(driver, device)
    if child and type(driver.try_delete_device) == "function" then
      local ok, res, err = pcall(driver.try_delete_device, driver, child.id)
      log.info("Skyfan DC fan removed: deleting its light device " .. tostring(child.label)
        .. ((not ok or err ~= nil) and (" failed: " .. tostring(err or res)) or " (requested)"))
    end
  end
  log.info("Skyfan DC device removed: " .. device.id)
end

-- ===== Capability commands =====

--- command.component == "light" covers a not-yet-split device (still on
--- a profile with both main+light components); is_light_child(device)
--- covers a split device's separate light device (whose only component
--- is "main", so the component check alone would wrongly fall through to
--- the fan branch). Both checks needed side by side — devices in either
--- state can exist at once while the pilot is scoped to one fan.
--- A newer fan on/off cancels a direction change still in progress (its
--- stop/verify steps would otherwise switch the fan back off).
local function cancel_direction_change(device)
  device:set_field("direction_change_token", (device:get_field("direction_change_token") or 0) + 1)
end

local function switch_on(driver, device, command)
  if is_light_child(device) or command.component == "light" then
    send_dp(driver, device, {["15"] = true}, true)
  else
    cancel_direction_change(device)
    send_dp(driver, device, {["1"] = true}, true)
  end
end

local function switch_off(driver, device, command)
  if is_light_child(device) or command.component == "light" then
    send_dp(driver, device, {["15"] = false}, true)
  else
    cancel_direction_change(device)
    send_dp(driver, device, {["1"] = false}, true)
  end
end

local function set_fan_speed(driver, device, command)
  if math.floor(command.args.speed) <= 0 then
    send_dp(driver, device, {["1"] = false}, true)
    return
  end
  local speed = math.min(5, math.floor(command.args.speed))
  -- A speed also turns the fan on (and cancels a direction change still in
  -- progress, whose stop would otherwise switch it back off).
  cancel_direction_change(device)
  send_dp(driver, device, {["1"] = true, ["3"] = speed}, true)
end

local function set_level(driver, device, command)
  local percent = math.max(0, math.min(100, command.args.level))
  -- 0% means off (the light's lowest brightness step is 20%).
  if percent <= 0 then
    send_dp(driver, device, {["15"] = false}, true)
    return
  end
  local bright_value = math.max(1, math.min(5, math.floor((percent / 100) * 5 + 0.5)))
  -- A level also turns the light on, like other SmartThings lights.
  send_dp(driver, device, {["15"] = true, ["16"] = bright_value}, true)
end

local function set_color_temp_preset(driver, device, command)
  send_dp(driver, device, {["19"] = command.args.colorTempPreset}, true)
end

local function set_mode(driver, device, command)
  send_dp(driver, device, {["2"] = command.args.mode}, true)
end

-- 2026-09-01: added a stop-the-fan-first interlock before committing a
-- direction change, ported from bigassfans-driver after a real incident
-- there proved that committing a reverse while the fan was still
-- spinning is a real risk, not a theoretical one (a fan ended up
-- reversed at full speed). Skyfan's set_direction was deliberately left
-- untouched during the earlier light-child-split work (see that section
-- above) since no failure had been observed here specifically -- this
-- closes the same gap as a precaution now, not in response to an
-- incident on this hardware.
local DIRECTION_STOP_VERIFY_DELAY_SECONDS = 2
local MAX_STOP_ATTEMPTS = 3
-- 2026-09-06: the stop-verify-commit sequence above spans several
-- seconds (up to DIRECTION_STOP_VERIFY_DELAY_SECONDS * MAX_STOP_ATTEMPTS
-- between the first stop commit and a final give-up), with zero
-- coordination between overlapping calls -- before this interlock,
-- set_direction was one synchronous send_dp with a race window of about
-- one TCP round-trip; widening that window by roughly an order of
-- magnitude without adding a guard meant two direction taps in quick
-- succession could run two independent stop/verify/commit chains at
-- once, with whichever one's delayed callback happened to land last
-- deciding the final direction, not necessarily the user's actual last
-- choice. Each new set_direction call stamps a fresh token on the
-- device; every step of the chain below checks it's still current
-- before doing anything, so a superseded in-flight sequence quietly
-- abandons itself instead of racing a newer one.
local DIRECTION_CHANGE_TOKEN_FIELD = "direction_change_token"

--- Why a direction step mustn't contact the fan now (the same checks as
--- send_dp), or nil.
local function direction_blocked(device, s)
  local problem = settings_problem(s)
  if problem then
    return problem
  end
  local backoff_until = device:get_field(KEY_BACKOFF_UNTIL_FIELD)
  if backoff_until and os.time() < backoff_until then
    return "the Local Key or Device ID looks wrong; check Settings"
  end
  return nil
end

--- Re-queries status and, once DP1 (switch) confirms off, commits DP8
--- (direction) and refreshes. Retries the stop commit up to
--- MAX_STOP_ATTEMPTS times if the fan hasn't confirmed stopped yet.
--- `s` (settings) is resolved once by the caller and threaded through,
--- since this runs from scheduled callbacks rather than a fresh command
--- invocation. `token` must still match the device's current
--- DIRECTION_CHANGE_TOKEN_FIELD for this call to do anything -- see the
--- comment above DIRECTION_CHANGE_TOKEN_FIELD for why. Wrapped in pcall
--- for the same reason as poll_once -- an uncaught error here must not
--- propagate out of a scheduled callback.
local function verify_stopped_then_set_direction(driver, device, s, target_direction, attempt, token)
  local ok, err = pcall(function()
    if device:get_field(DIRECTION_CHANGE_TOKEN_FIELD) ~= token then
      log.info("Skyfan DC direction-change sequence superseded by a newer request, abandoning this one")
      return
    end
    local blocked = direction_blocked(device, s)
    if blocked then
      log.warn("Skyfan DC direction change stopped (" .. tostring(device.label) .. "): " .. blocked)
      return
    end
    local function is_current()
      return device:get_field(DIRECTION_CHANGE_TOKEN_FIELD) == token
    end
    local dps, query_err = query_with_retry(s, device.label, is_current)
    if dps then
      mark_online(device)
    end
    -- Re-check right before committing too: the query above is a real
    -- network round-trip (a yield point), so a newer set_direction call
    -- could have landed while it was in flight.
    if device:get_field(DIRECTION_CHANGE_TOKEN_FIELD) ~= token then
      log.info("Skyfan DC direction-change sequence superseded during its status query, abandoning this one")
      return
    end
    if dps and dps["1"] == false then
      apply_fan_status(device, dps)
      local committed, commit_err = set_dps_with_retry(s, {["8"] = target_direction}, device.label, is_current)
      if not committed then
        log.error("Skyfan DC direction commit failed after confirming stopped (" .. tostring(device.label) .. "): " .. tostring(commit_err))
        return
      end
      socket.sleep(VERIFY_DELAY_SECONDS)
      local after = query_with_retry(s, device.label, is_current)
      if after then
        mark_online(device)
        apply_all_status(driver, device, after)
        if normalize_dp(after["8"]) == normalize_dp(target_direction) then
          log.info("Skyfan DC direction change to " .. tostring(target_direction) .. " verified (" .. tostring(device.label) .. ")")
        else
          log.warn("Skyfan DC direction change to " .. tostring(target_direction) .. " not confirmed, read back " ..
            tostring(after["8"]) .. " (" .. tostring(device.label) .. ")")
        end
      end
      return
    end
    if attempt < MAX_STOP_ATTEMPTS then
      log.warn("Skyfan DC fan not yet confirmed stopped before direction change (attempt " ..
        attempt .. "), resending stop: " .. tostring(query_err))
      set_dps_with_retry(s, {["1"] = false}, device.label, is_current)
      device.thread:call_with_delay(DIRECTION_STOP_VERIFY_DELAY_SECONDS, function()
        verify_stopped_then_set_direction(driver, device, s, target_direction, attempt + 1, token)
      end)
    else
      log.error("Skyfan DC fan did not confirm stopped after " .. attempt ..
        " attempts -- aborting direction change for motor safety")
      -- Reuse the dps this same attempt already fetched just above
      -- instead of opening a brand-new TCP connection purely to refresh
      -- the UI -- mirrors poll_once's own apply_fan_status/
      -- apply_light_status/light-child sequence so this stays a faithful
      -- substitute, not a narrower refresh. Only fall back to a fresh
      -- poll_once if the query itself failed outright (dps is nil), since
      -- there's nothing to reuse in that case.
      if dps then
        apply_fan_status(device, dps)
        apply_light_status(device, dps)
        local child = find_light_child(driver, device)
        if child then
          apply_light_status(child, dps)
        end
      else
        poll_once(driver, device)
      end
    end
  end)
  if not ok then
    log.error("Skyfan DC stop-then-direction sequence crashed: " .. tostring(err))
  end
end

local function set_direction(driver, device, command)
  local s = get_settings(device)
  if not s.ip or not s.local_key or not s.device_id then
    log.warn("Skyfan DC setDirection attempted before device is fully configured")
    return
  end
  -- Mint a fresh token for this call before anything else, so an
  -- in-flight sequence from an earlier, now-superseded setDirection
  -- (still waiting out its own delay) recognizes it's stale on its very
  -- next check and abandons itself instead of racing this one.
  local token = (device:get_field(DIRECTION_CHANGE_TOKEN_FIELD) or 0) + 1
  device:set_field(DIRECTION_CHANGE_TOKEN_FIELD, token)
  local blocked = direction_blocked(device, s)
  if blocked then
    log.warn("Skyfan DC direction change not sent (" .. tostring(device.label) .. "): " .. blocked)
    return
  end
  local function is_current()
    return device:get_field(DIRECTION_CHANGE_TOKEN_FIELD) == token
  end
  -- Already turning that way (e.g. a scene that sets the direction it
  -- has): nothing to do, and the fan must not be stopped for it.
  local now, now_err = query_with_retry(s, device.label, is_current)
  if not now then
    log.error("Skyfan DC direction change not started, status unreadable (" .. tostring(device.label) .. "): " .. tostring(now_err))
    return
  end
  mark_online(device)
  if normalize_dp(now["8"]) == normalize_dp(command.args.direction) then
    apply_all_status(driver, device, now)
    log.info("Skyfan DC already turning " .. tostring(command.args.direction) .. " (" .. tostring(device.label) .. "): fan not stopped")
    return
  end
  local stopped, err = set_dps_with_retry(s, {["1"] = false}, device.label, is_current)
  if not stopped then
    log.error("Skyfan DC direction-change stop commit failed (" .. tostring(device.label) .. "): " .. tostring(err))
    return
  end
  device.thread:call_with_delay(DIRECTION_STOP_VERIFY_DELAY_SECONDS, function()
    verify_stopped_then_set_direction(driver, device, s, command.args.direction, 1, token)
  end)
end

local function set_countdown(driver, device, command)
  send_dp(driver, device, {["22"] = command.args.countdown}, true)
end

local function refresh_handler(driver, device, command)
  refresh_after_command(driver, device)
end

local function add_another_handler(driver, device, command)
  discovery.create_another(driver)
end

-- ===== Driver =====

local skyfan_driver = Driver("skyfan-tuya-lan", {
  discovery = discovery.discovery_handler,
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    infoChanged = info_changed,
    removed = device_removed,
  },
  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = switch_on,
      [capabilities.switch.commands.off.NAME] = switch_off,
    },
    [capabilities.fanSpeed.ID] = {
      [capabilities.fanSpeed.commands.setFanSpeed.NAME] = set_fan_speed,
    },
    [capabilities.switchLevel.ID] = {
      [capabilities.switchLevel.commands.setLevel.NAME] = set_level,
    },
    [COLOR_TEMP_CAP.ID] = {
      [COLOR_TEMP_CAP.commands.setColorTempPreset.NAME] = set_color_temp_preset,
    },
    [MODE_CAP.ID] = {
      [MODE_CAP.commands.setMode.NAME] = set_mode,
    },
    [DIRECTION_CAP.ID] = {
      [DIRECTION_CAP.commands.setDirection.NAME] = set_direction,
    },
    [SLEEP_TIMER_CAP.ID] = {
      [SLEEP_TIMER_CAP.commands.setCountdown.NAME] = set_countdown,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = refresh_handler,
    },
    [ADD_ANOTHER_CAP.ID] = {
      [ADD_ANOTHER_CAP.commands.push.NAME] = add_another_handler,
    },
  },
})

skyfan_driver:run()

--- Connects to a Tuya strip over its local Tuya TCP port (6668), sends one
--- framed command, reads the response, and closes. One connection per
--- request rather than a held-open session — simpler and more robust to
--- reason about in an Edge Driver's cooperative-scheduling model, same
--- choice made for the SolarEdge Modbus client.

local socket = require "cosock.socket"
local log = require "log"
local Tuya = require "tuya_protocol"
local Tuya34 = require "tuya34"
local Tuya35 = require "tuya35"
local json = require "dkjson"
local json_null = json.null

local TUYA_PORT = 6668

local TuyaClient = {}
local sequence = 0

-- Lua 5.3 doesn't seed math.random; 3.5's GCM IVs and nonces need it.
math.randomseed(math.floor((socket.gettime() * 1000000) % 2147483647))

-- Protocol per strip ("3.1", "3.3", "3.4" or "3.5"), keyed by ip|device_id, learned at
-- runtime (2026-10-09). Not a preference: the existing protocolVersion
-- preference was never read by the driver, and editing a live profile's
-- preferences is risky (see the top-level CLAUDE.md). A fan is marked 3.5
-- only after a 3.5 handshake proves it holds this local_key, which a 3.3
-- fan can never do. A fan marked 3.3 (it answered 3.3 since the driver
-- started) is never probed with 3.5.
local protocol_for = {}

local function next_sequence()
  sequence = (sequence + 1) % 0xFFFFFFFF
  return sequence
end

--- Reads exactly one full Tuya frame off `sock`. Returns the raw bytes or nil, error.
local function read_frame(sock)
  local header, err = sock:receive(16)
  if not header then
    return nil, "header receive failed: " .. tostring(err)
  end

  local total_length = Tuya.expected_length(header)
  if not total_length then
    return nil, "could not determine message length from header"
  end

  local remaining = total_length - 16
  local rest = ""
  if remaining > 0 then
    rest, err = sock:receive(remaining)
    if not rest then
      return nil, "body receive failed: " .. tostring(err)
    end
  end

  return header .. rest
end

--- Reads exactly one full 3.5 frame off `sock`.
local function read_frame35(sock)
  local header, err = sock:receive(18)
  if not header then
    return nil, "header receive failed: " .. tostring(err)
  end
  local total_length = Tuya35.expected_length(header)
  if not total_length then
    return nil, "not a 3.5 frame"
  end
  local rest
  rest, err = sock:receive(total_length - 18)
  if not rest then
    return nil, "body receive failed: " .. tostring(err)
  end
  return header .. rest
end

-- The two protocols with a session key: same steps, different framing.
local SESSION_PROTOCOLS = {
  ["3.4"] = { codec = Tuya34, read_frame = read_frame },
  ["3.5"] = { codec = Tuya35, read_frame = read_frame35 },
}

--- The data points in a parsed 3.4/3.5 reply, or nil. Some modules put them
--- one level down, in {"data":{"dps":{..}}}.
local function session_dps(reply)
  if type(reply) ~= "table" then
    return nil
  end
  if type(reply.dps) == "table" then
    return reply.dps
  end
  if type(reply.data) == "table" and type(reply.data.dps) == "table" then
    return reply.data.dps
  end
  return nil
end

--- Protocols 3.4 and 3.5: opens a connection, negotiates a session key,
--- sends one command and returns the parsed reply to it. Returns reply, or
--- nil, error, handshake_ok. `want_dps`: the command is a device22 status
--- query, see run_session.
local run_session

local function send_session(version, ip, local_key, command, plaintext, timeout_sec, want_dps)
  local sock, err = socket.tcp()
  if not sock then
    return nil, "socket create failed: " .. tostring(err)
  end
  sock:settimeout(timeout_sec or 5)
  local ok, connect_err = sock:connect(ip, TUYA_PORT)
  if not ok then
    sock:close()
    return nil, "connect failed: " .. tostring(connect_err)
  end

  -- Whatever happens in the session (even an unexpected error, e.g. a key
  -- the cipher rejects), the connection is closed: these modules accept
  -- one local connection at a time.
  local ok2, reply, reply_err, handshake = pcall(run_session, version, sock, ip, local_key, command, plaintext, want_dps)
  sock:close()
  if not ok2 then
    return nil, version .. " session failed: " .. tostring(reply)
  end
  return reply, reply_err, handshake
end

run_session = function(version, sock, ip, local_key, command, plaintext, want_dps)
  local codec, read_one = SESSION_PROTOCOLS[version].codec, SESSION_PROTOCOLS[version].read_frame
  local function send(bytes) return sock:send(bytes) end
  local function read() return read_one(sock) end

  local session_key, neg_err, handshake_ok = codec.negotiate(send, read, local_key, next_sequence)
  if not session_key then
    return nil, neg_err, handshake_ok
  end

  local sent, send_err = sock:send(codec.encode(command, next_sequence(), plaintext, session_key))
  if not sent then
    return nil, "send failed: " .. tostring(send_err), true
  end

  -- The reply to our command can be preceded by an unsolicited status push
  -- (0x08); skip anything that isn't the reply, up to a few frames.
  for _ = 1, 4 do
    local frame, read_err = read_one(sock)
    if not frame then
      return nil, read_err, true
    end
    local reply_command, reply = codec.decode(frame, session_key)
    if not reply_command then
      -- The handshake already proved the key, so a frame this session key
      -- can't read (e.g. a push under the local key) is skipped, and never
      -- reported as "decrypt failed" (which would mean a wrong key).
      log.debug("Tuya strip at " .. ip .. ": skipping an unreadable " .. version .. " frame (" .. tostring(reply) .. ")")
    elseif want_dps then
      -- A device22 query is a CONTROL_NEW, which can be acknowledged with an
      -- empty reply before the status arrives as a push (0x08): wait for the
      -- data points, or for an error text.
      if reply_command == command or reply_command == codec.COMMAND.STATUS then
        local parsed = codec.parse_payload(reply)
        if session_dps(parsed) or type(parsed) == "string" then
          return parsed, nil, true
        end
      end
    elseif reply_command == command then
      return codec.parse_payload(reply), nil, true
    end
  end
  return nil, "no reply to command " .. command, true
end

--- Sends `payload_table` as `command` and returns the decoded response
--- table, or nil, error. `local_key` must be the raw 16-byte key string.
--- Protocol 3.3 only.
function TuyaClient.send(ip, local_key, command, payload_table, timeout_sec)
  local sock, err = socket.tcp()
  if not sock then
    return nil, "socket create failed: " .. tostring(err)
  end
  sock:settimeout(timeout_sec or 5)

  local ok, connect_err = sock:connect(ip, TUYA_PORT)
  if not ok then
    sock:close()
    return nil, "connect failed: " .. tostring(connect_err)
  end

  local message = Tuya.encode(command, payload_table, local_key, next_sequence())
  local sent, send_err = sock:send(message)
  if not sent then
    sock:close()
    return nil, "send failed: " .. tostring(send_err)
  end

  -- A status query's reply can be preceded by an unsolicited status push
  -- (0x08, e.g. someone using the remote just then) carrying only the DPs
  -- that changed: skip frames that aren't the reply, up to a few. Other
  -- commands keep the first frame (a CONTROL may be answered by a push).
  local frame, read_err
  for _ = 1, 4 do
    frame, read_err = read_frame(sock)
    if not frame or command ~= Tuya.COMMAND.DP_QUERY then
      break
    end
    local reply_command = #frame >= 12 and string.unpack(">I4", frame, 9) or nil
    if reply_command == command then
      break
    end
    log.debug("Tuya strip at " .. ip .. ": skipping a " .. tostring(reply_command) .. " frame while waiting for the status reply")
    frame, read_err = nil, "no status reply (only other frames)"
  end
  sock:close()
  if not frame then
    return nil, read_err
  end

  local decoded, decode_err = Tuya.decode(frame, local_key)
  if not decoded then
    return nil, decode_err
  end

  return decoded
end

-- Fans whose module is a Tuya "device22" (answers a normal status query with
-- "json obj data unvalid" and must be queried with CONTROL_NEW listing the
-- DPs as null, as tinytuya does), keyed like protocol_for. The DPs to list
-- are set by the driver (TuyaClient.device22_dps).
local device22_for = {}
TuyaClient.device22_dps = { "1" }

--- Protocol 3.1: one framed command over a fresh connection; returns the
--- decoded reply {command, payload} or nil, error. Status queries and
--- replies are plain JSON; CONTROL is signed and encrypted (tuya_protocol).
local function send31(ip, local_key, command, payload_table, timeout_sec)
  local sock, err = socket.tcp()
  if not sock then
    return nil, "socket create failed: " .. tostring(err)
  end
  sock:settimeout(timeout_sec or 5)
  local ok, connect_err = sock:connect(ip, TUYA_PORT)
  if not ok then
    sock:close()
    return nil, "connect failed: " .. tostring(connect_err)
  end
  local sent, send_err = sock:send(Tuya.encode31(command, payload_table, local_key, next_sequence()))
  if not sent then
    sock:close()
    return nil, "send failed: " .. tostring(send_err)
  end
  -- Skip unsolicited status pushes while waiting for a status reply.
  local frame, read_err
  for _ = 1, 4 do
    frame, read_err = read_frame(sock)
    if not frame or command ~= Tuya.COMMAND.DP_QUERY then
      break
    end
    local reply_command = #frame >= 12 and string.unpack(">I4", frame, 9) or nil
    if reply_command == command then
      break
    end
    frame, read_err = nil, "no status reply (only other frames)"
  end
  sock:close()
  if not frame then
    return nil, read_err
  end
  return Tuya.decode31(frame, local_key)
end

local function query_status31(ip, local_key, device_id, timeout_sec)
  local payload = {gwId = device_id, devId = device_id, uid = device_id, t = tostring(os.time())}
  local response, err = send31(ip, local_key, Tuya.COMMAND.DP_QUERY, payload, timeout_sec)
  if not response then
    return nil, err
  end
  if type(response.payload) == "string" then
    local text = response.payload
    if text:find("[\0-\8\14-\31\127-\255]") then
      return nil, "decrypt failed: garbled reply (wrong local key?)"
    end
    local lower = text:lower()
    if lower:find("unvalid", 1, true) or lower:find("invalid", 1, true) or lower:find("error", 1, true) then
      return nil, "device rejected the request (wrong Device ID?): " .. text:sub(1, 60)
    end
    return nil, "reply was not a status (" .. text:sub(1, 40) .. ")"
  end
  if type(response.payload) ~= "table" or type(response.payload.dps) ~= "table" then
    return nil, "reply had no status data"
  end
  return response.payload.dps
end

local function set_dps31(ip, local_key, device_id, dps, timeout_sec)
  local payload = {devId = device_id, uid = device_id, t = tostring(os.time()), dps = dps}
  local response, err = send31(ip, local_key, Tuya.COMMAND.CONTROL, payload, timeout_sec)
  if not response then
    return nil, err
  end
  -- A command the module can't verify (wrong key: bad signature or
  -- garbage) is answered with an error text or nothing readable.
  if type(response.payload) == "string" and response.payload ~= "" then
    local text = response.payload
    local lower = text:lower()
    if text:find("[\0-\8\14-\31\127-\255]") or lower:find("err", 1, true)
        or lower:find("invalid", 1, true) or lower:find("unvalid", 1, true) then
      return nil, "command refused (wrong local key?): " .. (text:gsub("[^%g ]", "?")):sub(1, 40)
    end
  end
  return true
end

--- Queries current status of all DPs over protocol 3.3.
local query_status33
query_status33 = function(ip, local_key, device_id, timeout_sec)
  local id = ip .. "|" .. device_id
  local payload = {gwId = device_id, devId = device_id, uid = device_id, t = tostring(os.time())}
  local command = Tuya.COMMAND.DP_QUERY
  if device22_for[id] then
    local dps = {}
    for _, dp in ipairs(TuyaClient.device22_dps) do
      dps[dp] = json_null
    end
    payload = {devId = device_id, uid = device_id, t = tostring(os.time()), dps = dps}
    command = Tuya.COMMAND.CONTROL_NEW
  end
  local response, err = TuyaClient.send(ip, local_key, command, payload, timeout_sec)
  if not response then
    return nil, err
  end

  log.info("Tuya strip raw response: command=" .. tostring(response.command) ..
    " payload=" .. tostring(response.payload) .. " (type " .. type(response.payload) .. ")")

  -- Only an undecodable reply points at the key; an ACK or an empty reply
  -- is just a reply that isn't a status (retried like a network failure).
  if type(response.payload) == "string" then
    local text = response.payload
    if text:find("[\0-\8\14-\31\127-\255]") then
      return nil, "decrypt failed: garbled reply (wrong local key?)"
    end
    local lower = text:lower()
    if lower:find("unvalid", 1, true) and not device22_for[id] then
      -- A device22 module refuses the normal query this way: try its
      -- variant once before calling the Device ID wrong.
      device22_for[id] = true
      log.info("Fan at " .. ip .. " refused the status query (" .. text:sub(1, 40) .. "); trying the device22 query")
      local dps, err22 = query_status33(ip, local_key, device_id, timeout_sec)
      if dps then
        log.info("Fan at " .. ip .. " answers the device22 query; using it from now on")
        return dps
      end
      device22_for[id] = nil
      log.debug("device22 query at " .. ip .. " failed too: " .. tostring(err22))
      return nil, "device rejected the request (wrong Device ID?): " .. text:sub(1, 60)
    end
    if lower:find("unvalid", 1, true) or lower:find("invalid", 1, true) or lower:find("error", 1, true) then
      return nil, "device rejected the request (wrong Device ID?): " .. text:sub(1, 60)
    end
    return nil, "reply was not a status (" .. text:sub(1, 40) .. ")"
  end
  if type(response.payload) ~= "table" then
    return nil, "reply was not a status (" .. type(response.payload) .. ")"
  end

  local dps = response.payload.dps
  if not dps then
    return nil, "reply had no status data"
  end
  return dps, nil, response.plain
end

--- Sets one or more DPs. `dps` is a table like {["1"] = true, ["3"] = 4}.
--- Uses the older CONTROL command (0x07), not CONTROL_NEW (0x0D) — confirmed
--- 2026-08-20 this fan's firmware silently drops every CONTROL_NEW request
--- (TCP-acks it, never sends an application response) regardless of framing,
--- but responds normally to CONTROL. Root-caused via a standalone reference
--- implementation (jasonacox/tinytuya) succeeding against the same device
--- where this driver's original CONTROL_NEW send did not; see
--- skyfan-driver-project-status memory for the full investigation. Paired
--- with the encode()-side header fix in tuya_protocol.lua — both were
--- required together, neither alone was sufficient.
local function set_dps33(ip, local_key, device_id, dps, timeout_sec)
  local payload = {devId = device_id, uid = device_id, t = tostring(os.time()), dps = dps}
  local response, err = TuyaClient.send(ip, local_key, Tuya.COMMAND.CONTROL, payload, timeout_sec)
  if not response then
    return nil, err
  end
  return true
end

--- The device22 status query over 3.4/3.5 (as tinytuya sends it on 3.4):
--- CONTROL_NEW listing the data points as null.
local function query_device22_session(version, ip, local_key, device_id, timeout_sec)
  local codec = SESSION_PROTOCOLS[version].codec
  local dps = {}
  for _, dp in ipairs(TuyaClient.device22_dps) do
    dps[dp] = json_null
  end
  local plaintext = version .. string.rep("\0", 12) .. json.encode({
    gwId = device_id, devId = device_id, uid = device_id, t = tostring(os.time()), dps = dps,
  })
  local reply, err, handshake_ok = send_session(version, ip, local_key, codec.COMMAND.CONTROL_NEW,
    plaintext, timeout_sec, true)
  if not reply then
    return nil, err, handshake_ok
  end
  local found = session_dps(reply)
  if found then
    return found, nil, true
  end
  return nil, "device rejected the request (wrong Device ID?): " .. tostring(reply):sub(1, 60), true
end

local function query_status_session(version, ip, local_key, device_id, timeout_sec)
  local id = ip .. "|" .. device_id
  if device22_for[id] then
    return query_device22_session(version, ip, local_key, device_id, timeout_sec)
  end
  local codec = SESSION_PROTOCOLS[version].codec
  local reply, err, handshake_ok = send_session(version, ip, local_key, codec.COMMAND.DP_QUERY_NEW,
    codec.query_plaintext(), timeout_sec)
  if not reply then
    return nil, err, handshake_ok
  end
  local dps = session_dps(reply)
  if dps then
    return dps, nil, true
  end
  if type(reply) == "string" and reply:lower():find("unvalid", 1, true) then
    -- A device22 module, as in query_status33: remembered once it answers.
    log.info("Tuya strip at " .. ip .. " refused the " .. version .. " status query (" .. reply:sub(1, 40)
      .. "); trying the device22 query")
    local dps22, err22 = query_device22_session(version, ip, local_key, device_id, timeout_sec)
    if dps22 then
      device22_for[id] = true
      log.info("Tuya strip at " .. ip .. " answers the device22 query; using it from now on")
      return dps22, nil, true
    end
    log.debug("device22 query at " .. ip .. " failed too: " .. tostring(err22))
    return nil, err22, true
  end
  return nil, version .. " status reply had no dps field"
    .. (type(reply) == "string" and " (" .. reply:sub(1, 40) .. ")" or ""), true
end

--- Queries current status of all DPs. Returns a table of {[dp_id_string] = value}.
--- Picks the protocol per strip (see protocol_for above).
function TuyaClient.query_status(ip, local_key, device_id, timeout_sec)
  local id = ip .. "|" .. device_id
  if SESSION_PROTOCOLS[protocol_for[id]] then
    return query_status_session(protocol_for[id], ip, local_key, device_id, timeout_sec)
  end
  if protocol_for[id] == "3.1" then
    return query_status31(ip, local_key, device_id, timeout_sec)
  end

  local dps, err, plain = query_status33(ip, local_key, device_id, timeout_sec)
  if dps then
    -- A plain-JSON reply is a protocol 3.1 module (commands must be 3.1).
    protocol_for[id] = plain and "3.1" or "3.3"
    if plain then
      log.info("Tuya strip at " .. ip .. " speaks Tuya protocol 3.1; using it from now on")
    end
    return dps
  end

  -- An older module (3.1) answers status queries in plain JSON, which a 3.3
  -- query can't read. Only tried while the protocol is unknown and the fan
  -- did answer (not on a connect failure or a timeout).
  if protocol_for[id] == nil and not tostring(err):find("timeout")
      and not tostring(err):find("connect failed", 1, true) then
    local dps31 = query_status31(ip, local_key, device_id, timeout_sec)
    if dps31 then
      protocol_for[id] = "3.1"
      log.info("Tuya strip at " .. ip .. " speaks Tuya protocol 3.1; using it from now on")
      return dps31
    end
  end

  -- A 3.5 fan ignores 3.3 frames, so the read times out. Resets and refused
  -- connections are the known 3.3 "first connection after idle" problem,
  -- not a protocol mismatch, so they never trigger a 3.5 attempt.
  if protocol_for[id] == nil and tostring(err):find("timeout")
      and not tostring(err):find("connect failed", 1, true) then
    local dps35, err35, handshake_ok = query_status_session("3.5", ip, local_key, device_id, timeout_sec)
    if handshake_ok then
      protocol_for[id] = "3.5"
      log.info("Tuya strip at " .. ip .. " speaks Tuya protocol 3.5; using it from now on")
    end
    if dps35 then
      return dps35
    end
    log.debug("3.5 attempt at " .. ip .. " failed too: " .. tostring(err35))
    -- The fan answered the 3.5 handshake but its reply couldn't be
    -- decrypted (a wrong key fails the GCM tag check before the HMAC is
    -- compared) or its HMAC didn't verify: a 3.5 fan with the wrong local
    -- key, not a network problem. Only a real 3.5 frame can fail this way.
    if not handshake_ok and (tostring(err35):find("3.5 decrypt failed", 1, true)
        or tostring(err35):find("HMAC", 1, true)) then
      return nil, err35
    end
  end

  -- A 3.4 module ignores a 3.3 query or closes the connection on it. Tried
  -- last; its handshake proves the protocol, as with 3.5.
  if protocol_for[id] == nil and (tostring(err):find("timeout") or tostring(err):find("closed")
      or tostring(err):find("reset")) and not tostring(err):find("connect failed", 1, true) then
    local dps34, err34, handshake_ok = query_status_session("3.4", ip, local_key, device_id, timeout_sec)
    if handshake_ok then
      protocol_for[id] = "3.4"
      log.info("Tuya strip at " .. ip .. " speaks Tuya protocol 3.4; using it from now on")
    end
    if dps34 then
      return dps34
    end
    log.debug("3.4 attempt at " .. ip .. " failed too: " .. tostring(err34))
    if handshake_ok or tostring(err34):find("HMAC", 1, true) then
      return nil, err34
    end
  end

  -- Some 3.1 modules ignore a query they can't read instead of answering it.
  -- Tried last; only a real status in plain JSON proves 3.1, any other reply
  -- is just logged.
  if protocol_for[id] == nil and tostring(err):find("timeout")
      and not tostring(err):find("connect failed", 1, true) then
    local dps31, err31 = query_status31(ip, local_key, device_id, timeout_sec)
    if dps31 then
      protocol_for[id] = "3.1"
      log.info("Tuya strip at " .. ip .. " speaks Tuya protocol 3.1; using it from now on")
      return dps31
    end
    log.info("Tuya strip at " .. ip .. ": no answer to any protocol (3.1: " .. tostring(err31) .. ")")
  end
  return nil, err
end

--- Sets one or more DPs. `dps` is a table like {["1"] = true, ["3"] = 4}.
function TuyaClient.set_dps(ip, local_key, device_id, dps, timeout_sec)
  local id = ip .. "|" .. device_id
  if protocol_for[id] == nil then
    -- Protocol not learned yet (a command arrived before the first poll
    -- after a restart): a status query learns it, so a 3.5 fan isn't sent
    -- 3.3 writes it will never answer. If that query timed out (the fan
    -- may speak 3.5 or be unreachable), the write would time out too:
    -- return the error. A reset or refusal still gets the 3.3 write, the
    -- known first-connection-after-idle problem of 3.3 fans.
    local _, learn_err = TuyaClient.query_status(ip, local_key, device_id, timeout_sec)
    -- Still unknown: no guessed write (a 3.3 command to a 3.1 strip, or the
    -- reverse, is never applied); the caller retries.
    if protocol_for[id] == nil then
      return nil, learn_err or "protocol not learned yet"
    end
  end
  if protocol_for[id] == "3.1" then
    return set_dps31(ip, local_key, device_id, dps, timeout_sec)
  end
  local session = SESSION_PROTOCOLS[protocol_for[id]]
  if session then
    local reply, err = send_session(protocol_for[id], ip, local_key, session.codec.COMMAND.CONTROL_NEW,
      session.codec.control_plaintext(dps), timeout_sec)
    if not reply then
      return nil, err
    end
    return true
  end
  return set_dps33(ip, local_key, device_id, dps, timeout_sec)
end

local UPDATE_TIMEOUT_SECONDS = 0.5
local UPDATE_MAX_FAILURES = 3
local update_failures = {}

--- Asks the module to measure the given data points (numbers) again; the
--- next status query returns the new values. Best effort: an answer is
--- optional, nothing is returned, and a module that keeps closing the
--- connection on it isn't asked again until forget() or a restart. Not on
--- 3.1, which doesn't have this command.
function TuyaClient.request_update(ip, local_key, device_id, dp_ids)
  local id = ip .. "|" .. device_id
  local version = protocol_for[id]
  if not version or version == "3.1" or (update_failures[id] or 0) >= UPDATE_MAX_FAILURES then
    return
  end
  local sock = socket.tcp()
  if not sock then
    return
  end
  sock:settimeout(2)
  if not sock:connect(ip, TUYA_PORT) then
    sock:close() -- a network problem: the polls deal with it
    return
  end
  local ok, answer_err = pcall(function()
    local session, read_one = SESSION_PROTOCOLS[version], read_frame
    if session then
      read_one = session.read_frame
      local key, err = session.codec.negotiate(function(b) return sock:send(b) end,
        function() return read_one(sock) end, local_key, next_sequence)
      if not key then
        return err
      end
      sock:send(session.codec.encode(Tuya.COMMAND.UPDATEDPS, next_sequence(), json.encode({ dpId = dp_ids }), key))
    else
      sock:send(Tuya.encode(Tuya.COMMAND.UPDATEDPS, { dpId = dp_ids }, local_key, next_sequence()))
    end
    sock:settimeout(UPDATE_TIMEOUT_SECONDS)
    local _, err = read_one(sock)
    return err
  end)
  sock:close()
  if not ok or (answer_err and not tostring(answer_err):find("timeout")) then
    update_failures[id] = (update_failures[id] or 0) + 1
    log.debug("Tuya strip at " .. ip .. ": asking for new readings failed: " .. tostring(answer_err))
  else
    update_failures[id] = 0
  end
end

--- Forgets what was learned about a fan (protocol, query variant), e.g.
--- after its settings are saved, so a module updated to another protocol
--- is detected again without a driver restart.
function TuyaClient.forget(ip, device_id)
  if ip and device_id then
    protocol_for[ip .. "|" .. device_id] = nil
    device22_for[ip .. "|" .. device_id] = nil
    update_failures[ip .. "|" .. device_id] = nil
  end
end

--- The protocol learned for a device ("3.1", "3.3", "3.4", "3.5") or nil.
function TuyaClient.protocol(ip, device_id)
  return ip and device_id and protocol_for[ip .. "|" .. device_id] or nil
end

--- Test hook.
TuyaClient._protocol_for = protocol_for

return TuyaClient

--- Minimal Modbus TCP client: Read Holding Registers (function code 0x03) only.
--- Enough to read the SunSpec inverter model block from a SolarEdge inverter.
--- NOT tested against a live device — verify register values against a known
--- reading (e.g. current AC power shown on the inverter display) before trusting it.

local socket = require "cosock.socket"
local log = require "log"

local Modbus = {}
Modbus.__index = Modbus

-- Replies to an earlier request that timed out can still be on the socket.
local MAX_STALE_REPLIES = 3

local function u16(hi, lo)
  return (hi << 8) | lo
end

local function build_request(transaction_id, unit_id, start_addr, quantity)
  if start_addr < 0 or quantity < 1 or start_addr + quantity - 1 > 0xFFFF then
    return nil
  end
  local pdu = string.pack(">BHH", 0x03, start_addr, quantity)
  local length = #pdu + 1 -- + unit id byte
  local mbap = string.pack(">HHHB", transaction_id, 0x0000, length, unit_id)
  return mbap .. pdu
end

--- Opens a TCP connection to the inverter. Returns a Modbus client object or nil+error.
function Modbus.connect(ip, port, timeout_sec)
  local sock, err = socket.tcp()
  if not sock then
    return nil, "socket create failed: " .. tostring(err)
  end
  sock:settimeout(timeout_sec or 5)
  local ok, connect_err = sock:connect(ip, port)
  if not ok then
    sock:close()
    return nil, "connect failed: " .. tostring(connect_err)
  end
  local self = setmetatable({ sock = sock, tid = 0 }, Modbus)
  return self
end

--- Reads `quantity` holding registers starting at `start_addr` (SunSpec addresses
--- are 1-based in documentation but 0-based on the wire — callers should pass the
--- wire address, i.e. documented_address - 40001 style offsets already applied).
--- Returns a table of raw 16-bit register values (unsigned), or nil+error.
function Modbus:read_holding_registers(start_addr, quantity)
  -- After a reply was only partly read, the rest of it is still on the
  -- socket and would be parsed as the next reply's header: the session's
  -- remaining reads fail at once instead (the next poll reconnects).
  if self.broken then
    return nil, "connection unusable after an incomplete reply (" .. self.broken .. ")"
  end
  self.tid = (self.tid + 1) % 0xFFFF
  local request = build_request(self.tid, self.unit_id or 1, start_addr, quantity)
  if not request then
    return nil, string.format("register range %s+%s is outside 0..65535", tostring(start_addr), tostring(quantity))
  end

  local sent, send_err = self.sock:send(request)
  if not sent then
    return nil, "send failed: " .. tostring(send_err)
  end

  local pdu
  for _ = 0, MAX_STALE_REPLIES do
    local header, header_err, partial = self.sock:receive(7)
    if not header then
      if partial and #partial > 0 then
        self.broken = "header cut off"
      end
      return nil, "header receive failed: " .. tostring(header_err)
    end
    local resp_tid, proto_id, length = string.unpack(">HHHB", header)
    if proto_id ~= 0x0000 then
      self.broken = "bad protocol id"
      return nil, "unexpected protocol id: " .. tostring(proto_id)
    end
    -- At least unit id, function code and one more byte; a smaller length
    -- would read nothing (or ask receive for a negative count).
    if length < 3 then
      self.broken = "bad length"
      return nil, "Modbus reply header too short (length " .. tostring(length) .. ")"
    end

    local body, pdu_err = self.sock:receive(length - 1)
    if not body then
      self.broken = "reply body cut off"
      return nil, "pdu receive failed: " .. tostring(pdu_err)
    end
    if resp_tid == self.tid then
      pdu = body
      break
    end
    log.warn(string.format("Modbus: dropping late reply to request %d (waiting for %d)", resp_tid, self.tid))
  end
  if not pdu then
    return nil, "no Modbus reply matched request " .. tostring(self.tid)
  end

  local func_code = string.byte(pdu, 1)
  if func_code == 0x83 then
    local exception_code = string.byte(pdu, 2)
    return nil, "modbus exception code " .. tostring(exception_code)
  elseif func_code ~= 0x03 then
    return nil, "unexpected function code " .. tostring(func_code)
  end

  local byte_count = string.byte(pdu, 2)
  -- byte_count is a value the response itself claims, not something
  -- already verified against what was actually received -- on a
  -- malformed/truncated response (or a byte_count/length mismatch from a
  -- misbehaving gateway) the loop below would index past the end of pdu,
  -- and string.byte returns nil for an out-of-range index, which then
  -- throws inside u16's bitwise shift ("attempt to perform bitwise
  -- operation on a nil value") -- an unhelpful crash instead of a clean
  -- error. Validate both the parity (registers are always 2 bytes) and
  -- the actual length before trusting it.
  if byte_count % 2 ~= 0 then
    return nil, "odd byte_count " .. tostring(byte_count) .. " in Modbus response (registers are 2 bytes each)"
  end
  if #pdu ~= 2 + byte_count then
    return nil, "Modbus response byte_count (" .. tostring(byte_count) ..
      ") doesn't match actual received PDU length (" .. tostring(#pdu - 2) .. " data bytes)"
  end
  if byte_count ~= quantity * 2 then
    return nil, "Modbus response has " .. tostring(byte_count / 2) ..
      " registers, requested " .. tostring(quantity)
  end
  local registers = {}
  for i = 1, byte_count / 2 do
    local offset = 3 + (i - 1) * 2
    local hi = string.byte(pdu, offset)
    local lo = string.byte(pdu, offset + 1)
    registers[i] = u16(hi, lo)
  end
  return registers
end

function Modbus:set_unit_id(unit_id)
  self.unit_id = unit_id
end

function Modbus:close()
  if self.sock then
    self.sock:close()
  end
end

--- Converts two consecutive 16-bit registers (big-endian, hi word first) into
--- an unsigned 32-bit integer. Used for the accumulated lifetime energy value.
function Modbus.registers_to_u32(hi_reg, lo_reg)
  return (hi_reg << 16) | lo_reg
end

--- Converts a raw unsigned 16-bit register into a signed 16-bit integer.
--- Several SunSpec fields (power, temperature, scale factors) are signed.
function Modbus.to_int16(raw)
  if raw >= 0x8000 then
    return raw - 0x10000
  end
  return raw
end

--- Applies a SunSpec scale factor register (a signed int16, typically -5..0)
--- to a raw value: real_value = raw_value * 10^SF. nil when the scale factor
--- is "not implemented" (0x8000) or garbled (outside -10..10), or the result
--- isn't a finite number: those would show as a real 0, inf or NaN.
function Modbus.apply_scale_factor(raw_value, sf_raw)
  if raw_value == nil or sf_raw == nil then
    return nil
  end
  local sf = Modbus.to_int16(sf_raw)
  if sf < -10 or sf > 10 then
    return nil
  end
  local v = raw_value * (10 ^ sf)
  if v ~= v or v == math.huge or v == -math.huge then
    return nil
  end
  return v
end

return Modbus

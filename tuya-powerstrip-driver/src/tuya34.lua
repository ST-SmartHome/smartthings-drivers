--- Tuya local LAN protocol 3.4. Same interface as tuya35.lua; kept separate
--- from tuya_protocol.lua so the proven 3.1/3.3 path stays untouched.
--- Follows tinytuya's implementation.
---
--- Frame (all big-endian), as 3.3 but with an HMAC instead of the CRC:
---   4  prefix   0x000055AA
---   4  sequence
---   4  command
---   4  length   = payload + 32 (HMAC) + 4 (suffix)
---   N  payload  AES-128-ECB, PKCS7 (replies: a clear 4-byte retcode first)
---   32 HMAC-SHA256(key, header + payload)
---   4  suffix   0x0000AA55
---
--- Session (one per TCP connection, before any command): the messages are
--- those of 3.5 (see tuya35.lua), under the local key;
---   session key = AES-ECB(local_key, local nonce XOR remote nonce)
--- Then: status query 0x10 with "{}"; writes 0x0d with
--- {"protocol":5,"t":..,"data":{"dps":{..}}} behind "3.4" + 12 zero bytes,
--- all encrypted.

local Tuya = require("tuya_protocol")
local Tuya35 = require("tuya35")
local json = require("dkjson")

local Tuya34 = {}

local PREFIX = 0x000055AA
local SUFFIX = 0x0000AA55
local HEADER_LEN = 16
local HMAC_LEN = 32
local VERSION_HEADER = "3.4" .. string.rep("\0", 12)

Tuya34.COMMAND = Tuya35.COMMAND
local hmac_sha256 = Tuya35.hmac_sha256

--- Builds one frame. `plaintext` is raw bytes.
function Tuya34.encode(command, sequence, plaintext, key)
  local payload = Tuya.aes_ecb_encrypt(key, plaintext)
  local message = string.pack(">I4I4I4I4", PREFIX, sequence, command, #payload + HMAC_LEN + 4) .. payload
  return message .. hmac_sha256(key, message) .. string.pack(">I4", SUFFIX)
end

--- Checks and decrypts one complete frame. Returns command, plaintext or
--- nil, error.
function Tuya34.decode(frame, key)
  if #frame < HEADER_LEN + HMAC_LEN + 4 then
    return nil, "3.4 frame too short (" .. #frame .. " bytes)"
  end
  local prefix, _, command, length = string.unpack(">I4I4I4I4", frame)
  if prefix ~= PREFIX or #frame < HEADER_LEN + length or length < HMAC_LEN + 4 then
    return nil, "malformed 3.4 frame"
  end
  local payload_end = HEADER_LEN + length - HMAC_LEN - 4
  if frame:sub(payload_end + 1, payload_end + HMAC_LEN) ~= hmac_sha256(key, frame:sub(1, payload_end)) then
    return nil, "3.4 frame check failed", command
  end
  local payload = frame:sub(HEADER_LEN + 1, payload_end)
  if #payload % 16 == 4 then
    payload = payload:sub(5) -- retcode
  end
  if #payload == 0 then
    return command, ""
  end
  if #payload % 16 ~= 0 then
    return nil, "malformed 3.4 frame (" .. #payload .. " bytes of ciphertext)"
  end
  local ok, plaintext = pcall(Tuya.aes_ecb_decrypt, key, payload)
  if not ok then
    return nil, "3.4 frame unreadable: " .. tostring(plaintext)
  end
  return command, plaintext
end

--- Parses a reply's JSON (behind an optional "3.4" header). Returns a
--- table, or the raw string if it isn't JSON.
function Tuya34.parse_payload(plaintext)
  local p = plaintext
  if p:sub(1, 3) == "3.4" and #p >= 15 then
    p = p:sub(16)
  end
  if p == "" then
    return {}
  end
  local ok, parsed = pcall(json.decode, p)
  if ok and type(parsed) == "table" then
    return parsed
  end
  return p
end

--- Runs the session-key handshake, as Tuya35.negotiate. Returns the session
--- key, or nil, error, handshake_ok.
function Tuya34.negotiate(send, read_frame, local_key, next_sequence)
  local local_nonce = Tuya35.random_bytes(16)
  local ok, err = send(Tuya34.encode(Tuya34.COMMAND.SESS_KEY_NEG_START, next_sequence(), local_nonce, local_key))
  if not ok then
    return nil, "3.4 handshake send failed: " .. tostring(err)
  end
  local frame, read_err = read_frame()
  if not frame then
    return nil, "3.4 handshake receive failed: " .. tostring(read_err)
  end
  local command, plaintext, checked_command = Tuya34.decode(frame, local_key)
  if not command then
    -- Only a 3.4 module answers with a handshake response, so one that
    -- fails its check was signed with another key.
    if checked_command == Tuya34.COMMAND.SESS_KEY_NEG_RESP then
      return nil, "3.4 handshake: HMAC didn't verify (wrong local key?)"
    end
    return nil, "3.4 handshake: " .. plaintext
  end
  if command ~= Tuya34.COMMAND.SESS_KEY_NEG_RESP then
    return nil, string.format("3.4 handshake: unexpected command 0x%02x", command)
  end
  if #plaintext < 48 then
    return nil, "3.4 handshake: short response (" .. #plaintext .. " bytes)"
  end
  local remote_nonce = plaintext:sub(1, 16)
  if plaintext:sub(17, 48) ~= hmac_sha256(local_key, local_nonce) then
    return nil, "3.4 handshake: HMAC didn't verify (wrong local key?)"
  end
  ok, err = send(Tuya34.encode(Tuya34.COMMAND.SESS_KEY_NEG_FINISH, next_sequence(),
    hmac_sha256(local_key, remote_nonce), local_key))
  if not ok then
    return nil, "3.4 handshake finish failed: " .. tostring(err), true
  end
  -- One block: the padding block that follows is dropped.
  return Tuya.aes_ecb_encrypt(local_key, Tuya35.xor16(local_nonce, remote_nonce)):sub(1, 16), nil, true
end

--- Plaintext for a status query.
function Tuya34.query_plaintext()
  return "{}"
end

--- Plaintext for a DP write.
function Tuya34.control_plaintext(dps)
  return VERSION_HEADER .. json.encode({protocol = 5, t = os.time(), data = {dps = dps}})
end

return Tuya34

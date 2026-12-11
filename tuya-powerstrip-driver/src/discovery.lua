--- Discovery for Tuya power strips. Tuya's own LAN broadcast can't be
--- received by an Edge driver (UDP sockets can only bind port 0), so the
--- strip's IP, Local Key and Device ID are entered in the device's
--- settings. A scan creates ONE strip device the first time (later scans
--- add nothing); the "Add another device" button creates each further one.

local log = require "log"

local PROFILE = "tuya-powerstrip.v3"
local DNI_PREFIX = "tuyastrip-"
local FIRST_DNI = "tuyastrip-1"

local Discovery = {}

function Discovery.is_strip_dni(dni)
  return dni ~= nil and dni:sub(1, #DNI_PREFIX) == DNI_PREFIX and not dni:find("-dp%d+$")
end

function Discovery.create_device(driver, dni)
  log.info("Creating Tuya power strip device (" .. dni .. "); set its IP, Local Key and Device ID in Settings")
  local ok, err = driver:try_create_device({
    type = "LAN",
    device_network_id = dni,
    label = "Tuya Power Strip",
    profile = PROFILE,
    manufacturer = "Tuya",
    model = "WiFi Power Strip",
    vendor_provided_label = "Tuya Power Strip",
  })
  if not ok and not tostring(err):find("DNI already exists") then
    log.error("Failed to create Tuya power strip device: " .. tostring(err))
  end
end

function Discovery.create_another(driver)
  Discovery.create_device(driver, DNI_PREFIX .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999)))
end

function Discovery.discovery_handler(driver, opts, cons)
  for _, device in ipairs(driver:get_devices()) do
    if Discovery.is_strip_dni(device.device_network_id) then
      log.info("A Tuya power strip device already exists; use its 'Add another device' button for more")
      return
    end
  end
  Discovery.create_device(driver, FIRST_DNI)
end

return Discovery

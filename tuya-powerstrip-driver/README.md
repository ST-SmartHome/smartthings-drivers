# tuya-wifi-outlets-lan

SmartThings Edge driver for Tuya **Wi-Fi** outlets (Smart Life / Tuya Smart): smart plugs, in-wall outlets, power strips (power boards) and other on/off devices such as breakers, with optional power monitoring. Controlled over Tuya's local LAN protocol (TCP 6668); no cloud.

Called `tuya-wifi-powerstrip-lan` until December 2026. It's the same driver, so existing devices, settings and routines carry over.

Used so far with a 4-outlet + USB strip, a 4-outlet extender, and single and double plugs with and without power monitoring. Breakers with their switch on data point 1 should work, but none has been tested yet.

Not for dimmers, lights, fans or thermostats, or for Zigbee Tuya devices (e.g. `TS011F`): Zigbee ones pair to the hub directly and use Zigbee drivers.

## Features

- One SmartThings device per plug or strip, with an **All** switch plus a switch for each outlet and the USB ports on its own screen. The screen shows only the outlets you've set (1 to 8), and USB if it has a data point. Outlets or USB the strip doesn't have are hidden automatically after about 5 minutes.
- **Separate Outlet Devices** (on by default): each outlet and the USB ports also get their own SmartThings device, so Alexa, Google and routines can switch them one by one. A device you delete stays deleted; turning the setting off and on brings them all back.
- Multiple devices, via an "Add another device" button.
- Commands are retried and verified by reading the state back; the latest command for an outlet wins.
- Shows **offline** if the local key or device ID is wrong, or after 3 failed polls in a row.
- **Power Monitoring** (off by default): power, voltage and current for the whole device, if it measures them.
- Tuya protocol 3.1, 3.3, 3.4 and 3.5, detected per strip and re-detected automatically if a firmware update changes it.

## Setup

1. Get the device's local key, device ID and LAN IP. [tinytuya](https://github.com/jasonacox/tinytuya) does this: `pip install tinytuya`, then `python -m tinytuya wizard`.
   - Use the device's LAN IP from your router, not the `ip` field from Tuya's cloud API (that's your WAN address). A DHCP reservation keeps it from changing.
   - Error 28841002 means your Tuya IoT Core trial has expired. Extend it at iot.tuya.com (Cloud → Cloud Services → IoT Core).
2. First device: **Add Device → Scan Nearby**, then open the new device's settings and enter the IP, local key and device ID. Paste the key rather than typing it: phone keyboards can swap in curly quotes or dashes.
3. Set **Number of Outlets** (default 4) and **USB Data Point** (default 5; 0 hides USB, for a device that has none). The outlet and USB devices are created after the first good poll.
4. More devices: press **Add another device** on any of them, then fill in the new device's settings.
5. For a plug or strip that measures power, turn on **Power Monitoring**. The readings appear within a minute or so.
6. Optionally, turn on **Hide 'Add Another Device' Button** once all devices are added.

Settings take effect immediately. Re-pairing a device in Smart Life gives it a new local key, so run the wizard again after that.

## Data points

The common layout, configurable in the settings:

| DP | Values | Shown as |
|---|---|---|
| 1–4 | bool | Outlet 1–4 |
| 5 | bool | USB |

Strips with a different number of outlets work by changing **Number of Outlets**; a USB group on another data point by changing **USB Data Point**. A USB data point that is also one of the outlets is shown as that outlet. Timers and other data points are ignored.

Power readings, found automatically when **Power Monitoring** is on:

| Current | Power | Voltage | Seen on |
|---|---|---|---|
| 18 | 19 | 20 | BN-LINK single plug |
| 4 | 5 | 6 | Energizer single plug |
| 7 | 8 | 9 | NX-SP201 double plug |

## Behaviour notes

- With protocol 3.1 the strip answers status requests unencrypted, so a wrong local key isn't noticed until commands are refused. The driver then marks the strip offline with a hint to check the key.
- The strip's own timers and schedules aren't exposed; use SmartThings routines instead.
- The driver asks the module to measure again after each poll, as many only do so when asked. The readings are for the whole device, not each outlet. Nothing is added if no readings are found.
- After a layout change the SmartThings app can keep showing the old rows. Pull down to refresh on the device's page, or close and reopen the app.

## Limitations

- Protocol 3.4, and the alternative status query some modules need on 3.4 and 3.5, have only been tested against a simulated device so far.
- No energy total (kWh), only live power, voltage and current.
- A strip accepts one local connection at a time. Other local clients (e.g. Home Assistant) can collide with the driver.

## Source

- `src/tuya_protocol.lua`: framing and AES encryption (protocols 3.1 and 3.3).
- `src/tuya34.lua`: protocol 3.4 session handshake and framing.
- `src/tuya35.lua`, `src/gcm.lua`: protocol 3.5 session handshake and AES-GCM.
- `src/tuya_client.lua`: one TCP connection per request; learns the protocol per strip.
- `src/init.lua`: device handlers, polling, connection health, outlet/USB devices.
- `src/discovery.lua`: creates the first device; later strips come from the button.
- `src/lockbox`: bundled pure-Lua crypto (the platform has none): [lua-lockbox](https://github.com/somesocks/lua-lockbox), MIT, © 2015 James L. Its licence is in `src/lockbox/LICENSE`.

Shares its Tuya transport with [skyfan-driver](../skyfan-driver/) and [hunterpacific-driver](../hunterpacific-driver/).

## Support

If you're finding the driver useful, please make a donation through [GitHub Sponsors](https://github.com/sponsors/benmanfield) as a sign of your appreciation.

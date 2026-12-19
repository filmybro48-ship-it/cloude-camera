# CloudeCam wire protocol (v1)

All integers are little-endian. One TCP stream, phone = server (port 5586), PC = client.

```
+------+-------+----------+-----------+------------------+
| type | flags | reserved | length    | payload (length) |
| u8   | u8    | u16      | u32       |                  |
+------+-------+----------+-----------+------------------+
```

| type | name    | direction     | payload |
|------|---------|---------------|---------|
| 1    | HELLO   | phone -> PC   | JSON: `{"v":1,"name":"...","width":1920,"height":1080,"fps":30,"codec":"h264"}` |
| 2    | VIDEO   | phone -> PC   | `u64 pts_us` + one H.264 access unit in Annex-B. flags bit0 = keyframe (SPS/PPS are prepended on every keyframe) |
| 3    | CONTROL | PC -> phone   | JSON: `{"cmd":"keyframe"}`, or `{"cmd":"codec","value":"h264"}` when the PC has no HEVC decoder |

`codec` in HELLO is `"hevc"` or `"h264"`; both are Annex-B with VPS/SPS/PPS (HEVC) or SPS/PPS (H.264) before each keyframe.

HELLO is sent right after a PC connects and again whenever resolution/fps changes.
The decoder on the PC must be re-initialised on every HELLO.

## Transports

* **USB**: the PC talks to Apple's usbmuxd (`127.0.0.1:27015`, installed with Apple Devices / iTunes),
  sends `Connect` for the device ID and port 5586, then the socket becomes a raw tunnel to the phone's server.
* **Wi-Fi**: the phone advertises Bonjour `_cloudecam._tcp`; the PC connects to `<phone-ip>:5586`.

## PC internal: decoder -> virtual camera

The Windows app decodes to NV12, letterboxes to 1920x1080 and pushes frames to the virtual
camera media source (which runs inside the Windows Frame Server, a different process/session) over
loopback TCP `127.0.0.1:5587`:

```
u32 magic 'LLK1' | u32 width | u32 height | u32 reserved | u64 pts | NV12 (width*height*3/2)
```


## Remote control (v1.1)

- Type 4 `STATE` (phone -> PC): JSON snapshot of every control (lens, modes, fps, cinematic, aperture + range, zoom, exposure, focus, white balance, effects, status text). Sent on connect and ~150 ms after any change.
- CONTROL (PC -> phone) additions: `{"cmd":"set","key":"zoom","value":2.0}`, `{"cmd":"focus","x":0.5,"y":0.5}`, `{"cmd":"state"}`.

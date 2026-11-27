# Logitech K380 for Mac (`046D:B362`) Linux Bluetooth Disconnect Fix

Fixes rhythmic ~6-second Bluetooth disconnections (`Reason: Remote User Terminated Connection (0x13)`) and infinite stuck-key loops on the **Logitech K380 for Mac** under Linux (tested on Pop!_OS / COSMIC / Linux 7.0 / BlueZ 5.72 / MediaTek MT7921).

## Symptoms

- Keyboard connects normally, types for ~5–6 seconds, then hangs with infinitely repeating keys (`ffffffffffff...`) before disconnecting and reconnecting in a loop.
- `dmesg` logs:
  ```text
  hid-generic 0005:046D:B362.xxxx: Event data for report 3 was too short (7 vs 1)
  ```
- `btmon` shows the host sending `41 03` (`HIDP: Get report` on Report ID 3) immediately before the keyboard drops the connection with `Reason: Remote User Terminated Connection (0x13)`.

### Verify You Have This Exact Bug

Before applying the fix, you can confirm you are hitting this exact firmware/HID quirk in a few seconds:

1. Check kernel logs right after a disconnect:
   ```bash
   sudo dmesg | grep -iE "046D:B362|report 3"
   ```
2. Or watch live Bluetooth traffic with `sudo btmon` while waking the keyboard — right before the disconnect you will see:
   ```text
   < ACL Data TX: Handle 256 flags 0x00 dlen 6
         Channel: 64 len 2 [PSM 17 mode Basic (0x00)] {chan 0}
         HIDP: Get report: Feature report (0x41)
           41 03                                            A.
   > HCI Event: Disconnect Complete (0x05) plen 4
           Status: Success (0x00)
           Handle: 256
           Reason: Remote User Terminated Connection (0x13)
   ```

## Root Cause

The K380 for Mac HID report descriptor declares `Usage: Battery Strength` (`05 06 09 20`) inside Report ID 3 (`85 03 05 01 09 06 A1 02 05 06 09 20`).

1. When the keyboard connects, the Linux HID subsystem parses `09 20` and creates `/sys/class/power_supply/hid-<mac>-battery`.
2. `udev-worker`, `kworker`, and `upowerd` immediately probe that power supply node (confirmed via `kprobes` on `uhid_hid_raw_request`).
3. Probing emits `HIDP GET_REPORT` (`41 03`) over L2CAP control channel `PSM 17`.
4. The K380 firmware rejects this request and terminates the link (`0x13`), causing an endless disconnect/reconnect cycle.

> [!WARNING]
> **Solaar Conflict:** If `solaar` is running in the background, it opens `/dev/hidraw*` and sends Logitech HID++ pings (`a2 11 ff 00 1d...`) on `PSM 19`, triggering the exact same `0x13` disconnect. The script automatically checks for active/installed Solaar instances and warns you, without modifying installed packages.

## How the Fix Works

1. Checks whether `solaar` is running, installed, or configured to autostart and warns if detected.
2. Enables `UserspaceHID=true` and `IdleTimeout=0` in `/etc/bluetooth/input.conf` so BlueZ handles the keyboard via `uhid` using its cached SDP descriptor.
3. Patches **1 byte** in the BlueZ SDP cache for the keyboard:
   - `8503 0501 0906 A102 0506 0920` → `8503 0501 0906 A102 0506 0900`
   - Changes `Usage (Battery Strength)` (`0x20`) to `Usage (Undefined)` (`0x00`).
4. The kernel no longer registers the faulty `hid-*-battery` power supply node, so no process ever sends `41 03`. All keyboard and media keys remain unaffected.

*(Note: Because this is a pure 1-byte HID report descriptor quirk, it is also a clean candidate for an upstream `udev-hid-bpf` rule in the future.)*

## Usage

1. Pair your Logitech K380 for Mac normally first.
2. Run the fix script:
   ```bash
   sudo ./fix-k380-mac-bt.sh
   ```
   Or include `--fast-connect` to also enable `FastConnectable=true` in `/etc/bluetooth/main.conf`:
   ```bash
   sudo ./fix-k380-mac-bt.sh --fast-connect
   ```
3. Press any key on the K380 to reconnect and verify:
   ```bash
   ls -la /sys/class/power_supply/
   ```
   The `hid-*-battery` entry should no longer appear.

## Optional: Instant Wake-Up, MediaTek MT7921 & COSMIC Desktop

These tweaks are **not required** to stop the `41 03` disconnect loop, but significantly improve reconnection speed from standby (1–2s on keypress) and coexistence with BLE mice (e.g., Logitech Pebble) on MediaTek MT7921 adapters.

### 1. Instant Wake-Up (`FastConnectable=true`)

Passing `--fast-connect` sets `FastConnectable=true` under `[General]` in `/etc/bluetooth/main.conf`. This uses a faster Bluetooth page-scan window so the K380 reconnects almost immediately on the first keypress after idle sleep (at a negligible host power cost).

Verify it is active:
```bash
sudo btmgmt info | grep "current settings"
# Expected output includes: fast-connectable
```

### 2. MediaTek MT7921 (`btusb` / `mt7921e`)

On laptops equipped with a **MediaTek MT7921** Wi-Fi/Bluetooth combo card, USB autosuspend on the internal Bluetooth controller and aggressive Wi-Fi/BT coexistence power management can add multi-second wake delays or stutter when mixing Classic Bluetooth (K380) and BLE peripherals.

Disable USB autosuspend for `btusb`:
```bash
echo "options btusb enable_autosuspend=n" | sudo tee /etc/modprobe.d/btusb-no-autosuspend.conf
```

Reboot and verify (`N` means disabled):
```bash
cat /sys/module/btusb/parameters/enable_autosuspend
```

If you also experience Wi-Fi/BT coexistence drops on 2.4 GHz, prefer 5 GHz Wi-Fi when possible or disable PCIe ASPM on `mt7921e` (`options mt7921e disable_aspm=1` in `/etc/modprobe.d/mt7921e.conf`).

### 3. Pop!_OS / COSMIC Desktop

Continuous active Bluetooth discovery severely degrades BR/EDR HID latency and reconnection speed on MediaTek adapters. Keep the Bluetooth Settings panel closed during normal use and verify discovery is off:
```bash
bluetoothctl show | grep -E "Powered|Discovering"
# Expected:
#   Powered: yes
#   Discovering: no
```

If `Discovering: yes` stays stuck on after closing settings, turn it off manually with `bluetoothctl scan off`.

## Rollback

Backups of `/etc/bluetooth/input.conf`, `/etc/bluetooth/main.conf` (if modified), and the SDP cache are stored in `/var/backups/k380-mac-bt-fix/`. To revert everything:
```bash
sudo ./fix-k380-mac-bt.sh --restore
```

## Persistence

- Survives all reboots and BlueZ updates.
- Only needs to be re-run if you completely remove and re-pair the keyboard.

## Other K380 Variants / Contributing

This script targets the **Logitech K380 for Mac (`046D:B362`)**. If you experience the same ~6s disconnect loop on a standard **K380 (`046D:B342`)** or **Pebble Keys 2 K380s** and want to check whether your firmware exposes a similar `Battery Strength` (`05 06 09 20`) report descriptor on a different Report ID, dump your HID descriptor while connected:

```bash
sudo cat /sys/kernel/debug/hid/*046D*/rdesc
# Or raw hex bytes:
sudo xxd -p /sys/bus/hid/devices/*046D*/report_descriptor | tr -d '\n'; echo
```

Feel free to open an Issue or PR with your device's USB/Bluetooth product ID (`046D:xxxx`) and raw `report_descriptor` hex output.

## License

Released under the [MIT License](LICENSE).

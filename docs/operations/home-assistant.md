# Home Assistant on PowerLab

PowerLab installs Home Assistant from the App Store as the official **Home Assistant Container** image. It is the supported way to run Home Assistant next to PowerLab: upstream ended support for the Core and Supervised methods with release 2025.12, and Home Assistant OS needs a machine (or VM) of its own.

## Requirements

- Linux host (Raspberry Pi 4/5, mini-PC or any amd64/arm64 server). Host networking does not work on Docker Desktop, so macOS installs cannot run it.
- Port **8123** free on the host. Home Assistant always listens there; PowerLab does not remap it.
- For Bluetooth: a working adapter and the host's BlueZ/D-Bus (present on Raspberry Pi OS, Debian and Ubuntu).

## Install

1. Open **App Store → Home Assistant → Install**.
2. Open the app from the dashboard (`http://<host>:8123`) and complete Home Assistant's onboarding.

Configuration lives in `/DATA/PowerLabAppData/homeassistant/config`. It is included in [backup and restore](backup-restore.md) like any other app data.

## What the app is allowed to do

| Grant | Why |
| --- | --- |
| `network_mode: host` | Device discovery (mDNS, SSDP, HomeKit, Chromecast, DHCP) needs the host's network. |
| `cap_add: NET_ADMIN, NET_RAW` | Required by the Bluetooth integration to manage the adapter. |
| `/run/dbus` (read-only) | Bluetooth talks to the host's BlueZ over D-Bus. |

The app does **not** run in privileged mode. See [ADR-0051](../decisions/0051-home-assistant-host-network-exception.md).

## Zigbee, Z-Wave and Thread USB sticks

USB radios are not mapped by default because their device path differs per host. App Store apps cannot be edited in place, so you attach the stick through a custom copy of the app. Your configuration is kept, because the copy uses the same data folder.

1. Find the stable path of the stick on the host:

    ```bash
    ls -l /dev/serial/by-id/
    ```

2. Stop the Home Assistant app, so the copy can take port 8123.
3. From the app's menu choose **Fork as Custom App**. Under **Storage & Devices → Devices (Hardware)**, add the stick with the same path on both sides (for example `/dev/serial/by-id/usb-ITead_Sonoff_Zigbee_3.0_USB_Dongle_Plus-if00-port0`) and deploy.
4. Once the copy works, uninstall the original App Store entry **without** deleting app data.
5. In Home Assistant, add the ZHA or Z-Wave integration and point it at the same path.

Use the `by-id` path rather than `/dev/ttyUSB0`: the numbered name can change after a reboot or when another USB device is plugged in.

## Add-ons (Apps) are not available

Home Assistant's Apps store (formerly add-ons) needs the Supervisor, which only Home Assistant OS ships. On PowerLab, run those services as separate apps, for example an MQTT broker, Zigbee2MQTT, ESPHome or Node-RED, and connect them to Home Assistant through their integrations.

## Troubleshooting

- **Devices are not discovered:** check that the container runs with host networking (`docker inspect homeassistant --format '{{.HostConfig.NetworkMode}}'` should print `host`) and that the host firewall allows multicast (UDP 5353 and 1900) on the LAN.
- **"Missing required permissions for Bluetooth management" in the log:** the container was created before the capabilities were added (an install from an older PowerLab version). Reinstall the app without deleting app data so PowerLab recreates the container.
- **Port 8123 already in use:** stop whatever holds the port (often an older Home Assistant container started outside PowerLab) and start the app again.

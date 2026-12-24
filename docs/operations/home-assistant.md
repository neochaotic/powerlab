# Home Assistant on PowerLab

PowerLab installs Home Assistant from the App Store as the official **Home Assistant Container** image. It is the supported way to run Home Assistant next to PowerLab: upstream ended support for the Core and Supervised methods with release 2025.12, and Home Assistant OS needs a machine (or VM) of its own.

## Requirements

- Linux host (Raspberry Pi 4/5, mini-PC or any amd64/arm64 server). Host networking does not work on Docker Desktop, so macOS installs cannot run it.
- Port **8123** free on the host. Home Assistant always listens there; PowerLab does not remap it.
- For Bluetooth: a working adapter and BlueZ running on the host. It is not always installed by default (Ubuntu Server minimal images, for example): `sudo apt install bluez && sudo systemctl enable --now bluetooth`. On Ubuntu, also see [Bluetooth and AppArmor](#bluetooth-and-apparmor).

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
| AppArmor profile `powerlab-homeassistant` | Docker's default profile plus D-Bus access to BlueZ only. Applied when the host has AppArmor; see below. |

The app does **not** run in privileged mode. See [ADR-0051](../decisions/0051-home-assistant-host-network-exception.md).

## Bluetooth and AppArmor

Docker confines every container with its default AppArmor profile, `docker-default`. On hosts where AppArmor also mediates D-Bus, such as Ubuntu 24.04, that profile denies every D-Bus call, so Home Assistant cannot reach BlueZ and Bluetooth stays off.

PowerLab ships its own profile for this app, `powerlab-homeassistant`. It is `docker-default` with one addition: the container may talk to BlueZ (`org.bluez`) on the system bus and receive its signals. Every other system service on D-Bus (systemd, NetworkManager, logind and so on) stays out of reach, and all of `docker-default`'s other restrictions still apply.

How it is applied:

- The installer copies the profile to `/etc/apparmor.d/powerlab-homeassistant` and loads it, but only when AppArmor is enabled on the host. AppArmor loads it again on every boot.
- The app asks for it with `security_opt: [apparmor=powerlab-homeassistant]`. When the profile is not loaded, for example on a host without AppArmor, PowerLab leaves the option out and Docker uses its default profile, so the app still starts.

Check that it is active:

```bash
sudo aa-status | grep powerlab-homeassistant          # profile loaded
docker inspect homeassistant --format '{{.AppArmorProfile}}'   # should print powerlab-homeassistant
```

If the container shows `docker-default`, the profile was not loaded when the container was created. Load it with `sudo apparmor_parser -r -W /etc/apparmor.d/powerlab-homeassistant`, then reinstall the app without deleting app data (or rerun the PowerLab installer). Denials still show up in the kernel log, `sudo journalctl -k | grep -i 'apparmor.*denied'`; a line with `profile="powerlab-homeassistant"` names a D-Bus call the profile does not allow, which is worth reporting.

If you cannot use a local adapter at all, an ESPHome Bluetooth proxy on an ESP32 works over the network and needs no host access.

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
- **"Missing required permissions for Bluetooth management" in the log:** check, in order: BlueZ is running on the host (`systemctl status bluetooth`); the container runs with the `powerlab-homeassistant` AppArmor profile (see [Bluetooth and AppArmor](#bluetooth-and-apparmor)); the container has the capabilities (`docker inspect homeassistant --format '{{.HostConfig.CapAdd}}'` should list `NET_ADMIN` and `NET_RAW`). If they are missing, the container was created by an older PowerLab version: reinstall the app without deleting app data.
- **Port 8123 already in use:** stop whatever holds the port (often an older Home Assistant container started outside PowerLab) and start the app again.

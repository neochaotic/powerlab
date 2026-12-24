# Home Assistant

Home Assistant is an open source home automation platform that runs locally. It connects lights, sensors, thermostats, media players and thousands of other devices, and lets you automate them without a cloud account. This app runs the official Home Assistant Container image.

**First run:** open `http://<host>:8123` and follow the onboarding wizard to create the owner account. Devices on your network (Chromecast, HomeKit, ESPHome, Hue and others) are discovered automatically.

**Requirements:** Linux host. The app uses host networking, which local discovery needs and which Docker Desktop on macOS or Windows does not support. Port 8123 must be free on the host.

**Permissions:** no privileged mode. The container gets `NET_ADMIN` and `NET_RAW` plus a read-only view of the host D-Bus, which the Bluetooth integration needs.

**Bluetooth:** the host must run BlueZ (`sudo apt install bluez`, with the `bluetooth` service enabled).

**USB radios (Zigbee, Z-Wave, Thread):** not mapped by default, because the device path differs on every machine. Use "Fork as Custom App" and add the stick under Devices with its `/dev/serial/by-id/...` path.

**Add-ons:** the Apps (add-ons) store is only available on Home Assistant OS. Install companion services, such as an MQTT broker, as separate PowerLab apps.

**Data:** `/DATA/PowerLabAppData/homeassistant/config` holds the configuration, database and backups.

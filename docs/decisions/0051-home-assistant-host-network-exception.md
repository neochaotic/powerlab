# 0051. Home Assistant: host network exception, no privileged mode

- **Status:** accepted
- **Date:** 2026-12-24
- **Builds on:** [ADR-0039](0039-powerlab-native-curated-catalog.md) (curated catalog security lint), [ADR-0032](0032-mdns-strategy.md) (mDNS strategy)

## Context

Home Assistant ships in the curated catalog as the official `ghcr.io/home-assistant/home-assistant` image (the "Home Assistant Container" install method). Upstream ended support for the Core and Supervised methods with release 2025.12, so Container is the only supported way to run Home Assistant next to PowerLab; Home Assistant OS needs its own machine or a VM.

The entry used `network_mode: host` and `privileged: true`. ADR-0039's compose lint (`scripts/check-catalog-app-safety.sh`) rejects both, and CI runs it in strict mode over `community-catalog/`, the catalog that ships. The entry only escaped the lint because it lived in `store/Apps/`, which is neither scanned nor packaged.

Each grant has a different justification:

- **Host networking** is required. Discovery (mDNS/zeroconf, SSDP, HomeKit, Chromecast, DHCP) uses multicast or broadcast, which does not cross the Docker bridge. Other self-hosting platforms that run Home Assistant on a bridge network report discovery that does not work.
- **Privileged mode** is not required. Upstream's sample compose sets it to cover USB radios and Bluetooth, but the Bluetooth integration documents the exact needs: `NET_ADMIN` and `NET_RAW` plus a read-only mount of the host's `/run/dbus`. USB radios need only an explicit `devices:` entry for the specific stick.

## Decision

1. The Home Assistant entry keeps `network_mode: host`. It is the one catalog app with a standing exception to the host-network rule: `HOST_NETWORK_ALLOWLIST=(homeassistant)` in `scripts/check-catalog-app-safety.sh`, keyed on the app directory, mirrored in powerlab-store's `validate.py` and `check-safety.sh` (store ADR-0001). It is an explicit per-app allowance, not a general relaxation. Every other rule, `privileged` included, still applies to it. Adding an app to the list needs its own ADR.
2. The entry does **not** use `privileged: true`. It grants `cap_add: [NET_ADMIN, NET_RAW]` and binds `/run/dbus` read-only. `SYS_ADMIN` and `ALL` remain forbidden.
3. USB radios are not mapped by default, because the device path differs per host. The operator attaches the stick through "Fork as Custom App" (store apps are not editable in place), using its stable `/dev/serial/by-id/...` path. The install tip and `docs/operations/home-assistant.md` describe the steps.
4. Port auto-remap skips host-network services. Docker discards published ports in host mode, so a remap would only point the "Open UI" link and the health check at a port nothing listens on.
5. Bluetooth runs under a PowerLab AppArmor profile, `powerlab-homeassistant`, instead of `apparmor:unconfined`. The profile is `docker-default` plus D-Bus rules that reach only BlueZ (`org.bluez`) and the bus daemon. The installer installs and loads it when AppArmor is enabled (`scripts/apparmor/`). The app requests it with `security_opt: apparmor=powerlab-homeassistant`, and app-management drops that option when the profile is not loaded, because Docker refuses to start a container whose named profile is missing. Without AppArmor the app runs under Docker's default, as before.

## Consequences

- **Positive:** Discovery works. The container no longer has full access to every host device and kernel interface.
- **Positive:** Bluetooth runs in full mode instead of the degraded mode Home Assistant falls back to without the management API.
- **Found in testing on Ubuntu 24.04 (2026-12-24):** the grants above are necessary but not sufficient for Bluetooth. The host must run BlueZ, and Docker's `docker-default` AppArmor profile denies the container's D-Bus calls on hosts whose AppArmor mediates D-Bus. Decision 5 addresses it.
- **Negative:** USB radios need a manual fork after install. Editing devices of a store app in place, or a device picker in the install flow, is a possible follow-up.
- **Negative:** Linux only. Host networking does not work on Docker Desktop (macOS/Windows), and the UI already warns about it.
- **Neutral:** `store/Apps` is not shipped in the package; users get the app from `neochaotic/powerlab-store` via `community-catalog/`. That entry pins a version tag plus digest (for example `2026.12.3@sha256:…`), which is also what makes the update check work: only `latest` gets a digest comparison (`NeedCheckDigestTags`), so a `stable` tag would never show an update. The store's safety gates need the same per-app host-network exception.
- **Negative:** the profile copies `docker-default` and has to follow it when Docker changes its default. A PowerLab older than this change that uses the store as an external catalog would pass the option to Docker unfiltered and fail to start the app on hosts without the profile.

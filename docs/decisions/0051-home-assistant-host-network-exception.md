# 0051. Home Assistant: host network exception, no privileged mode

- **Status:** accepted
- **Date:** 2026-12-24
- **Builds on:** [ADR-0039](0039-powerlab-native-curated-catalog.md) (curated catalog security lint), [ADR-0032](0032-mdns-strategy.md) (mDNS strategy)

## Context

Home Assistant ships in the curated catalog as the official `ghcr.io/home-assistant/home-assistant` image (the "Home Assistant Container" install method). Upstream ended support for the Core and Supervised methods with release 2025.12, so Container is the only supported way to run Home Assistant next to PowerLab; Home Assistant OS needs its own machine or a VM.

The entry used `network_mode: host` and `privileged: true`. ADR-0039's compose lint rejects both. It currently runs in warn-only mode, so the entry passes today, but it would fail once strict mode is turned on.

Each grant has a different justification:

- **Host networking** is required. Discovery (mDNS/zeroconf, SSDP, HomeKit, Chromecast, DHCP) uses multicast or broadcast, which does not cross the Docker bridge. Other self-hosting platforms that run Home Assistant on a bridge network report discovery that does not work.
- **Privileged mode** is not required. Upstream's sample compose sets it to cover USB radios and Bluetooth, but the Bluetooth integration documents the exact needs: `NET_ADMIN` and `NET_RAW` plus a read-only mount of the host's `/run/dbus`. USB radios need only an explicit `devices:` entry for the specific stick.

## Decision

1. The Home Assistant entry keeps `network_mode: host`. It is the one catalog app with a standing exception to the host-network rule. When the lint moves to strict mode, the exception is an explicit per-app allowance for `homeassistant`, not a general relaxation.
2. The entry does **not** use `privileged: true`. It grants `cap_add: [NET_ADMIN, NET_RAW]` and binds `/run/dbus` read-only. `SYS_ADMIN` and `ALL` remain forbidden.
3. USB radios are not mapped by default, because the device path differs per host. The operator attaches the stick through "Fork as Custom App" (store apps are not editable in place), using its stable `/dev/serial/by-id/...` path. The install tip and `docs/operations/home-assistant.md` describe the steps.
4. Port auto-remap skips host-network services. Docker discards published ports in host mode, so a remap would only point the "Open UI" link and the health check at a port nothing listens on.

## Consequences

- **Positive:** Discovery works. The container no longer has full access to every host device and kernel interface.
- **Positive:** Bluetooth runs in full mode instead of the degraded mode Home Assistant falls back to without the management API.
- **Negative:** USB radios need a manual fork after install. Editing devices of a store app in place, or a device picker in the install flow, is a possible follow-up.
- **Negative:** Linux only. Host networking does not work on Docker Desktop (macOS/Windows), and the UI already warns about it.
- **Neutral:** `store/Apps` is not shipped in the package; users get the app from `neochaotic/powerlab-store` via `community-catalog/`. That entry pins a version tag plus digest (for example `2026.12.3@sha256:…`), which is also what makes the update check work: only `latest` gets a digest comparison (`NeedCheckDigestTags`), so a `stable` tag would never show an update. The store's safety gates need the same per-app host-network exception.

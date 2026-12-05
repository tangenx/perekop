# Audit runtime verification checklist

This checklist covers items from the perekop code audit that require a real OpenWrt router (or equivalent runtime) to verify. Run commands as root unless noted. Replace interface/section names with values from your config.

## Safety

- Test on a router you can recover (serial/local access or failsafe plan). Some checks stop/start xray, modify nftables, dnsmasq, cron, and `/tmp`.
- Back up config before testing: `cp -a /etc/config/perekop /etc/config/perekop.bak.$(date +%s)`.
- After tests, confirm normal routing: `ping -c1 1.1.1.1`, `nslookup example.com`, and a site that should go direct.

## 1. Remote/local list matcher (basename fix)

Goal: `remote_domain_lists`, `remote_subnet_lists`, `local_domain_lists`, `local_subnet_lists` load correctly after import/download.

```sh
uci show perekop | grep -E 'remote_(domain|subnet)_lists|local_(domain|subnet)_lists'
/usr/bin/perekop list_update
ls -la /tmp/perekop/lists 2>/dev/null | sed -n '1,80p'
logread -e perekop | tail -n 120
/usr/bin/perekop check_nft
```

Expected: imported/downloaded files exist with `remote-<section>-*` / `local-<section>-*` names where applicable; matchers/rulesets are built; no fatal errors about missing list files that were actually downloaded.

## 2. Subscription degradation and cache fallback

Goal: subscription download failures do not abort the whole service when cache/last-good config is usable; affected sections degrade.

```sh
cat /etc/perekop/cache/subscription-*.lst 2>/dev/null | wc -l
ls -la /tmp/perekop/degraded.d 2>/dev/null || true
/usr/bin/perekop start
logread -e perekop | grep -E 'fatal|degrad|subscription|cache|last-known-good' | tail -n 80
/usr/bin/perekop show_xray_config | head
```

Negative test (controlled): temporarily break a subscription URL in a non-production config copy or use a test section, run `perekop list_update`/`start`, confirm:
- no hard `fatal` abort for missing downloaded links when a usable cache/last-good config exists;
- degraded marker created for the affected section;
- unaffected sections still work.

Restore the original URL after the test.

## 3. Invalid Xray config rollback

Goal: invalid generated config does not replace usable runtime config; running xray loads restored/preserved config.

```sh
ls -la /etc/perekop/cache/xray-config.last-good.json
/usr/bin/perekop show_xray_config >/tmp/perekop-xray.json
xray run -test -confdir /tmp/perekop 2>&1 | tail -n 40   # adjust if needed
logread -e perekop | grep -E 'not valid|restored|preserving|last-known-good' | tail -n 60
/etc/init.d/xray status
```

Controlled negative test (advanced): create a temporary config-generation failure in a safe lab setup only; verify `perekop` logs validation failure, restores/preserves usable config, and restarts xray when it was running.

## 4. `install.sh` flows

Test on matching firmware/package manager:

```sh
sh -n install.sh
sh install.sh --xray-latest   # or normal install path, depending on scenario
xray version
opkg list-installed xray-core 2>/dev/null || apk info xray-core 2>/dev/null
logread -e perekop | tail -n 60
```

Verify:
- Hysteria2/repo logic: if firmware repo `xray-core >= 26.1.13`, installer offers repo upgrade path; otherwise XTLS binary path.
- XTLS zip SHA256 is verified when `.dgst` is available.
- If release publishes `SHA256SUMS*`, perekop package checksums are verified.
- Config migration downloads default config from latest release tag (or `main` fallback) and restores old config on download failure.
- `ntpd` time sync is best-effort/timeout-bound and does not hang install.

## 5. Xray API validation (CLI and LuCI)

```sh
/usr/bin/perekop xray_api get_proxies
/usr/bin/perekop xray_api set_group_proxy <valid_group> auto
/usr/bin/perekop xray_api test_group_delay <valid_group>
/usr/bin/perekop xray_api set_group_proxy 'bad"group' auto || true
/usr/bin/perekop xray_api set_group_proxy <valid_group> 'bad"tag' || true
```

Expected: valid calls return JSON; invalid group/tag are rejected with JSON error, no shell/JSON injection artifacts.

## 6. Mixed proxy and source interfaces

```sh
uci show perekop | grep -E 'mixed_proxy_port|mixed_proxy_address|source_network_interfaces|service_listen_address'
/usr/bin/perekop restart
logread -e perekop | grep -E 'mixed proxy|Invalid mixed proxy|Skipping invalid source interface' | tail -n 40
```

Expected:
- invalid `mixed_proxy_port` (non-numeric, `<1`, `>65534`) does not create mixed proxy for that section;
- `0.0.0.0`/`::` bind logs warning;
- invalid interface names are skipped, valid ones added.

## 7. Cleanup / uninstall residue

```sh
/usr/bin/perekop cleanup
ls /etc/nftables.d 2>/dev/null | grep -i perekop || echo "no perekop nftables.d files"
crontab -l 2>/dev/null | grep perekop || echo "no perekop cron"
nft list table inet PerekopTable 2>/dev/null || echo "no PerekopTable"
ping -c1 1.1.1.1
nslookup example.com
```

Expected: no stale `/etc/nftables.d` perekop include referencing missing `PerekopTable`; no perekop cron entries after cleanup; normal internet connectivity remains.

## 8. DNS/fallback behavior

```sh
uci show perekop.settings | grep dns
/usr/bin/perekop check_dns_available
logread -e perekop | grep -E 'Unsupported DNS type|Using default UDP DNS|dns' | tail -n 60
```

If testing unsupported `dns_type` in a lab config, confirm perekop falls back to safe default DNS config rather than globally aborting config generation.

## Notes

- This repository currently validates changes with shell syntax checks and static review; it does not provide automated runtime coverage for OpenWrt/procd/nft/xray integration.
- Any router credentials exposed in development chat should be rotated.

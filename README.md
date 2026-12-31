# Ethernet Wi-Fi Failover

A macOS background utility for a Mac connected to two internet providers. It prefers Ethernet, uses Wi-Fi as a backup, and tries Ethernet again after an hour. It checks internet access even when the local cable and router are still connected.

**Start with the read-only monitor.** The active switcher changes persistent macOS network preferences. Automated tests simulate failures and rollback. Live failover and VPN reconnection still need supervised validation on each target Mac.

## 1. Try the monitor

Use macOS 13 or later with the Apple Command Line Tools. No third-party packages are required.

```sh
make
./monitor --list
```

Identify one enabled Ethernet device and one enabled Wi-Fi device, shown as IEEE80211. Use the device identifiers, not the service names. The examples below use `en1` for Ethernet and `en2` for Wi-Fi. Substitute the values from your Mac.

```sh
./monitor --once en1 en2
./monitor --monitor en1 en2
```

The first command runs one check. The second runs until interrupted and reports what it would do. Both send HTTPS requests to Apple and Google. Those services can see the public IP address of the connection or VPN exit. The monitor binary has no preference writer. It logs transitions and five-minute heartbeats to the macOS unified log.

```sh
/usr/bin/log show --last 1h --style compact --predicate 'eventMessage BEGINSWITH "EthernetWiFiFailover:"'
```

The first service in the stored order must be one of the two selected devices. The stored order can include services omitted by System Settings or `networksetup`. If the monitor reports an unknown order, compare the devices and types with `--list` before proceeding. Do not select an unrelated adapter just to satisfy this check.

## 2. Switching rules

- Every five seconds, check Apple's connectivity page and Google's no-content endpoint in parallel. The HTTPS requests use system routing, DNS, proxy and VPN settings.
- One expected response means the internet is up. Both requests must report network failures to count as down. Inconclusive results, such as certificate errors without another successful response, break the failure streak.
- Two consecutive down checks trigger an emergency swap. Only the positions of the selected Ethernet and Wi-Fi services change. Other services retain their positions.
- If neither provider works, wait 30 seconds, then 1, 2, 4, 8 and finally 10 minutes between attempts. A minute of continuous success resets the outage delay.
- With Wi-Fi first, wait **one hour** before voluntarily trying Ethernet. If Wi-Fi loses internet sooner, the emergency rule applies without waiting for the hour.
- A voluntary trial requires a wired link with a usable local IPv4 address. Keep Ethernet only if macOS reports it as the primary IPv4 interface and two consecutive fresh HTTPS checks succeed within three samples. Otherwise restore the Wi-Fi order and wait another hour. Timers restart when the process restarts.

An Ethernet trial may briefly interrupt a call or remote connection. A reachable public website does not prove that a private VPN resource works. An outage inside a VPN may affect both providers. This utility does not disconnect the VPN, bypass its routes, or guarantee session continuity.

## 3. Build and verify

```sh
make test
```

Tests build both binaries, exercise simulated outages, hourly retries and transaction recovery, check launchd templates and code signatures, and verify that the monitor rejects activation. They do not change live network preferences. For an out-of-tree build, set `OUT` to an existing directory.

## 4. Supervised use

The two launchd files are **templates**. Copy them into the ignored `local-config/` directory before customization. Replace `ETHERNET_DEVICE` and `WIFI_DEVICE` with the selected device names. For active mode, also replace `EXPECTED_HOSTNAME` with the exact output of `hostname` on the target Mac. The hostname guard prevents accidental installation on another host. Never commit local copies.

- The login monitor template expects the monitor binary at `/usr/local/bin/ethernet-wifi-monitor`. It runs as the logged-in user.
- The system daemon template expects the switch binary at `/Library/PrivilegedHelperTools/local.ethernet-wifi-failover`. It requires root, explicit active mode and a matching hostname. Both the executable and the system daemon configuration must be root-owned and protected from unprivileged writes.
- Use only one job at a time. Before activating, record the original service order and arrange local access. Test the loss of each provider upstream, with the local link still connected. Check DNS, VPN, remote access, Ethernet recovery and rollback.
- The switcher records incomplete changes in `/var/db/local.ethernet-wifi-failover.pending.plist`. An unresolved transaction blocks further switches. Inspect the recorded and current orders before intervening.
- To stop a loaded system job locally, run `sudo launchctl bootout system/local.ethernet-wifi-failover`. This does not revert a completed switch. Restore the original service order in Network settings if needed.

## 5. License

[MIT](LICENSE). You can use, modify and redistribute the software, including commercially, provided you retain the copyright and permission notice.

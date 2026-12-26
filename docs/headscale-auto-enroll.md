# Headscale Auto Enroll

This firmware overlay can join the private Headscale tailnet after WAN is ready. It is designed for router management, not for replacing the local rescue path.

## Runtime model

- Keep Dropbear with key-based LAN SSH as the rescue path.
- Use ordinary SSH to the router over its Tailscale IP for normal management after the router joins Headscale, for example `ssh root@100.64.x.x`.
- `tailscale up --ssh` enables Tailscale's built-in SSH path. It does not modify Dropbear, but it can claim port `22` for traffic arriving at the router's Tailscale IP; LAN/rescue SSH still uses Dropbear.
- Keep `accept_dns` disabled so Tailscale MagicDNS does not take over dnsmasq, mosdns, Nikki, or DAE DNS split routing.
- `tailscale.settings.accept_routes` is the sole router route-acceptance policy; this overlay defaults it to `1` for the private multi-site Mesh. Auto-enrollment only reads and applies that setting, including after state restore and on already-enrolled routers. The CI runner is separate and explicitly uses `--accept-routes=false`. The private-Mesh gateway adds explicit `lan -> tailscale` and `tailscale -> lan` forwarding while retaining the `tailscale` zone's `forward=REJECT`; Headscale ACLs remain the Tailnet-to-LAN access boundary. Before promotion, check table 52 against WireGuard, WAN policy routing, DAE and Nikki on real hardware.
- Keep the optional `tailscale-settings` LuCI reconciler disabled. Its current package service runs `tailscaled --cleanup` during service startup; with an already-running daemon this can remove `tailscale0`'s address and table 52 routes. `headscale-auto-enroll` owns the persistent `tailscale set` preferences instead.
- After `tailscale set` or `tailscale up`, auto-enrollment verifies that the control-plane IPv4 is also present on `tailscale0`. If that kernel state is missing, it makes one bounded Tailscale restart and waits for recovery; this avoids a boot that reports `Running` while Tailnet traffic is unavailable.

## Files

- `/etc/config/headscale_auto_enroll` controls enrollment.
- An explicit build hostname generates `/etc/uci-defaults/93-headscale-explicit-hostname`, which applies that name once before `94-headscale-auto-enroll` starts enrollment, including with a retained configuration.
- `/data/tailscale/tailscaled.state` is the persistent Tailnet identity. The
  `tailscale-state-persist` service migrates an existing legacy state from
  `/etc/tailscale/` only when `/data` is a real block-backed mount; it never
  overwrites an existing `/data` state file. Changing `state_file` stops and
  starts the daemon; readiness is published only after a successful start.
  An empty existing state or a failed migration/start holds enrollment.
- USB block hotplug calls the persistence worker directly under its lock. An
  already-running daemon with the correct state path is not started or restarted,
  preserving its live addresses and routes. State-path migration, stopped daemon
  recovery and mount-loss protection retain their checked fail-closed behavior.
  The shared WRT-CORE overlay provides this to route-reconcile builds; arbitrary
  external builds and direct repeated unpatched init start calls are not covered.
- `/usr/sbin/headscale-auto-enroll` performs enrollment.
- `/etc/init.d/headscale-auto-enroll` runs it through procd.
- `/etc/hotplug.d/iface/95-headscale-auto-enroll` starts enrollment when an interface comes up; it never restarts a live one-shot worker.
- `/etc/tailscale/headscale.authkey` is the optional one-line auth key file.
- `/etc/tailscale/auto-enroll.done` marks a successful enrollment.
- `/etc/uci-defaults/95-tailscale-settings-disable` prevents the optional LuCI reconciler from being enabled at first boot; the auto-enroll script applies the same defensive disable for sysupgrade remnants.
- `/root/wrtbak/firstboot/gate.json` is the wrtbak recovery gate used to stop a factory image from registering a temporary node before a saved Tailscale state has been restored.
- `/etc/uci-defaults/90-tailscale-dropbear-access` keeps Dropbear reachable through `tailscale0` and creates a fw4 `tailscale` zone with router input allowed and forwarding rejected.
- `/etc/dropbear/authorized_keys` can be injected into private firmware builds through GitHub Actions.

The default config is disabled:

```text
config enroll 'main'
	option enabled '0'
	option login_server 'https://headscale.jmsu.top'
	option auth_key_file '/etc/tailscale/headscale.authkey'
	option provision_url ''
	option hostname_mode 'legacy'
	option hostname_model ''
	option hostname_prefix ''
	option ssh '1'
	option accept_dns '0'
	option advertise_routes ''
```

## Recommended first test

On a flashed router:

```sh
mkdir -p /etc/tailscale
printf '%s\n' 'REDACTED_HEADSCALE_AUTH_KEY' >/etc/tailscale/headscale.authkey
chmod 600 /etc/tailscale/headscale.authkey
uci set headscale_auto_enroll.main.enabled='1'
uci commit headscale_auto_enroll
/etc/init.d/headscale-auto-enroll restart
logread -e headscale-auto-enroll
tailscale status
```

After a successful enrollment, recovery of an existing state, or detection of an
already-enrolled node, the script removes the writable
`/etc/tailscale/headscale.authkey` path by default. This is not secure erasure of
a build-time key: a SquashFS copy remains recoverable under `/rom` and from the
original firmware artifact.

## GitHub Actions secret pattern

Do not commit an auth key to this repository. If a private firmware build must auto-enroll during first boot, store the key as the GitHub Actions secret `HEADSCALE_OPENWRT_AUTHKEY`. The workflow calls `Scripts/HeadscaleAutoEnroll.sh` after copying the overlay into `wrt/files`; when the secret is present it writes `/etc/tailscale/headscale.authkey` into that private build root and sets `headscale_auto_enroll.main.enabled=1`. When the secret is empty, the script leaves firmware auto-enroll disabled.

> **Warning:** the firmware artifact contains the enrollment key inside the
> read-only SquashFS image. The first-boot `rm` only creates a whiteout in the
> writable overlay; the original key is still recoverable under `/rom` and from
> the firmware artifact itself. Treat every private build as a secret-bearing
> artifact: do not distribute it, and revoke/rotate the key after a build or
> device is lost, retired, or shared.

The resulting firmware artifact permanently contains the enrollment key. An
overlay deletion after boot does not modify immutable SquashFS. Keep those
artifacts private and use a one-use, short-expiry, per-device key. Prefer
`provision_url` so the firmware contains no Headscale key at all.

Optional non-secret environment variables:

```text
HEADSCALE_LOGIN_SERVER=https://headscale.jmsu.top
HEADSCALE_OPENWRT_HOSTNAME_PREFIX=
HEADSCALE_OPENWRT_HOSTNAME=
HEADSCALE_OPENWRT_ENABLE_SSH=1
HEADSCALE_OPENWRT_ADVERTISE_ROUTES=
```

For Dropbear-backed ordinary SSH over the Tailscale IP, store one or more public keys in the GitHub Actions secret `OPENWRT_DROPBEAR_AUTHORIZED_KEYS`. The workflow writes those keys to `/etc/dropbear/authorized_keys` in the private build overlay. Do not put private keys in this secret and do not commit private keys to the repository. If Tailscale SSH is enabled and allowed by policy, tailnet port `22` connections use Tailscale SSH authorization instead of Dropbear keys.

The Tailscale firewall overlay intentionally uses `firewall.tailscale.device='tailscale0'` instead of creating `network.tailscale`. Tailscaled owns the TUN address and routes; letting netifd manage `tailscale0` can remove the assigned `100.64.0.0/10` address and make `ssh root@100.64.x.x` time out.

## Stable identity across Factory images

For managed devices, `hostname_mode='lan-site'` derives
`<model-short>-<active-LAN-third-octet>`, such as `cs02-11` for
`RE-CS-02` on `192.168.11.1`. The model is injected at build time, but the
numeric suffix comes from the validated live LAN interface, never from
`WRT_IP`, WAN DHCP, or PPPoE. `hostname_mode='explicit'` records an administrator-selected label, such as
CPE-5G B's `cpe-5g-s13`, and is not automatically CD-eligible. A new one-shot migration recognizes only the repository's legacy
`openwrt-re-...-<octet>` and `re-...-s<octet>` forms; operator-chosen names are
not changed. The name is a label, while `/data/tailscale/tailscaled.state`
holds the cryptographic device identity that prevents duplicate Headscale
nodes and stale subnet-route records after a supported Factory flash.

Install one retained-config sysupgrade carrying this migration before relying
on Factory images. If the independent `/data` partition is missing, raw, or
reformatted, the service refuses to create a replacement state in the root
overlay and holds auto-enrollment; restore `/data` or use the physical rescue
path instead.

Before a Factory flash, verify `findmnt /data` reports the intended block
device and `ls -l /data/tailscale/tailscaled.state` exists. After the retained
upgrade has booted once, the same state file reconnects the existing Headscale
node and only changes its hostname label; it does not register a `-1` node.

When `/etc/config/headscale_auto_enroll` has `option ssh '1'`, the auto-enroll script applies `tailscale set --ssh=true` even if the node is already enrolled. This keeps recovered or LuCI-enrolled routers from staying in `RunSSH=false`.

## CPE-5G B identity and first deployment

CPE B passes the non-secret reusable input `WRT_HEADSCALE_HOSTNAME=cpe-5g-s13`,
which CORE exposes as `HEADSCALE_OPENWRT_HOSTNAME`. The injector stores this
explicit label even when the auth key is empty, while keeping registration
`enabled=0` and removing any auth key left in a reused build root. The intended
MagicDNS name is `cpe-5g-s13.hs.jmsu.top` after registration and preferences are
applied. A keyless disabled auto-enroll service does not rename an existing
control-plane node just because UCI contains the new label.

For a retained-config upgrade, the generated
`93-headscale-explicit-hostname` applies this explicit build choice before
`94-headscale-auto-enroll` starts the service. It changes only
`hostname_mode`, `hostname_override`, `hostname_model` and `hostname_prefix`;
it preserves the retained `enabled` setting and never reads a key or state
file. The four fields use this build's sanitized explicit label and optional
prefix; CPE's empty prefix clears any retained legacy prefix. Thus the current CPE's retained `openwrt-cpe-5g-13` label becomes
`cpe-5g-s13` without changing its enrollment policy. Successful uci-defaults
execution removes the migration; failed UCI writes or commits leave it for a
later retry. Later operator renames made in the UCI hostname settings remain
local choices until another explicit-name firmware upgrade is installed.
An empty build hostname generates no such migration and retains the existing
LAN-derived naming behavior.

The CPE preset also explicitly enables the guarded RE eMMC provisioner. The
2026-10-03 device observation still showed `NeedsLogin`, no independent `/data`
mount and GPT anomalies. Build-time configuration alone cannot make that
router registered or its storage persistent: inspect and back up its exact
layout, establish a valid `/data`, and perform one authorized enrollment first.
No state file or private key is injected into the firmware. See
[CPE IPv6 and backup networking](cpe-ipv6-backup.md) for deployment and
validation boundaries. Do not reuse the fleet record for `ss01-12` or assume
all factory flashing tools preserve `/data`.

## wrtbak recovery gate

When `wrtbak.main.firstboot_auto_enabled=1`, Headscale registration waits for the wrtbak recovery gate. `pending` and `reboot_pending` keep registration closed. `already_done` and `restored` cause tailscaled to reload the recovered state before any auth key is read. `no_backup`, `failed_final`, and `disabled` allow a new registration. The wait is bounded; after the configured timeout, registration proceeds to preserve the Tailnet rescue path.

The init service and WAN hotplug hook can fire close together. A PID-aware
runtime lock serializes these attempts, reclaims stale locks after service
restart, and prevents two concurrent `tailscale up` calls. The hotplug hook
uses `start`, not `restart`: a restart can SIGKILL an in-progress one-shot
enrollment and leave an otherwise healthy router half configured.

Prefer a one-use, short-expiry, per-device key with only the narrow tags needed
by the router:

- `tag:service-host`
- `tag:ssh-target`
- `tag:subnet-router`
- `tag:peer-relay-client` only for routers that should use Peer Relay

Do not use a shared reusable key for firmware enrollment. If a legacy artifact
contains one, revoke it from Headscale and rotate the GitHub secret even if every
router reports successful enrollment.

## Route advertisement validation

The runtime advertises exactly one IPv4 LAN route. It reads the active LAN
address and prefix from ubus, with UCI as a fallback, and accepts only a
canonical RFC1918 `/24`-`/30` that exactly equals the active LAN prefix. It
rejects `0.0.0.0/0`, public space and wide aggregates. A preserved or
build-time `advertise_routes` value is never trusted: it is replaced with the
active prefix and persisted before both new enrollment and an already-enrolled
node's `tailscale set`. A controller-side site/CIDR inventory is still required
to detect a collision between two different firmware builds.

## Deployment cautions for 192.168.12.1

Flashing a new image may reset DAE, mosdns, Nikki, WireGuard, and DHCP-specific runtime config. Keep a separate post-flash restore workflow for proxy mode and WireGuard settings. This auto-enroll layer only restores tailnet reachability so the router can be managed again over Headscale.

## Interaction with `cpe5g-tailnet-udx` (CPE-5G S13 only)

`cpe5g-tailnet-udx` runs at `START=99` (after `S96tailscale-state-persist` and `S98headscale-auto-enroll`) only on CPE-5G WiFi B images whose explicit `WRT_HEADSCALE_HOSTNAME` matches `cpe-5g-s*`. It verifies the active Tailscale node identity (`Self.DNSName` / `prefs.Hostname`) before restoring `TCP 6677 -> 192.168.66.1:6677`. It never deletes, re-enrolls, or resets Headscale identity, and never touches Tailscale SSH, ACL, DNS, or advertised LAN routes.

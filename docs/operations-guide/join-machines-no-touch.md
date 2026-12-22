# Join machines with no-touch join

Add new worker machines to an existing `bootc-mke3` MKE 3 cluster using the
image's built-in first-boot join — no SSH to the new machine and no re-run of
the Ansible installer.

**This is the standard process for joining machines after the initial
install.** Production clusters typically disable SSH on cluster machines once
installed, which makes the Ansible installer unusable for later additions —
no-touch join is designed for exactly that situation.

The standard operating procedure is batch-oriented:

1. Issue a worker join token on a manager.
2. Join a **batch** of machines with that token.
3. **Rotate the token immediately after the batch has joined** — rotation
   invalidates the issued token, so a leaked credential is no longer a risk.
   Already-joined machines are unaffected.

This guide joins workers. To add a manager, join the machine as a worker and
promote it. See [Add a manager](#add-a-manager-join-then-promote).

For how the mechanism works internally, see the
[no-touch join description](no-touch-join.md).

## Requirements

1. A running MKE 3 / Docker Swarm cluster with at least one reachable manager.
2. New machines provisioned from a `bootc-mke3` image (all current images ship
   `swarm-join.service` enabled).
3. Network path from each new machine to a manager per the [port
   requirements](#port-requirements) below — the join itself only needs the
   join-minimum row.
4. Access to a manager node to issue a join token.

### Port requirements

| Scenario | Ports |
|---|---|
| Join minimum | `2377/tcp`, `7946/tcp+udp`, `4789/udp` |
| Full post-join operation | `mke_worker_internal`: `179/tcp`, `4789/udp`, `7946/tcp+udp`, `9091/tcp`, `9100/tcp`, `10250/tcp`, `12376/tcp`; `mke_worker_self`: `6444/tcp`, `9099/tcp`, `10248/tcp`, `12378/tcp`, `12389/tcp` |
| Promotion to manager | The services `mke_manager_external` and `mke_manager_internal` open these ports in the zone `public`: `443/tcp`, `2376/tcp`, `2377/tcp`, `6443/tcp`, `9055/tcp`, `12379-12388/tcp`, `12391/tcp`, `12392/tcp`. The service `mke_manager_self` opens ports in the zone `trusted`. |

The service definitions are visible via `firewall-cmd --get-services` on any
manager. To list the ports of one service, run
`firewall-cmd --info-service=<name>`. The ports of the promotion row come from
a check of the AMI `bootc-mke3-r9.8-mcr29.6.1.1-mke3.9.6-cloud-20260928-85`.
Opening only the join-minimum set is enough for the join handshake
itself, but a later `ucp upgrade checks` run — or any full-cluster health
probe — will fail naming blocked ports once it reaches past the
join-minimum set. Provision the full set at the AWS security-group (or
equivalent network) layer from the start rather than widening it after the
fact.

## Procedure

### 1. Collect the join credential (on any manager)

```
docker swarm join-token -q worker                    # -> SWMTKN-1-...
docker info --format '{{.Swarm.NodeAddr}}'           # -> manager advertise IP
```

Use the **worker** token. The manager endpoint is `<NodeAddr>:2377`.

### 2. Inject the credential into each new machine

Pick the delivery path that matches how the machine is provisioned. The
credential payload is identical in all cases:

```
SWARM_TOKEN=SWMTKN-1-<your-worker-token>
SWARM_MANAGER=10.0.0.10:2377
```

**Kickstart is the primary path**: production `bootc-mke3` machines are
provisioned from the ISO (bare metal), where kickstart is the standard
customization mechanism. Cloud-init applies **only to the cloud-platform
builds** (AMI/QCOW2) — it does not exist on bare-metal ISO installs. AMI
builds are primarily used for internal testing; QCOW2 is publicly
announced/downloadable. systemd credentials work on either, where the
infrastructure can deliver them.

The payload may need to carry more than the credential — firewall rules,
kernel module preloading, and hardening are all applied by whoever
provisions the machine, not by the join. See [What else should the
provisioning payload
include?](#what-else-should-the-provisioning-payload-include) before
copying an example below.

#### Bare metal (kickstart — the standard path; file shredded after join)

Append to the kickstart `%post`: the credential file, plus the optional
items from [What else should the provisioning payload
include?](#what-else-should-the-provisioning-payload-include) — here the
firewalld services, in the correct zones. Use `firewall-offline-cmd`, not
`firewall-cmd`:

```
%post --erroronfail
install -d -m 0700 /etc/mke3
cat > /etc/mke3/swarm-join.env <<'EOF'
SWARM_TOKEN=SWMTKN-1-<your-worker-token>
SWARM_MANAGER=10.0.0.10:2377
EOF
chmod 600 /etc/mke3/swarm-join.env

firewall-offline-cmd --zone=trusted --add-interface=lo
firewall-offline-cmd --zone=public --add-service=mke_worker_internal
firewall-offline-cmd --zone=trusted --add-service=mke_worker_self
%end
```

The credential file is written to disk but shredded automatically after a
confirmed join.

The installer runs `%post` in a chroot where firewalld does not run.
`firewall-cmd` needs the running daemon, so it fails there. In a container
without a running firewalld, `firewall-cmd --permanent` exits with code 36
(`DBUS_ERROR`). `firewall-offline-cmd` edits the configuration files
directly and exits with code 0. firewalld reads the files at first boot, so
the kickstart needs no reload.

#### Cloud (cloud-init user-data — cloud builds only; tmpfs delivery)

Applies only to the cloud-platform builds (AMI/QCOW2) — AMI primarily used
for internal testing, QCOW2 publicly announced/downloadable. The credential
file itself is written to tmpfs and never touches disk. Note that cloud-init independently caches the raw user-data
under `/var/lib/cloud`; that cache is scrubbed automatically after a
successful join.

The same firewalld handling as the kickstart path above, expressed as
cloud-config — pass as instance user-data (e.g. `aws ec2 run-instances
--user-data file://...`):

```yaml
#cloud-config
write_files:
  - path: /run/mke3/swarm-join.env
    permissions: '0600'
    content: |
      SWARM_TOKEN=SWMTKN-1-<your-worker-token>
      SWARM_MANAGER=10.0.0.10:2377
runcmd:
  - firewall-cmd --zone=trusted --add-interface=lo --permanent
  - firewall-cmd --zone=public --add-service=mke_worker_internal --permanent
  - firewall-cmd --zone=trusted --add-service=mke_worker_self --permanent
  - firewall-cmd --reload
```

On AWS, harden the instance metadata service so the token in user-data is not
reachable from containers — require IMDSv2 with a hop limit of 1:

```
--metadata-options HttpTokens=required,HttpPutResponseHopLimit=1
```

#### systemd credentials (most secure)

Deliver `swarm.token` and `swarm.manager` as systemd system credentials
(SMBIOS OEM strings, kernel cmdline, or an encrypted/TPM-bound credstore). The
unit already imports both; no node-side change is needed. This source takes
precedence over both file paths.

### 3. Boot the machines

Nothing else to do. On first boot, after Docker is healthy, each machine joins
the swarm as a worker and MKE onboards it automatically.

### 4. Rotate the join token (after the batch has joined)

Once every machine in the batch appears in `docker node ls`, rotate the worker
token on a manager:

```
docker swarm join-token --rotate worker
```

Rotation invalidates the token used for the batch: even if a copy leaked
(user-data snapshot, kickstart archive, shoulder-surfed console), it can no
longer be used to join the cluster. Machines that already joined are
unaffected. The next batch starts again at step 1 with the fresh token.

## Add a manager (join, then promote)

The no-touch join adds only workers. To add a manager, join the machine as a
worker, then promote it with `docker node promote`. The promotion needs no SSH.

The machine must have the manager firewalld rules before the promotion. A
machine that has only the worker rules stays `Down`, has an empty
`ManagerStatus` and never joins the Raft group. Without SSH, nobody can open
the ports afterwards. Put the manager rules in the provisioning payload.

> [!NOTE]
> The no-touch join does not change a machine that the Ansible installer set
> up as a worker. The installer opens only the worker services. With the
> default settings, it then masks `sshd` and revokes the sudo access of the
> install user. Nobody can add the manager services to such a worker without
> break-glass access. Do not retrofit it. Provision a new machine as described
> below. To replace the old worker, expel it after the new machine works. See
> [Expel a machine from the cluster](expel-machine.md).

### Step 1: Provision the machine with the manager rules

Use the same payload as for a worker, with two differences:

1. Open the manager services, not the worker services.
2. Open the manager ports in the network layer (see the [port
   requirements](#port-requirements)).

The installer gives a manager only the manager services
(`ansible/tasks/mke-open-ports-tasks.yml`). Do not add the worker services.

| Zone | Services |
|---|---|
| `public` | `mke_manager_external`, `mke_manager_internal` |
| `trusted` | `mke_manager_self`, and the interface `lo` |

Kickstart `%post`:

```
%post --erroronfail
install -d -m 0700 /etc/mke3
cat > /etc/mke3/swarm-join.env <<'EOF'
SWARM_TOKEN=SWMTKN-1-<your-worker-token>
SWARM_MANAGER=10.0.0.10:2377
EOF
chmod 600 /etc/mke3/swarm-join.env

firewall-offline-cmd --zone=trusted --add-interface=lo
firewall-offline-cmd --zone=public --add-service=mke_manager_external
firewall-offline-cmd --zone=public --add-service=mke_manager_internal
firewall-offline-cmd --zone=trusted --add-service=mke_manager_self
%end
```

Cloud-init user-data (cloud builds only):

```yaml
#cloud-config
write_files:
  - path: /run/mke3/swarm-join.env
    permissions: '0600'
    content: |
      SWARM_TOKEN=SWMTKN-1-<your-worker-token>
      SWARM_MANAGER=10.0.0.10:2377
runcmd:
  - firewall-cmd --zone=trusted --add-interface=lo --permanent
  - firewall-cmd --zone=public --add-service=mke_manager_external --permanent
  - firewall-cmd --zone=public --add-service=mke_manager_internal --permanent
  - firewall-cmd --zone=trusted --add-service=mke_manager_self --permanent
  - firewall-cmd --reload
```

The token is the **worker** token. The machine joins as a worker.

The helper scripts `no-ssh/gen-kickstart.sh` and `no-ssh/gen-userdata.sh` write
these payloads. Use the mode `day2` and the role `manager` in the node list.
See [Add a node after the install (day
2)](../installation-guide/install-without-ssh.md#add-a-node-after-the-install-day-2).
The scripts are convenience helpers. They are not a fully supported piece of
code.

### Step 2: Join the machine and wait for the firewall

Boot the machine. It joins as a worker. Wait until `kubectl get nodes` shows
it as `Ready`.

On the cloud path, the firewall rules open when `cloud-final.service` runs.
This can be minutes later than `Ready`. In an AWS test, the `runcmd` form
opened the ports about five minutes after the machine became `Ready`. See the
note under [Expected Results](#expected-results).

Check the firewall from a machine in the cluster network before you promote:

```
nc -vz <machine-ip> 6443
```

The answer `No route to host` means that the firewall still blocks the port.
Promote the machine when the answer is no longer `No route to host`.

### Step 3: Promote one machine at a time

Run this command from an MKE client bundle ([Access the
cluster](access-cluster.md)):

```
docker node promote <machine-name>
```

The machine name is the hostname that `docker node ls` shows. Wait until
`docker node ls` shows `Reachable` as the `ManagerStatus` of the machine.
Then promote the next machine. Keep the number of managers odd. See [Promote
and demote machines](promote-demote-machine.md).

### Step 4: Rotate the join token

The promotion does not use the join token. Rotate the worker token after the
last machine of the batch joins, as in step 4 of the worker procedure.

### How to check the result

The machine is a reachable manager when all of these are true:

- `docker node ls` shows the machine as `Ready` and `Reachable`.
- `kubectl get nodes` shows the machine as `Ready`, with the role `master`.
- `docker info --format '{{.Swarm.Managers}}'` shows the expected number of managers.

## Expected Results

On a manager, `kubectl get nodes` is the authoritative check — confirm the
new machine appears and is `Ready`:

```
kubectl get nodes
```

`docker node ls` and the MKE UI (Shared Resources → Nodes) also list the
node, but treat both as secondary/informational only. A confirmed anomaly
(sourced from `ucp-controller`) can leave a fully `Ready`, schedulable
worker showing `Down` in `docker node ls` indefinitely, with the message
"Node not yet found in classic node inventory" — this does not mean the
node is broken. Don't block a batch, or start troubleshooting, on
`docker node ls`/the MKE UI alone; cross-check `kubectl get nodes` first.

> [!NOTE]
> `Ready` in `kubectl get nodes` does not mean the local firewall of the node is
> configured yet. `cloud-final.service` runs the `runcmd` of cloud-init. On
> cloud builds, this is where the firewalld steps above run. The unit starts
> after `multi-user.target`.
>
> `swarm-join.service` and `mke3-endpoint-join.service` start after
> `mke-images.service` has ended. `mke-images.service` loads the product and
> controller images, and it can take several minutes. `multi-user.target` waits
> for it, and `cloud-final.service` starts after `multi-user.target`. So the join
> units and `cloud-final.service` both start when the images are loaded. Nothing
> orders `cloud-final.service` after the join. It can run while the join
> retries. The firewall opens when `cloud-final.service` has run. So the gap
> between `Ready` and the open firewall is short, but it is not zero. A join
> does not wait for a failed `mke-images.service`.
>
> An image that has no such order joins the node before the images are loaded.
> There the gap can be several minutes. Automation can probe a joined node over
> the cluster ports. It must wait until `cloud-final.service` ends on that node.
> Or it must tolerate closed ports for a short time after `Ready`. The join
> handshake is outbound-only and needs no open port.

On the joined machine (if you have access):

```
systemctl status swarm-join.service               # active (exited); unit now disabled
cat /var/lib/mke3/joined                          # UTC join timestamp
docker info --format '{{.Swarm.LocalNodeState}}'  # active
```

No token residue remains: `/etc/mke3/swarm-join.env` is shredded (bare metal),
`/run/mke3` is RAM-only (cloud), and cloud-init's cached user-data copies are
scrubbed. The token value appears in no log.

## Troubleshooting

Inspect `journalctl -u swarm-join` on the machine first — failures log a
`swarm-join: ERROR` prefix (never the token value).

| Symptom | Likely cause | Remediation |
|---|---|---|
| `failed to join swarm after 5 attempts` | Manager unreachable: wrong `SWARM_MANAGER`, or TCP `2377` blocked | Check `nc -vz <manager> 2377` from the machine; fix address/firewall; re-trigger |
| Join rejected on every attempt | Token was rotated on the swarm, or a manager token was supplied | Issue a fresh `docker swarm join-token -q worker`; re-inject; re-trigger |
| `SWARM_TOKEN and SWARM_MANAGER must both be set` | Malformed or partial env file | Fix the injected file; both keys are required, `SWARM_MANAGER` needs `:2377` |
| `Docker not ready after 300s` | `docker.service` failed to start | Diagnose `systemctl status docker` on the machine; fix; re-trigger |
| Unit exits 0, no join, no sentinel | No credential was injected (typo'd path, user-data not applied) | Confirm the file exists at `/run/mke3/swarm-join.env` or `/etc/mke3/swarm-join.env`; inject and reboot |
| Unit no-ops on boot | Sentinel `/var/lib/mke3/joined` present from a prior join | Expected. To force a re-join, remove the sentinel and re-enable the unit |

### Re-triggering a join

The unit disables itself only on success, so after a failure it runs again on
the next boot. To re-run immediately after fixing the credential or network:

```
sudo rm -f /var/lib/mke3/joined          # only if a sentinel was written
sudo systemctl enable --now swarm-join.service
sudo systemctl status swarm-join.service
```

## F.A.Q

### Can this join managers?

No — the mechanism joins **workers only**. After the initial install, a new
manager is added by no-touch-joining the machine as a worker and then
promoting it with `docker node promote` from an MKE client bundle, which
needs no SSH to the machine. The machine must have the manager firewall
services in its provisioning payload before the promotion. See [Add a
manager](#add-a-manager-join-then-promote) for the payload, the order of the
steps and the check. The Ansible installer joins managers at install time
only.

### Does this replace the Ansible worker join?

After the initial install — yes. The Ansible installer joins the workers it
provisions at install time, but SSH is typically disabled on cluster machines
afterwards, so the installer cannot add machines later. No-touch join is the
standard process for all post-install additions.

### Is the join secure against a rogue manager?

The `SWMTKN-1-<ca-hash>-<secret>` token embeds the cluster CA hash, so the
joining node validates the manager's TLS certificate as part of the join.

### What else should the provisioning payload include?

The no-touch join adds the machine to the cluster and changes nothing else
about it. Anything else the machine needs is applied by whatever provisions
it, in the same kickstart `%post` or cloud-init configuration that carries
the join credential.

**Hardening.** For a cluster expected to be hardened, masking sshd and
revoking the provisioning user's sudo belong here too — see [Does the
joined machine end up hardened (sshd masked, sudo
revoked)?](#does-the-joined-machine-end-up-hardened-sshd-masked-sudo-revoked).

**Firewall rules.** A fresh machine's firewalld is active by default and
ships only the `ssh`, `cockpit` and `dhcpv6-client` services — none of the
cluster ports. The join itself still succeeds, being outbound-only, but the
machine is unreachable for inbound gossip and overlay traffic until the
firewall is opened. Two options:

- Open the cluster ports, using the same zones and services a worker gets
  from the installer's `tasks/mke-open-ports-tasks.yml` — `public` zone for
  `mke_worker_internal`, `trusted` zone plus a trusted loopback interface
  for `mke_worker_self`. `firewall-cmd --permanent` followed by
  `firewall-cmd --reload` takes effect immediately; no reboot. This is the
  cloud-init form. In a kickstart `%post`, use `firewall-offline-cmd` with the
  same options and no reload (see the kickstart example above).
- Disable firewalld, where a perimeter firewall already restricts the
  equivalent ports. This is the no-touch equivalent of the installer's
  `disable_firewalld` variable. That variable's value for the cluster has no
  effect here — the installer never runs on this machine. In a cloud-init
  `runcmd`:

  ```
  systemctl disable --now firewalld
  ```

  In a kickstart `%post`, run `systemctl disable firewalld` without `--now`.
  No daemon runs there, and `systemctl ... --now` exits with an error when
  systemd does not run.

  Nothing pulls firewalld in with `Wants=`, so `disable` is enough; use
  `mask` only to prevent a later `systemctl start`.

Opening the [full post-join port set](#port-requirements), not just the
join-minimum rows, avoids a second pass once the machine is carrying
workloads.

**Kernel modules.** The image preloads what MKE and Calico need. Any
additional module a workload requires is written as a drop-in, one module
name per line. In a kickstart `%post`:

```
cat > /etc/modules-load.d/site-extra.conf <<'EOF'
nfs
nfsv4
EOF
```

As cloud-init, either the same line in `runcmd` or a `write_files` entry:

```yaml
write_files:
  - path: /etc/modules-load.d/site-extra.conf
    permissions: '0644'
    content: |
      nfs
      nfsv4
```

`systemd-modules-load.service` loads the drop-in on every boot, before any
`kernel.modules_disabled` setting applies.

**When it takes effect differs by path.** A kickstart `%post` writes into
the installed tree, so the module is loaded on the machine's *first* boot.
Cloud-init does not: `write_files` and `runcmd` both run after
`systemd-modules-load.service` has already finished, and creating the
drop-in does not re-run it, so on the cloud path the module is loaded from
the *second* boot onward. To have it on a cloud machine's first boot,
either `modprobe <module>` alongside the `write_files` entry (possible
where `kernel.modules_disabled` is `0`, as on current images), or reboot
after the join. Under the lockdown, `modprobe` fails and a reboot is the
only route.

**systemd service changes.** Enabling, disabling or masking a unit
(firewalld and sshd above, and anything else the machine's role needs) is
part of the payload for the same reason: the join changes no unit except
`swarm-join.service`, which disables itself on success. A kickstart `%post`
can use `services --enabled=`/`--disabled=` in the main command section or
`systemctl` against the installed tree; cloud-init `runcmd` runs
`systemctl` against the live system, where `--now` avoids a reboot.
Masking, rather than disabling, is required for any unit another unit pulls
in with `Wants=` — see the hardening entry below for the sshd case.

### Does the joined machine end up hardened (sshd masked, sudo revoked)?

Only if the provisioning configuration does it. Hardening a machine is the
responsibility of whoever provisions it, and belongs in the same kickstart
`%post` or cloud-init configuration that carries the join credential. The
no-touch mechanism joins the machine to the cluster and changes nothing else:
`swarm-join.service` and `/usr/libexec/swarm-join` need neither sshd nor sudo,
so hardening can be applied before, during or after the join without affecting
it.

For a cluster that is expected to be hardened, add both of the following to
the provisioning configuration.

Revoke the provisioning user's sudo, substituting the user your
configuration creates:

```
gpasswd -d <provisioning-user> wheel 2>/dev/null || true
gpasswd -d <provisioning-user> sudo 2>/dev/null || true
sed -i '/^<provisioning-user>[[:space:]]/d' /etc/sudoers
find /etc/sudoers.d/ -maxdepth 1 -type f \
  -exec sed -i '/^<provisioning-user>[[:space:]]/d' {} \;
```

Disable SSH — mask rather than disable, and `--now` so no reboot is needed:

```
systemctl mask --now sshd
```

Notes:

- **Mask, not disable.** On cloud images `cloud-init.service` carries
  `Wants=sshd.service`, which activates a disabled unit on every boot; only a
  masked unit stays inactive across reboots. See
  [Harden MKE 3 Kubernetes](harden-mke3-kubernetes.md).
- **No reboot is required.** In a kickstart `%post` the mask and the sudo
  removal are written into the installed tree, so the machine's first boot is
  already hardened. Use `systemctl mask sshd.service sshd.socket` there,
  without `--now`: no daemon runs in `%post`, and `--now` makes `systemctl`
  exit with an error. In cloud-init `runcmd`, `systemctl mask --now sshd`
  stops the running daemon and installs the mask in the same call.
- **Run both in a single elevated context, sudo revocation first.** Masking
  sshd first drops an existing SSH session before the revocation can run;
  revoking sudo first is safe, because the shell is already root and losing
  `wheel` does not affect it.
- Masking sshd before the join is confirmed leaves no shell access for
  diagnosing a failed join. A one-shot `runcmd` test for
  `/var/lib/mke3/joined` is not a usable gate: `cloud-final.service` can run
  while the join is still retrying, find no sentinel, skip the hardening and
  never run again. To keep a diagnosis window, install a unit ordered after
  `swarm-join.service` that waits for the sentinel and hardens then, or
  harden as a separate step once the machine reports `Ready` — in both cases
  decide what happens to a machine whose join never succeeds.
- Recovery, from the console or a
  [node debug shell](node-debug-shell.md): `systemctl unmask sshd` then
  `systemctl enable --now sshd` — unmasking alone leaves the daemon stopped.

A configuration that also hardens the kernel by setting
`kernel.modules_disabled = 1` locks the module subsystem once the sysctl
applies, so any module loaded on demand after that point fails. Current
images ship `0` in `/usr/lib/sysctl.d/20-secure-kernel-params.conf`; verify
the live value with `sysctl kernel.modules_disabled` rather than assuming
either setting. Under the lockdown, the image still preloads the modules MKE
and Calico need, so it bites only a workload needing something else —
preload it as described above.


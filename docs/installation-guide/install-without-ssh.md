# Install bootc-mke3 without SSH (experimental)

This experimental feature installs a cluster from one bootstrap manager. Each other node gets the worker join token from a small mTLS endpoint on the bootstrap node. No node has a Docker API listener, and Docker does not restart.

After MKE, the bootstrap manager also installs the platform controllers from the image: System Upgrade Controller (SUC), `cluster-upgrade-controller` and `machine-config-controller`. You need no workstation step and no `kubectl` for this. See "Platform controllers".

Earlier versions had two more designs. In the push design, the bootstrap node called the Docker API of each other node. In the pull design, each other node called the Docker API of the bootstrap node. Both designs left a root-equivalent Docker API open until a close step, and both restarted Docker. They are removed. They are in the history of this repository, in commit `417d108`.

> [!WARNING]
> This feature is experimental and not secure. The user-data contains private keys and the MKE admin password. Use it only in a test network. Do not use it for production clusters. Its settings and files can change in a later release.

> [!NOTE]
> The scripts `no-ssh/gen-userdata.sh` and `no-ssh/gen-kickstart.sh` are convenience helpers. They are not a fully supported piece of code. You can write the provisioning input without them.

firewalld stays on by default (see `FIREWALLD` in "Settings of the generator").

## Quick start

You need these things before you start:

- An image from `bootc-mirantis` that has the endpoint scripts and units. Build it from the branch `PRODENG-3894`, at commit `1fae774` or later. On a node of the image, `ls /usr/libexec/mke3/` must list `endpoint-install`, `endpoint-join` and `join-handler`. An image from before the branch does not work. The install of the platform controllers needs an image from `bootc-mirantis` at commit `f01fe96` or later. This image also has `controllers-install` and `suc-priv-grant` in this directory. An image from before this commit installs MKE and no controllers. An image from before commit `1fae774` has no firewalld support in the controller. With such an image, set `FIREWALLD=off`.
- A cloud image with cloud-init (AMI or QCOW2). Bare metal is not tested.
- A fixed IPv4 address for each node. The endpoint accepts a request from a node only from its address. This must be the address that the node uses to reach the bootstrap node.
- On your machine: a checkout of this repository, and `bash`, `openssl`, `gzip` and `base64`.

Follow these steps:

1. Write the list of nodes. Copy `no-ssh/nodes.conf.example` to `no-ssh/nodes.conf`, and set the name, the address and the role of each node. Use exactly one `bootstrap` node. The bootstrap node is also a manager. Use an odd number of managers in total (1, 3 or 5):

   ```
   # <name> <ip> <role>
   mke-boot  172.31.0.10  bootstrap
   mke-mgr2  172.31.0.11  manager
   mke-mgr3  172.31.0.12  manager
   mke-wrk1  172.31.0.20  worker
   mke-wrk2  172.31.0.21  worker
   ```

2. Let the network pass the traffic between the nodes. In AWS, the security group must allow all traffic between its members. At the least, it must allow `2377/tcp`, `2378/tcp` and the MKE ports. Also let your machine reach `443/tcp` of the bootstrap node.

3. Go to the directory `no-ssh` of this repository, and generate the user-data. `MKE_URL` is the address that you use to open MKE. The install adds it to the certificate of MKE (`--san`). It is the address of the bootstrap node, or of a load balancer in front of the managers:

   ```sh
   cd no-ssh
   MKE_URL=172.31.0.10 ./gen-userdata.sh nodes.conf out/
   ```

   The directory `out/` has one `<name>.cloud-config.yaml` for each node, the CA, and `admin-creds.txt`. All of these files hold secrets (keys or the admin password). Keep `out/` private.

4. Start every node with its own file as user-data. The nodes can start in any order. Start all of them inside the join window (`JOIN_WINDOW`, default one hour). In AWS:

   ```sh
   aws ec2 run-instances --image-id <ami> --instance-type <type> --subnet-id <subnet> \
     --private-ip-address 172.31.0.10 --security-group-ids <sg> \
     --user-data fileb://out/mke-boot.cloud-config.yaml
   ```

5. Watch the bootstrap node. Its console shows lines that start with `endpoint-install:`. The install is complete when the console shows `endpoint-install: done`. The console shows `controllers-install: controllers ready` just before it. In the AWS tests this took about 7 minutes after the start of the bootstrap node. The other nodes log `endpoint-join: done` when they have joined. The EC2 console shows only the last 64 KB, so read it from time to time:

   ```sh
   aws ec2 get-console-output --instance-id <id> --latest --output text | grep -E 'endpoint-|controllers-install:'
   ```

6. Check the cluster. MKE answers with `OK`, and all nodes are `ready`:

   ```sh
   curl -sk https://<MKE_URL>/_ping
   . out/admin-creds.txt     # sets admin_user and admin_pass
   TOKEN=$(jq -n --arg u "$admin_user" --arg p "$admin_pass" '{username:$u,password:$p}' | curl -sk https://<MKE_URL>/auth/login -d @- | jq -r .auth_token)
   curl -sk -H "Authorization: Bearer $TOKEN" https://<MKE_URL>/nodes | jq -r '.[] | [.Status.Addr,.Spec.Role,.Status.State] | @tsv'
   ```

7. Check the platform controllers (optional). The console of the bootstrap node shows `controllers-install: controllers ready`. To see the Deployments, use the client bundle of MKE (see [Access the cluster](../operations-guide/access-cluster.md)):

   ```sh
   kubectl get deploy -n mke cluster-upgrade-controller
   kubectl get deploy -n system-upgrade system-upgrade-controller machine-config-controller
   ```

   All three Deployments must show `1/1` ready.

8. Remove `out/` or keep it in a safe place. It holds the admin password and keys. The cloud-init copies of the user-data on the nodes also hold secrets. The limits are in the runbook `docs/runbooks/no-ssh-install-endpoint.md` of `bootc-mirantis`.

If the install stops, read the exit code in "Exit codes and behavior on failure". To add a node later, see "Add a node after the install (day 2)".

## Single-node cluster

A cluster can have only the bootstrap node. The steps are the same as in the quick start, with these differences:

1. Write one line in `nodes.conf`. The bootstrap node is the only node, and it is also the only manager:

   ```
   mke-single  172.31.0.10  bootstrap
   ```

2. Open only `443/tcp` from your machine to the node. The node has no peers, so it needs no cluster ports.
3. Generate the user-data as in the quick start. The generator sets `EXPECTED_NODES=1` and `MIN_NODES=1`. It writes an empty allow file.
4. Start the node with its file. The controller does not wait for other nodes, so `JOIN_WINDOW` and `JOIN_GRACE` do not matter. The node is ready when the console shows `endpoint-install: done`.

The controller still starts the join endpoint and stops it again at once. Nothing joins. To add a node later, use the day-2 join (see "Add a node after the install (day 2)").

One manager has no fault tolerance. If the node is lost, the cluster is lost.

What the tests cover:

- The generator accepts a one-node list, and no `write_files` item has a null content (test G58 in `bootc-mirantis`).
- The controller completes the install on a swarm with only the bootstrap node (test F24). MKE is a stub in that test.
- An AWS run (scenario O1) started one node with the user-data of a one-node list. The console showed `endpoint-install: done` about 110 seconds after the start of the MKE install. `/_ping` answered `OK`, and MKE showed one manager that was ready and reachable. After a reboot of the node, `/_ping` answered `OK` again. The controller did not run again, and firewalld and the sshd mask were the same.
- In the same run, the MKE settings had `enable_admin_ucp_scheduling = true`. The node was active, so MKE can schedule workloads on it.

What the tests do not cover: a workload that runs on the node. The run read the setting and did not start a workload.

## Install from an ISO with a kickstart file

The generic ISO has no cloud-init. Use `no-ssh/gen-kickstart.sh` instead of `gen-userdata.sh`. The script takes the same `nodes.conf`. It writes one complete kickstart file for each node (`<name>.ks` by default, see `KS_FILENAME`), the CA and `admin-creds.txt`. The `%post` section of each file writes the same input files as the user-data, and sets firewalld and sshd. The defaults of the script differ from the defaults of `gen-userdata.sh`: `FIREWALLD=off` and `KS_FINISH=reboot`.

1. Write `nodes.conf` as in the quick start. For a cluster with one node, write one `bootstrap` line.
2. Generate the kickstart files. `IMAGE_REF` is the OCI reference of the image on the ISO. `KS_NETWORK=static` needs `KS_PREFIX`, `KS_GATEWAY` and `KS_DNS`:

   ```sh
   cd no-ssh
   MKE_URL=172.31.0.10 IMAGE_REF=<oci reference> \
     KS_PREFIX=24 KS_GATEWAY=172.31.0.1 KS_DNS=172.31.0.2 \
     ./gen-kickstart.sh nodes.conf out/
   ```

3. Give each node its own kickstart file. Name the file `ks.cfg` (for one node, set `KS_FILENAME=ks.cfg`, or rename the file), and put it in the root of a second ISO. Attach the ISO to the node as a second drive. Add `inst.ks=cdrom:/dev/sr1:/ks.cfg` to the kernel arguments of the installer. If the ISO has the volume label `OEMDRV`, Anaconda reads `ks.cfg` from it without this argument.
4. Start the nodes. By default the kickstart ends with `reboot` (`KS_FINISH`). The node restarts with the installation media still attached. Set `KS_FINISH=poweroff` if you want to remove the media before the first start.
5. Watch the console of the bootstrap node, as in the quick start.

You can put the settings in a file and not in the environment. Write one `NAME=value` line for each setting, and pass the file with `-c <file>` (for example `./gen-kickstart.sh -c settings.env nodes.conf out/`). Lines that start with `#` are comments. The script reads the file as text. It does not run the file and does not expand the values. A variable that is set in the environment keeps its value, so the environment overrides the file. The file can hold secrets such as `ADMIN_PASS` and `SWARM_TOKEN`. Keep it private and do not commit it. This is an example:

```sh
MKE_URL=172.31.0.10
IMAGE_REF=<oci reference>
KS_NETWORK=static
KS_PREFIX=24
KS_GATEWAY=172.31.0.1
KS_DNS=172.31.0.2
KS_FILENAME=ks.cfg
```

The kickstart partitions one disk for UEFI. Set `KS_DISK`, `KS_ROOT_MB`, `KS_SWAP_MB` and `KS_VAR_MB` to change the layout. The script locks the root account unless you set `KS_ROOT_PASSWORD_HASH`. The header of `gen-kickstart.sh` lists all settings. The settings of `gen-userdata.sh` (`FIREWALLD`, `DISABLE_SSHD`, `MIN_NODES` and others) work in the same way.

### DHCP network

Set `KS_NETWORK=dhcp` to leave the address to DHCP. The bootstrap node needs a fixed address, because the endpoint, the certificate and `docker swarm init` use it. Give it a DHCP reservation, and write the reserved address in `nodes.conf`. Do not use a node without a reservation as the bootstrap node.

### Day 2 with a kickstart file

To add nodes to a running cluster, use the day-2 mode. It writes the no-touch join input (`/etc/mke3/swarm-join.env`) and the firewalld rules. It uses no certificates. The file `nodes.conf` has the lines `<name> <ip> <manager|worker>`. The role `manager` opens the firewalld services of a manager. The node joins as a worker, and the operator promotes it later. Write `-` as the address of a node that uses DHCP:

```sh
SWARM_TOKEN=<worker token> SWARM_MANAGER=<manager address>:2377 IMAGE_REF=<oci reference> \
  KS_NETWORK=dhcp ./gen-kickstart.sh day2 nodes-day2.conf out-day2/
```

Read the worker token as described in "Add a node after the install (day 2)". The kickstart file holds the token. Remove the file after the nodes join.

For a node with the role `manager`, promote the node after it joins. See [Add a manager](../operations-guide/join-machines-no-touch.md#add-a-manager-join-then-promote).

## Files of the generator

The generator is in the directory `no-ssh/` of this repository.

| Path | Content |
|---|---|
| `no-ssh/gen-userdata.sh` | The generator for cloud-init. It writes the certificates and one cloud-config file for each node. It also has a day-2 mode. |
| `no-ssh/gen-kickstart.sh` | The generator for the ISO. It writes the certificates and one kickstart file for each node. It also has a day-2 mode. |
| `no-ssh/lib-gen.sh` | The functions of both generators: certificates, input checks, firewalld rules. |
| `no-ssh/nodes.conf.example` | An example of the node list. |

## Where the code lives

| Repository | Content |
|---|---|
| `bootc-mke3` (the directory `no-ssh/`) | The generator of the provisioning input and the documents. The generator is operator tooling. It does not go into the image. |
| `bootc-mirantis` | The scripts and the systemd units of the endpoint design. They ship in the image (branch `PRODENG-3894`, runbook `docs/runbooks/no-ssh-install-endpoint.md`). The tests are in `automation/test/no-ssh/`. |

The directory `no-ssh/` has no scripts and no units. The image has them, and the units are enabled. Each unit has a `ConditionPathExists=` on its input file, so a node without input does nothing. The user-data holds only certificates, keys, env files and the firewalld and sshd commands. An image from before the branch `PRODENG-3894` does not work with this generator.

The swarm handshake goes from each node to `<bootstrap>:2377`. The port `2377/tcp` of the bootstrap node must accept connections from all nodes. Swarm does not use `REMOTE_PORT` (default 2378). Swarm uses `2377/tcp`, `7946/tcp+udp` and `4789/udp` between the nodes.

## How it works

1. `gen-userdata.sh` creates a CA, one server certificate for the bootstrap node and one client certificate for each other node. It writes one cloud-config file for each node and an allow file for the endpoint.
2. The bootstrap node runs `mke3-endpoint-install.service` (the controller). The controller runs `docker swarm init`. It writes the worker token to `/run/mke3/join-api/token` and starts `mke3-join-api.service`.
3. `mke3-join-api.service` runs `socat` as an mTLS listener on `REMOTE_PORT` (default 2378). For each connection, `socat` checks that the client certificate has the signature of the CA. Then it runs the handler `/usr/libexec/mke3/join-handler`.
4. Each other node runs `mke3-endpoint-join.service`. The service waits for a random time, then asks the endpoint for the token with `curl`. It retries until the endpoint answers. Then it runs `docker swarm join` and shreds its client key.
5. The controller promotes the nodes that the endpoint served with the role `manager`. It promotes them one after the other and waits until each is Reachable.
6. The controller reads the swarm with two Docker calls for each poll, so the cost does not grow with the square of the node count. It waits until the swarm has `EXPECTED_NODES` healthy nodes. Every minute it logs the nodes that are missing (see below). If `MIN_NODES` is lower, it continues without the missing workers when no new node joined for `JOIN_GRACE` seconds, or when the join time is over.
7. The controller stops the endpoint, closes its port, shreds the server key and rotates the worker token. A stolen token or certificate cannot add a node after this. A node that already joined with it stays in the swarm.
8. The controller checks that each swarm node got its token from the endpoint. The old token is dead at this point, so no node can join between the check and the install. A node that the endpoint never served stops the install with exit code 65. The controller runs this check on every start until the MKE install starts.
9. The controller removes the workers that are down, because MKE waits for them. Then it checks that `MIN_NODES` nodes and all managers are healthy. After a restart of the controller, it first waits until the nodes are healthy. If a removal fails, the controller stops with exit code 1, and the unit starts it again.
10. The controller runs `mirantis/ucp install` and waits until MKE answers and all nodes are healthy.
11. The controller installs the platform controllers (see "Platform controllers"). Then it shreds `install.env` and logs `endpoint-install: done`.

## Platform controllers

After the MKE install, the controller runs `/usr/libexec/mke3/controllers-install` on the bootstrap manager. The script installs three controllers from `/usr/share/mke-controllers/` of the image:

| Controller | Namespace |
|---|---|
| System Upgrade Controller (SUC) | `system-upgrade` |
| `cluster-upgrade-controller` | `mke` |
| `machine-config-controller` | `system-upgrade` |

The script does these steps:

1. It logs in to the MKE API on the node as the admin.
2. It gives SUC the pod privileges and the node scheduling that it needs. It changes the MKE config only when the config does not have these settings. This is the same change as in the Ansible path.
3. It downloads the client bundle to a directory on tmpfs. It removes the bundle when it ends.
4. It runs `kubectl` in the `rancher/kubectl` container image that the image preloaded. It never pulls an image, so an air-gapped network works.
5. It applies the manifests of the image: the CRD and the manifest of SUC, the manifest of `cluster-upgrade-controller` and the manifest of `machine-config-controller`.
6. It waits until all CRDs exist and the three Deployments are ready.

The result is the same as the result of the Ansible path, with the default settings. The pod images are the versions in `/usr/share/mke-controllers/versions.txt`. See [Post-install controllers](install-controllers.md).

The script is idempotent. If it fails, the controller exits with code 1, and the unit starts it again after 30 seconds. The controller shreds `install.env` only after the script succeeds. Until then, the admin password stays on the node.

To skip the controllers, add this line to `install.env` with the generator setting `INSTALL_ENV_EXTRA`:

```sh
MKE_URL=172.31.0.10 INSTALL_ENV_EXTRA='INSTALL_CONTROLLERS=false' ./gen-userdata.sh nodes.conf out/
```

Do not use this install and the Ansible installer on the same cluster. The Ansible installer applies the same controllers again.

## The endpoint

The request is `GET /v1/worker-token?addr=<IPv4>`. The handler returns the token only when all these conditions are true:

1. The common name of the client certificate is in the allow file.
2. The source address of the connection is one of the addresses in the allow file.
3. The `addr` in the request is the source address.
4. The certificate has fewer than `max` earlier requests. The handler counts the requests in a ledger and holds a lock, so parallel requests cannot go over the limit.

Every other request gets 404. The handler ignores all other client input. It never logs the token. The endpoint never serves a manager token. Managers join as workers and the controller promotes them.

The allow file has one line for each client: `<common name> <ip[,ip...]> <role> <max>`. A certificate of one node has one address. A certificate that several workers share has a list. The role in the allow file decides which node the controller promotes. The node cannot claim a role.

### Limits of the unit

`mke3-join-api.service` has no privileges: `DynamicUser`, an empty capability set, `ProtectSystem=strict`, `NoNewPrivileges` and the other settings in the unit file. It reads the token and the allow file through `LoadCredential=`. `max-children=32` limits parallel connections. `RuntimeMaxSec` (`JOIN_WINDOW`, default 3600 s) stops the endpoint if the controller fails. Nothing enables the unit at boot.

## Settings of the generator

Set these in the environment of `gen-userdata.sh`. You can also write them as `NAME=value` lines in a file and pass it with `-c <file>`. The rules of the file are the same as for `gen-kickstart.sh` (see "Install from an ISO with a kickstart file").

| Variable | Default | Meaning |
|---|---|---|
| `WORKER_CERT` | `per-node` | `per-node`: each node has its own certificate. `shared`: all workers share one client certificate and key. Each worker still has its own file, because the file holds the address of the worker (`NODE_IP`). Managers always have their own. |
| `MAX_FETCH` | 5 | Requests that the endpoint accepts for each certificate. For `shared` the limit is `MAX_FETCH` times the number of workers. |
| `JOIN_WINDOW` | 3600 | Seconds until the endpoint stops by itself, and the time the controller waits for the nodes. |
| `MIN_NODES` | all nodes | Nodes (with the bootstrap node) that must join. A lower value lets the install continue without the missing workers. The value must be at least the number of managers plus one. All managers must always join. |
| `JOIN_GRACE` | 300 | Seconds without a new node before the install continues with `MIN_NODES` nodes. |
| `FIREWALLD` | `on` | `on`: firewalld stays on. The `bootcmd` of each node opens the MKE ports of its role. It uses the firewalld services of the image, in the same zones as the Ansible path. The controller opens `REMOTE_PORT` on the bootstrap node (a runtime rule) when it starts the endpoint. It closes the port when it stops the endpoint. `off`: the `runcmd` stops and disables firewalld. |
| `DISABLE_SSHD` | 1 | `1`: the `runcmd` masks `sshd.service` and `sshd.socket`, so the node has no SSH, also after a reboot. `0`: sshd stays as the image has it. Use `0` when you need SSH to troubleshoot. |
| `ADMIN_USER`, `ADMIN_PASS`, `REMOTE_PORT`, `CERT_DAYS`, `MKE_FLAGS` | see the generator | The MKE login, the port of the endpoint, the lifetime of the certificates and the flags of `ucp install`. |
| `USERDATA_WARN_BYTES` | 16384 | The generator warns when a file is larger. AWS EC2 refuses more than 16384 bytes of user-data. Compress the file with `gzip -9 -n` and pass it with `fileb://`. cloud-init reads gzip data. |
| `EXTRA_ALLOW` | empty | More allow-file lines with the role `test`. For tests only. |
| `INSTALL_ENV_EXTRA` | empty | More lines for `install.env` of the bootstrap node. Use `INSTALL_CONTROLLERS=false` to skip the platform controllers. |

## Log lines for missing nodes

Every `REPORT_INTERVAL` seconds (default 60) the controller logs the number of joined nodes and the nodes that are missing. It logs at most 20 lines each time. For each node that is not in the swarm it logs one of these states:

- `has not asked for the token`: the ledger has no request from the address of the node.
- `got the token, has not joined`: the endpoint served the node, but the node is not in the swarm.

The controller also logs the nodes that are in the swarm but not healthy. When the install continues without nodes, the controller logs the same list with a warning.

## Exit codes and behavior on failure

| Script | Exit code | Meaning | Restart by the unit |
|---|---|---|---|
| Controller | 64 | `mirantis/ucp install` failed. | No |
| Controller | 65 | The swarm has more nodes than expected, or a node joined that the endpoint never served. | No |
| Controller | 67 | Too few nodes are healthy, or a promoted manager did not become healthy. | No |
| Controller | 68 | The MKE install was interrupted, and MKE does not answer or is not complete. | No |
| Controller | 1 | The install of the platform controllers failed, or a worker that is down could not be removed. | Yes, after 30 seconds |
| Join client | 66 | The endpoint denied the request (403). | No |
| Join client | 69 | The node is in another swarm. | No |

- On 65 and 67 the controller stops the endpoint and rotates the worker token before it stops. A token that a node or an attacker holds cannot add a node any more. A node that already joined stays in the swarm, and the controller does not remove it. A swarm that lost its quorum cannot rotate the token. The controller then logs `WARNING: the worker token was not rotated`, and it tries the rotation again at its next start.
- Before the cleanup starts, the controller writes a pending file (`/var/lib/mke3/install-abort-pending`). If the node stops in the middle of the cleanup, the next start finishes the cleanup and does not open the endpoint again. The controller writes the final marker (`/var/lib/mke3/install-aborted`) only after the rotation worked. The marker keeps the exit code over a reboot. The controller does not run again until an operator removes the marker or provisions the node again.
- The controller treats workers that are not healthy as missing. When `MIN_NODES` healthy nodes joined and all managers are healthy, the install continues. The controller removes the workers that are not ready from the swarm before the MKE install, because MKE waits for them. A removed worker can join later with the no-touch join.
- After an interrupted MKE install, the controller checks two things: MKE answers on `/_ping`, and the worker agent service of MKE exists. If one is missing, the controller stops with exit code 68.
- The join client keeps the token in a file on tmpfs (`/run/mke3/join-token`) until the node joined. A restart of the script does not ask the endpoint again. After a failed `docker swarm join`, the client leaves the half-joined state and tries again. It logs the error text of `curl` and `docker`. These texts do not contain the token.
- The generator refuses duplicate names and addresses, addresses that are not valid, names with path or shell characters, and numbers out of range. It compares names without case. It refuses the names `ca` and `workers`, because the files of the CA and of the shared worker certificate use them. It warns when the cluster has an even number of managers.
- The generator refuses `REMOTE_PORT` below 1024, because the endpoint runs without privileges. It refuses 2377 and 7946, because Swarm listens on them. It refuses numbers and address octets with a leading zero.
- When the output directory has a CA, the generator reuses it. It stops when the CA expires inside the join window. Remove the `ca` directory or use another output directory.
- The generator writes `admin-creds.txt` so that a shell can source it. Characters of the shell in the password stay as they are.

## What the image has and what you supply

| The image has | You supply in the user-data |
|---|---|
| The controller, the join client, the endpoint handler and their units. | A CA, a server certificate and key for the bootstrap node, and a client certificate and key for each other node. |
| The firewalld services for the MKE ports and for the endpoint port. | The allow file, with the address and the request limit of each node. |
| The MKE images, loaded by `mke-images.service`. The install does not need a binary from a bucket. | `install.env` with the MKE URL and the admin password. |
| The platform controllers: the manifests and the preloaded images in `/usr/share/mke-controllers/`, and the script `controllers-install`. | |
| | The firewalld rules and the sshd mask (`bootcmd` and `runcmd`). |

`gen-userdata.sh` writes all the files in the right column. The admin password and the keys are in the user-data. This is accepted. The limits are in the runbook `docs/runbooks/no-ssh-install-endpoint.md` of `bootc-mirantis`.

## The endpoint does not stay open

The controller closes the endpoint on its own. No operator step is needed in these cases.

- All nodes joined, or `MIN_NODES` nodes joined and no new node came for `JOIN_GRACE` seconds: the install continues, and the controller closes the endpoint.
- Fewer than `MIN_NODES` nodes joined after `JOIN_WINDOW` seconds: the controller closes the endpoint, rotates the worker token and stops with exit code 67.
- The controller itself fails or stops: the unit `mke3-join-api.service` has `RuntimeMaxSec`. systemd stops the endpoint when the time is over, also when the controller is gone.

After exit code 65 or 67, the controller does not run again, also after a reboot. An operator must decide what to do (see "Exit codes and behavior on failure"). The controller does not remove a node that joined with a stolen token. The operator removes it with `docker node rm --force` or provisions the cluster again.

## Add a node after the install (day 2)

The endpoint is closed after the install, so a new node uses the no-touch join of the image (`swarm-join.service`). No SSH is needed.

1. Read the worker token from the MKE API. The call needs an admin login:

   ```sh
   TOKEN=$(jq -n --arg u admin --arg p '<password>' '{username:$u,password:$p}' | curl -sk https://<mke>/auth/login -d @- | jq -r .auth_token)
   curl -sk -H "Authorization: Bearer $TOKEN" https://<mke>/swarm | jq -r .JoinTokens.Worker
   ```

2. Write the list of the new nodes, for example `nodes-day2.conf`. Each line is `<name> <ip> <manager|worker>`. The role `manager` opens the firewalld services of a manager. The node still joins as a worker, and you promote it after the join. The address has no use in this mode. Write `-` if you do not know it.

3. Generate the user-data. `SWARM_MANAGER` is the address of a manager with port 2377:

   ```sh
   cd no-ssh
   SWARM_TOKEN=<worker token> SWARM_MANAGER=<manager address>:2377 \
     ./gen-userdata.sh day2 nodes-day2.conf out-day2/
   ```

   The directory `out-day2/` has one `<name>.cloud-config.yaml` for each node. Each file holds the token. Remove the files after the nodes join. The settings `FIREWALLD` (default `on`) and `DISABLE_SSHD` (default `1`) work as in the install.

   Without the generator, start the node with this user-data. This example is for a worker:

   ```yaml
   #cloud-config
   write_files:
     - path: /run/mke3/swarm-join.env
       permissions: "0600"
       content: |
         SWARM_TOKEN=<worker token>
         SWARM_MANAGER=<manager address>:2377
   ```

4. Start each new node with its own file as user-data.
5. Let the new node reach port 2377 of the manager, and open the MKE ports between the nodes. For a manager, see the ports for a promotion in the [port requirements](../operations-guide/join-machines-no-touch.md#port-requirements).
6. For a node with the role `manager`, promote the node after it joins. See [Add a manager](../operations-guide/join-machines-no-touch.md#add-a-manager-join-then-promote).

For the full procedure, see [Join machines with no-touch join](../operations-guide/join-machines-no-touch.md). For bare metal, see `docs/runbooks/swarm-worker-onboot-join.md` in `bootc-mirantis`. A token that the old user-data holds stays valid until someone rotates it. The rotation after a scale-out is not tested.

## See also

- [Install bootc-mke3](install-bootc-mke3.md): the installer that uses Ansible and SSH.
- [Provisioning](provisioning.md): the registry, the machines and the customisation at provision time.
- [No-touch cluster join](../operations-guide/no-touch-join.md): how the first-boot join of the image works.

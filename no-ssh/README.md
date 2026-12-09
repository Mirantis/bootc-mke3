# POC: install a bootc-mke3 cluster without SSH

This POC installs a cluster from one bootstrap manager. Each other node gets the worker join token from a small mTLS endpoint on the bootstrap node. No node has a Docker API listener, and Docker does not restart.

Earlier versions of this POC had two more designs. In the push design, the bootstrap node called the Docker API of each other node. In the pull design, each other node called the Docker API of the bootstrap node. Both designs left a root-equivalent Docker API open until a close step, and both restarted Docker. They are removed. They are in the history of this repository, in commit `417d108`.

> [!WARNING]
> This POC is not secure. The user-data contains private keys and the MKE admin password. Use the POC only in a test network.

firewalld stays on by default (see `FIREWALLD` in the section "Use"). The runs in `TEST-RESULTS.md` ran with firewalld off, unless the text says otherwise. The runs in `automation/test/no-ssh/` of `bootc-mirantis` ran with firewalld on.

## Layout

| Path | Content |
|---|---|
| `gen-userdata.sh` | The generator. It writes the certificates and one cloud-config file for each node. |
| `lib-gen.sh` | The functions of the generator: certificates, input checks, firewalld rules. |
| `nodes.conf.example` | An example of the node list. |
| `files/` | The scripts and units of the endpoint design (copies of the image files, see "Scripts and units"). |
| `TEST-RESULTS.md` | The results of the runs of the POC and of the image. |

## Where the code lives

| Repository | Content |
|---|---|
| `bootc-mke3` (this directory) | The generator of the provisioning input and the documents. The generator is operator tooling. It does not go into the image. |
| `bootc-mirantis` | The units and scripts of the endpoint design. They ship in the image (branch `PRODENG-3894`, runbook `docs/runbooks/no-ssh-install-endpoint.md`). The tests are in `automation/test/no-ssh/`. |

With an image that has the units, run the generator with `IMAGE_UNITS=1`. The user-data then holds only certificates, keys and env files. The units are enabled in the image. Each unit has a `ConditionPathExists=` on its input file, so a node without input does nothing.

Without the units in the image (an older AMI), run the generator with `IMAGE_UNITS=0` (default). The user-data then also holds the scripts and the units.

The swarm handshake goes from each node to `<bootstrap>:2377`. The port `2377/tcp` of the bootstrap node must accept connections from all nodes. Swarm does not use `REMOTE_PORT` (default 2378). Swarm uses `2377/tcp`, `7946/tcp+udp` and `4789/udp` between the nodes.

## Scripts and units

The scripts and units in `files/` are the POC copy. They run from the user-data with `IMAGE_UNITS=0`. The image copy is in the `bootc-mirantis` repository. It differs in three ways:

- The paths are `/usr/libexec/mke3/*`.
- The units have `ConditionPathExists=` on the input files, and they are enabled in the image.
- The controller sets `RuntimeMaxSec` of the endpoint in a runtime drop-in.

## How it works

1. `gen-userdata.sh` creates a CA, one server certificate for the bootstrap node and one client certificate for each other node. It writes one cloud-config file for each node and an allow file for the endpoint.
2. The bootstrap node runs `mke3-endpoint-install.service` (the controller). The controller runs `docker swarm init`. It writes the worker token to `/run/mke3/join-api/token` and starts `mke3-join-api.service`.
3. `mke3-join-api.service` runs `socat` as an mTLS listener on `REMOTE_PORT` (default 2378). For each connection, `socat` checks that the client certificate has the signature of the CA. Then it runs `files/join-handler.sh`.
4. Each other node runs `mke3-endpoint-join.service`. The service waits for a random time, then asks the endpoint for the token with `curl`. It retries until the endpoint answers. Then it runs `docker swarm join` and shreds its client key.
5. The controller promotes the nodes that the endpoint served with the role `manager`. It promotes them one after the other and waits until each is Reachable.
6. The controller reads the swarm with two Docker calls for each poll, so the cost does not grow with the square of the node count. It waits until the swarm has `EXPECTED_NODES` healthy nodes. Every minute it logs the nodes that are missing (see below). If `MIN_NODES` is lower, it continues without the missing workers when no new node joined for `JOIN_GRACE` seconds, or when the join time is over. It checks that each swarm node got its token from the endpoint. A node that the endpoint never served stops the install with exit code 65.
7. The controller stops the endpoint, shreds the server key and rotates the worker token. A stolen token or certificate is then useless.
8. The controller runs `mirantis/ucp install` and waits until MKE answers and all nodes are healthy.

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

## Use

1. Copy `nodes.conf.example` and set the node names, IP addresses and roles. Use exactly one `bootstrap` node. Every node needs its IPv4 address. The endpoint accepts a request from a node only from that address. The address must be the one that the node uses to reach the bootstrap node.
2. Run `MKE_URL=<mke endpoint> ./gen-userdata.sh nodes.conf out/`.
3. Start each node with `out/<name>.cloud-config.yaml` as user-data. The image must be a cloud image (AMI or QCOW2). The nodes can start in any order and at any time during the join window.
4. Let the network pass the traffic between the nodes. In AWS, the security group must allow `REMOTE_PORT/tcp`, `2377/tcp` and the other MKE ports between the nodes. firewalld stays on by default (see `FIREWALLD`).
5. Read the progress in the console output of the bootstrap node. The admin credentials are in `out/admin-creds.txt`.

Settings for `gen-userdata.sh` (environment):

| Variable | Default | Meaning |
|---|---|---|
| `WORKER_CERT` | `per-node` | `per-node`: each node has its own certificate. `shared`: all workers share one certificate, so their user-data is identical. Managers always have their own. |
| `MAX_FETCH` | 5 | Requests that the endpoint accepts for each certificate. For `shared` the limit is `MAX_FETCH` times the number of workers. |
| `JOIN_WINDOW` | 3600 | Seconds until the endpoint stops by itself, and the time the controller waits for the nodes. |
| `MIN_NODES` | all nodes | Nodes (with the bootstrap node) that must join. A lower value lets the install continue without the missing workers. The value must be at least the number of managers plus one. All managers must always join. |
| `JOIN_GRACE` | 300 | Seconds without a new node before the install continues with `MIN_NODES` nodes. |
| `FIREWALLD` | `on` | `on`: firewalld stays on. The `bootcmd` of each node opens the MKE ports of its role. It uses the firewalld services of the image, in the same zones as the Ansible path. The controller opens `REMOTE_PORT` on the bootstrap node (a runtime rule) when it starts the endpoint. It closes the port when it stops the endpoint. `off`: the `runcmd` stops and disables firewalld. |
| `DISABLE_SSHD` | 1 | `1`: the `runcmd` masks `sshd.service` and `sshd.socket`, so the node has no SSH, also after a reboot. `0`: sshd stays as the image has it. Use `0` when you need SSH to troubleshoot. |
| `IMAGE_UNITS` | 0 | `1`: the image has the scripts and the units (`bootc-mirantis`). The user-data then holds only certificates, keys and env files. `0`: the user-data also holds the scripts and the units. |
| `ADMIN_USER`, `ADMIN_PASS`, `REMOTE_PORT`, `CERT_DAYS`, `MKE_FLAGS` | see the generator | The MKE login, the port of the endpoint, the lifetime of the certificates and the flags of `ucp install`. |
| `EXTRA_ALLOW` | empty | More allow-file lines with the role `test`. For tests only. |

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
| Join client | 66 | The endpoint denied the request (403). | No |
| Join client | 69 | The node is in another swarm. | No |

- On 65 and 67 the controller stops the endpoint and rotates the worker token before it stops. A token that a node or an attacker holds is then useless. A swarm that lost its quorum cannot rotate the token. The controller then logs `WARNING: the worker token was not rotated`.
- A marker file (`/var/lib/mke3/install-aborted`) keeps the exit code over a reboot. The controller does not run again until an operator removes the file or provisions the node again.
- The controller treats workers that are not healthy as missing. When `MIN_NODES` healthy nodes joined and all managers are healthy, the install continues. The controller removes the workers that are not ready from the swarm before the MKE install, because MKE waits for them. A removed worker can join later with the no-touch join.
- After an interrupted MKE install, the controller checks two things: MKE answers on `/_ping`, and the worker agent service of MKE exists. If one is missing, the controller stops with exit code 68.
- The join client keeps the token in a file on tmpfs (`/run/mke3/join-token`) until the node joined. A restart of the script does not ask the endpoint again. After a failed `docker swarm join`, the client leaves the half-joined state and tries again. It logs the error text of `curl` and `docker`. These texts do not contain the token.
- The generator refuses duplicate names and addresses, addresses that are not valid, names with path or shell characters, and numbers out of range. It warns when the cluster has an even number of managers.

## Tests

The tests are in the repository `bootc-mirantis`, directory `automation/test/no-ssh/`. They test the scripts of the image. The directory has local tests (Docker only) and AWS tests. See `automation/test/no-ssh/README.md` in that repository. The results of the runs are in `TEST-RESULTS.md`. The tests of the generator and the AWS tests need a checkout of this repository (`BOOTC_MKE3_DIR`).

The scripts in `files/` are copies of the scripts in `bootc/mke3/static/` of `bootc-mirantis`. The copy in `bootc-mirantis` is the master, and the tests run against it. Update `files/` from it, or the generator with `IMAGE_UNITS=0` puts old scripts in the user-data.

## What the image has and what you supply

| The image has | You supply in the user-data |
|---|---|
| The controller, the join client, the endpoint handler and their units. | A CA, a server certificate and key for the bootstrap node, and a client certificate and key for each other node. |
| The firewalld services for the MKE ports and for the endpoint port. | The allow file, with the address and the request limit of each node. |
| The MKE images, loaded by `mke-images.service`. The install does not need a binary from a bucket. | `install.env` with the MKE URL and the admin password. |
| | The firewalld rules and the sshd mask (`bootcmd` and `runcmd`). |

`gen-userdata.sh` writes all the files in the right column. The admin password and the keys are in the user-data. This is accepted. See "Limits of this design".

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
   TOKEN=$(curl -sk https://<mke>/auth/login -d '{"username":"admin","password":"<password>"}' | jq -r .auth_token)
   curl -sk -H "Authorization: Bearer $TOKEN" https://<mke>/swarm | jq -r .JoinTokens.Worker
   ```

2. Start the new node with this user-data. `SWARM_MANAGER` is the address of a manager with port 2377:

   ```yaml
   #cloud-config
   write_files:
     - path: /run/mke3/swarm-join.env
       permissions: "0600"
       content: |
         SWARM_TOKEN=<worker token>
         SWARM_MANAGER=<manager address>:2377
   ```

3. Let the new node reach port 2377 of the manager, and open the MKE worker ports between the nodes. For firewalld, use the `bootcmd` lines of `gen-userdata.sh`.

For bare metal, see `docs/runbooks/swarm-worker-onboot-join.md` in `bootc-mirantis`. A token that the old user-data holds stays valid until someone rotates it. The rotation after a scale-out is not tested.

## Limits of this design

- The endpoint is open from the start of the controller until the last node joins. During this time, a client certificate can get the worker token. A node that joins late keeps the window open.
- With `WORKER_CERT=shared`, any one of the user-data files gives the same access from any of the worker addresses. The endpoint cannot tell the workers apart. A rogue host must still have the source address of a worker that has not joined.
- The endpoint cannot revoke a single certificate. Use short certificate lifetimes and a short join window.
- If a manager never joins, the controller waits `JOIN_WINDOW`, closes the endpoint and stops with exit code 67. The same happens when fewer than `MIN_NODES` nodes join. A worker that joins after the install continued must use the standard no-touch join.
- A client of the endpoint gets the worker token. A rogue worker could receive tasks and their secrets until the controller rotates the token. The count check finds extra nodes only at the end.
- cloud-init keeps a copy of the user-data on the disk of each node, in `/var/lib/cloud/instance/`. The controller shreds the files in `/etc/mke3`, but it does not remove this copy. The copy of the bootstrap node holds the server key and the admin password. The copy of a worker holds its client key. The keys do not work after the endpoint stops. Remove the copy if your policy requires it.
- The user-data of the bootstrap node still holds the server key and the admin password in plain text. The server key is useless after the close step. The admin password stays valid.
- For bare metal, put the same files in the kickstart `%post`. The scripts and units do not need cloud-init.
- The user-data of every node holds a client key, and the user-data of the bootstrap node holds the server key and the admin password. This is accepted for the POC.
- The generated files must have the node IP addresses before the nodes start. The Terraform AWS module does not set the IP addresses. Create the nodes in two steps, or use static addresses.
- The services do not run the post-install steps (controllers, hardening, calico patch). The services end after `ucp install`.
- If `ucp install` fails, the service stops with exit code 64 and does not restart. Remove the leftover `com.docker.ucp.config` Docker config object before you try again.
- A cluster with two managers loses its quorum if one of them fails. Use three managers or more.

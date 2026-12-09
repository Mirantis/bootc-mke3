# POC: install a bootc-mke3 cluster without SSH

This POC installs a cluster from one bootstrap manager. The POC has three designs. The **endpoint design is the primary design**. The push and pull designs stay in the repository as records of the other options.

- Endpoint design (primary): each other node gets the worker join token from a small mTLS endpoint on the bootstrap node. No node has a Docker API listener, and Docker does not restart.
- Push design: the bootstrap node calls the Docker API of each other node.
- Pull design: each other node calls the Docker API of the bootstrap node.

In the push and pull designs, the bootstrap node closes the Docker API after the join and installs MKE.

> [!WARNING]
> This POC is not secure. The user-data contains private keys and the MKE admin password. In the push and pull designs, a Docker API is a root-equivalent remote channel until the close step. Use the POC only in a test network.

The push and pull designs do not use firewalld. Their user-data disables firewalld on every node. The endpoint design keeps firewalld on by default (see `endpoint/README.md`). The test runs in the sections below ran with firewalld off.

## Layout

| Path | Content |
|---|---|
| `push/` | Push design. The bootstrap node calls the Docker API of each other node. See `push/README.md`. |
| `pull/` | Pull design. Each other node calls the Docker API of the bootstrap node. See `pull/README.md`. |
| `endpoint/` | Endpoint design (primary). Each other node gets the worker token from a small mTLS endpoint on the bootstrap node. See `endpoint/README.md`. |
| `common/` | The code that the designs share: the generator functions, the close script and the Docker socket drop-in. The endpoint design uses only the generator functions. |

## Where the code lives

| Repository | Content |
|---|---|
| `bootc-mke3` (this directory) | The generator of the provisioning input and the documents. The generator is operator tooling. It does not go into the image. |
| `bootc-mirantis` | The units and scripts of the endpoint design. They ship in the image (branch `PRODENG-3894`, runbook `docs/runbooks/no-ssh-install-endpoint.md`). The tests of the endpoint design are in `automation/test/no-ssh/`. |

With an image that has the units, run the generator with `IMAGE_UNITS=1`. The user-data then holds only certificates, keys and env files. The units are enabled in the image. Each unit has a `ConditionPathExists=` on its input file, so a node without input does nothing.

Without the units in the image (an older AMI), run the generator with `IMAGE_UNITS=0` (default). The user-data then also holds the scripts and the units. The push and pull designs always put their scripts and units in the user-data.

## Design choice: push, pull or endpoint

| | Push | Pull | Endpoint |
|---|---|---|---|
| What the nodes call or serve | A Docker API listener on each other node | A Docker API listener on the bootstrap node | A token endpoint on the bootstrap node. No Docker API listener. |
| Client of the call | The bootstrap node | Each other node | Each other node |
| Who runs `swarm join` | The bootstrap node, through the API of the node | The node, with a token from the bootstrap node | The node, with a token from the bootstrap node |
| What a stolen user-data gives | Bootstrap: root on all nodes. Node: only its server key. | Node: root on the bootstrap node. | Node: the worker token while the endpoint is open. Never root. |
| Private key in user-data | Client key on the bootstrap node. Server key on each node. | Server key on the bootstrap node. Client key on each node. | Server key on the bootstrap node. Client key on each node. |
| Limit for one certificate | None | None | Allowed source address and a request limit for each certificate. |
| Docker restarts | On every node, one after the other | On the bootstrap node, once | Never |
| Close step | A restart of Docker on each node, about 25 s for each node | A restart of Docker on the bootstrap node | Stop one service, shred the key, rotate the token |
| Start order of the nodes | The bootstrap node waits for each node. | Any order | Any order, at any time in the join window |
| Node IP addresses known in advance | Required | Required in the current script | Required. The endpoint checks the source address. |
| New component | Close script on each node | Close script on the bootstrap node | `socat` unit and handler on the bootstrap node |
| Who promotes the managers | The bootstrap node | The bootstrap node | The bootstrap node, by the role in the allow file |
| Missing workers | The install fails | The install fails | Optional: continue with `MIN_NODES` nodes. The log names the missing nodes. |

In all designs, the swarm handshake goes from each node to `<bootstrap>:2377`. The port `2377/tcp` of the bootstrap node must accept connections from all nodes. Swarm does not use `REMOTE_PORT` (default 2378). Swarm uses `2377/tcp`, `7946/tcp+udp` and `4789/udp`.

## How the push and pull designs close the Docker API

The Docker daemon keeps its TCP listener until Docker restarts. Other methods do not work:

- Stopping `docker.socket` also stops `docker.service`.
- A second socket unit does not help, because the daemon keeps the file descriptor.

So `mke3-close-docker-api.service` removes the `docker.socket` drop-in and `daemon.json`, shreds the server key and restarts Docker. The push and pull designs close the API before the MKE install. The restart of Docker then does not interrupt MKE containers. The unit waits for `mke-images.service`, because the restart of Docker also restarts that unit.

A promoted manager joins the raft group of the swarm. Docker must not restart on the node before the manager is Reachable. The push and pull designs wait for this. The endpoint design never restarts Docker, but it also waits for each promoted manager.

## Limits of the POC

- The generated files must have the node IP addresses before the nodes start. The Terraform AWS module does not set the IP addresses. Create the nodes in two steps, or use static addresses.
- Until the close step, only the network can limit access to the Docker API.
- The services do not run the post-install steps (controllers, hardening, calico patch). The services end after `ucp install`.
- If `ucp install` fails, the service stops with exit code 64 and does not restart. Remove the leftover `com.docker.ucp.config` Docker config object before you try again.
- The restart of Docker also restarts `mke-images.service`. The unit loads the controller images again. This is harmless.
- A cluster with two managers loses its quorum while one manager restarts. Use three managers or more.
- The user-data still holds the keys and the admin password in plain text. The keys are useless after the close step. The admin password stays valid.
- For bare metal, put the same files in the kickstart `%post`. The scripts and the units do not need cloud-init.
- The designs duplicate a few helper functions in their install scripts.

## Tests that ran

Common:

- `shellcheck` accepts all scripts.
- The cloud-config files of both designs are valid YAML. The decoded files are correct. `openssl verify` accepts all certificates.
- After the move of the shared code to `common/`, the push generator writes the same files as before. All files except the PEM files are identical.

Push design:

- An early version of `bootstrap-install.sh` ran against two `docker:dind` nodes with the real TLS listener settings. Docker rejected a client without a certificate.
- AWS, `ami-0bae17be7e8f11150` (Rocky 9.8, MCR 29.9.2, MKE 3.9.9), us-east-2. Three nodes: one bootstrap, one manager and one worker. firewalld was disabled. No SSH was used.
  - The `docker.socket` drop-in worked. The daemon applied the TLS settings to the TCP socket.
  - The service ended with `bootstrap-install: done` at about 600 seconds after boot. MKE reported two ready, reachable managers and one ready worker. `kubectl get nodes` showed three Ready nodes and 14 Running pods.
- AWS, same AMI. Six nodes: three managers (one is the bootstrap node) and three workers. A small probe machine in the same subnet tried to connect to port 2378 of each node every 10 seconds. The probe wrote each change to its console.
  - Each non-bootstrap node refused connections before the listener started, accepted them for about 1 to 2 minutes, and refused them again after the close step. The port stayed closed at the end on all six nodes. The bootstrap node never accepted connections.
  - The control port 22 stayed open on all nodes.
  - The service ended with `bootstrap-install: done` at about 610 seconds after boot. MKE reported three managers (ready, reachable) and three ready workers. `kubectl get nodes` showed six Ready nodes and 21 Running pods.
- A first run on AWS failed. The script restarted Docker on the new manager less than one second after `docker node promote`. The swarm then had no leader and never recovered. The script now waits until the promoted manager is Reachable before it closes the API.

Pull design:

- `pull-join.sh` ran in two `docker:dind` nodes against a `docker:dind` bootstrap node with a TLS listener. Both nodes joined with a token from the bootstrap node. The script shredded the client keys. The swarm reported the address of each node as the address that the node advertised.
- AWS, same AMI. Six nodes: three managers (one is the bootstrap node) and three workers. The workers and managers started first. The bootstrap node started last. No SSH was used. MKE reported three managers (ready, reachable) and three ready workers. `kubectl get nodes` showed six Ready nodes and 21 Running pods.
  - A small probe machine in the same subnet tried to connect to port 2378 of each node every 5 seconds. The five other nodes never accepted connections. The bootstrap node refused connections before its listener started. It accepted connections from 21:13:30 to 21:13:56, and refused them again after that. The port stayed closed at the end. Port 22 stayed open on all nodes.
  - All five other nodes logged `pull-join: done` between 266 and 271 seconds after their boot. Each node started its join service up to 40 seconds apart, and all nodes joined inside the 26 seconds of the open window.
  - The bootstrap node logged `pull-install: done` at 553 seconds after boot. The console buffer kept only this last line of its log.

Endpoint design:

- The handler ran in a Rocky 9 container (`socat` 1.7.4.1) with the real `curl` client. A client with a valid certificate got the token. These cases got no token:
  - no client certificate
  - a certificate from another CA
  - a certificate that is not in the allow file
  - a wrong source address or a wrong claimed address
  - a wrong path, or an address with injected text

  The limit held for 8 parallel requests. Exactly one of them got the token when one request was left.
- AWS, same AMI. Six nodes: three managers (one is the bootstrap node) and three workers. `WORKER_CERT=per-node`. One worker had the address `any`. This test ran with an earlier version of the design. The version with the address `any` is gone: every node needs an IP address now. I started the worker `poc-wrk2` 5 minutes after the other nodes, to keep the endpoint open. A small probe machine in the same subnet used certificates and sent requests while the endpoint was open:
  - No client certificate: the TLS handshake failed (`curl` exit code 56).
  - Certificate from another CA: the TLS handshake failed.
  - The valid certificate of `poc-wrk2` from the probe address: HTTP 403.
  - A valid certificate with a claimed address that is not its own: HTTP 403.
  - `GET /v1/manager-token`: HTTP 404.
  - A certificate with `max` 3: three times HTTP 200 with a token in the correct format, then HTTP 403.
  - After the controller closed the endpoint, connections to the port were refused (`curl` exit code 7).
- The late node joined inside the window. The endpoint was open from 22:58:54 to 23:04:46. The bootstrap node logged `Docker did not restart during the install` and `done` at 766 seconds after boot. MKE reported three managers (ready, reachable) and three ready workers. `kubectl get nodes` showed six Ready nodes and 21 Running pods. No SSH was used.
- After this run, I changed the endpoint design. The controller now reads the swarm with two Docker calls for each poll. It logs the missing nodes. `MIN_NODES` lets the install continue without workers. I removed the address `any`. The handler accepts a list of addresses for a shared certificate.
- The new handler ran in a Rocky 9 container. A certificate that several workers share got the token only from an address in its list. The claimed address had to be the source address. The old value `any` has no special meaning.
- The new controller code ran against a swarm of three `docker:dind` nodes. The controller promoted a manager. It continued without two missing workers after the grace time, and the log named both of them with their state. It stopped with the code 67 when fewer than `MIN_NODES` nodes joined. It stopped with the code 67 when a manager never joined, although `MIN_NODES` was met. It stopped with the code 65 when the swarm had more nodes than expected. It returned at once when all nodes had joined. One poll with the state checks used 2 Docker calls.
- AWS, same AMI, changed endpoint design. Six nodes in the plan (three managers, three workers), and `MIN_NODES=5` with `JOIN_GRACE=120`. Every node had its own certificate (`WORKER_CERT=per-node`) and a static address. I did not start the sixth node, `poc-wrk3`.
  - The controller promoted both managers one after the other. It logged `5 of 6 nodes joined (minimum 5)` and `missing: poc-wrk3@172.31.0.205 (worker): has not asked for the token`.
  - The endpoint closed about 2 minutes after the fifth node joined. The controller then installed MKE and logged `Docker did not restart during the install` and `done` at 643 seconds after boot.
  - MKE reported three managers (ready, reachable) and two ready workers. `kubectl get nodes` showed five Ready nodes and 19 Running pods. No SSH was used.
  - The probe tests gave the same results as in the earlier run. The 403 for a wrong source address now comes from the address list. The probe saw the endpoint refuse connections after the close.
  - The console buffer did not keep the log line `WARNING: continue with 5 of 6 nodes`. The 2-minute delay before the close and the 5-node install show the behavior.
- The controller exits with an error and does not log `done` if the rotation leaves the token unchanged. The console buffer kept only the last two log lines of the controller, so I did not see the log line about the rotation.

Endpoint design in the image (AMI `ami-0628bf3d448a64521`, dev build 20261207-104, branch `PRODENG-3894` of `bootc-mirantis`, `IMAGE_UNITS=1`):

- First run: failed, and the failure found a defect in the units. Both units were `Type=oneshot` and enabled, so they held `multi-user.target`. `cloud-final.service` runs after `multi-user.target`, so the `runcmd` of the user-data did not run until the join client gave up after about 30 minutes. The `runcmd` disabled firewalld, so firewalld blocked port 2378 and no node could join. A node without join input was not affected. The change to `Type=simple` is in the third commit on the branch. The AMI above does not have this change.
- Second run on the same AMI: the user-data had a `bootcmd` that wrote a `Type=simple` drop-in for both units, ran `daemon-reload` and disabled firewalld. This copies the change for the AMI. Six nodes (three managers, three workers) and one node without any join input, and a probe machine:
  - The units started from the files in the user-data. No script and no unit was in the user-data. The controller logged `all 6 nodes joined and are healthy`, `join endpoint stopped, keys shredded, worker token rotated` and `done`. It logged `Docker did not restart during the install`.
  - MKE reported three managers (ready, reachable) and three ready workers. `kubectl get nodes` showed six Ready nodes and 21 Running pods. No SSH was used.
  - The runtime drop-in for the join window worked: `RuntimeMaxUSec=41min` with `JOIN_TIMEOUT` 2400 plus 60 seconds.
  - The probe gave the same results as before:
    - No certificate, and a certificate from another CA: the handshake failed.
    - A wrong source address, and a wrong claimed address: 403.
    - `/v1/manager-token`: 404.
    - A limit of 3: three tokens, then 403.
    - After the install: the port was closed.
  - SELinux was `Enforcing` on every node. The journal had no `avc: denied` message. The handler ran under `DynamicUser` from `/usr/libexec/mke3`.
  - `rsyslog` was enabled and active on every node (`type=notify`).
  - The node without join input showed `cond=no` and `inactive` for both units. The three scripts were in `/usr/libexec/mke3`.
  - After the install, `mke3-join-api.service` was `failed` with `result=exit-code`, because `socat` exits with 143 on `systemctl stop`. The unit now has `SuccessExitStatus=143`. The AMI does not have this change.
  - The late worker `poc-wrk3` started 170 seconds after the others. It joined before the controller finished. So this run did not test `MIN_NODES` or the grace time.

Endpoint design in the image with the `Type=simple` change (AMI `ami-03eec5da3e2b5e25c`, dev build 20261207-105, `IMAGE_UNITS=1`, no `bootcmd` workaround). Five of six nodes started first: three managers and two workers. A node without join input and a probe machine also started. The sixth node, `poc-wrk3`, started after the controller finished:

- Both join units had `type=simple` and no drop-in. The `runcmd` of the user-data ran at once and disabled firewalld. So the AMI has the change.
- The controller logged `5 of 6 nodes joined (minimum 5)`, then `WARNING: continue with 5 of 6 nodes (minimum 5). No new node joined for 120s.` It stopped the endpoint, shredded the keys and rotated the token. It installed MKE and logged `Docker did not restart during the install` and `done` at 573 seconds after boot.
- MKE reported three managers (ready, reachable) and two ready workers. `kubectl get nodes` showed five Ready nodes and 19 Running pods. No SSH was used.
- After the install, `mke3-join-api.service` was `inactive` with the runtime drop-in. It was not `failed`, so `SuccessExitStatus=143` works.
- The probe gave the same results as before. The endpoint refused connections after the controller stopped it.
- SELinux was `Enforcing` on every node and the journal had no `avc: denied` message. `rsyslog` was enabled and active.
- The node without join input showed `cond=no` for both units, in the early and in the late check.
- The late worker `poc-wrk3` retried every 15 to 20 seconds and got `http code 000`. It had made 73 attempts after 19 minutes and did not join. With the default of 120 attempts, the join service stops after about 35 minutes. That worker must then use the no-touch join. It cannot join through the endpoint.

## Not tested

- Bare metal, vSphere and OpenStack.
- Reboot of a node during the install.
- The post-install controllers and the hardening.
- A rerun of a service after a failure in the middle of the close step.
- The Ansible install path on the new image. Bare metal and kickstart.
- The endpoint design with `WORKER_CERT=shared` on AWS, a controller rerun after a crash, and a cluster with more than six nodes.

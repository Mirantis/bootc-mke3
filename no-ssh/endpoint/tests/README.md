# Tests of the endpoint design

The tests check how the install behaves when something goes wrong. Tier 1 runs on one machine with Docker. Tier 2 runs on AWS.

## Tier 1: local tests (no cloud access)

Build the test images once:

```sh
docker build -t mke3-poc-test:rocky9 tests/
docker build -f tests/Dockerfile.dind -t mke3-poc-dind tests/
```

Run all tests with `tests/run-tier1.sh`. Run one script alone. Run single scenarios with `ONLY="F7 F9"`. Do not run two scripts at the same time. They use the same container names.

| Script | What it tests | Tests |
|---|---|---|
| `generator-input.sh` | `gen-userdata.sh` refuses bad input. Examples: duplicate names or addresses, addresses out of range, names with path or shell characters, bad numbers. It also checks the firewalld and sshd lines of the user-data for each node role. | 38 |
| `handler-abuse.sh` | `join-handler.sh` in Rocky 9 with `socat`. Examples: oversized and stalled requests, header floods, malformed `addr` values, 100 parallel requests, a full disk, a corrupt ledger. | 18 |
| `impostor-server.sh` | The join client against a false endpoint, with real TLS. Cases: a certificate of another CA, a worker certificate (clientAuth only) used as server certificate, and a certificate of the real CA for another address. The client must not send a request and must not join. A control case proves that the client joins a real endpoint. | 4 |
| `controller-faults.sh` | `endpoint-install.sh` on a real swarm in Docker-in-Docker. The test kills the controller (SIGKILL) at each step and starts it again. Other cases: workers and managers stop, unknown and extra nodes join, too few nodes join, the MKE install stops. After each rotation, a spare node tries to join with the old token and must be refused. A stub of `firewall-cmd` checks that the endpoint port is open while the endpoint runs and closed at the end. | 17 |
| `join-client.sh` | `endpoint-join.sh` on a real swarm. Cases: the endpoint answers 403 or 500, the handshake fails, the node is in another swarm, port 2377 is blocked. | 9 |

In `controller-faults.sh`, a stub of `systemctl`, `docker`, `curl` and `firewall-cmd` replaces what the controller needs from the image. The swarm, the joins and the promotions are real. The runner follows the rules of the units (`Restart=on-failure`, `RestartPreventExitStatus`, `ConditionPathExists`).

## Tier 2: AWS tests

`tests/aws/batch1.sh` runs each scenario in its own cluster (one bootstrap node and two workers). The test unit `postcheck.sh` is on each node and prints its state to the console. The script delivers the current scripts and units in the user-data, so the AMI needs no rebuild.

```sh
AMI=ami-... tests/aws/batch1.sh B2 N1 W2 S1
IMAGE_HAS_SCRIPTS=1 AMI=ami-... tests/aws/batch1.sh      # the AMI has the current scripts: the user-data has only the input files
W2_STOP=420 W2_GRACE=420 IMAGE_HAS_SCRIPTS=1 AMI=ami-... tests/aws/batch1.sh W2   # on a slow AMI
tests/aws/teardown.sh
```

| Scenario | Fault | Pass criterion |
|---|---|---|
| B1 | The bootstrap node reboots in the join window and again after the install | The controller continues. `swarm init` does not repeat. A late worker joins. The cluster is healthy after both reboots. |
| B2 | The bootstrap node reboots in the middle of the MKE install | The controller does not report `done` unless MKE is complete (the worker agent service exists). Otherwise it stops with exit code 68. |
| W2 | A worker stops after it joined | The controller continues without it after the grace time, removes it from the swarm and installs MKE. |
| D2 | After the install, two new workers start with the no-touch join. One has the token of before the rotation. The other has the current token, which the harness reads from the MKE API. Both probe port 2378 and port 2377 of the bootstrap node from inside the VPC. | The old token fails. The new token joins, and MKE shows the node ready. Port 2378 is closed. Port 2377 is open. |
| X1 | A node joins the swarm with the worker token and not through the endpoint. A test unit on the bootstrap node prints the token to the console, to model a stolen token. | The controller stops with `nodes that the endpoint never served joined the swarm`, rotates the token and writes the abort marker. A second node with the same token cannot join. |
| W8 | A worker is already in another swarm | The worker stops with exit code 69 and a clear message. The install continues without it. |
| N1 | Port 2377 is blocked for one worker | The worker logs why the join fails, and retries. It does not stop with an error that a restart cannot remove. |
| S1 | The client certificates of two workers are swapped | The endpoint refuses both (403). |
| P1 | None. The default user-data: firewalld on, sshd masked. A test unit prints the state of each node to the console after the install. Then all nodes reboot. | The MKE ports are open in firewalld. Port 2378 is closed. sshd stays masked after the reboot. The cluster is healthy after the reboot. |

The scenarios use the AWS tag `Purpose=PRODENG-3891-poc`. `teardown.sh` removes every instance with this tag and every security group with this tag.

## Results on a built image

AMI `ami-0cc9fc4a8ea393e32` (dev build 20261208-106) has the scripts and units of the branch `PRODENG-3894`. The user-data has only certificates, keys and input files (`IMAGE_HAS_SCRIPTS=1`).

| Scenario | Result |
|---|---|
| B1 | Pass. The controller started again after each reboot of the bootstrap node, and did not run `swarm init` again. The cluster had 1 manager and 2 ready workers after both reboots. |
| B2 | Pass. The controller found the interrupted install, checked MKE, and logged `done`. MKE had 2 ready workers. |
| W2 | Pass on the second run. The worker stopped after it joined. The controller continued with 2 healthy nodes, removed the worker that was down, installed MKE, and logged `done`. |
| W8 | Pass. The worker logged the error for a node in another swarm. The install continued without it. |
| N1 | Pass. The install continued with 2 nodes. The blocked worker kept trying, and it logged no state error. |
| S1 | Pass. The endpoint refused both swapped certificates. The install continued with the bootstrap node only. |

## Results of the day-2 and stolen-token scenarios (D2 and X1)

Both ran on the same AMI with the current scripts in the user-data, with firewalld on and sshd masked.

| Scenario | Result |
|---|---|
| D2, install | Pass. 3 nodes, MKE complete. |
| D2, old token | Pass. The node with the token of before the rotation stayed in the state `inactive`. The unit `swarm-join.service` ended with `Failed to start`. |
| D2, new token | Pass. The harness read the token with `GET /swarm` of the MKE API and a login of the admin, with no SSH. The node joined. MKE listed it as a ready worker. |
| D2, closed port from inside the VPC | Pass. Both new nodes found port 2378 of the bootstrap node closed and port 2377 open. |
| X1, stolen token | Pass. A node joined with the token outside the endpoint. The controller logged `ERROR: nodes that the endpoint never served joined the swarm: 172.31.9.13`, closed the port, logged `worker token rotated` and stopped. `install-aborted` was the only marker file. |
| X1, token after the stop | Pass. A second node with the same token stayed `inactive`. |

Findings from X1:

- The rogue node stays in the swarm as a worker. The controller does not remove it. The docs now say that the operator removes it.
- After the stop, `install.env` stays on the bootstrap node, with the admin password. A copy of it is in the cloud-init files too.
- The log of the join unit has two lines about `ImportCredential`, which this systemd does not know. The lines come from `swarm-join.service` of the image, not from this work. They have no effect on the join.

## Results of the hardening scenario (P1)

P1 ran on the same AMI. The AMI does not have the firewalld change of the controller yet, so the user-data delivered the current scripts and units. The user-data had the defaults: firewalld on and sshd masked. A test unit (`postcheck.sh`) printed the state of each node to the console. Then all nodes rebooted.

| Check | Result |
|---|---|
| Install with firewalld on | Pass. The controller logged `firewalld: port 2378 of the join endpoint is open`, then `is closed` 11 seconds later. All nodes joined, and MKE was complete. |
| MKE ports in firewalld | Pass. The bootstrap node had `mke_manager_external` and `mke_manager_internal` in the zone `public`, and `mke_manager_self` in `trusted`. The workers had the worker services. The zone `public` also had `ssh` and `cockpit`. |
| sshd | Pass. `sshd.service` and `sshd.socket` were `masked` and `inactive` on every node, before and after the reboot. Nothing listened on port 22. |
| Port 2378 after the install | Pass. The endpoint unit was `inactive`, and nothing listened on 2378. |
| Reboot of all nodes | Pass. The boot IDs changed. The controller did not run again. The cluster had 1 manager and 2 ready workers. firewalld and the masks were the same after the reboot. |
| Secrets on the disk | Finding. `/etc/mke3/join/allow` stays on the bootstrap node (names and addresses, no key). The controller shredded the key files, the token and `install.env`. cloud-init keeps copies of the user-data in `/var/lib/cloud/instances/<id>/` and in `/run/cloud-init/`. The copies on the bootstrap node name `join/server-key.pem` and `install/install.env`, so they hold the server key and the admin password. The copies on a worker name its client key. All copies have mode 600. |

The first W2 run did not test the removal of a worker that is down. The AMI booted slower than the fixed delay, and the worker stopped before it joined. That is why `W2_STOP` and `W2_GRACE` exist.

## Defects that the tests found

| # | Defect | Found by | Change |
|---|---|---|---|
| D1 | A worker that is down blocked the controller until the join time was over | F8 | `partial_state` counts healthy nodes. |
| D2 | A node in another swarm reported success and shredded its keys | J4 | The join client checks that the bootstrap node is a manager of its swarm. It stops with exit code 69. |
| D3 | After an interrupted MKE install, the controller skipped the install and looped | F7 | A marker for a finished install. Exit code 68. |
| D4 | Each restart of the join client used one request of the certificate | J6 | The join client keeps the token in a file on tmpfs until it joined. |
| D6 | The handler gave a token when it could not write the ledger | A6 | The handler answers 500. |
| D7 | The handler counted requests of other certificates with a similar name (`a.b` and `axb`) | A8 | An exact comparison. |
| D8 | The generator accepted duplicate names and addresses, and bad numbers | G2 to G26 | Input checks in `lib-gen.sh`. |
| D9 | After a failed install (exit 65 or 67), the worker token stayed valid | F11, F12, F13 | The controller rotates the token before it stops. |
| D10 | A manager that died after its promotion blocked the controller for a fixed 300 seconds | F9 | `PROMOTE_TIMEOUT`. |
| D11 | After a failed `swarm join`, the node was in the state `error`, and every later attempt failed | N1 on AWS, J9 | The join client leaves the state and joins again. |
| D12 | After an interrupted MKE install, MKE answered the ping and the controller reported `done`, but MKE had no worker agent and every worker was down | B2 on AWS, F7b | The controller also checks that the worker agent service exists. |
| D13 | A worker that is down made the MKE install wait, and the install did not finish | W2 on AWS | The controller removes workers that are not ready before it installs MKE. |
| D14 | The generator disabled firewalld on every node and left sshd running, so a no-SSH cluster was less hardened than an Ansible cluster | A review comment | `FIREWALLD=on` and `DISABLE_SSHD=1` are the defaults. The controller opens and closes the endpoint port. |

## Not covered yet

- The rotation of the worker token after a scale-out, without SSH.
- Whether `/run/cloud-init/combined-cloud-config.json` on a day-2 node holds the token. The test unit now counts it (`names-swarm-token`), but no run used it yet.
- A cloud-init that runs the user-data again after a reboot with a new instance ID.
- Clusters with three managers on AWS: the death of a manager candidate before and after its promotion.
- A block of port 2378 for several minutes, and a node with a wrong clock.
- 32 half-open connections against the endpoint (`max-children`).
- Bare metal, and a reboot of a worker in the middle of its join.
- A cluster with more than 6 nodes.

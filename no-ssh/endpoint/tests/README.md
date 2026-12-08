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
| `generator-input.sh` | `gen-userdata.sh` refuses bad input. Examples: duplicate names or addresses, addresses out of range, names with path or shell characters, bad numbers. | 26 |
| `handler-abuse.sh` | `join-handler.sh` in Rocky 9 with `socat`. Examples: oversized and stalled requests, header floods, malformed `addr` values, 100 parallel requests, a full disk, a corrupt ledger. | 18 |
| `controller-faults.sh` | `endpoint-install.sh` on a real swarm in Docker-in-Docker. The test kills the controller (SIGKILL) at each step and starts it again. Other cases: workers and managers stop, unknown and extra nodes join, too few nodes join, the MKE install stops. | 16 |
| `join-client.sh` | `endpoint-join.sh` on a real swarm. Cases: the endpoint answers 403 or 500, the handshake fails, the node is in another swarm, port 2377 is blocked. | 9 |

In `controller-faults.sh`, a stub of `systemctl`, `docker` and `curl` replaces what the controller needs from the image. The swarm, the joins and the promotions are real. The runner follows the rules of the units (`Restart=on-failure`, `RestartPreventExitStatus`, `ConditionPathExists`).

## Tier 2: AWS tests

`tests/aws/batch1.sh` runs each scenario in its own cluster (one bootstrap node and two workers). It delivers the current scripts and units in the user-data, so the AMI needs no rebuild.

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
| W8 | A worker is already in another swarm | The worker stops with exit code 69 and a clear message. The install continues without it. |
| N1 | Port 2377 is blocked for one worker | The worker logs why the join fails, and retries. It does not stop with an error that a restart cannot remove. |
| S1 | The client certificates of two workers are swapped | The endpoint refuses both (403). |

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

## Not covered yet

- Clusters with three managers on AWS: the death of a manager candidate before and after its promotion.
- A block of port 2378 for several minutes, and a node with a wrong clock.
- 32 half-open connections against the endpoint (`max-children`).
- Bare metal, and a reboot of a worker in the middle of its join.
- A cluster with more than 6 nodes.

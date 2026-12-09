# Test results of the POC

These are the runs of the POC and of the image, in time order. Earlier runs used the option `IMAGE_UNITS` of the generator. The option is removed. The image always has the scripts and the units. The tests of the scripts are in `automation/test/no-ssh/` of the repository `bootc-mirantis` (see its `README.md`). The AWS results of those tests are in that README.

## Runs of the endpoint design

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

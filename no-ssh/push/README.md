# Push design

The bootstrap node calls the Docker API of each other node. For the comparison with the pull design, see the [main README](../README.md).

## How it works

1. `gen-userdata.sh` creates a CA, one client certificate and one server certificate for each node except the bootstrap node. It writes one cloud-config file for each node.
2. Each non-bootstrap node gets a TLS listener for its Docker daemon. The listener uses `docker.socket` on the port `REMOTE_PORT` (default 2378). Port 2376 is not usable on managers, because MKE can use it. Swarm does not use `REMOTE_PORT`. Swarm uses `2377/tcp`, `7946/tcp+udp` and `4789/udp`.
3. The bootstrap node runs `mke3-bootstrap-install.service`. The service runs `files/bootstrap-install.sh`.
4. The script runs `docker swarm init`. For each node, the script runs `docker --tlsverify -H tcp://<node>:<port> swarm join`.
5. The script promotes the nodes with the role `manager`. Managers join with the worker token and are then promoted. This is the same as `ansible/tasks/swarm-init-tasks.yml`. The script waits until each promoted manager is Reachable.
6. The script closes the Docker API on each node, one node after the other:
   1. The script waits until the node has the image `mirantis/ucp`.
   2. The script uses the Docker API one last time. It starts a privileged container with `nsenter`. The container starts `mke3-close-docker-api.service` in systemd of the host.
   3. The service waits for `mke-images.service`. Then it removes the `docker.socket` drop-in and `daemon.json`, shreds the server key and restarts Docker.
   4. The script checks that the port refuses connections. Then it waits until the node is Ready. A manager must also be Reachable.
7. The script shreds the client key, the client certificate, the CA and the node list on the bootstrap node.
8. The script runs `mirantis/ucp install` with the same flags as the Ansible installer. Then it waits until MKE answers on `/_ping` and all nodes are Ready.

The bootstrap node creates the join token at run time. The token is never in the user-data.

The script closes the API before the MKE install. The restart of Docker then does not interrupt MKE containers.

## Use

1. Copy `nodes.conf.example` and set the node names, IP addresses and roles. Use exactly one `bootstrap` node.
2. Run `MKE_URL=<mke endpoint> ./gen-userdata.sh nodes.conf out/`.
3. Start each node with `out/<name>.cloud-config.yaml` as user-data. The image must be a cloud image (AMI or QCOW2).
4. Open `REMOTE_PORT/tcp` from the bootstrap node to all other nodes in the network. Open `2377/tcp` from all nodes to the bootstrap node. Open the other MKE ports between the nodes.
5. Read the progress in the console output of the bootstrap node. The service writes its log to the console. The log does not contain the token or the password.
6. The admin credentials are in `out/admin-creds.txt`.

You can set `ADMIN_USER`, `ADMIN_PASS`, `REMOTE_PORT`, `CERT_DAYS` and `MKE_FLAGS` before you run `gen-userdata.sh`.

## Limits of this design

- The remote Docker API is open on each node from the start of the node until the close step.
- The script joins and closes the nodes one after the other.
- A stolen user-data of the bootstrap node gives root on all nodes until the close step.

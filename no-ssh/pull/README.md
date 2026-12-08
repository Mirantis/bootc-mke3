# Pull design

Each other node calls the Docker API of the bootstrap node. For the comparison with the push design, see the [main README](../README.md).

## How it works

1. `gen-userdata.sh` creates a CA, one server certificate for the bootstrap node and one client certificate for each other node. It writes one cloud-config file for each node.
2. The bootstrap node gets a TLS listener for its Docker daemon. The listener uses `docker.socket` on the port `REMOTE_PORT` (default 2378).
3. The bootstrap node runs `mke3-pull-install.service`. The service runs `files/pull-install.sh`. The script runs `docker swarm init`.
4. Each other node runs `mke3-pull-join.service`. The service runs `files/pull-join.sh`:
   1. The script waits until the Docker API of the bootstrap node answers.
   2. The script gets the worker join token with `docker --tlsverify -H tcp://<bootstrap>:<port> swarm join-token -q worker`. The script retries until the bootstrap node has run `docker swarm init`.
   3. The script runs `docker swarm join --advertise-addr <node ip>` on the node.
   4. The script shreds the client key, the client certificate, the CA and the settings file.
5. The bootstrap script waits for each node of its node list, one node after the other. The script finds a node by its address. It promotes the nodes with the role `manager` and waits until each promoted manager is Reachable.
6. The bootstrap script starts `mke3-close-docker-api.service` on its own node. The service waits for `mke-images.service`. Then it removes the `docker.socket` drop-in and `daemon.json`, shreds the server key and restarts Docker.
7. The bootstrap script waits until all swarm nodes are healthy and the port refuses connections.
8. The bootstrap script waits until `mke-images.service` has finished. Then it runs `mirantis/ucp install` with the same flags as the Ansible installer. Then it waits until MKE answers on `/_ping` and all nodes are Ready.

The bootstrap node creates the join token at run time. The token is never in the user-data.

`mke3-pull-install.service` has `Wants=` and no `Requires=` for `docker.service` and `mke-images.service`. The script restarts Docker. A `Requires=` dependency would restart the script together with Docker.

## Use

1. Copy `nodes.conf.example` and set the node names, IP addresses and roles. Use exactly one `bootstrap` node.
2. Run `MKE_URL=<mke endpoint> ./gen-userdata.sh nodes.conf out/`.
3. Start each node with `out/<name>.cloud-config.yaml` as user-data. The image must be a cloud image (AMI or QCOW2). The nodes can start in any order.
4. Open `REMOTE_PORT/tcp` from all other nodes to the bootstrap node. Open `2377/tcp` from all nodes to the bootstrap node. Open the other MKE ports between the nodes.
5. Read the progress in the console output of the bootstrap node. The service writes its log to the console. The log does not contain the token or the password.
6. The admin credentials are in `out/admin-creds.txt`.

You can set `ADMIN_USER`, `ADMIN_PASS`, `REMOTE_PORT`, `CERT_DAYS` and `MKE_FLAGS` before you run `gen-userdata.sh`.

## Limits of this design

- The Docker API of the bootstrap node is open from the start of the node until the close step.
- A stolen user-data of any other node gives root on the bootstrap node until the close step.
- The bootstrap node must know the addresses of the other nodes. It finds each node by the address that the swarm reports for the node.
- The close step restarts Docker on the bootstrap node. A cluster with two managers loses its quorum while the bootstrap node restarts. Use three managers or more.

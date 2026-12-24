# qdb-observability

A self-hosted observability stack for QuasarDB on AWS: one small instance
next to a QuasarDB cluster that stores the cluster's metrics and logs on its
own disk, shows them in Grafana and sends alerts to an SNS topic.

This is a prototype. It runs on Debian 13 and has been tested with QuasarDB
3.14.4 on arm64 (Graviton).

## Design

```
 QuasarDB node (any number)                     monitoring server (one)
+----------------------------------+           +---------------------------+
| qdbd                             |           | Prometheus  :9090         |
|  ^ C API, loopback               |  metrics  |   remote-write receiver   |
| qdb-stats-collector :9471        | --------> |                           |
|  ^ scrape                        |           | Loki        :3100         |
| Grafana Alloy                    |   logs    |                           |
|   host metrics, log files,       | --------> | Grafana     :3000         |
|   qdb_rest /metrics              |           |   dashboards, alerts      |
+----------------------------------+           +------------+--------------+
                                                            | alerts
                                                            v
                                                        SNS topic
```

Every node pushes. The server knows no node, opens no connection to a node
and holds no QuasarDB credential.

## Make a QuasarDB node observable

Two things: install the node component when the node's image is built, and
tell it at deployment where the server is.

### In the image build

Copy the `node/` directory to the build instance and run its installer as
root. From a Packer template:

```hcl
provisioner "shell" {
  inline = ["mkdir -p /tmp/qdb-observability-node"]
}

provisioner "file" {
  source      = "qdb-observability/node/"
  destination = "/tmp/qdb-observability-node"
}

provisioner "shell" {
  inline = ["sudo sh /tmp/qdb-observability-node/install.sh --qdb-version 3.14.4"]
}
```

`--qdb-version` is the QuasarDB version of the node. Leave it out on a host
without `qdbd`, such as a host that only runs `qdb_rest`. The installer adds
Grafana Alloy, the statistics collector and, with `--qdb-version`, the
QuasarDB C API library of that version (36 MB). It enables its services and
starts nothing: without the settings file below the component stays idle.

### At deployment

Write `/etc/qdb-observability/node.env`, for example with cloud-init, and
attach the ingest clients security group of the server to the node:

```yaml
#cloud-config
write_files:
  - path: /etc/qdb-observability/node.env
    content: |
      QDB_OBS_SERVER=10.0.0.10
      QDB_OBS_CLUSTER=production
      QDB_OBS_USER_SECURITY_SECRET_ID=arn:aws:secretsmanager:...
```

| Setting                           | Default                                      | Meaning                                                                                         |
| --------------------------------- | -------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `QDB_OBS_SERVER`                  | required                                     | Address of the monitoring server                                                                |
| `QDB_OBS_CLUSTER`                 | `quasardb`                                   | Value of the `cluster` label                                                                    |
| `QDB_OBS_HOST`                    | the hostname                                 | Value of the `instance` label of metrics and the `host` label of logs                           |
| `QDB_OBS_QDBD`                    | `auto`                                       | Collect from `qdbd`: `true`, `false`, or `auto` when `/usr/bin/qdbd` exists                     |
| `QDB_OBS_REST`                    | `auto`                                       | Collect from `qdb_rest`, likewise                                                               |
| `QDB_OBS_USER_SECURITY_SECRET_ID` | none                                         | Secrets Manager secret that holds the monitoring user's security file                           |
| `QDB_OBS_USER_SECURITY_FILE`      | `/etc/qdb-observability/monitoring-user.key` | The same as a file on the node, used when no secret is set. When it is set, the file must exist |
| `QDB_OBS_CLUSTER_PUBLIC_KEY_FILE` | `/usr/share/qdb/cluster_public.key`          | Public key of a secured cluster                                                                 |
| `QDB_OBS_NODE_URI`                | `auto`                                       | Address of the local node; `auto` reads it from `qdbd.conf`                                     |
| `QDB_OBS_WRITE_PROBE`             | `false`                                      | Also write and remove one entry per scrape and report `qdb_node_writable`                       |

For other paths and ports:

| Setting                        | Default                                 | Meaning                                |
| ------------------------------ | --------------------------------------- | -------------------------------------- |
| `QDB_OBS_REMOTE_WRITE_URL`     | `http://<server>:9090/api/v1/write`     | Where metrics go                       |
| `QDB_OBS_LOKI_URL`             | `http://<server>:3100/loki/api/v1/push` | Where logs go                          |
| `QDB_OBS_QDBD_CONFIG`          | `/etc/qdb/qdbd.conf`                    | Read for `QDB_OBS_NODE_URI=auto`       |
| `QDB_OBS_QDBD_LOG_DIR`         | `/var/log/qdb`                          | Directory of the `qdbd` log files      |
| `QDB_OBS_ROCKSDB_LOG`          | `/var/log/qdb/rocksdb/LOG`              | The RocksDB log                        |
| `QDB_OBS_REST_LOG`             | `/var/log/qdb/qdb_rest.log`             | The `qdb_rest` log file                |
| `QDB_OBS_REST_METRICS_ADDRESS` | `127.0.0.1:40443`                       | Where `qdb_rest` serves `/metrics`     |
| `QDB_OBS_REST_METRICS_SCHEME`  | `https`                                 | `http` for a `qdb_rest` without TLS    |
| `QDB_OBS_COLLECTOR_ADDRESS`    | `127.0.0.1:9471`                        | Where the statistics collector listens |

Reading from Secrets Manager needs the `aws` command on the node and
`secretsmanager:GetSecretValue` on that secret in the node's role.

A node without a key, one where neither setting is given and the default
file does not exist, is read as a cluster that is not secured.

A problem with QuasarDB does not stop the rest. While the key cannot be
read or `qdbd` does not answer, the host metrics and the logs keep flowing
and the node counts as down. The collector reads the key again whenever it
starts: every 15 seconds while the key cannot be read, and after 20 failed
scrapes in a row, about five minutes. A key that was replaced therefore
takes effect by itself.

### The monitoring user

On a secured cluster the collector signs in as a QuasarDB user. That user
needs no privileges. Create it on one node, add its public key to the user
list of every node, and keep the private part in a secret:

```
qdb_user_add -u monitoring --uid 10 --privileges 0 \
  -p /etc/qdb/users.conf -s monitoring-user.key
```

## Decisions

Each decision names the evidence that settled it. "Live" means a command run
against QuasarDB 3.14.4 on Debian 13 (arm64) in AWS.

### QuasarDB metrics: a collector in this repository

`node/files/usr/local/lib/qdb-observability/qdb_stats_collector.py` reads the
statistics of the local node through the QuasarDB C API and serves them in
the Prometheus text format. It is one file and uses the Python standard
library only. The existing `qdb-prometheus-exporter` is not used.

What was measured, live, on the same secured node:

|                           | qdb-prometheus-exporter 3.14.4                     | qdb-stats-collector                |
| ------------------------- | -------------------------------------------------- | ---------------------------------- |
| qdbd stopped              | HTTP 200, empty body; `/health` says ok            | `qdb_up 0`                         |
| qdbd hung (SIGSTOP)       | no timeout is set                                  | `qdb_up 0` after the timeout       |
| Wrong user key            | HTTP 200, empty body                               | `qdb_up 0`, reason in the journal  |
| Scope of one scrape       | every node of the cluster                          | the local node                     |
| Writes to the cluster     | puts, reads and removes a key per node, per scrape | none (a write probe is opt-in)     |
| Installed size            | 210 MB: 19 packages from PyPI, only one pinned     | 36 MB: one file, one shared object |
| Resident memory           | 81 MB                                              | 46 MB                              |
| Time of one scrape        | 140 ms                                             | 18 ms                              |
| Metric names              | no prefix, `total` and `count` removed anywhere    | `qdb_` + the statistic name        |
| `# HELP` / `# TYPE` lines | repeated per sample, help empty                    | one per metric                     |

The first row decides it. A scrape that succeeds with nothing in it leaves
Prometheus' `up` at 1, so a down node is silent. Because the exporter reads
every node in one pass and one unreachable node fails the pass, on a cluster
it goes silent for all nodes at once.

Metric names map one to one onto the statistic names in the QuasarDB
documentation: `requests.total_count` is `qdb_requests_total_count`. Two
kinds of name segment become labels, so that queries can aggregate:
`uid_<n>` becomes `uid="<n>"` and `pipe_<n>` becomes `pipe="<n>"`. A
statistic of type `label` becomes `<name>_info{value="..."} 1`. The collector
adds `qdb_up`, `qdb_collector_statistics` and
`qdb_collector_scrape_duration_seconds`.

The monitoring user needs no privileges: live, a user created with
`--privileges=0` reads every statistic.

### Logs: Grafana Alloy

Promtail reached end of life on 2026-03-02 and Grafana Agent before it.
Alloy is the Grafana agent that is maintained. It also replaces a separate
node_exporter and scrapes the collector, so a node runs one agent.

Its cost, measured live: 413 MB installed and about 250 MB resident.

Three logs are followed, each with its timestamp and level parsed: the
`qdbd` log (text or JSON), the RocksDB `LOG`, whose multi-line entries stay
together, and the `qdb_rest` log. The `qdb-rest` package appends that log to
`/var/log/qdb/qdb_rest.log`; a unit that leaves stdout alone sends it to the
journal. Both places are followed.

### Transport: nodes push

Alloy pushes metrics with Prometheus remote write and logs with the Loki
push API. The server needs no list of nodes and no service discovery, and a
replaced node appears by itself. One security group covers ingestion: the
server deployment creates an "ingest clients" group, and whatever carries
it may push.

The price of pushing is that a host that disappears completely sends
nothing, not even a failure. The "down" alert rules therefore ask which
series were present during the last day and are not present and healthy
now. A node that is removed on purpose is therefore reported as down for a
day.

A node reports only itself: live, with `qdbd` stopped on one of two nodes,
that node reported `qdb_up 0` and the other kept every sample.

The two ingestion ports have no authentication and also serve the query
APIs of Prometheus and Loki. Whoever may push can also read.

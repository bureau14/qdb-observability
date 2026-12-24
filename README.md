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
|  ^ C API, this node only         |  metrics  |   remote-write receiver   |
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

## Requirements

- Packer, OpenTofu or Terraform 1.6 or newer with the AWS provider 6.10 or
  newer, and the AWS CLI v2 with its Session Manager plugin. Python 3.9 or
  newer for the checks in `verify/`. Tested with Packer 1.16, OpenTofu 1.13 and
  Terraform 1.7.
- AWS credentials in the environment, for example `AWS_PROFILE`. The `aws`
  commands below act in the region of the AWS CLI, which must be the region
  of the deployment: check `AWS_REGION` and `AWS_DEFAULT_REGION`.
- An existing VPC with a private subnet. What the subnet has to reach
  differs:
  - The image build downloads packages from the Debian mirrors,
    `apt.grafana.com`, `github.com` and `s3.amazonaws.com`, so it needs a
    route to the internet, for example a NAT gateway.
  - The running server downloads nothing. It calls Secrets Manager and
    Systems Manager, and SNS when an alert topic is set. A route to the
    internet or VPC endpoints for these services will do.
- For notifications, a standard SNS topic. A FIFO topic does not work.
- A machine that can reach the private subnet, for the image build and for
  the browser that opens Grafana: a VPN, or a host inside the VPC.

Account-specific values (VPC, subnet, AMI ids) go into local variable files
that git ignores. Each directory has an `.example` file to copy.

## Build the server image

```
cd packer/monitoring-server
cp local.auto.pkrvars.hcl.example local.auto.pkrvars.hcl   # then edit
packer init .
packer validate .
packer build .
```

The file needs four values: `region`, `vpc_id`, `subnet_id`, and
`ssh_source_cidrs`, the address ranges that Packer connects from. Use the
`/32` of the machine that runs Packer, or else the narrowest range that it
connects from, such as that of your VPN. An empty list, a malformed range
and a range that covers every address are refused. With a valid range that
does not contain your address the build ends in an SSH timeout.

The AWS credentials need the permissions that the Packer documentation
lists for its
[Amazon plugin](https://developer.hashicorp.com/packer/integrations/hashicorp/amazon).

Every build takes the newest Debian 13 image and current Debian packages.
Set `source_ami` to start from one certain Debian image instead.

The build takes about 20 minutes, most of it the snapshot. The image is
named `QuasarDB-Monitoring-Server-<YYYYMMDDhhmmss>`; its id is printed at
the end and written to `packer-manifest.json`.

The image holds Grafana, Prometheus (the long-term support release), Loki
and Grafana Alloy at the versions set in `monitoring-server.pkr.hcl`,
together with the datasources, dashboards and alert rules under `files/`.
`-var architecture=amd64` builds for x86. Only arm64 has been tested.

## Make a QuasarDB node observable

Two things: install the node component when the node's image is built, and
tell it at deployment where the server is.

### In the image build

Copy the `node/` directory to the build instance and run its installer as
root. From a Packer template:

```hcl
provisioner "shell" {
  # Fails when the directory exists, so that nobody can prepare it.
  inline = ["mkdir -m 0700 /tmp/qdb-observability-node"]
}

provisioner "file" {
  # A checkout of this repository next to the template.
  source      = "${path.root}/qdb-observability/node/"
  destination = "/tmp/qdb-observability-node"
}

provisioner "shell" {
  inline = [
    "sudo sh /tmp/qdb-observability-node/install.sh --qdb-version 3.14.4",
    "rm -rf /tmp/qdb-observability-node",
  ]
}
```

`--qdb-version` is the QuasarDB version of the node. Leave it out on a host
without `qdbd`, such as a host that only runs `qdb_rest`. The installer adds
Grafana Alloy, the statistics collector and, with `--qdb-version`, the
QuasarDB C API library of that version (36 MB). It enables its services and
starts nothing: without the settings file below the component stays idle.

Running the installer again updates the installation. When that upgrades
Alloy, the Alloy package restarts a running Alloy. The installer refuses a
host that already has an Alloy configuration or service override of its own,
or an account `qdbobs` that is not a system account without a login shell.
It adds the Grafana package repository to the host, as
`/etc/apt/sources.list.d/grafana.list`.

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

| Setting                           | Default                                      | Meaning                                                                                                                                        |
| --------------------------------- | -------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| `QDB_OBS_SERVER`                  | required, unless both URLs below are set     | Address of the monitoring server                                                                                                               |
| `QDB_OBS_CLUSTER`                 | `quasardb`                                   | Value of the `cluster` label                                                                                                                   |
| `QDB_OBS_HOST`                    | the hostname                                 | Value of the `instance` label of metrics and the `host` label of logs. Unique in the cluster: two hosts with one name mix their data           |
| `QDB_OBS_QDBD`                    | `auto`                                       | Collect from `qdbd`: `true`, `false`, or `auto` when `/usr/bin/qdbd` exists                                                                    |
| `QDB_OBS_REST`                    | `auto`                                       | Collect from `qdb_rest`, likewise                                                                                                              |
| `QDB_OBS_USER_SECURITY_SECRET_ID` | none                                         | Secrets Manager secret that holds the monitoring user's security file                                                                          |
| `QDB_OBS_USER_SECURITY_FILE`      | `/etc/qdb-observability/monitoring-user.key` | The same as a file on the node, used when no secret is set. When it is set, the file must exist                                                |
| `QDB_OBS_CLUSTER_PUBLIC_KEY_FILE` | `/usr/share/qdb/cluster_public.key`          | Public key of a secured cluster                                                                                                                |
| `QDB_OBS_NODE_URI`                | `auto`                                       | Address of the local node, one only; `auto` reads it from `qdbd.conf`, where it can be an address, an interface or a hostname                  |
| `QDB_OBS_WRITE_PROBE`             | `false`                                      | Also write and remove one entry per scrape in the node's local storage and report `qdb_node_writable`. It does not test a write to the cluster |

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

The collector has no authentication, so leave `QDB_OBS_COLLECTOR_ADDRESS` on
the loopback interface. The certificate at `QDB_OBS_REST_METRICS_ADDRESS` is
not verified, because `qdb_rest` makes its own, so that address too belongs on
the node itself.

Changed settings take effect with:

```sh
sudo systemctl restart qdb-observability-node alloy qdb-stats-collector
```

A node without a key, one where neither setting is given and the default
file does not exist, is read as a cluster that is not secured.

A problem with QuasarDB does not stop the rest. While `qdbd` does not answer
or refuses the key, the host metrics and the logs keep flowing and the
collector reports `qdb_up 0`. While the key cannot be read at all, the
collector does not start: there is no `qdb_up`, and `up{job="qdbd"}` is 0.

To see why a node reports nothing:

```sh
systemctl status qdb-observability-node alloy qdb-stats-collector
journalctl -b -u qdb-observability-node -u alloy -u qdb-stats-collector
curl -s http://127.0.0.1:9471/metrics | grep -E '^qdb_(up|collector)'
```

### The key on the node

Reading from Secrets Manager needs the `aws` command on the node and
`secretsmanager:GetSecretValue` on that secret in the node's role. A secret
under a customer managed KMS key also needs `kms:Decrypt` on that key.

The key is read as root at every start of the collector, and handed over as a
copy in memory, `/run/qdb-observability/user-security.key`, that only the
account `qdbobs` and root can read. The copy is removed when the collector
stops. Two things around it are yours to protect:

- A key that is given as a file: make it readable by root only
  (`chmod 0600`). The installer and the collector do not check that.
- The node's role: every process that can reach the instance metadata service
  can use the role, and so read the secret. This component adds no firewall
  rule against that, because it is installed into images whose other programs
  may need the role.

To replace the key, add the new user to QuasarDB, change the secret or the
file, and restart the collector on every node with
`sudo systemctl restart qdb-stats-collector`. Remove the old user after that.
A collector with a working connection does not notice a new key by itself.
Only when the old key is refused does it read the key again: after 20 failed
scrapes in a row, about five minutes. A key that could not be read is tried
again every 15 seconds.

### With another monitoring server

The node component needs nothing else from this repository. It can push to
any Prometheus and Loki:

```
QDB_OBS_REMOTE_WRITE_URL=http://prometheus.example.com:9090/api/v1/write
QDB_OBS_LOKI_URL=http://loki.example.com:3100/loki/api/v1/push
QDB_OBS_CLUSTER=production
QDB_OBS_HOST=node-1
```

Prometheus accepts the metrics only when it runs with
`--web.enable-remote-write-receiver`. The nodes must reach both addresses. No
setting exists for credentials. An `.alloy` file in
`/etc/qdb-observability/alloy.d` is loaded next to the configuration of this
component and can collect more.

### The monitoring user

On a secured cluster the collector signs in as a QuasarDB user. That user
needs no privileges. Create it on one node, add its public key to the user
list of every node, and keep the private part in a secret:

```
qdb_user_add -u monitoring --uid 10 --privileges 0 \
  -p /etc/qdb/users.conf -s monitoring-user.key
```

## Dashboards and alerts

Grafana shows four dashboards in the folder "QuasarDB":

- **Cluster overview**: which nodes are up, requests, sessions, storage,
  memory, RocksDB health, license, and the latest warnings and errors.
- **Node**: one host in depth, QuasarDB statistics and host resources. It
  serves every host that reports; the QuasarDB part stays empty for a host
  without `qdbd`.
- **REST API**: request rates, latencies, errors, sessions and the process.
- **Logs**: every log line, by cluster, host, source and level.

The alert rules are in
`packer/monitoring-server/files/etc/grafana/provisioning/alerting/rules.yaml`:

| Rule                                         | Fires when                                                    |
| -------------------------------------------- | ------------------------------------------------------------- |
| QuasarDB node down                           | A node known during the last day is not up for a minute       |
| Host not reporting                           | A host seen during the last day sent nothing for four minutes |
| QuasarDB REST API down                       | A `qdb_rest` known during the last day is not up for a minute |
| QuasarDB REST API cannot reach the cluster   | The circuit breaker of `qdb_rest` is open                     |
| QuasarDB sessions nearly exhausted           | More than 90% of a node's sessions are in use                 |
| QuasarDB requests failing                    | More than 5% of a node's requests fail                        |
| RocksDB background errors                    | A flush or compaction failed since `qdbd` started             |
| RocksDB slows down writes                    | RocksDB limits the write rate                                 |
| QuasarDB license expires soon                | Fewer than 30 days are left                                   |
| QuasarDB REST API answers with server errors | More than 5% of the answers are 5xx                           |
| Disk space low                               | A filesystem has less than 15% free                           |
| CPU usage high                               | More than 90% for five minutes                                |
| Memory low                                   | Less than 10% available                                       |
| Errors in the QuasarDB log                   | `qdbd` logged a line of level error or above                  |
| Errors in the RocksDB log                    | The RocksDB log has a line of level error or above            |

With `alert_sns_topic_arn` set, every alert and every recovery is published
to that topic. Without it the rules still show their state in Grafana. In
the test, the message for a stopped `qdbd` reached the topic two minutes
after the stop, and the recovery two minutes after the start.

Two things to know about the numbers, both seen on QuasarDB 3.14.4:

- The RocksDB totals for flush and compaction bytes and for background
  errors keep growing between events. The dashboards therefore show a
  read and write rate from other statistics, and "errors or none" where a
  count would mislead.
- `qdbd` reports as used memory everything that is not free, the page cache
  included. The host's "Memory used" is the lower, more useful number.

Dashboards and rules are files in the image. To change one, change the file
and build a new image.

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

Metric names follow the statistic names in the QuasarDB documentation:
`requests.total_count` is `qdb_requests_total_count`. The name gets the prefix
`qdb_`, and every character other than a letter, a digit or `_` becomes `_`.
Two kinds of name segment become labels, so that queries can aggregate:
`uid_<n>` becomes `uid="<n>"` and `pipe_<n>` becomes `pipe="<n>"`. A
statistic of type `label` becomes `<name>_info{value="..."} 1`.

The names therefore do not follow the Prometheus conventions: a counter does
not end in `_total`, a gauge can end in `_count`, and a value keeps the unit
of QuasarDB, which its `# HELP` line names. The mapping is also not
reversible: `a.b` and `a_b` would both be `qdb_a_b`. The first one is then
kept and the other one is counted as skipped.

The collector adds metrics of its own:

| Metric                                  | Meaning                                                                              |
| --------------------------------------- | ------------------------------------------------------------------------------------ |
| `qdb_up`                                | 1 when statistics were read. 0 when none could be read within 8 seconds              |
| `qdb_node_writable`                     | Only with the write probe: 1 when an entry was written and removed                   |
| `qdb_collector_statistics`              | Statistics in this scrape                                                            |
| `qdb_collector_skipped_statistics`      | Statistics that the node lists and this scrape left out; the journal names up to ten |
| `qdb_collector_statistics_truncated`    | 1 when the node lists more than the 100,000 entries that the collector reads         |
| `qdb_collector_scrape_duration_seconds` | Time spent reading                                                                   |

A failed scrape has only `qdb_up`, `qdb_collector_statistics` and
`qdb_collector_scrape_duration_seconds`.

The number of series grows with the QuasarDB users and pipes, because each
one has samples of its own. Where a statistic exists both in total and per
user, the metric holds both, so a sum over it counts twice: select `uid=""`
for the total.

The monitoring user needs no privileges: live, a user created with
`--privileges=0` reads every statistic.

### Logs: Grafana Alloy

Promtail reached end of life on 2026-03-02 and Grafana Agent before it.
Alloy is the Grafana agent that is maintained. It also replaces a separate
node_exporter and scrapes the collector, so a node runs one agent. Its own
metrics are collected as `job="alloy"`: what waits, what was dropped and how
far each log file was read.

Its cost, measured live: 413 MB installed and about 250 MB resident.

Three logs are followed, each with its timestamp and level parsed: the
`qdbd` log (text or JSON), the RocksDB `LOG` and the `qdb_rest` log. The
`qdb-rest` package appends that log to `/var/log/qdb/qdb_rest.log`; a unit
that leaves stdout alone sends it to the journal. Both places are followed,
and a line is in one of them only. Of the journal, the last 12 hours are read
when Alloy starts.

The limits of the parsing:

- An entry without a readable timestamp gets the time it was read at, and one
  without a known level gets `level="unknown"`, or `info` in the RocksDB log.
- Lines that belong together become one entry, up to 128 lines for `qdbd` and
  2000 for RocksDB. A longer entry, or one with a pause of more than 3 seconds
  in it, is split.
- An entry is cut off at 250 KiB, because Loki refuses more than 256 KB.

### Transport: nodes push

Alloy pushes metrics with Prometheus remote write and logs with the Loki
push API. The server needs no list of nodes and no service discovery, and a
replaced node appears by itself. One security group covers ingestion: the
server deployment creates an "ingest clients" group, and whatever carries
it may push.

Prometheus documents its remote-write receiver as meant for specific
low-volume uses, not as a replacement for scraping. This stack relies on it
for one cluster and one small server.

What is lost when something stops:

| Event                                | Metrics                                                                                                                                       | Logs                                                                                        |
| ------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| The server is away, Alloy runs       | Wait on disk and are sent later. The disk buffer is cleaned up every 2 hours, so samples can be lost from then on, and after 8 hours they are | Reading stops until the server is back. Lost only when a file is renamed twice in that time |
| Alloy or the node restarts meanwhile | Samples that were not sent yet are lost                                                                                                       | Up to 10 MiB that was read and not sent is lost                                             |
| Alloy is killed                      | The last seconds can be lost                                                                                                                  | The last lines can be sent twice                                                            |

Log rotation: Alloy follows a file by its path, and reads a renamed file to
its end before it goes on with the new one. It does not look at rotated
copies. What it had not read when a file was renamed while Alloy was stopped
is lost, and so is what a rotation by `copytruncate` cuts off before it was
read. After such a rename, a new file that is already longer than the old
position is read from that position on.

The price of pushing is that a host that disappears completely sends
nothing, not even a failure. The "down" alert rules therefore ask which
series were present during the last day and are not present and healthy
now. A node that is removed on purpose is therefore reported as down for a
day.

A node reports only itself: live, with `qdbd` stopped on one of two nodes,
that node reported `qdb_up 0` and the other kept every sample.

The two ingestion ports have no authentication and also serve the query
APIs of Prometheus and Loki and their operational endpoints. Whoever may
push can also read every metric and log line, and can make Loki flush or
restart.

### Limits of the server

Whoever may push to Prometheus and Loki can also:

- read all metrics and logs, and the configuration of both services;
- push under the name of another node;
- stop Loki through `/ingester/shutdown`, after which systemd starts it
  again, and make it write its buffers to disk through `/flush`.

It cannot delete what is stored: the delete API of Loki is disabled, and the
admin API of Prometheus is off by default.

Prometheus is made to scrape, and its documentation advises against its
remote-write receiver as a general way to collect metrics. Here the
receiver takes the metrics of one cluster's nodes, which is a low volume.
Do not use this server for much more than that.

What arrives late or is too large is lost in these cases, also when the
node still has it:

| Limit                                                            | Set in           |
| ---------------------------------------------------------------- | ---------------- |
| A sample more than three hours older than the newest one         | `prometheus.yml` |
| A log line older than seven days                                 | `config.yml`     |
| A log line over an hour older than the newest one of its stream  | default of Loki  |
| The part of a log line above 256 KB, which is cut off and marked | `config.yml`     |

Prometheus deletes its oldest metrics before their retention ends when it
fills half of the data volume. Loki limits its logs by age only, so the
volume must be large enough for them.

### Alerts: Grafana-managed rules

Grafana evaluates the rules and sends the notifications. One rule engine
covers both Prometheus and Loki queries, the SNS contact point signs with
the instance role, and no further daemon runs on the server.

### Versions

Grafana 13.4.1, Loki 3.7.11 and Alloy 1.23.0 come from the Grafana package
repository. Prometheus 3.13.7, the long-term support line, comes from its
release archive, checked against a SHA-256 that is pinned in the Packer
template.

# Fixture: a small QuasarDB cluster

One or two `qdbd` nodes and one REST instance with a small workload, all of
which push to a monitoring server. A test fixture, not a way to run
QuasarDB. The order of all steps is in the
[main README](../../../README.md#test-fixtures).

- **Input**: `terraform.tfvars`, copied from `terraform.tfvars.example`. It
  needs the two fixture images and the output `ingest` of the monitoring
  server. The region and the credentials come from the environment, for
  example from `AWS_REGION` and `AWS_PROFILE`.
- **Output**: instance ids, addresses and host labels of the nodes and of
  the REST instance, and the cluster URI.
- **Owns**: three instances with their network interfaces, one security
  group, three secrets, and three roles with an instance profile each. The
  state file stays in this directory. The images are not part of it.

A root can also call the directory as a module. It then uses the provider of
that root, and its resources are in the state of that root. When the same root
calls the module of the server, `ingest = module.monitoring_server.ingest`
hands everything over.

## What destroys data

The database is on the root volumes of the nodes. A change of an image, of
`name`, `node_count`, `instance_type`, of a URL or the `push_secret_arn` in
`ingest`, or of a secret of the fixture can replace or restart instances, and a
replaced node starts empty. A new value in the push secret replaces nothing.
A `dns_name` that the server gets later changes the URLs, so it replaces the
nodes too. The first apply of a cluster that was made before the variable
`ingest` existed also replaces its nodes, even with the same server. A `region`
in its `terraform.tfvars` no longer counts, so set `AWS_REGION`.
`tofu destroy` deletes the secrets at once, without a recovery window. Read
the plan before you confirm it.

## Keys

Node 1 makes all keys at its first boot. No key is in the state, in
user-data or in an image.

| Secret            | Holds                                                                 | Written by | Read by       |
| ----------------- | --------------------------------------------------------------------- | ---------- | ------------- |
| `node_keys`       | Cluster private and public key, user list, key of the monitoring user | node 1     | every node    |
| `client_keys`     | Cluster public key, keys of the users `qdb_rest` and `workload`       | node 1     | REST instance |
| `monitoring_user` | Key of the monitoring user, in the form that the node component wants | node 1     | every node    |

When `monitoring_user` is replaced, node 1 fills the new secret from
`node_keys`. The other two belong together. Replace both, and every instance
is replaced with new keys:

```
tofu apply -replace=aws_secretsmanager_secret.node_keys \
  -replace=aws_secretsmanager_secret.client_keys
```

In a root that calls the directory as a module, put `module.<name>.` in front
of both addresses.

## When an instance does not come up

The first boot waits up to 15 minutes for its keys. When it fails, `qdbd` or
`qdb_rest` does not start, and the host metrics and logs still arrive. The
reason is in the journal of the instance:

```
journalctl -u qdb-fixture
```

A reboot tries again, with the same keys. The workloads log to
`qdb-fixture-workload-direct` and `qdb-fixture-workload-rest`.

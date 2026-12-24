# Fixture: a REST API image

Debian 13 with `qdb_rest`, the node component of this repository and two
small workloads. A test fixture, built plainly and without hardening. The
order of all steps is in the
[main README](../../../README.md#test-fixtures).

- **Input**: `local.auto.pkrvars.hcl`, copied from the `.example` file.
  `ssh_source_cidrs` must not be empty or cover every address.
- **Output**: an image and its snapshot. The id is printed at the end and
  written to `packer-manifest.json`. Nothing removes them by itself.
- **At boot** an instance needs `/etc/qdb-fixture/fixture.env`, which
  `fixtures/opentofu/cluster` writes. Without it `qdb-fixture.service` fails
  and `qdb_rest` does not start.

`workload-direct` inserts and reads with `qdbsh`, `workload-rest` queries
through the REST API and sends one query in thirty that fails on purpose.
Both run as the user `qdbworkload`. `workload-rest` does not check the
server's certificate, which is tolerable on the loopback address only.

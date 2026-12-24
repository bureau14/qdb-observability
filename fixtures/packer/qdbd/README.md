# Fixture: a QuasarDB node image

Debian 13 with `qdbd` and the node component of this repository. A test
fixture, built plainly and without hardening. The order of all steps is in
the [main README](../../../README.md#test-fixtures).

- **Input**: `local.auto.pkrvars.hcl`, copied from the `.example` file.
  `ssh_source_cidrs` must not be empty or cover every address.
- **Output**: an image and its snapshot. The id is printed at the end and
  written to `packer-manifest.json`. Nothing removes them by itself.
- **At boot** an instance needs `/etc/qdb-fixture/fixture.env`, which
  `fixtures/opentofu/cluster` writes. Without it `qdb-fixture.service` fails
  and `qdbd` does not start.

The image holds no key. The last build step, `scripts/check-image.sh`, fails
the build when a key, a user list or data of the build instance is left.

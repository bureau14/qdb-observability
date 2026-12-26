# monitoring-server

One QuasarDB monitoring server in an existing VPC. The
[README of the repository](../../../README.md) explains how to build the
image, what each setting does later, and how to protect and remove the
server.

```hcl
module "monitoring_server" {
  source = "github.com/bureau14/qdb-observability//terraform/modules/monitoring-server"

  vpc_id    = "vpc-xxxxxxxxxxxxxxxxx"
  subnet_id = "subnet-xxxxxxxxxxxxxxxxx"

  ui_ingress_cidr = "10.0.0.10/32"
}
```

It needs OpenTofu or Terraform 1.6 or newer and the AWS provider 6.10 or
newer. Set an upper bound for the provider in your root.

## Inputs

| Name                            | Type          | Default        | Meaning                                                                                                                  |
| ------------------------------- | ------------- | -------------- | ------------------------------------------------------------------------------------------------------------------------ |
| `name`                          | `string`      | see right      | Prefix of every `Name` tag, `"qdb-observability"` by default. Must not change later. A second server needs its own       |
| `ami_ssm_parameter_name`        | `string`      | see right      | SSM parameter with the id of the image, `"/qdb/observability/server/ami-id"` by default. Not read when `ami_id` is set   |
| `ami_id`                        | `string`      | `""`           | A certain monitoring server image, in place of the last one built                                                        |
| `vpc_id`                        | `string`      | required       | Existing VPC                                                                                                             |
| `subnet_id`                     | `string`      | required       | Existing private subnet with a route to the AWS APIs                                                                     |
| `private_ip`                    | `string`      | `""`           | Fixed address of the server. Empty lets AWS choose                                                                       |
| `dns_name`                      | `string`      | `""`           | Name for the server in every URL and in the certificate. You make the DNS record. Set it before the first cluster pushes |
| `instance_type`                 | `string`      | `"t4g.medium"` | Must have the architecture of the image                                                                                  |
| `instance_enabled`              | `bool`        | `true`         | `false` removes the instance and keeps everything else                                                                   |
| `root_volume_size_gb`           | `number`      | `16`           | At least the size of the root snapshot of the image                                                                      |
| `data_volume_size_gb`           | `number`      | `20`           | Volume for Grafana's database and the newest metrics and logs                                                            |
| `data_volume_iops`              | `number`      | `3000`         | From 3000 to 80000                                                                                                       |
| `data_volume_throughput_mibps`  | `number`      | `125`          | From 125 to 2000                                                                                                         |
| `bucket_name`                   | `string`      | `""`           | Existing bucket that no other running monitoring server uses. Empty creates one                                          |
| `metrics_retention_days`        | `number`      | `30`           | From 1 to 3650                                                                                                           |
| `logs_retention_days`           | `number`      | `30`           | From 1 to 3650                                                                                                           |
| `ui_ingress_cidr`               | `string`      | `""`           | IPv4 CIDR that may open Grafana                                                                                          |
| `ui_ingress_prefix_list_id`     | `string`      | `""`           | Prefix list that may open Grafana                                                                                        |
| `ui_ingress_security_group_id`  | `string`      | `""`           | Security group whose members may open Grafana                                                                            |
| `ingest_ingress_cidr`           | `string`      | `""`           | IPv4 CIDR that may reach the push port                                                                                   |
| `ingest_ingress_prefix_list_id` | `string`      | `""`           | Prefix list that may reach the push port                                                                                 |
| `kms_key_arn`                   | `string`      | `""`           | Customer managed key for both volumes, the secrets and a created bucket                                                  |
| `permissions_boundary_arn`      | `string`      | `""`           | Permissions boundary of the instance role                                                                                |
| `alert_sns_topic_arn`           | `string`      | `""`           | Standard SNS topic for alerts                                                                                            |
| `tags`                          | `map(string)` | `{}`           | Tags for every resource that can carry them. `Name` is ignored                                                           |

The five ingress settings and `bucket_name` must be known at plan time, because
they decide which resources exist. Create a prefix list, a security group or a
bucket that you pass in an earlier apply. A bucket can also be in the same root:
give it a fixed name with `bucket`, and pass `aws_s3_bucket.<name>.bucket`. That
value is known at plan time, and the server then waits for the bucket.

## Bucket

The bucket holds the metrics and the logs. The newest, up to about an hour and a
half of them, are on the data volume only, until the server uploads them. While
the bucket is out of reach it is everything since the outage began. The README of
the repository says
[what a lost or a replaced server costs](../../../README.md#what-a-lost-or-a-replaced-server-costs)
and [what a bucket of your own needs](../../../README.md#the-bucket). A `destroy`
fails while a bucket that the module created holds objects, so keep to the
[order of a removal](../../../README.md#remove).

## Data volume

The EBS volume holds Grafana's database, with its users, permissions, silences
and the dashboards that somebody made by hand, and the newest metrics and logs.
It ties the server to the availability zone of the subnet. Nothing backs it up:
with the volume the database is lost, while a new server with an empty volume
shows the metrics and logs of the bucket again. The README of the repository has
[the whole list](../../../README.md#the-data-volume).

A volume can grow but not shrink. The default of `data_volume_size_gb` was 50
before the metrics and logs moved to the bucket. A deployment from that time that
never set it must set 50 before it takes this version, or the `apply` fails.

## The image

By default the module runs the last image that
`packer/monitoring-server/build.sh` built in the account and region of its
provider. The script writes the image's id to an SSM parameter, which a plan
reads unless `ami_id` is set or `instance_enabled` is `false`. Without it the
plan stops with
`reading SSM Parameter (/qdb/observability/server/ami-id): couldn't find resource`:
no image was recorded under this name in this account and region. Usually none
was built there, or the build could not write the parameter and said so.
[Build the image](../../../README.md#build-the-server-image) first, or set
`ami_id`.

When the plan stops with `Your query returned no results`, the image that the
parameter or `ami_id` names is not in this region or was removed.

After another build, the next apply replaces the instance, whatever else it
changes. The data volume, the bucket and the address stay. To decide yourself
when that happens, set `ami_id`. It must be known at plan time.

Whoever may write the parameter chooses the image that the next apply runs, with
the role of the server, its secrets and its data. The module does not check who
owns the image. So allow `ssm:PutParameter` on it only to those who build the
image, or set `ami_id`.

**Do not put a `depends_on` on the module call.** When anything in the
dependency changes, even a tag, the parameter is read only during the apply.
The plan then does not know the image, and the instance is replaced although
the image is the same. Pass references instead, such as the subnet id from
your network module, or set `ami_id`.

## Access

People open Grafana on port 443, from the sources that a `ui_ingress` setting
names. Nodes push on port 8443. A node that pushes needs the group
`ingest_client_security_group_id` or
[two rules for a group of its own](../../../README.md#at-deployment), the policy
`push_policy_arn` on its role, and `push_secret_arn` in its settings.

The output `ingest` is one object with all of this, to hand to the
configuration of a cluster: `server_address`, `remote_write_url`,
`loki_push_url`, `security_group_id`, `ingest_client_security_group_id`,
`push_secret_arn` and `push_policy_arn`. `server_address` is the `dns_name`, or
the private address without one. To read the object from another root through
`terraform_remote_state`, declare it as an output of your root, because only
those are visible there. Whoever reads the outputs that way can read the whole
state. Where that is too much, write the object with `jsonencode` into an SSM
parameter of the type `String` from your root, and read it in the other root
with `jsondecode` from the attribute `insecure_value` of the data source
`aws_ssm_parameter`. The object holds no secret, and the attribute `value` would
hide it in every plan. The README of the repository says
[what to do with each value](../../../README.md#at-deployment).

The server signs its certificate with a CA of its own, which browsers do not
know. The README of the repository shows how to
[trust it or replace it](../../../README.md#trust-the-certificate-of-the-server).
No value of a secret is in the state: the module creates the three secrets
empty, and the server fills them at its first boot.

## Outputs

| Name                              | Meaning                                                            |
| --------------------------------- | ------------------------------------------------------------------ |
| `instance_id`                     | The instance, null while it is disabled                            |
| `private_ip`                      | The address of the server                                          |
| `grafana_url`                     | Where Grafana answers                                              |
| `remote_write_url`                | Where nodes push metrics                                           |
| `loki_push_url`                   | Where nodes push logs                                              |
| `security_group_id`               | The group of the server                                            |
| `ingest_client_security_group_id` | The group whose members reach the push port                        |
| `admin_secret_arn`                | The secret with the Grafana admin password                         |
| `tls_secret_arn`                  | The secret with the server's own CA, or with your certificate      |
| `push_secret_arn`                 | The secret with the push token and the CA certificate              |
| `push_policy_arn`                 | The policy that lets a node read that secret                       |
| `ingest`                          | All that a cluster needs, in one object, see "Access"              |
| `data_volume_id`                  | The volume with Grafana's database and the newest metrics and logs |
| `bucket_name`                     | The bucket, created or passed in                                   |
| `iam_role_name`                   | The role of the instance                                           |

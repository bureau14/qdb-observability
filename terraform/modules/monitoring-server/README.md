# monitoring-server

One QuasarDB monitoring server in an existing VPC. The next section goes from
nothing to a first sign-in. The [README of the repository](../../../README.md)
explains what the server does, what each setting does later, and how to
protect and remove the server.

## From nothing to a first sign-in

There is no ready image to download. You build one in your own AWS account,
and the module finds it there.

You need git, Packer, Python 3.9 or newer, the AWS CLI v2, and OpenTofu or
Terraform 1.6 or newer; `terraform` works in place of `tofu` below. In AWS you
need a VPC with a private subnet that has a route to the internet, such as a
NAT gateway. The machine that you work on must reach addresses in that subnet,
through a VPN for example.
[Requirements](../../../README.md#requirements) has the details.

Credentials come from the environment, for example from `AWS_PROFILE`. Do all
steps in one shell with the region set:

```sh
export AWS_REGION=us-east-1
```

### 1. Build the image

Once for each account and region:

```sh
git clone https://github.com/bureau14/qdb-observability.git
cd qdb-observability/packer/monitoring-server
./build.sh -var vpc_id=vpc-xxxxxxxxxxxxxxxxx -var subnet_id=subnet-xxxxxxxxxxxxxxxxx \
  -var 'ssh_source_cidrs=["10.0.0.10/32"]'
```

`ssh_source_cidrs` holds the address that Packer connects from: that of your
machine, as the subnet sees it. The build takes about 20 minutes. The script
writes the id of the image to the SSM parameter
`/qdb/observability/server/ami-id`, where the module reads it.
[Build the server image](../../../README.md#build-the-server-image) says more.

### 2. Deploy the server

Make a new directory for your own root, outside the clone, with this `main.tf`:

```hcl
terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.10, < 7.0"
    }
  }
}

# The region comes from AWS_REGION.
provider "aws" {}

module "monitoring_server" {
  source = "github.com/bureau14/qdb-observability//terraform/modules/monitoring-server?ref=master"

  vpc_id    = "vpc-xxxxxxxxxxxxxxxxx"
  subnet_id = "subnet-xxxxxxxxxxxxxxxxx"

  # Who may open Grafana. Without a source nobody can.
  ui_ingress_prefix_list_id = "pl-xxxxxxxxxxxxxxxxx"
}

# A root shows only what it declares. The commands below read these five.
output "grafana_url" {
  value = module.monitoring_server.grafana_url
}

output "admin_secret_arn" {
  value = module.monitoring_server.admin_secret_arn
}

output "push_secret_arn" {
  value = module.monitoring_server.push_secret_arn
}

output "instance_id" {
  value = module.monitoring_server.instance_id
}

output "bucket_name" {
  value = module.monitoring_server.bucket_name
}

# For the clusters, see "Access".
output "ingest" {
  value = module.monitoring_server.ingest
}
```

For one address range, set `ui_ingress_cidr = "10.0.0.10/32"` in place of the
prefix list.

The module creates an S3 bucket for the metrics and logs, and a data volume of
20 GiB for Grafana's database and the newest of them. To use a bucket that you
have, set `bucket_name`, see [Bucket](#bucket). A bucket that the module created
has to be emptied before a removal, see [Removal](#removal). Then:

```sh
tofu init
tofu apply
```

When the plan stops with
`reading SSM Parameter (/qdb/observability/server/ami-id): couldn't find resource`,
no image was recorded in this account and region: do step 1 there, or see
[The image](#the-image) when you did.

### 3. Sign in

The server fills its secrets a minute or two after the start, and Grafana
answers after two to three minutes. Until then the commands fail; repeat them.

The server signs its certificate with a CA of its own, which your browser does
not know. This gets the certificate of that CA and checks that Grafana
answers:

```sh
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(tofu output -raw push_secret_arn)" |
  python3 -c 'import json, sys; sys.stdout.write(json.load(sys.stdin)["ca"])' \
  > ca.crt
curl --fail --cacert ca.crt "$(tofu output -raw grafana_url)/api/health"
```

Import `ca.crt` into the browser before you sign in, so that the password goes
to this server and to no other.
[Trust the certificate of the server](../../../README.md#trust-the-certificate-of-the-server)
says what that means, and how to use a certificate of your own.

This prints the password of the user `admin`, so do not run it where the
terminal is recorded or shared:

```sh
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(tofu output -raw admin_secret_arn)"
```

Open the address that `tofu output -raw grafana_url` prints, and sign in. The
folder "QuasarDB" has the dashboards. Until a cluster pushes, see
[Access](#access), only those for nodes and logs show something: the server
itself, as the cluster `monitoring`. When Grafana does not answer after five
minutes, see
[Check that the server is ready](../../../README.md#check-that-the-server-is-ready).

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
| `data_volume_iops`              | `number`      | `3000`         | From 3000 to 80000, at most 500 per GiB of the volume. 3000 always works                                                 |
| `data_volume_throughput_mibps`  | `number`      | `125`          | From 125 to 2000, at most 0.25 per IOPS. Some releases of the AWS provider refuse more than 1000                         |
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

## Versions

There are no releases. `?ref=master` is the newest state of the module. To stay
on one state, put the full id of a commit there: `?ref=<commit>`.

- `tofu init` downloads the module once and then keeps it, also when `master`
  has moved on. `tofu init -upgrade` gets the present one, and newer providers
  within your bounds. A directory without `.terraform`, such as a fresh
  checkout in CI, always gets the present one. Two machines can therefore work
  with different states of `master`, but not of a commit.
- The image does not follow the module. The module and the image can be of
  different commits, and are only tested together at the same one. After an
  upgrade of the module, build the image again from the same commit, and then
  apply.

The first command shows the commit of the module, by the name of the module
call. The second shows the commit of the image that the server runs:

```sh
git -C .terraform/modules/monitoring_server rev-parse HEAD
aws ec2 describe-images --query "Images[0].Tags[?Key=='GitCommit'].Value" \
  --output text --image-ids "$(aws ec2 describe-instances \
    --instance-ids "$(tofu output -raw instance_id)" \
    --query 'Reservations[0].Instances[0].ImageId' --output text)"
```

To fix both, set `?ref=<commit>` and the `ami_id` of an image that was built
from that commit.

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

The module of your cluster can receive it in a variable with what a node needs:

```hcl
variable "ingest" {
  description = "Where and how to push: the ingest output of the monitoring server."
  type = object({
    remote_write_url                = string
    loki_push_url                   = string
    ingest_client_security_group_id = string
    push_secret_arn                 = string
    push_policy_arn                 = string
  })
}
```

`server_address` and `security_group_id` are strings too. Add them to the type
when your cluster uses them, for example `security_group_id` for rules of its
own.

Two examples hand the object to the test cluster of this repository, with
nothing copied by hand:

- [`server-and-cluster`](../../examples/server-and-cluster/main.tf): both in one
  root.
- [`cluster-from-remote-state`](../../examples/cluster-from-remote-state/main.tf):
  the cluster in a root of its own, which reads the state of the server.

The server signs its certificate with a CA of its own, which browsers do not
know. The README of the repository shows how to
[trust it or replace it](../../../README.md#trust-the-certificate-of-the-server).
No value of a secret is in the state: the module creates the three secrets
empty, and the server fills them at its first boot.

## Removal

The order matters:

1. Remove the clusters. A node that still carries the ingest clients group, a
   role that still has the push policy, or a rule of another group in the same
   VPC that names the server's group makes `tofu destroy` fail, and only after it
   has deleted a part of the server. In one root with the clusters, leave this
   step out: the `tofu destroy` of step 4 removes them before the server.
2. Set `instance_enabled = false` in the module call and run `tofu apply`. A
   server that runs goes on writing into its bucket, once more when it stops.
3. Empty the bucket that the module created. **Not when another server has taken
   it over**, and not when you want to keep the metrics and logs:

   ```sh
   aws s3 rm "s3://$(tofu output -raw bucket_name)" --recursive
   ```

   Leave this command out for a bucket of your own that you passed in. The
   module never deletes that one.

4. Run `tofu destroy`. It deletes the data volume with Grafana's database, the
   secrets and the bucket that the module created. While that bucket holds
   objects, it fails there, after the volume and the secrets are gone.

To keep a bucket that the module created, read
[Remove](../../../README.md#remove) before step 2: it takes other steps. That
section also says what to delete in a bucket of your own, and has the commands
for the images and the SSM parameter, which stay.

## With CloudFormation

The template
[`monitoring-server.yaml`](../../../cloudformation/monitoring-server.yaml)
creates the same server, see
[Deploy the server](../../../README.md#cloudformation). In place of the object
`ingest` it exports its outputs, and
[`consumer.yaml`](../../../cloudformation/examples/consumer.yaml) is a stack
that plugs in with them. Exports have limits:

- They work only within one account and region.
- An exported value cannot change or go away while a stack imports it. That
  includes the URLs, so a new `dns_name` takes
  [more steps](../../../README.md#a-new-dns-name-while-clusters-are-connected).
- A nested stack cannot use them well, see
  [As a nested stack](../../../README.md#as-a-nested-stack).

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

# qdb-observability

A self-hosted observability stack for QuasarDB on AWS: one small instance
next to a QuasarDB cluster that stores the cluster's metrics and logs in an S3
bucket, shows both in Grafana and sends alerts to an SNS topic.

This is a prototype. It runs on Debian 13 and has been tested with QuasarDB
3.14.4 on arm64 (Graviton).

## Design

```
 QuasarDB node (any number)                     monitoring server (one)
+----------------------------------+           +---------------------------+
| qdbd                             |           | nginx                     |
|  ^ C API, this node only         |  metrics  |   :8443 pushes            |
| qdb-stats-collector :9471        |  and logs |     -> Mimir, Loki        |
|  ^ scrape                        | --------> |                           |
| Grafana Alloy                    |   https,  |   :443 people             |
|   host metrics, log files,       |   token   |     -> Grafana            |
|   qdb_rest /metrics              |           |        dashboards, alerts |
+----------------------------------+           +-----+-------------+-------+
                                                     | metrics,    | alerts
                                                     v logs        v
                                                 S3 bucket     SNS topic
```

Every node pushes. The server knows no node, opens no connection to a node
and holds no QuasarDB credential.

On the server only nginx can be reached from outside. It ends TLS on both
ports. A push needs a token and can do nothing but push; Grafana has its own
sign-in. The server makes the token and a certificate by itself and hands the
nodes what they need through a secret.

## What is in this repository

| Path                                    | What it is                                                              |
| --------------------------------------- | ----------------------------------------------------------------------- |
| `packer/monitoring-server/`             | The image of the monitoring server                                      |
| `node/`                                 | The node component: what a QuasarDB image installs to become observable |
| `terraform/modules/monitoring-server/`  | Deployment of the server as a Terraform / OpenTofu module               |
| `terraform/examples/monitoring-server/` | A small root that calls the module. Two roots beside it add a cluster   |
| `cloudformation/`                       | The same as a CloudFormation template, and a stack that plugs into it   |
| `verify/`                               | Checks to run against a deployed server                                 |
| `fixtures/`                             | Test fixtures: example QuasarDB images and their deployment             |

## Requirements

- Packer 1.10 or newer, below 2.0. OpenTofu or Terraform 1.6 or newer with the
  AWS provider 6.10 or newer, and below 7.0 for the example roots. The AWS CLI v2
  with its Session Manager plugin. Python 3.9 or
  newer for the checks in `verify/` and the build of the server image, which
  also needs a git clone of this repository. Tested with Packer 1.16, OpenTofu
  1.13 and Terraform 1.7.
- AWS credentials in the environment, for example `AWS_PROFILE`. The `aws`
  commands below act in the region of the AWS CLI, which must be the region
  of the deployment: check `AWS_REGION` and `AWS_DEFAULT_REGION`.
- An existing VPC with a private subnet. What the subnet has to reach
  differs:
  - The image build downloads packages from the Debian mirrors,
    `apt.grafana.com` and `s3.amazonaws.com`, so it needs a route to the
    internet, for example a NAT gateway.
  - The running server downloads nothing. It calls S3, Secrets Manager and
    Systems Manager, and SNS when an alert topic is set. A route to the
    internet or VPC endpoints for these services will do.
  - Every QuasarDB node that reports to the server calls Secrets Manager too,
    from its own subnet, on TCP port 443.
- For notifications, a standard SNS topic. A FIFO topic does not work.
- A machine that can reach the private subnet, for the image build and for
  the browser that opens Grafana: a VPN, or a host inside the VPC.

Account-specific values (VPC, subnet, AMI ids) go into local variable files
that git ignores. Each directory has an `.example` file to copy.

## Build the server image

```
cd packer/monitoring-server
cp local.auto.pkrvars.hcl.example local.auto.pkrvars.hcl   # then edit
export AWS_REGION=us-east-1
./build.sh
```

The script builds in the region of `AWS_REGION`, whatever the file says. The
file needs three more values: `vpc_id`, `subnet_id`, and
`ssh_source_cidrs`, the address ranges that Packer connects from. Use the
`/32` of the machine that runs Packer, or else the narrowest range that it
connects from, such as that of your VPN. An empty list, a malformed range
and a range that covers every address are refused. With a valid range that
does not contain your address the build ends in an SSH timeout.

Without the file, give the values as options. The script passes all options
on to `packer build`, except the two of its own that are described below:

```
./build.sh -var vpc_id=vpc-xxxxxxxxxxxxxxxxx -var subnet_id=subnet-xxxxxxxxxxxxxxxxx \
  -var 'ssh_source_cidrs=["10.0.0.10/32"]'
```

The AWS credentials need the permissions that the Packer documentation
lists for its
[Amazon plugin](https://developer.hashicorp.com/packer/integrations/hashicorp/amazon),
and `ssm:PutParameter` and `ssm:GetParameter` on the parameter
`/qdb/observability/server/ami-id`, or on the one that you name with
`--parameter`. A build with `--no-parameter` needs neither of the two, so
someone who may not change the image of the next deployment can still build.

Every build takes the newest Debian 13 image and current Debian packages.
Set `source_ami` to start from one certain Debian image instead.

The build takes about 20 minutes, most of it the snapshot. The image is
named `QuasarDB-Monitoring-Server-<YYYYMMDDhhmmss>`. The script prints its id
at the end and writes it to the SSM parameter
`/qdb/observability/server/ami-id`, which names the last image whose id the
script recorded in this account and region, for either architecture. To
read the id again, and to see which commit of this repository the image was
built from:

```
aws ssm get-parameter --name /qdb/observability/server/ami-id \
  --query Parameter.Value --output text
aws ec2 describe-images --image-ids ami-xxxxxxxxxxxxxxxxx \
  --query "Images[0].Tags[?Key=='GitCommit'].Value" --output text
```

A commit that ends in `-dirty` means that the checkout differed from the
commit: a file under `packer/monitoring-server`, `packer/common` or `node` was
changed, added or deleted and not committed.

All files under `packer/monitoring-server/files` and `node` are uploaded for
the image. The script stops before the build when git ignores one of them, such
as a key, a certificate, a `.DS_Store` or a `__pycache__` directory, and names
it. Delete it or move it away.

The script removes no older image.
When the build succeeds and the parameter cannot be written, the script fails
and names the image, which is complete and can be used by its id. AWS checks
the id before the parameter changes, which can take minutes. The script waits
for up to 5 minutes and also fails when it cannot confirm the new value by
then. The parameter can still change after that: read it again with the
command that the script prints before you deploy.

A deployment takes the image from this parameter unless you give it an id. So
once a server exists, a build also decides what the next apply or stack update
does to it, see [Replace the image](#replace-the-image).

To build an image that the next deployment must not take by itself, such as one
of a branch or for the other architecture, use one of these options. It must
come before all others:

```
./build.sh --parameter /qdb/observability/server/ami-id-test
./build.sh --no-parameter
```

The first writes the id to the parameter that you name. A deployment reads it
when `ami_ssm_parameter_name` or `ServerAmiParameterName` has that name. The
second writes no parameter. Deploy its image by the id that the script prints,
with `ami_id` or `ServerAmiId`. When no build has written the default parameter
in this account and region yet, CloudFormation also needs
`ServerAmiParameterName` set to an image parameter that exists, see
[CloudFormation](#cloudformation).

The image holds Grafana, Mimir for the metrics, Loki for the logs and Grafana
Alloy at the versions set in `monitoring-server.pkr.hcl`, and the nginx of
Debian, together with the datasources, dashboards and alert rules under
`files/`.
`-var architecture=amd64` builds for x86. Only arm64 has been tested.

## Deploy the server

Both ways create the same resources from the same image: the instance, a
network interface that keeps the server's address, an encrypted data volume,
an S3 bucket unless you name one, two security groups, an instance role, a
policy for the roles of the nodes, and three empty secrets, which the server
fills at its first boot: the Grafana admin password, the server's own CA, and
what a node needs to push.

Both tools report success when the resources exist, not when the server
works, see "Check that the server is ready". On a new instance Grafana takes
two to three minutes to answer, because the volume is still being filled
from the image. A later boot takes under a minute.

You name no image: both tools read the id of the last build from the SSM
parameter `/qdb/observability/server/ami-id` in the account and region of the
deployment. So the image must be built there first, with `build.sh`. The
credentials need `ssm:GetParameter` on the parameter for OpenTofu and
Terraform, and `ssm:GetParameters` for CloudFormation. The commands under
[CloudFormation](#cloudformation) also need `ssm:GetParameter` on it, and
`ssm:GetParametersByPath` to list the public parameters of AWS. To run a certain
image instead, set `ami_id` or `ServerAmiId`, which wins.

Whoever may write this parameter chooses the image that the next deployment
runs, with the role of the server, its secrets and its data. Neither tool checks
who owns the image. So allow `ssm:PutParameter` on it only to those who build
the image, or set `ami_id` or `ServerAmiId`.

### OpenTofu or Terraform

```
cd terraform/examples/monitoring-server
cp terraform.tfvars.example terraform.tfvars                # then edit
tofu init
tofu apply
```

`terraform` works in place of `tofu`. The example root keeps its state in
the directory; use the module from your own root to store it elsewhere:

```hcl
module "monitoring_server" {
  source = "github.com/bureau14/qdb-observability//terraform/modules/monitoring-server?ref=master"

  vpc_id    = "vpc-xxxxxxxxxxxxxxxxx"
  subnet_id = "subnet-xxxxxxxxxxxxxxxxx"

  ui_ingress_cidr = "10.0.0.10/32"
}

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
```

A root shows only the outputs that it declares itself, and the common commands
below need these five. Some sections name others: declare `private_ip`,
`tls_secret_arn`, `iam_role_name`, `security_group_id` or `data_volume_id` when
you need one. For a cluster in a root of its own, declare `ingest`
too, see [At deployment](#at-deployment). The example root declares all of them.
[The module's README](terraform/modules/monitoring-server/README.md) lists
its inputs and outputs. It also has the whole way from the image to the first
sign-in with a root of your own, and shows how to stay on one version.

The plan fails, before anything is changed, when the subnet is not in the
VPC, is in another zone than the data volume or assigns public addresses,
when `private_ip` is not a usable address of the subnet, and when the image
is not available, is built for another architecture than the instance type,
or has a larger root snapshot than `root_volume_size_gb`. The image must
therefore stay registered while the server exists. Without it, set
`instance_enabled` to `false` to change or remove the rest.

The plan also fails when the data volume cannot have what you ask for:
`data_volume_iops` is more than 500 for each GiB of `data_volume_size_gb`, where
3000 always works, or `data_volume_throughput_mibps` is more than a quarter of
`data_volume_iops`.

The plan also fails with `couldn't find resource` when the SSM parameter does
not exist: no image was recorded under this name in this account and region.
Usually none was built there, or the build could not write the parameter. It is not
read while `ami_id` is set or `instance_enabled` is `false`. The parameter must
have the type `String` and hold one image id, or the plan fails too.

`Your query returned no results` means that the image that the parameter or
`ami_id` names is not in this region or was removed. When you write a parameter
of your own, give it `--data-type aws:ec2:image`: AWS then stores only the id of
an image that exists in the region. It checks this after the command has
returned and drops a wrong id without an error, so read the parameter back.

### CloudFormation

CloudFormation checks only the VPC and the zone of the subnet. Check the
rest yourself, before the first deployment and before every change of the
image, the instance type or the root volume size. A mistake there otherwise
shows only after the old instance is gone. With `ServerAmiId` set, use that
image as `image`. With another name in `ServerAmiParameterName`, use that name
in the first command:

```
image="$(aws ssm get-parameter --name /qdb/observability/server/ami-id \
  --query Parameter.Value --output text)"

aws ec2 describe-subnets --subnet-ids subnet-xxxxxxxxxxxxxxxxx \
  --query 'Subnets[0].[CidrBlock,MapPublicIpOnLaunch]'
aws ec2 describe-images --image-ids "$image" \
  --query 'Images[0].[State,Architecture,BlockDeviceMappings[].Ebs.VolumeSize]'
aws ec2 describe-instance-types --instance-types t4g.medium \
  --query 'InstanceTypes[0].ProcessorInfo.SupportedArchitectures'
```

`MapPublicIpOnLaunch` must be `false`, or the server gets a public address.
A fixed `ServerPrivateIp` must be inside the `CidrBlock` and not one of its
first four addresses or its last one. The image must be `available`, its
architecture must be one that the instance type supports, and its volume
size must not be larger than `ServerRootVolumeSizeGb`. Note the previous
image and parameters, so that you can go back to them.

Every update reads the SSM parameter again. So let no build finish between this
check and the update that starts the instance, or set `ServerAmiId` to the image
that you checked.

A template cannot calculate, so check the data volume by hand too, before the
first deployment and before a change of its settings. `ServerDataVolumeIops` must
be at most 500 for each GiB of `ServerDataVolumeSizeGb`, where 3000 always works.
`ServerDataVolumeThroughputMibps` must be at most a quarter of
`ServerDataVolumeIops`.

```
cd cloudformation
cp params.example.yaml params.local.yaml                    # then edit
yq -o=json params.local.yaml > params.local.json
aws cloudformation deploy --stack-name qdb-monitoring \
  --template-file monitoring-server.yaml \
  --parameter-overrides file://params.local.json \
  --capabilities CAPABILITY_IAM
```

The AWS CLI reads a parameter list as JSON only, hence the conversion with
[yq](https://github.com/mikefarah/yq).

This command changes the stack at once. For an update of a stack that exists,
look at the changes first. Add `--no-execute-changeset` to the command: it then
only makes a change set, and prints a command with its ARN. The first command
below shows the changes, the second makes them:

```
aws cloudformation describe-change-set --change-set-name <ARN> --output table \
  --query 'Changes[].ResourceChange.[LogicalResourceId,Action,Replacement]'
aws cloudformation execute-change-set --change-set-name <ARN>
aws cloudformation wait stack-update-complete --stack-name qdb-monitoring
```

`Modify` and `True` beside `ServerInstance` mean a new instance, most often
because a build wrote another image id. Do not execute that: it fails, because a
new instance takes two updates, see [Replace the image](#replace-the-image).
`Conditional` there is normal for a changed setting, which only restarts the
server. But it can also stand for a new instance when `ServerSubnetId`,
`ServerPrivateIp` or `ServerRootVolumeSizeGb` changed, and these take two
updates too. A change set keeps the image id that it read when it was made, also
when a build ends before you execute it.

CloudFormation refuses the deployment when the SSM parameter does not exist,
also when nothing uses the value, because `ServerAmiId` is set or
`ServerInstanceEnabled` is `"false"`. Then set `ServerAmiParameterName` to any
image parameter that exists. So for an image that `build.sh` did not record in
this account and region, set both `ServerAmiId` and `ServerAmiParameterName`. AWS
has public parameters in every region. This lists their names:

```
aws ssm get-parameters-by-path --path /aws/service/ami-amazon-linux-latest \
  --query 'Parameters[].Name'
```

Before you empty `ServerAmiId`, or enable the instance without it, set
`ServerAmiParameterName` back to the parameter that `build.sh` writes,
`/qdb/observability/server/ami-id` by default. Otherwise the next instance runs
that other image, such as a plain Amazon Linux without Grafana, and the stack
update can still succeed.

#### As a nested stack

A template of your own can contain the server as a nested stack:

```yaml
Parameters:
  ServerImage:
    Type: AWS::SSM::Parameter::Value<AWS::EC2::Image::Id>
    Default: /qdb/observability/server/ami-id
  ServerInstanceEnabled:
    Type: String
    Default: "true"
    AllowedValues: ["true", "false"]

Resources:
  Monitoring:
    Type: AWS::CloudFormation::Stack
    Properties:
      # The path from your template to a checkout of this repository.
      TemplateURL: qdb-observability/cloudformation/monitoring-server.yaml
      Parameters:
        ServerVpcId: vpc-xxxxxxxxxxxxxxxxx
        ServerSubnetId: subnet-xxxxxxxxxxxxxxxxx
        ServerAvailabilityZone: us-east-1a
        ServerUiIngressCidr: 10.0.0.10/32
        ServerAmiId: !Ref ServerImage
        ServerInstanceEnabled: !Ref ServerInstanceEnabled
```

With this in `parent.yaml`, the first command uploads the nested template to a
bucket of yours in the same region and writes a template that names it. The
second one deploys that:

```
aws cloudformation package --template-file parent.yaml \
  --s3-bucket <bucket> --output-template-file parent.packaged.yaml
aws cloudformation deploy --template-file parent.packaged.yaml \
  --stack-name <name> --capabilities CAPABILITY_IAM
```

The other parameters have the defaults of [Settings](#settings): the nested stack
creates a data volume of 20 GiB (`ServerDataVolumeSizeGb`) and a bucket of its
own. To use a bucket of yours, also one that the same template creates, set
`ServerBucketName`.

Six things differ:

- Your template reads the SSM parameter and hands the id down, as above. AWS
  does not say whether an update of the outer stack reads a parameter of the
  nested one again. The SSM parameter that `ServerAmiParameterName` of the nested
  stack names must exist all the same. So when `ServerImage` names another one
  than the default, give that name as `ServerAmiParameterName` too.
- Give a cluster in the same template its values with
  `!GetAtt Monitoring.Outputs.PushSecretArn` and the like, and not with the
  exports. CloudFormation makes up the name of the nested stack, and the names
  of the exports start with it. For a stack elsewhere that has to import a value,
  an export of your own template has a name that you choose.
- What this README says about changes holds for the outer stack: a build also
  affects its next update, and a new image takes two updates. Those, and a
  removal, are what the parameter `ServerInstanceEnabled` above is for.
- So does the order of [Remove](#remove). The deletion of the outer stack fails
  while the bucket of the nested one holds objects, so disable the instance and
  empty the bucket first. To keep the metrics and logs after a removal, give the
  server a bucket of yours from the start.
- A change set that `aws cloudformation deploy` makes for the outer stack shows
  the nested one as a single change, and never `ServerInstance`. To see that, make
  the change set with `aws cloudformation create-change-set` and
  `--include-nested-stacks`. The change of the nested stack then has a
  `ChangeSetId`, and `describe-change-set` with that id shows `ServerInstance`.
  Execute only the change set of the outer stack.
- The commands below read the outputs of the server's stack, such as
  `BucketName`. Give the outer stack outputs with the same names, or use the
  name of the nested stack, which the outer one shows among its resources. An
  output for `InstanceId` needs a condition, because the nested stack has none
  while the instance is disabled.

### Settings

| Terraform variable              | CloudFormation parameter          | Default      | Meaning                                                                             |
| ------------------------------- | --------------------------------- | ------------ | ----------------------------------------------------------------------------------- |
| `name`                          | the stack name                    | see right    | Prefix of every `Name` tag. `qdb-observability` in Terraform, a stack name required |
| `ami_ssm_parameter_name`        | `ServerAmiParameterName`          | see right    | SSM parameter with the id of the image, `/qdb/observability/server/ami-id`          |
| `ami_id`                        | `ServerAmiId`                     | none         | A certain image, in place of the one that the parameter names                       |
| `vpc_id`                        | `ServerVpcId`                     | required     | Existing VPC                                                                        |
| `subnet_id`                     | `ServerSubnetId`                  | required     | Existing private subnet                                                             |
| (taken from the subnet)         | `ServerAvailabilityZone`          | required     | Zone of the subnet. CloudFormation cannot look it up                                |
| `instance_type`                 | `ServerInstanceType`              | `t4g.medium` |                                                                                     |
| `private_ip`                    | `ServerPrivateIp`                 | chosen       | Fixed address of the server                                                         |
| `dns_name`                      | `ServerDnsName`                   | none         | Name to use in place of the address, see below                                      |
| `root_volume_size_gb`           | `ServerRootVolumeSizeGb`          | 16           |                                                                                     |
| `data_volume_size_gb`           | `ServerDataVolumeSizeGb`          | 20           | Can grow later, not shrink, see [The data volume](#the-data-volume)                 |
| `data_volume_iops`              | `ServerDataVolumeIops`            | 3000         | From 3000 to 80000, at most 500 per GiB                                             |
| `data_volume_throughput_mibps`  | `ServerDataVolumeThroughputMibps` | 125          | From 125 to 2000, at most 0.25 per IOPS. Some provider releases refuse over 1000    |
| `bucket_name`                   | `ServerBucketName`                | created      | Existing bucket to use, see [The bucket](#the-bucket)                               |
| `metrics_retention_days`        | `ServerMetricsRetentionDays`      | 30           | From 1 to 3650                                                                      |
| `logs_retention_days`           | `ServerLogsRetentionDays`         | 30           | From 1 to 3650                                                                      |
| `ui_ingress_cidr`               | `ServerUiIngressCidr`             | none         | Who may open Grafana (port 443)                                                     |
| `ui_ingress_prefix_list_id`     | `ServerUiIngressPrefixListId`     | none         | The same, as a prefix list                                                          |
| `ui_ingress_security_group_id`  | `ServerUiIngressSecurityGroupId`  | none         | The same, as a security group                                                       |
| `ingest_ingress_cidr`           | `ServerIngestIngressCidr`         | none         | Who may reach the push port (8443), besides the members of the ingest clients group |
| `ingest_ingress_prefix_list_id` | `ServerIngestIngressPrefixListId` | none         | The same, as a prefix list                                                          |
| `kms_key_arn`                   | `ServerKmsKeyArn`                 | none         | Customer managed key for both volumes, the secrets and a created bucket             |
| `permissions_boundary_arn`      | `ServerPermissionsBoundaryArn`    | none         | Permissions boundary of the instance role                                           |
| `alert_sns_topic_arn`           | `ServerAlertSnsTopicArn`          | none         | Existing standard SNS topic for alerts                                              |
| `instance_enabled`              | `ServerInstanceEnabled`           | true         | See "Replace the image"                                                             |
| `tags`                          | `--tags` of the deploy command    | none         | Tags for every resource that can carry them                                         |

The example root also takes `region`. The module has no such variable: it
uses the provider of its caller. CloudFormation deploys to the region of
the AWS CLI.

By default no address range is admitted to any port: only members of the
ingest clients group can reach the server, on the push port. Without one of
the three `ui_ingress` settings nobody can open Grafana. The settings add up,
so every source that is set is admitted. Name the narrowest one that works,
and never `0.0.0.0/0`: the server is meant for a private network.

The server listens on two ports, both with TLS:

| Port | For                                                                | What is needed               |
| ---- | ------------------------------------------------------------------ | ---------------------------- |
| 443  | People: Grafana                                                    | A user of Grafana            |
| 8443 | Nodes: `/api/v1/push` for metrics and `/loki/api/v1/push` for logs | The token of the push secret |

A node with the token can push and nothing else: it cannot read what is
stored, and reaches no other part of Mimir or Loki. A push without a
valid token is answered with status 503. That stands for "refused" here and
is on purpose, see [Transport](#transport-nodes-push).

Everything behind nginx listens on the loopback interface of the server only:

| Port       | Service                                      |
| ---------- | -------------------------------------------- |
| 3000       | Grafana                                      |
| 9009, 9095 | Mimir, which stores the metrics (HTTP, gRPC) |
| 3100, 9096 | Loki, which stores the logs (HTTP, gRPC)     |
| 12345      | Alloy, which collects from the server itself |

With `dns_name` people and nodes use a name in place of the address. It is in
every URL and in the certificate. The record in your DNS is yours to make,
and must lead to the output `private_ip`. A certificate of your own needs a
name. Decide before the first cluster pushes, because a node keeps the URL
that it was deployed with.

The server itself opens connections on TCP port 443 only. The DNS and time
services of the VPC work without a rule. A VPC whose DHCP options name DNS
servers of its own needs one more egress rule for them.

The SNS topic must be a standard topic. A FIFO topic is refused, because it
would drop a recovery that follows its alert within five minutes.

With `kms_key_arn` the key policy must allow the instance role and the roles
of the nodes, for the secrets, and whoever deploys, for the volumes, to use
the key. The instance role also needs it for the bucket. Decide before the first
deployment: the data volume cannot change its key later.

`tags` and `--tags` reach every resource that can carry them. The `Name` tag
is set for you, and one of your own is ignored. AWS allows 50 tags on a
resource and reserves keys that start with `aws:`. Everyone who can describe
the resources can read the tags, so never put a secret in one.

Both have the same outputs, except for the object `ingest`:

| OpenTofu or Terraform             | CloudFormation                | Meaning                                                            |
| --------------------------------- | ----------------------------- | ------------------------------------------------------------------ |
| `instance_id`                     | `InstanceId`                  | The instance, for Session Manager                                  |
| `private_ip`                      | `PrivateIp`                   | The address of the server                                          |
| `grafana_url`                     | `GrafanaUrl`                  | Where Grafana answers                                              |
| `remote_write_url`                | `RemoteWriteUrl`              | Where nodes push metrics                                           |
| `loki_push_url`                   | `LokiPushUrl`                 | Where nodes push logs                                              |
| `security_group_id`               | `SecurityGroupId`             | The group of the server                                            |
| `ingest_client_security_group_id` | `IngestClientSecurityGroupId` | The group whose members reach the push port                        |
| `admin_secret_arn`                | `AdminSecretArn`              | The secret with the Grafana admin password                         |
| `tls_secret_arn`                  | `TlsSecretArn`                | The secret with the server's own CA, or with your certificate      |
| `push_secret_arn`                 | `PushSecretArn`               | The secret with the push token and the CA certificate              |
| `push_policy_arn`                 | `PushPolicyArn`               | The policy that lets a node read that secret                       |
| `ingest`                          | the exports, see below        | All that a cluster needs, in one object                            |
| `server_address` in `ingest`      | `ServerAddress`               | The DNS name of the server, or its address without one             |
| `data_volume_id`                  | `DataVolumeId`                | The volume with Grafana's database and the newest metrics and logs |
| `bucket_name`                     | `BucketName`                  | The bucket, created or your own                                    |
| `iam_role_name`                   | `IamRoleName`                 | The role of the instance                                           |

Read one with `tofu output -raw <name>`, or with

```
aws cloudformation describe-stacks --stack-name qdb-monitoring --output text \
  --query 'Stacks[0].Outputs[?OutputKey==`<name>`].OutputValue'
```

The object `ingest` has no raw form: read it with `tofu output ingest`.
While the instance is disabled, `instance_id` is absent like `InstanceId`, and
`tofu output -raw instance_id` fails.

`ingest` holds `server_address`, `remote_write_url`, `loki_push_url`,
`security_group_id`, `ingest_client_security_group_id`, `push_secret_arn` and
`push_policy_arn`. CloudFormation has no objects as outputs. There, every
output except `InstanceId` is exported as `<stack name>-<output>`, for example
`qdb-monitoring-RemoteWriteUrl`, and the stack of a cluster in the same account
and region imports what it needs. The price is that **CloudFormation refuses to
change or remove a value while a stack imports it**: an update that would do so
fails and is rolled back. This names the stacks that import a value, and ends
with an error when there are none:

```
aws cloudformation list-imports --export-name qdb-monitoring-RemoteWriteUrl
```

### The bucket

The metrics and the logs are in one S3 bucket: Mimir keeps the metrics below
`mimir/`, Loki the logs below `loki/`.

The newest metrics and logs, up to about an hour and a half of them, are on the
data volume only. It is more
[when the bucket is out of reach](#when-the-bucket-is-out-of-reach). Mimir
uploads the metrics in blocks of one hour, as a rule about half an hour after
each block is complete. Loki uploads logs when they span an hour, or earlier when
they are many or a source is quiet for 15 minutes, and up to a quarter of an hour
and a few minutes later the index without which nobody finds them.

Both upload the rest when the server stops as planned, and what they do not get
done stays on the volume. When that is nothing, the bucket alone is enough for a
new server to show the metrics and logs again. Before you give the volume up,
[check that everything is in the bucket](#check-that-everything-is-in-the-bucket).
On an empty data volume the newest metrics can
take a minute or two to appear: 14 seconds in the test on AWS, but in a lab up to
one minute. Nothing says so meanwhile.

[What a lost or a replaced server costs](#what-a-lost-or-a-replaced-server-costs)
has the measured losses.

`metrics_retention_days` and `logs_retention_days` say how long the bucket keeps
them. The server deletes what is older by itself, but not at once. Metrics go half
a day to a day and a half after their retention ends, because Mimir deletes whole
blocks of up to a day and waits half a day before it does. Logs go a few hours
after theirs. There is no other limit: the bucket has room for everything, and
costs grow with what it holds.

Without `bucket_name` the deployment creates the bucket. It is encrypted, with
your key when `kms_key_arn` is set, admits no public access and no plain HTTP,
and keeps no old versions. Its one lifecycle rule removes unfinished uploads
after seven days.

With `bucket_name` the server uses a bucket that you have, and the deployment
changes nothing on it. What it needs:

- It is in the account and the region of the server. The role of the server has
  no right to a bucket of another account.
- **No other running monitoring server uses it.** Two would show each other's
  data, and the one with the shorter retention would delete the other's. A new
  server can take over the bucket of an earlier one that no longer runs.
- No lifecycle rule expires objects below `mimir/` or `loki/`. The server
  deletes them itself when their retention ends. Only `loki/fake/` may have such
  a rule, see [Log storage](#log-storage-loki-on-s3).
- Nothing else is stored below `mimir/` and `loki/`, now or later, except what an
  earlier monitoring server left there.
- With versioning, a rule deletes old versions and expired delete markers.
  Otherwise everything that the server deletes stays, and costs money.
- A rule removes unfinished uploads, as in a bucket that the deployment makes.
- Nothing moves objects to an archive: no lifecycle rule to Glacier Flexible
  Retrieval or Glacier Deep Archive, and no archive tier of Intelligent-Tiering.
  The server cannot read an archived object.
- Its policy does not demand encryption headers. The server sends none, and
  leaves the encryption to the default of the bucket.
- When it is encrypted with a customer managed key, the instance role can use
  that key. The role has the right for `kms_key_arn` only. For another key,
  attach a policy with `kms:Decrypt` and `kms:GenerateDataKey` to the role
  `iam_role_name`. The key policy must allow the role in both cases.

The server can read and change only what is below `mimir/` and `loki/`, but it
can list the names of all objects in the bucket. A bucket of its own is best.

Neither tool notices a bucket that does not exist or that belongs to somebody
else. So check the name before you deploy, with the credentials of the account
that gets the server. This fails unless the bucket is in that account, and
prints its region as `BucketRegion`:

```
aws s3api head-bucket --bucket <bucket> --expected-bucket-owner \
  "$(aws sts get-caller-identity --query Account --output text)"
```

Give the VPC a gateway endpoint for S3 and add it to the route table of the
subnet. It costs nothing, and the traffic to the bucket then does not go
through the NAT gateway, which charges for every gigabyte.

#### When the bucket is out of reach

A server that runs goes on, for a while:

- Mimir and Loki go on taking metrics and logs, and keep them on the data volume
  until they can upload them. After about a quarter of an hour the alert "Object
  storage fails" fires. Watch the free space of the volume and the free memory
  of the server from then on. How long the server lasts depends on the load.
- Loki also keeps in memory what it cannot upload, so the memory can run out
  before the volume is full. A Loki that dies then comes back only when the
  bucket answers.
- Loki refuses new logs at 90% use of the volume. While Loki refuses logs or is
  down, the nodes hold theirs back.
- **When the volume is lost during the outage, everything since the outage began
  is lost**, and what was not uploaded before it.
- Queries for metrics work when they reach back no further than the end of the
  last block in the bucket, which is half an hour to an hour and a half before
  the outage. An older query also asks the bucket and can fail, even for metrics
  that the data volume has. The dashboards open on the last hour, so at first
  they can fail too. Queries for the newest logs work, and queries for older logs
  can fail. After 24 hours without the bucket every query for metrics fails, also
  one for recent data, because Mimir no longer trusts its copy of the list of
  blocks. The metrics still arrive.
- Six alert rules look back further than that last block, and so need the bucket
  at once. "QuasarDB node down", "Host not reporting", "QuasarDB
  REST API down", "Filesystem became read-only" and "Monitoring service down"
  look back a day, and "Disk fills up within a day" six hours. They go into the
  state Error, and Grafana sends an alert that says so. **A node that fails in
  that time is not named.** The other rules go on for the 24 hours, also "Disk
  space low" and "Disk almost full", which watch the data volume.

A server that starts cannot do without the bucket. Mimir and Loki give up and
exit, and systemd starts them again until the bucket answers. Mimir tries for a
few minutes each time, and Grafana starts only after the first try. The nodes
hold their metrics and logs back until the stores run, see
[Change a setting](#change-a-setting) for how long they can. When the server was
away for more than 24 hours, queries for metrics can fail for a minute or two
more, until Mimir has written a new list of blocks.

A stop takes up to five minutes, because Loki goes on trying to upload. What
could not be uploaded stays on the data volume, and the next start reads it.

#### Check that everything is in the bucket

A planned stop uploads everything, and what it does not get done stays on the
data volume for the next start. Nobody has to check that, unless **the data
volume is to be given up**: before a removal that keeps the bucket, or a move to
a server in another zone that takes the bucket over. The same holds before
**the server gets another bucket**, see [Change a setting](#change-a-setting).
AWS does not wait long for an instance that shuts down, so stop the services
yourself first, in a [shell](#get-a-shell) on the server:

1. Both stores must be running, because only a store that runs uploads at its
   stop. This prints `ready` twice:

   ```sh
   curl http://127.0.0.1:9009/ready
   curl http://127.0.0.1:3100/ready
   ```

   Loki counts 15 seconds from the first time that it is asked, and until then
   answers `Ingester not ready: waiting for 15s after being ready`: ask it once
   more after that time. When a store does not answer at all, run
   `sudo systemctl start mimir loki` and wait until both print `ready`. The
   steps below do not notice a store that never ran.

2. Stop nginx, so that the nodes hold back what they have, then Grafana, then
   the stores. The second command returns when the uploads are done:

   ```sh
   sudo systemctl stop nginx grafana-server
   sudo systemctl stop mimir loki
   ```

3. Both must have ended well. This prints `Result=success` twice:

   ```sh
   systemctl show -p Result mimir loki
   ```

4. Mimir keeps a list of the blocks that it uploaded. This prints the blocks on
   the volume that are not on it, and should print nothing:

   ```sh
   sudo sh -c 'cd /var/lib/observability/stores/mimir/tsdb/anonymous || exit
     for b in */meta.json; do
       grep -qF "${b%/meta.json}" mimir.shipper.json || echo "not uploaded: $b"
     done'
   ```

5. The journal names the errors of the stop. This should print nothing either.
   Choose the time so that it covers the stop and not much more:

   ```sh
   sudo journalctl -u mimir -u loki --since '10 minutes ago' | grep -E \
     'shipper failed|compaction for user has failed|failed to flush|failed to upload|failed to stop head manager'
   ```

When something is missing, start the stores again, wait until the bucket can be
reached, and repeat the steps. This also puts the server back to work:

```sh
sudo systemctl start mimir loki grafana-server nginx
```

### The data volume

The data volume is an EBS volume, mounted at `/var/lib/observability`. It
outlives the instance and holds:

- **Grafana's database**: users and their permissions, preferences, the
  dashboards that somebody made by hand, silences, and the memory of which alerts
  were sent.
- **The key of that database**, which encrypts the credentials of datasources.
  The datasources of this stack have none. It matters once somebody adds one that
  does.
- **The newest metrics and logs**: what Mimir and Loki have not uploaded yet, and
  about the last day of metrics for fast queries.
- **Plugins** that somebody installed in Grafana. This stack needs none.

**The server is tied to this volume, and so to its availability zone.** The
volume cannot be attached in another zone, and a server without it does not
start Grafana, Mimir and Loki. While the zone is down there is no monitoring.
[Move to another zone](#move-to-another-zone) shows the way to a server
elsewhere.

**Nothing backs the volume up.** The deployment makes no regular snapshots,
and the bucket has no copy of Grafana's database. When the volume is lost:

| What                                                           | After the loss                                                               |
| -------------------------------------------------------------- | ---------------------------------------------------------------------------- |
| Metrics and logs in the bucket                                 | A new server with an empty volume and the same bucket shows them again       |
| The newest metrics and logs                                    | Lost, see [the measured losses](#what-a-lost-or-a-replaced-server-costs)     |
| The dashboards, alert rules and datasources of this repository | Come back from the image                                                     |
| The user `admin`, the CA and the push token                    | Come back from the secrets when the same deployment gets a new volume        |
| Other users, permissions, preferences, dashboards made by hand | Lost                                                                         |
| Silences, and the memory of which alerts were sent             | Lost. Alerts that still fire are sent once more, also those you had silenced |
| Credentials of datasources that somebody added                 | Lost, together with those datasources                                        |
| Plugins that somebody installed in Grafana                     | Lost                                                                         |

So keep a dashboard that you need as a file in the image, see
[Dashboards and alerts](#dashboards-and-alerts).

**To replace a lost volume** with OpenTofu or Terraform, make the volume and the
instance anew. **This deletes the old volume if it still exists.** The address,
the secrets and the bucket stay, so the nodes go on without a change:

```
tofu apply -replace=module.monitoring_server.aws_ebs_volume.data \
  -replace='module.monitoring_server.aws_instance.server[0]'
```

The instance is in the command because it is stopped before its volume is
detached, and nothing would start it again. CloudFormation does not notice that a
volume is lost, so an update of the stack does not make a new one. There, a
second server takes over the bucket of the old one:

1. Set `ServerInstanceEnabled` of the old stack to `"false"`, and see in EC2 that
   its instance is terminated. Two servers must never share a bucket. Skip the
   check of the uploads: what was not in the bucket is gone with the volume.
2. Deploy the second server with the old bucket as its `ServerBucketName`, as in
   [Move to another zone](#move-to-another-zone), in the same zone if you like. It
   has an address, a CA and a push token of its own, so every node needs its
   values.
3. The bucket can still belong to the old stack. Never empty it, also not when you
   remove that stack.

With `prevent_destroy` on the volume, see [Protect the data](#protect-the-data),
OpenTofu and Terraform refuse the command above while the volume is in their
state. Take the block of the volume out of `protect_override.tf` first.

**The size.** 20 GiB is a size to start with. It is far more than the test needed:
with 65,778 series and 12,000 log lines a minute, Mimir, Loki and Grafana together
used less than half a GiB after two hours. More was not measured. This is an
estimate for 300,000 series, the limit of the server:

- About 7 GB for the last day of metrics, which Mimir keeps on the volume. The
  figure is scaled up from the test, where 26 minutes of metrics took 26 MB.
- About 2 GB for the write-ahead log of Mimir, which holds the newest metrics.
  This is scaled up too: Mimir used 433 MB after two hours of the test, and we take
  most of that to be the log.
- About 4.5 GB for the compaction of a whole day, for which Mimir fetches the
  blocks of that day to the volume. This is a planning figure of
  [Grafana](https://grafana.com/docs/mimir/latest/manage/run-production-environment/planning-capacity/).
- Half as much again to spare, as Grafana advises.

Together that is about 20 GB. So 20 GiB is too tight near the limit, and leaves
nothing for what piles up while the bucket is out of reach. Take a larger volume
there, such as 40 GiB, and a larger one still if you raise the limit.

The retention counts little. Mimir keeps a small index of every block in the
bucket on the volume: by Grafana's figures about 1 GiB for each year of retention
at 300,000 series. A retention of several years needs a larger volume.

The alert "Disk space low" fires when less than 15% has been free for five
minutes. Enlarge the volume then, see [Change a setting](#change-a-setting), and
do not wait for the alert "Disk almost full", at 5%: Loki refuses new logs from
90% use on, until space is free again.

**An EBS volume cannot shrink.** The default was 50 GiB before the metrics and
logs moved to the bucket. A deployment from that time must keep the size
that its volume has. Set it to 50 before the update when you never set it, see
[Replace the image](#replace-the-image).

### Trust the certificate of the server

The server makes a CA of its own at the first boot and signs its certificate
with it. The nodes take the CA from the push secret. A browser and `curl` do
not know it. This writes its certificate, which is no secret, to `ca.crt`:

```
# OpenTofu or Terraform
push_secret="$(tofu output -raw push_secret_arn)"

# CloudFormation
push_secret="$(aws cloudformation describe-stacks \
  --stack-name qdb-monitoring --output text \
  --query 'Stacks[0].Outputs[?OutputKey==`PushSecretArn`].OutputValue')"

aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$push_secret" |
  python3 -c 'import json, sys; sys.stdout.write(json.load(sys.stdin)["ca"])' \
  > ca.crt
```

The secret has its value a minute or two after the start of the server. It
holds the push token as well, so read the CA once and hand out `ca.crt`, and
not the right to read the secret.

For the browser there are three ways:

- **Go on past the warning.** The connection is encrypted, but the browser
  cannot tell this server from one that pretends to be it. A password that you
  then type can go to the wrong server.
- **Import `ca.crt`** as a trusted authority. Know what that means: whoever
  gets the key of this CA can pretend to be any site to that browser. The key
  is in the TLS secret. The instance role can read it, and whoever else in the
  account may read its secrets.
- **Give the server a certificate** that the browsers trust already.

For the last one, set `dns_name` to the name in the certificate and apply. The
certificate must have that name as a subject alternative name. Alloy and browsers
ignore a name that is only the common name.
Then write the certificate into the TLS secret, from a file outside any git
checkout. In a checkout of this repository, and only there, git ignores the name
`tls.local.json`:

```
aws secretsmanager put-secret-value --secret-id <TLS secret ARN> \
  --secret-string file://tls.local.json
```

The value is a JSON object of texts in PEM form, with a line break written as
`\n`:

```json
{
  "certificate": "<the certificate, then those between it and its CA>",
  "private_key": "<its key, without a passphrase>",
  "ca_certificate": "<the CA, only when it is a private one>"
}
```

This makes the file from the PEM files, so that only you can read it. Leave the
last name out when the CA is a public one:

```
rm -f tls.local.json
(umask 077 && python3 -c 'import json, sys
names = ("certificate", "private_key", "ca_certificate")
print(json.dumps({n: open(f).read() for n, f in zip(names, sys.argv[1:])}))' \
  certificate.pem private_key.pem ca_certificate.pem > tls.local.json)
```

The server hands the certificates in `ca_certificate` on to every node, without
any text around them. It refuses a `ca_certificate` that has no certificate, or
that also holds a private key or another PEM block.

Delete the file, and run `sudo systemctl restart qdb-observability-tls` on the
server or wait for the next day. The server looks at the secret at every boot
and once a day, so a renewed certificate needs the same two steps and no
restart. A certificate that does not fit its key is refused and the old one
stays until the next boot. So is one that has expired, that does not cover
`dns_name` (without a `dns_name`, the address), or that its `ca_certificate` did
not sign. The journal says why:

```
sudo journalctl -b -u qdb-observability-tls -u nginx
```

While a certificate is refused, the server also takes no new push token.
`rotate-push` then stops with the reason and changes nothing.

The server keeps no certificate on its disk, so after a boot there is no old one.
nginx then does not start while the certificate does not fit its key or
`ca_certificate` is refused. A certificate that has expired, or has the wrong
name or CA, is used with a warning in the journal, so that you can open Grafana.
The nodes refuse it and hold their data back.

The nodes learn of another CA through the push secret, within 20 minutes.
Until then they refuse the new certificate, hold their data back and send it
afterwards. Before you do this with clusters connected, make sure that all of
them push to the name and not to the address, which your certificate does not
cover, see
[A new DNS name while clusters are connected](#a-new-dns-name-while-clusters-are-connected).

### Check that the server is ready

From a machine that may open Grafana, with the `ca.crt` of above and the output
`grafana_url` (`GrafanaUrl`). Leave `--cacert` out when the server has a
certificate of a public CA:

```
curl --fail --cacert ca.crt <grafana_url>/api/health
```

The scripts in `verify/` check the rest: data sources, dashboards, alert
rules and incoming data. When Grafana does not answer after five minutes,
get a shell on the instance and look at:

```
systemctl --failed
sudo journalctl -b -u 'qdb-observability-*'
```

Two causes are likely. Without a route to Secrets Manager, nginx waits for its
certificate and Grafana for its password, so no port answers. Both say so in
the journal, and Mimir and Loki run. Without a data volume within ten
minutes of the start, Grafana, Mimir and Loki do not run, nginx answers
with status 502, and the instance needs a restart once the volume is attached.

A third cause only delays Grafana. It starts after the first try of Mimir, which
gives up after about five minutes when the subnet has no route to S3. Until then
nginx answers with status 502 and no unit is failed. The command below shows
that too.

When Grafana answers but shows no metrics and no logs, Mimir and Loki may not
reach their bucket, or may not be allowed to use it. They then stop and start
again and again, and `sudo journalctl -b -u mimir -u loki` names the error of
S3.

When Session Manager cannot reach the instance either, look at the route from
the subnet to the AWS APIs first.

### Sign in to Grafana

The server creates the password of the user `admin` at its first boot and
stores it in the secret. These commands print it, so do not run them where
the terminal is recorded or shared:

```
# OpenTofu or Terraform
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(tofu output -raw admin_secret_arn)"

# CloudFormation
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(aws cloudformation describe-stacks \
    --stack-name qdb-monitoring --output text \
    --query 'Stacks[0].Outputs[?OutputKey==`AdminSecretArn`].OutputValue')"
```

To change the password, put a new value into the secret, then restart the
instance or run `systemctl restart qdb-observability-grafana` on it. The
value must be a JSON object with a text `password` that is not empty, such
as `{"username":"admin","password":"..."}`. Only `password` is used:
`username` can be absent and changes nothing. Any other value is refused,
and Grafana keeps the password it has. The password is that of the admin
that Grafana made, the user with id 1, also after its login was changed in
Grafana. The password needs at least four characters, no control characters
and no space at either end. Sign in with the new password afterwards: when
Grafana could not store it, the unit
`qdb-observability-grafana-password.service` is failed, its journal says
why, and Grafana runs with the password it had.

The server reads the secret at every start. On its first boot Grafana waits
until the password is stored in the secret: the boot itself completes, the
server tries again every half minute, and Grafana starts once it succeeds.
Later, when the secret cannot be read within a minute, Grafana starts with
the password it has. nginx has no such way out: at every boot it needs the TLS
secret and the push secret, and until they can be read nobody reaches Grafana
and no node can push.
Mimir and Loki never wait for a secret, but they need the bucket, see
[When the bucket is out of reach](#when-the-bucket-is-out-of-reach).

The instance role can read the current value of the secret, not an earlier
one, and can write a new value. Only the first boot writes. The permission
stays afterwards, because neither tool can tell when that has happened. To
take it away, deny it in a policy on the secret itself, which neither tool
manages and a later deployment therefore leaves alone. The same works for
the TLS secret and the push secret:

```
aws secretsmanager put-resource-policy --secret-id <secret ARN> \
  --resource-policy '{
    "Version": "2012-10-17",
    "Statement": [{
      "Effect": "Deny",
      "Principal": {"AWS": "arn:aws:iam::111122223333:role/<iam_role_name>"},
      "Action": "secretsmanager:PutSecretValue",
      "Resource": "*"
    }]
  }'
```

Do this only when the secret has a value: until then Grafana or nginx waits.
`aws secretsmanager delete-resource-policy` takes the denial away again. A secret
has one policy, which the first command replaces and the second removes as a
whole. When it has statements of your own, keep them in what you put, and to take
the denial away put the policy again without it. The push secret needs that
before you give the server a certificate of another CA: the server has to write
the CA there. Until it can, it keeps the old
certificate, but only until the next boot. A new push token or a new CA of the
server needs it too, see
[Rotate certificates and credentials](#rotate-certificates-and-credentials).

### Change a setting

After a build of a new image, any change also concerns the image, unless you
set one yourself. See "Replace the image" first. Otherwise what a change does
depends on the setting:

- **Retention and the alert topic**: change the variable or parameter and
  apply again. Both tools stop and start the instance, and the server
  applies the new value when it starts.
- **Instance type**: a stop and a start, when the new type can run the same
  image. Another architecture needs another image, and the instance is
  replaced, see "Replace the image".
- **The ingress settings**: only security group rules change. Nothing
  restarts.
- **Data volume size, IOPS and throughput**: both tools change the volume in
  place, and neither restarts the instance. The filesystem takes new space
  at the next start of the instance. To give it the space at once, wait until
  this prints `optimizing` or `completed`, with the output `data_volume_id` or
  `DataVolumeId` as the volume:

  ```sh
  aws ec2 describe-volumes-modifications --volume-ids vol-xxxxxxxxxxxxxxxxx \
    --query 'VolumesModifications[].ModificationState' --output text
  ```

  Then grow the filesystem in a [shell](#get-a-shell) on the server. No service
  stops, and `df` shows the new size:

  ```sh
  sudo xfs_growfs -d /var/lib/observability
  df -h /var/lib/observability
  ```

  Do not restart `qdb-observability-server` for this. That restarts Mimir and Loki
  too, and they cannot start while the bucket is out of reach. A volume cannot
  shrink.

- **Root volume size**: OpenTofu and Terraform enlarge it in place.
  CloudFormation replaces the instance, see "Replace the image". It cannot
  shrink.
- **The address** (`private_ip`): the instance is replaced, see "Replace the
  image". With a new address every node needs its new `QDB_OBS_SERVER`, or its
  two new URLs when it has those, or,
  with a `dns_name`, your DNS record its new address. CloudFormation refuses a
  new address while another stack imports it or, without a `dns_name`, a URL:
  put the present values in place of the imports first.
- **The DNS name** (`dns_name`): a stop and a start. The server's own
  certificate then covers the address and the new name, so nodes that push to
  the address go on. Nodes that push to an earlier name hold their data back
  until they have the new one, as `QDB_OBS_SERVER` or in their two URLs. See
  [A new DNS name while clusters are connected](#a-new-dns-name-while-clusters-are-connected).
- **The bucket** (`bucket_name`): a stop and a start. The metrics and logs so far
  stay in the old bucket, and Grafana no longer shows them. What is still on the
  data volume would go to the new bucket, so clear it before you apply, as shown
  below. A bucket that the deployment created and that holds objects is
  not deleted. CloudFormation leaves it behind, and it no longer belongs to the
  stack. With OpenTofu or Terraform, take it out of the state first, as shown
  in [Remove](#remove). Otherwise they delete its settings, all but the block on
  public access, and then report an error at every `apply` until it is empty.
- **The permissions boundary**: the role changes in place.
- **The KMS key** and **the availability zone** cannot change, see "Move to
  another zone". OpenTofu and Terraform do accept it when `kms_key_arn` is
  emptied, but do not do that. The volumes keep their key, while the instance
  role loses the right to use it, and the server can no longer read what is
  already in the bucket. When it has to be, first attach a policy for the key to
  the role, as for another key in [The bucket](#the-bucket). Also then, a bucket
  that the deployment created encrypts new objects with a key of S3 and no longer
  with yours.
- **The name** must stay as it is. A new `name` in OpenTofu or Terraform
  replaces the security groups, the role, the push policy and the secrets. It
  also tries to replace a bucket that the deployment created. When that holds
  objects, the `apply` deletes most settings of the bucket and then fails, as
  with `bucket_name`. The old ingest clients group cannot be deleted while nodes
  carry it, and nodes that know only the old group and the old push secret can
  no longer push. A new stack name in CloudFormation creates a second, separate
  deployment.

None of these changes deletes the data volume. A shorter retention does
delete what is older than the new limit.

**Before the server gets another bucket**, clear what its stores keep on the
data volume. First
[check that everything is in the bucket](#check-that-everything-is-in-the-bucket).
Leave the services stopped, delete the two directories, and then apply:

```sh
sudo rm -rf /var/lib/observability/stores/mimir /var/lib/observability/stores/loki
```

The server makes them again when the instance starts. If the apply does not get
that far, run `sudo systemctl restart qdb-observability-server` before you start
the services again. Mimir and Loki cannot make the directories themselves.

Without this deletion the history is split between the buckets. Loki uploads
index files to the new bucket, also those that the old one has, and they name
logs that only the old bucket holds. Queries for those logs then fail. Mimir
uploads only the metrics that the old bucket had not received. Those that it had
received stay visible for a while, and then disappear.

While the server is away the nodes hold back what they cannot deliver and
send it when the server is back. This has limits. Metrics are held for about
two hours, less on a node that produces many. Logs are sent as long as their
files exist on the node under the names that the agent follows, and Loki
refuses lines older than seven days. In the test a stop and start of the
server left no gap in the metrics, and thirteen minutes without Loki left no
gap in the logs. A replacement of the image under load left no gap in either, see
[What a lost or a replaced server costs](#what-a-lost-or-a-replaced-server-costs).
An agent that is restarted while the server is away loses the lines it had read
and not yet delivered.

### Replace the image

Build the new image with `build.sh`. The running server does not change until
the next deployment. The data volume, the bucket and the address stay in a
replacement.

OpenTofu and Terraform replace the instance in the next `apply`, whatever else
it changes. The plan shows it.

Update the module or template together with the image, to the same version. An
image that misses a setting of its deployment says so in the journal of
`qdb-observability-server`, and neither Mimir, Loki nor Grafana starts.

CloudFormation starts a replacement before it removes the old instance,
which cannot work while the old one holds the address and the volume. It
takes two updates: first `ServerInstanceEnabled` set to `"false"`, then
`"true"`, which starts the new image.

**With CloudFormation, a build also affects updates that are not about the
image.** Every update reads the SSM parameter again. After a build, an update
that only changes the retention therefore tries to replace the instance too. It
fails, and is rolled back. A [change set](#cloudformation) shows this before.
Either replace the image first, with the two updates, or keep the running
image: set `ServerAmiId` to its id, which this prints, in the same update:

```
aws ec2 describe-instances --query 'Reservations[0].Instances[0].ImageId' \
  --output text --instance-ids "$(aws cloudformation describe-stacks \
    --stack-name qdb-monitoring --output text \
    --query 'Stacks[0].Outputs[?OutputKey==`InstanceId`].OutputValue')"
```

To decide yourself when a server gets a new image, set `ami_id` or
`ServerAmiId` for good. A new image is then a new value there, or an empty one
for the last build: one `apply`, or the second of the two updates. Set it to
the id of an earlier image to go back to that one. Also set it when you build
for two architectures, because the parameter holds only the last build of
either. Before you empty `ServerAmiId`, make sure that `ServerAmiParameterName`
names the parameter that `build.sh` writes, see
[CloudFormation](#cloudformation).

**From a version without TLS**, where Grafana answered on port 3000 and nodes
pushed to ports 9090 and 3100, the server, its deployment and the nodes only
work together at the same version. Nothing refuses a mixture, and it cuts the
server off:

1. Build the server image and the node images, or have the installer of the
   node component ready.
2. Update the server with the new module or template and the new image at the
   same time: one `apply`, or both updates of CloudFormation with the new
   template. The address, Grafana's database and the admin password stay. The
   metrics and logs do not, see below. Grafana is at the output
   `grafana_url` from now on.
3. Update every node right after that: the new node component, and the policy
   and the settings of [At deployment](#at-deployment). Until then it sends
   nothing, and the metrics that it holds back are lost when its Alloy
   restarts.

**From a version that did not use S3**, make sure before the update that the
server will reach the bucket. Otherwise it takes in nothing that belongs there:

- The subnet needs a route to S3: a gateway endpoint or a NAT gateway.
- A permissions boundary must allow `s3:ListBucket` on the bucket, and
  `s3:GetObject`, `s3:PutObject`, `s3:DeleteObject` and
  `s3:AbortMultipartUpload` on its objects. With `kms_key_arn` it must also
  allow `kms:Decrypt` and `kms:GenerateDataKey` through S3.

**From a version that accepted a bucket of another account**, run the
`head-bucket` check of [The bucket](#the-bucket) before the update when you set
`bucket_name` or `ServerBucketName`. The role of the server no longer has a right
to a bucket of another account. The update succeeds all the same, and Mimir and
Loki can then neither read nor write there. When the check fails for this reason,
first give the server a bucket in its own account, as described for `bucket_name`
in [Change a setting](#change-a-setting).

**From a version whose data volume had 50 GiB by default**, keep the size that the
volume has. When you never set it, set `data_volume_size_gb` to 50 before the
update, or keep `ServerDataVolumeSizeGb` at `"50"` in your parameters file. The
default is 20 now, and an EBS volume cannot shrink: AWS refuses the change, and
the `apply` or the stack update fails. An `apply` that also brings a new image can
have removed the old instance by then. Only a new volume can be smaller, from a
new deployment or from the replacement that [The data volume](#the-data-volume)
shows for OpenTofu and Terraform. It starts with an empty database of Grafana.

**From a version that kept the metrics or the logs on the data volume**, those
from before are not copied to the bucket, and Grafana no longer shows them. The
users, dashboards and silences in Grafana stay. The old metrics and logs still
take their space on the volume. Once you are sure that you will not go back to
the old image, delete them in a [shell](#get-a-shell) on the server:

```
sudo rm -rf /var/lib/observability/prometheus /var/lib/observability/loki
```

Take care to name these two directories exactly. Mimir and Loki now keep their
files in `/var/lib/observability/stores`, which must stay. Nothing deletes the
two directories by itself.

A newer image may number its system users differently. The server hands
the directories on the data volume to the right users when it starts.

### Security updates

A running server installs the security updates of Debian every day, and no
other updates. This covers nginx and the operating system. Grafana, Mimir, Loki
and Alloy do not come from Debian and stay at the version of the image, so a
security fix for one of them needs a [new image](#replace-the-image).

Nothing restarts the server by itself. A new kernel takes effect at the next
restart, and so can a fix in a library that a running service uses.

### Move to another zone

An EBS volume belongs to one availability zone and keeps its KMS key.
OpenTofu and Terraform refuse a subnet in another zone, or another key, at
plan time. CloudFormation supports neither change: the update fails and the
stack is rolled back. Do not count on a snapshot from it.

Deploy a second server under another name in the new zone instead, attach
its ingest clients group to the nodes and its push policy to their roles, and
give them its `QDB_OBS_SERVER`, or its two URLs when they have those, and its
`QDB_OBS_PUSH_SECRET_ID`. Keep the old server until nobody needs its data any
more, then remove it.

The new server can also take over the metrics and logs: deploy it with the old
one's `bucket_name`. Two servers must never share a bucket, so stop the old one
for good before, as shown in
[Check that everything is in the bucket](#check-that-everything-is-in-the-bucket),
and set its `instance_enabled` to `false`. **Give the new server the
`metrics_retention_days` and `logs_retention_days` of the old one when you deploy
it.** From its first start it deletes what is older than its own values, and the
default is 30 days. What only Grafana's database holds, such as users, stays
behind, see [The data volume](#the-data-volume).

A bucket that the old deployment created still belongs to it. **Never empty that
bucket when you remove the old deployment**, and follow "To keep a bucket that
the deployment created" in [Remove](#remove). The usual removal would delete the
data or the settings of the bucket that the new server uses.

### Get a shell

There is no SSH key and no open SSH port. Use Session Manager:

```
# OpenTofu or Terraform
aws ssm start-session --target "$(tofu output -raw instance_id)"

# CloudFormation
aws ssm start-session --target "$(aws cloudformation describe-stacks \
  --stack-name qdb-monitoring --output text \
  --query 'Stacks[0].Outputs[?OutputKey==`InstanceId`].OutputValue')"
```

The instance role allows Session Manager and Run Command and no other part
of Systems Manager: inventory, patching and State Manager associations need
permissions that it does not have.

### Rotate certificates and credentials

| What                                                                       | When                                      | How                                                           |
| -------------------------------------------------------------------------- | ----------------------------------------- | ------------------------------------------------------------- |
| [The server's certificate](#the-servers-certificate), signed by its own CA | Never by hand                             | The server makes a new one every day                          |
| [The server's certificate](#the-servers-certificate), your own             | Before it expires                         | A new value in the TLS secret                                 |
| [The push token](#the-push-token)                                          | After a leak, or as your rules ask        | `server-tls rotate-push`                                      |
| [The CA of the server](#the-ca-of-the-server)                              | After a leak, or before its ten years end | `server-tls rotate-ca`                                        |
| The Grafana admin password                                                 | As your rules ask                         | A new value in its secret, see [Sign in](#sign-in-to-grafana) |
| The QuasarDB monitoring user's key                                         | As your rules ask                         | On the nodes, see [The key on the node](#the-key-on-the-node) |

None of these needs a restart of a node. Where a node has to wait for a new
token or CA, it holds its metrics and logs back and sends them afterwards. No
data is lost as long as every node can read the push secret again within about
two hours and Alloy is not restarted while it waits, see
[what is lost when something stops](#transport-nodes-push).

The commands for the server run in a [shell](#get-a-shell) on it. The two
`rotate` commands write secrets: `rotate-push` the push secret, `rotate-ca` the
TLS secret and the push secret. When you denied the instance role to do that, take
the denial away first and put it back afterwards, see
[Sign in to Grafana](#sign-in-to-grafana).

#### The server's certificate

There is nothing to do for a certificate that the server's own CA signed. To
have a new one at once:

```sh
sudo systemctl restart qdb-observability-tls
```

[Trust the certificate of the server](#trust-the-certificate-of-the-server)
shows how to use a certificate of your own. To renew it, put the new one into
the TLS secret in the same way and run the command above, or wait for the next
day. When the same CA signed it, the nodes notice nothing. With another CA
they wait for up to 20 minutes, as after a rotation of the CA.

#### The push token

1. Make a new token:

   ```sh
   sudo /usr/local/lib/qdb-observability/server-tls rotate-push
   ```

   From then on the server accepts the new token and the one before it, so no
   node is refused. When the server refuses the certificate in the TLS secret,
   the command stops with the reason and makes no token. Put
   [a good certificate](#trust-the-certificate-of-the-server) there first.

2. Wait 20 minutes. By then every node has read the new token. A node that
   could not read the secret goes on with the old one, and says so in its
   journal: `sudo journalctl -u qdb-observability-push-credential`.
3. After a leak, do step 1 a second time. The server accepts no more than two
   tokens, so the leaked one is out within a minute.

A node that still has a token from before is refused after the second time. It
loses nothing until its buffers are full, but its data is missing until it can
read the secret. The server names the address of such a node:

```sh
sudo journalctl -u nginx --since '20 minutes ago' | grep may_push=0
```

Every request on port 8443 without a valid token has such a line. That of a node
has a `uri` that ends in `/push`.

Leave 20 minutes between a new token and a new CA, or a certificate of another
CA. The CA goes to the nodes through the same secret. The old token is then
accepted only until the server reads its secrets again, at the next boot or within
a day, and a node that still has it waits until it has read the secret. A new CA
is also no way to shut out a leaked token: for that, do step 1 twice as above.

#### The CA of the server

`openssl x509 -in ca.crt -noout -enddate` shows when the ten years end.

1. Make a new CA:

   ```sh
   sudo /usr/local/lib/qdb-observability/server-tls rotate-ca
   ```

   The server puts it into the push secret and uses a certificate of it at
   once. This also replaces a certificate of your own, and is the way back
   from one.

2. The nodes refuse the server until they have read the new CA, for up to 20
   minutes. In that time alerts such as "Host not reporting" fire. To make it
   shorter, have all nodes read the secret now, from your own machine:

   ```
   aws ssm send-command --document-name AWS-RunShellScript \
     --instance-ids <node> <node> \
     --parameters 'commands=["systemctl start qdb-observability-push-credential"]'
   ```

3. Get the new `ca.crt` as shown in
   [Trust the certificate of the server](#trust-the-certificate-of-the-server)
   and import it into the browsers in place of the old one. After a leak, do
   not leave the old one in any browser: whoever has its key can still pretend
   to be any site there.
4. After a leak of the key, also change [the push token](#the-push-token) twice, the
   first time 20 minutes after step 1. Whoever has the key could pretend to be the
   server to every node that still trusted the old CA, and read the token.

#### A new DNS name while clusters are connected

A node keeps the address or name that it was deployed with. Only the token and
the CA reach it by themselves. In this order all of them go on pushing:

1. Make the DNS record. When the nodes use an earlier name, prepare the
   server for both names. With a certificate of your own, put one into the TLS
   secret that covers the old name and the new one. With the server's own CA,
   give the nodes the server's address in place of the name first: its
   certificate covers the address and only one name.
2. Keep the next step away from the nodes.

   With CloudFormation: in every stack that imports `ServerAddress`,
   `GrafanaUrl`, `RemoteWriteUrl` or `LokiPushUrl`, put the present value in
   place of the import, and update the stack. No node changes by that. While a
   stack imports one of the four, the next step fails and is rolled back.

   With OpenTofu or Terraform, when the server and the cluster are in one root:
   give the cluster the two URLs that its nodes have now, in place of those in
   the output `ingest`. Otherwise the next step changes the nodes in the same
   apply. The plan must show no change of a node:

   ```hcl
   ingest = merge(module.monitoring_server.ingest, {
     remote_write_url = "https://<present name or address>:8443/api/v1/push"
     loki_push_url    = "https://<present name or address>:8443/loki/api/v1/push"
   })
   ```

   Do the same with `server_address` when your cluster uses it. A cluster in
   another root that reads `ingest` needs no edit, but do not apply its root
   before step 4.

3. Set `dns_name` and apply. The server stops and starts. Wait until
   [it is ready](#check-that-the-server-is-ready) and Grafana shows the newest
   metrics and logs of every node. A node that is restarted or replaced before
   that loses data that it still holds back.
4. Give every node the new name, as `QDB_OBS_SERVER` or in its two URLs, see
   [At deployment](#at-deployment). The stacks of step 2 can import the values
   again, and the cluster of step 2 can take `ingest` as it is.

   New user-data alone does not reach a node that is already up: cloud-init
   writes `node.env` only at the first boot. Replace the instance, or make the
   same change in `/etc/qdb-observability/node.env` on it and run
   `sudo systemctl restart qdb-observability-node alloy`. Before the next step,
   `/run/qdb-observability/alloy.env` on every node must show the new name.

5. Only then, if you want one, give the server a certificate of your own that
   covers only the new name.

#### A secret that was made anew

When a deployment had to make a secret again, for example because somebody had
deleted it, the server fills it at its next boot. The new secret has another
ARN. For the push secret, give every node the new one as
`QDB_OBS_PUSH_SECRET_ID`; the policy `push_policy_arn` follows by itself. For
the TLS secret the server makes a new CA, so steps 2 and 3 of
[The CA of the server](#the-ca-of-the-server) apply.

Only OpenTofu and Terraform make a deleted secret again, at the next `apply`.
CloudFormation does not notice that one is gone, and without the TLS secret or
the push secret nginx does not start at the next boot. Bring the secret back
while Secrets Manager still keeps it, which is 30 days unless the deletion said
otherwise. Its value and its ARN are then as before:

```
aws secretsmanager restore-secret --secret-id <secret ARN>
```

### Protect the data

Nothing protects the data volume and the secrets by default, so that a removal
can delete everything. Only a bucket that holds objects is refused by both
tools, and by then the rest is gone. For a server whose data matters, add
protection that a removal must first take away.

For CloudFormation, a stack policy refuses updates that replace or delete the
volume, the secrets or the bucket, and termination protection refuses the
deletion of the stack. Run this from the root of the repository:

```
aws cloudformation set-stack-policy --stack-name qdb-monitoring \
  --stack-policy-body file://cloudformation/stack-policy.example.json
aws cloudformation update-termination-protection \
  --stack-name qdb-monitoring --enable-termination-protection
```

OpenTofu and Terraform take `prevent_destroy` only as a fixed value inside
the module. Use your own copy of the module and add a file
`protect_override.tf` to it, which both tools merge into the resources:

```hcl
resource "aws_ebs_volume" "data" {
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket" "data" {
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_secretsmanager_secret" "grafana_admin" {
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_secretsmanager_secret" "tls" {
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_secretsmanager_secret" "push" {
  lifecycle {
    prevent_destroy = true
  }
}
```

Every plan that would delete one of them then fails, except when the module call
itself is gone from your configuration: the protection goes with it, and the
`apply` deletes them.

Before you [remove](#remove) the server, take the protection away. With OpenTofu
or Terraform delete the file. With CloudFormation:

```
aws cloudformation update-termination-protection \
  --stack-name qdb-monitoring --no-enable-termination-protection
```

### Remove

The order matters. AWS deletes no bucket that holds objects, and a server that
runs goes on writing into its bucket, once more when it stops:

1. Detach the ingest clients security group from every node and the push policy
   from every role. AWS deletes neither while it is in use. The same holds for
   the server's security group while a rule of another group in the same VPC
   names it. A rule in a peered VPC does not hold the group back, but it stays
   behind: delete it there. OpenTofu and Terraform notice what is in use only
   after they have deleted a part of the rest. CloudFormation refuses at once to
   delete a stack whose exports another stack imports.
2. Remove the instance alone: set `instance_enabled` to `false`, or
   `ServerInstanceEnabled` to `"false"`, and apply or deploy.
3. Delete the metrics and logs in the bucket. **Not when another server has
   taken the bucket over**: this would delete the data of that server. Keep the
   bucket then, as described below. The name is the output `bucket_name`
   (`BucketName`). For a bucket that the deployment created:

   ```
   aws s3 rm s3://<bucket> --recursive
   ```

   The deployment never deletes a bucket of your own, so there you can leave out
   this step. These two commands delete everything below the two prefixes,
   whoever wrote it, also what an earlier monitoring server left there. Add
   `--dryrun` first, to see the list and delete nothing:

   ```
   aws s3 rm s3://<bucket>/mimir/ --recursive
   aws s3 rm s3://<bucket>/loki/ --recursive
   ```

   In a bucket with versioning they only add delete markers. The old versions
   stay until the lifecycle rule of your bucket removes them.

4. Remove the rest, with one of these. This deletes the data volume, the three
   secrets and the bucket that the deployment created. When you protected them,
   take that away first, see [Protect the data](#protect-the-data):

   ```
   tofu destroy
   aws cloudformation delete-stack --stack-name qdb-monitoring
   ```

When the bucket still holds objects, step 4 fails at the bucket, and the data
volume and the secrets are gone all the same. Empty the bucket and repeat
step 4. After a failed `tofu destroy` the bucket has also lost settings: the
encryption with your key, the rule for unfinished uploads and the policy that
refuses plain HTTP. If you decide to keep it after all, set them again. The
block on public access stays, when the last `apply` was with this version of the
module. With CloudFormation the bucket still has all of them.

**To keep a bucket that the deployment created**, leave out step 3. Before
step 2,
[check that everything is in the bucket](#check-that-everything-is-in-the-bucket).
With OpenTofu or Terraform, take the bucket and its settings out of the state
before step 4, and go on to the `destroy` directly, because an `apply` would
create a new bucket. In the example root:

```
tofu state rm \
  module.monitoring_server.aws_s3_bucket.data \
  module.monitoring_server.aws_s3_bucket_lifecycle_configuration.data \
  module.monitoring_server.aws_s3_bucket_policy.data \
  module.monitoring_server.aws_s3_bucket_public_access_block.data \
  module.monitoring_server.aws_s3_bucket_server_side_encryption_configuration.data
```

With CloudFormation the deletion of the stack fails at the bucket while it holds
objects. **An empty bucket is deleted.** After the failure, repeat the deletion
and leave the bucket out. CloudFormation accepts that only for a stack in the
state `DELETE_FAILED`:

```
aws cloudformation wait stack-delete-complete --stack-name qdb-monitoring
aws cloudformation delete-stack --stack-name qdb-monitoring \
  --retain-resources ServerBucket
```

The first command ends with an error once the deletion has failed.

The images and their snapshots stay until they are removed, and so does the
parameter that names the last image. The first command lists the images of
all builds, the second removes one of them, and the third removes the
parameter. Keep an image that a server runs, and the one that the parameter
names while it exists. Remove the parameter last, and only when no server in
the account and region is left: other deployments read it, and so does
`tofu destroy` while the instance is enabled and `ami_id` is not set.

```
aws ec2 describe-images --owners self \
  --filters 'Name=name,Values=QuasarDB-Monitoring-Server-*' \
  --query 'Images[].[ImageId,Name]' --output text
aws ec2 deregister-image --image-id ami-xxxxxxxxxxxxxxxxx --delete-associated-snapshots
aws ssm delete-parameter --name /qdb/observability/server/ami-id
```

The first command does not show an image that was built with another name
(`-var name=...`). Put that name in the filter to find it. A parameter that
you named with `--parameter` is removed in the same way as the third.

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
Grafana Alloy, the statistics collector, the `aws` command of Debian and,
with `--qdb-version`, the QuasarDB C API library of that version (36 MB). It
enables its services and starts nothing: without the settings file below the
component stays idle.

Running the installer again updates the installation. When that upgrades
Alloy, the Alloy package restarts a running Alloy. The installer itself
restarts nothing. On a host that is already up, reboot afterwards or run:

```sh
sudo systemctl restart qdb-observability-node alloy qdb-stats-collector
```

Until then the old version goes on running. Do it while the server can be
reached, because a restarted Alloy loses what it still holds back.

The installer refuses a host that already has an Alloy configuration or
service override of its own, or an account `qdbobs` that is not a system
account without a login shell. It adds the Grafana package repository to the
host, as `/etc/apt/sources.list.d/grafana.list`.

### At deployment

A node needs three things of the server's deployment:

1. The network, in one of two ways:
   - Attach the group `ingest_client_security_group_id` to the node. Its
     members may open port 8443 of the server. The group allows that one way
     out and nothing in, so it widens nothing else on the node. It belongs to
     the VPC of the server, and the node must be in that VPC too.
   - Or attach nothing and write two rules for a group that the node has
     already, both for TCP port 8443: ingress on the server's group
     `security_group_id` from your group, and egress on your group to the
     server's group. The rules belong to your deployment, and that of the
     server leaves them alone.

   In both cases a group of the node itself must also allow the way out to
   Secrets Manager on TCP port 443, which the subnet reaches through a NAT
   gateway or a VPC endpoint. A node that has never been able to read the
   push secret sends nothing at all, see
   [The push credential](#the-push-credential).

   A node in a peered VPC of the same region uses the second way, once the
   peering is active and both VPCs have routes for it. Between regions a rule
   cannot name a group: open the server to the addresses of the nodes with
   `ingest_ingress_cidr` or `ServerIngestIngressCidr`, and allow the way out to
   the server's address on a group of the node. Such a node reads the push secret
   in the region of the server. A VPC endpoint for its own region is not enough
   for that: it needs a NAT gateway or another route there. A node in another AWS
   account is not covered, because it
   may not read the push secret.

2. The permission: attach the policy `push_policy_arn` to the node's role.
3. The values: write `/etc/qdb-observability/node.env`, for example with
   cloud-init. `QDB_OBS_PUSH_SECRET_ID` is the output `push_secret_arn`. In
   place of `QDB_OBS_SERVER` you can set `QDB_OBS_REMOTE_WRITE_URL` to
   `remote_write_url` and `QDB_OBS_LOKI_URL` to `loki_push_url`.

Nothing of this has to be copied by hand. With OpenTofu or Terraform, all of it
is in the output `ingest`: pass `module.monitoring_server.ingest` on in the same
root, or read it from the state of the server with `terraform_remote_state`.
Whoever reads the outputs that way can read the whole state. Where that is too
much, write `ingest` as JSON into an SSM `String` parameter from your root of the
server. Read it with `jsondecode` from the attribute `insecure_value` of the data
source `aws_ssm_parameter`: the object holds no secret, and `value` would hide
it in every plan. In CloudFormation, give the stack of the
cluster the name of the server's stack as a parameter, here
`MonitoringStackName`, and import the values:

```yaml
Fn::ImportValue: !Sub "${MonitoringStackName}-PushSecretArn"
```

Three examples show it whole:

- [`terraform/examples/server-and-cluster`](terraform/examples/server-and-cluster/main.tf):
  the server and a cluster in one root.
- [`terraform/examples/cluster-from-remote-state`](terraform/examples/cluster-from-remote-state/main.tf):
  a cluster in a root of its own, which reads the state of the server.
- [`cloudformation/examples/consumer.yaml`](cloudformation/examples/consumer.yaml):
  a stack with one node, which takes the name of the server's stack. A comment
  in it has the two rules for a node without the server's group.

Remove a cluster before the server, see [Remove](#remove).

The settings file, written with cloud-init:

```yaml
#cloud-config
write_files:
  - path: /etc/qdb-observability/node.env
    content: |
      QDB_OBS_SERVER=10.0.0.10
      QDB_OBS_PUSH_SECRET_ID=arn:aws:secretsmanager:...
      QDB_OBS_CLUSTER=production
      QDB_OBS_USER_SECURITY_SECRET_ID=arn:aws:secretsmanager:...
```

| Setting                           | Default                                      | Meaning                                                                                                                                                  |
| --------------------------------- | -------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `QDB_OBS_SERVER`                  | required, unless both URLs below are set     | The server's `private_ip`, or its `dns_name` when it has one. Not used when both URLs below are set                                                      |
| `QDB_OBS_PUSH_SECRET_ID`          | none                                         | The server's `push_secret_arn`: the secret with the token and the CA for the pushes, see "The push credential". Without it the server refuses every push |
| `QDB_OBS_CLUSTER`                 | `quasardb`                                   | Value of the `cluster` label                                                                                                                             |
| `QDB_OBS_HOST`                    | the hostname                                 | Value of the `instance` label of metrics and the `host` label of logs. Unique in the cluster: two hosts with one name mix their data                     |
| `QDB_OBS_QDBD`                    | `auto`                                       | Collect from `qdbd`: `true`, `false`, or `auto` when `/usr/bin/qdbd` exists                                                                              |
| `QDB_OBS_REST`                    | `auto`                                       | Collect from `qdb_rest`, likewise                                                                                                                        |
| `QDB_OBS_USER_SECURITY_SECRET_ID` | none                                         | Secrets Manager secret that holds the monitoring user's security file                                                                                    |
| `QDB_OBS_USER_SECURITY_FILE`      | `/etc/qdb-observability/monitoring-user.key` | The same as a file on the node, used when no secret is set. When it is set, the file must exist                                                          |
| `QDB_OBS_CLUSTER_PUBLIC_KEY_FILE` | `/usr/share/qdb/cluster_public.key`          | Public key of a secured cluster                                                                                                                          |
| `QDB_OBS_NODE_URI`                | `auto`                                       | Address of the local node, one only; `auto` reads it from `qdbd.conf`, where it can be an address, an interface or a hostname                            |
| `QDB_OBS_WRITE_PROBE`             | `false`                                      | Also write and remove one entry per scrape in the node's local storage and report `qdb_node_writable`. It does not test a write to the cluster           |

For other paths and ports:

| Setting                        | Default                                  | Meaning                                |
| ------------------------------ | ---------------------------------------- | -------------------------------------- |
| `QDB_OBS_REMOTE_WRITE_URL`     | `https://<server>:8443/api/v1/push`      | Where metrics go                       |
| `QDB_OBS_LOKI_URL`             | `https://<server>:8443/loki/api/v1/push` | Where logs go                          |
| `QDB_OBS_QDBD_CONFIG`          | `/etc/qdb/qdbd.conf`                     | Read for `QDB_OBS_NODE_URI=auto`       |
| `QDB_OBS_QDBD_LOG_DIR`         | `/var/log/qdb`                           | Directory of the `qdbd` log files      |
| `QDB_OBS_ROCKSDB_LOG`          | `/var/log/qdb/rocksdb/LOG`               | The RocksDB log                        |
| `QDB_OBS_REST_LOG`             | `/var/log/qdb/qdb_rest.log`              | The `qdb_rest` log file                |
| `QDB_OBS_REST_METRICS_ADDRESS` | `127.0.0.1:40443`                        | Where `qdb_rest` serves `/metrics`     |
| `QDB_OBS_REST_METRICS_SCHEME`  | `https`                                  | `http` for a `qdb_rest` without TLS    |
| `QDB_OBS_COLLECTOR_ADDRESS`    | `127.0.0.1:9471`                         | Where the statistics collector listens |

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

### The push credential

The server fills its push secret at the first boot: a token that is the same
for all nodes, and the certificate of its CA. A node needs only the ARN of the
secret and the policy `push_policy_arn` on its role. The rest of this section
is for those who want to know more, or who use the node component with another
server.

The secret holds a JSON object with two texts:

```json
{ "token": "<64 hexadecimal digits>", "ca": "<certificates in PEM form>" }
```

A secret without a token of this form is refused, and so is one whose `ca` is
missing or is neither certificates nor an empty text.

Alloy sends the token as `Authorization: Bearer <token>` with every push of
metrics and logs, and accepts only a server certificate that one of the
certificates in `ca` vouches for. An empty `ca` stands for the public CAs that
Debian trusts. When you set a push secret and the two URLs yourself, both URLs
must start with `https://`. Any other address is refused and the node sends
nothing, because over `http://` the token would travel in clear text.

The policy allows `secretsmanager:GetSecretValue` on the current value of the
secret, and `kms:Decrypt` when a customer managed KMS key encrypts it.

The secret is read before every start of Alloy and every 15 minutes, into the
files `token` and `ca.crt` in `/var/lib/qdb-observability/push`, which only
root and Alloy can read. Any process on the node that can use the node's role
can read the secret itself, see [The key on the node](#the-key-on-the-node).

Alloy takes new files without a restart, so a node follows a change of the
secret within 20 minutes. To do it at once:

```sh
sudo systemctl start qdb-observability-push-credential
```

The command fails when the secret could not be used, also when the node still
has files from before. Alloy goes on running either way.

When the secret cannot be read or has another form, the node goes on with the
files that it has, also after a reboot. A node that never had them sends no
metrics and no logs: Alloy does not start, and tries again every 15 seconds.
Both cases are in the journal:

```sh
sudo journalctl -b -u alloy -u qdb-observability-push-credential
```

A node whose token the server does not accept gets the status 503 on every
push. Alloy logs that, holds the data back and tries again. The server names
the address of such a node in the journal of nginx, with `may_push=0` and a `uri`
that ends in `/push`. Any other request without a valid token is there too:
`sudo journalctl -u nginx`, or the source `monitoring` on the dashboard Logs.

### The key on the node

Reading from Secrets Manager needs `secretsmanager:GetSecretValue` on that
secret in the node's role. A secret under a customer managed KMS key also
needs `kms:Decrypt` on that key.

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
any Prometheus and Loki, with the two URLs in place of `QDB_OBS_SERVER`:

```
QDB_OBS_REMOTE_WRITE_URL=http://prometheus.example.com:9090/api/v1/write
QDB_OBS_LOKI_URL=http://loki.example.com:3100/loki/api/v1/push
QDB_OBS_CLUSTER=production
QDB_OBS_HOST=node-1
```

Prometheus accepts the metrics only when it runs with
`--web.enable-remote-write-receiver`. The nodes must reach both addresses. For
a server that asks for a bearer token, see
[The push credential](#the-push-credential); no other kind of credential is
supported. An `.alloy` file in `/etc/qdb-observability/alloy.d` is loaded next
to the configuration of this component and can collect more.

Most servers answer a wrong token with 401 or 403, and Alloy then drops the
data of that push for good. When you change the token, let the server accept
the old and the new one together until every node has read the new one, which
takes up to 20 minutes.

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
  It opens on one host; select more to compare them.
- **Logs**: the log lines by cluster, host, source and level, with a search
  for a regular expression or plain text. Each list shows the newest 500
  lines that match. For older ones, narrow the time range or open the query
  in Explore.

A node, a host or a REST API is known from its first report until 24 hours
after its last one. For that time it counts, and is shown as down when it
does not report or when the collector never got an answer. The overview and
the alerts use the same query for this. A cluster or host that reported
within the selected time range can be selected for longer than that.

The alert rules are in
`packer/monitoring-server/files/etc/grafana/provisioning/alerting/rules.yaml`:

| Rule                                         | Condition                                                                | Must hold for |
| -------------------------------------------- | ------------------------------------------------------------------------ | ------------- |
| QuasarDB node down                           | The latest answer within 1 minute is "down", or there is none            | 1 minute      |
| Host not reporting                           | The latest host metrics scrape within 2 minutes failed, or there is none | 2 minutes     |
| QuasarDB REST API down                       | The latest scrape within 1 minute failed, or there is none               | 1 minute      |
| QuasarDB REST API cannot reach the cluster   | The circuit breaker of `qdb_rest` is open                                | 1 minute      |
| QuasarDB sessions nearly exhausted           | More than 90% of a node's sessions are in use                            | 5 minutes     |
| QuasarDB requests failing                    | More than 5% of a node's requests of the last 5 minutes failed           | 5 minutes     |
| RocksDB background errors                    | A flush or compaction failed since `qdbd` started; stays until a restart | at once       |
| RocksDB slows down writes                    | RocksDB limits the write rate                                            | 2 minutes     |
| QuasarDB license expires soon                | Fewer than 30 days are left                                              | 1 hour        |
| QuasarDB REST API answers with server errors | More than 5% of the answers of the last 5 minutes are 5xx                | 5 minutes     |
| QuasarDB REST API is slow                    | A request took more than 5 seconds on average over 5 minutes             | 10 minutes    |
| QuasarDB REST API sessions nearly exhausted  | More than 90% of the sessions that `qdb_rest` allows itself are in use   | 5 minutes     |
| Disk space low                               | A writable filesystem has less than 15% free                             | 5 minutes     |
| Disk almost full                             | A writable filesystem has less than 5% free                              | 5 minutes     |
| Disk fills up within a day                   | Less than 40% free, and none left in 24 hours at the pace of the last 6  | 1 hour        |
| Inodes low                                   | A writable filesystem has less than 10% of its inodes free               | 5 minutes     |
| Filesystem became read-only                  | It was writable during the last day                                      | 2 minutes     |
| CPU usage high                               | More than 90% over 5 minutes, without iowait and steal                   | 5 minutes     |
| Memory low                                   | Less than 10% available                                                  | 5 minutes     |
| Disk saturated                               | More than 10 requests queued on average over 5 minutes                   | 30 minutes    |
| Host metrics incomplete                      | The CPU, disk, filesystem or memory metrics of a host cannot be read     | 5 minutes     |
| Errors in the QuasarDB log                   | `qdbd` logged a line of level error or above in the last 15 minutes      | at once       |
| Errors in the RocksDB log                    | The same for the RocksDB log                                             | at once       |
| Monitoring service down                      | Mimir, Loki or Grafana had no good scrape within 2 minutes               | 2 minutes     |
| Server certificate needs attention           | The server cannot apply it, or warned about it within the last hour      | 5 minutes     |
| Alert rules are not evaluated                | Evaluations failed or were skipped in the last 5 minutes                 | 10 minutes    |
| Alert notifications fail                     | A notification failed in the last 15 minutes                             | at once       |
| Loki does not accept logs                    | Loki answered pushes with a 5xx status in the last 5 minutes             | 5 minutes     |
| Loki does not delete old logs                | Loki did not apply the retention of the logs in the last 6 hours         | 5 minutes     |
| Object storage fails                         | Requests of Mimir or Loki to the bucket failed in the last 10 minutes    | 15 minutes    |
| Index of the metrics in the bucket is old    | Mimir has not renewed its list of the blocks in the bucket for 3 hours   | 5 minutes     |
| Metrics are not uploaded                     | A block waits for more than an hour, or Mimir could not write one        | 15 minutes    |
| Metrics in the bucket are not compacted      | Mimir has had no good compaction run for 3 hours                         | 5 minutes     |
| Metrics series nearly exhausted              | The server holds more than 80% of the series that it accepts             | 5 minutes     |
| Metrics are lost on the way to the server    | Alloy lost samples in the last 5 minutes                                 | at once       |
| Logs are lost on the way to the server       | Alloy dropped log lines in the last 5 minutes                            | at once       |
| Alloy component unhealthy                    | A part of Alloy is unhealthy or has exited                               | 10 minutes    |

Grafana evaluates the first four rules every 30 seconds and the others every
minute, so an alert comes up to one evaluation later than the table says. A
host that disappears needs both times: about two minutes for "QuasarDB node
down" and four for "Host not reporting". A scrape that fails counts at once.

What to know when reading an alert:

- **Unreachable or not reporting.** "QuasarDB node down" alone means that the
  host reports, and `qdbd` or its collector does not answer. Together with
  "Host not reporting" it means that nothing arrives from the host, and says
  nothing about `qdbd` itself.
- **Missing data is no recovery.** When the data behind a firing alert stops,
  the alert keeps firing until the data is back, for up to a day, or longer in
  the exception that the next point describes.
- **Planned removal.** A host that is removed on purpose is reported as down
  for 24 hours. Create a silence for its `instance` label before you remove
  it. After those 24 hours the host is forgotten and the alert resolves, with
  the annotation `grafana_state_reason: MissingSeries`: it is no longer
  watched, not repaired. There is one exception: no host with `qdbd` is left in
  any cluster, for example after the removal of the only cluster. Then "QuasarDB
  node down" goes on after the 24 hours for every host that stopped at about the
  same time as the last one, until another host with `qdbd` reports. The same
  holds for `qdb_rest` and "QuasarDB REST API down", and for every other alert on
  the metrics of `qdbd` or `qdb_rest` that was firing for such a host. Let the
  silences of all these hosts last until then.
- **Labels.** `severity` is `critical` or `warning`. `category` is
  `availability`, `database`, `rest`, `host`, `log` or `monitoring`.
- **Server certificate needs attention.** The server warns once a day while your
  own certificate has less than 21 days left or the nodes will not trust it. The
  alert then fires for about an hour, and again the next day. It keeps firing
  while the server cannot read its secrets or refuses what is in them.

The rules cannot report that the whole monitoring server is gone. For that,
let something outside of it ask `https://<server>/api/health` regularly.
When only nginx is down, the server goes on recording itself, and reports the
nodes as "Host not reporting".

### Notifications

With `alert_sns_topic_arn` set, alerts and recoveries are published to that
topic. Without it the rules still show their state in Grafana. In the test,
the message for a stopped `qdbd` reached the topic two minutes after the
stop, and the recovery two minutes after the start.

- The topic must be a **standard** topic. Do not use a FIFO topic, whose ARN
  ends in `.fifo`: Grafana uses the same deduplication id for all messages of
  a group, so SNS would silently drop a recovery that follows its alert
  within five minutes.
- Alerts on the metrics of the same host share a message, so a host that fails
  sends one message that lists every such rule it trips. The two alerts on errors
  in a log and "Server certificate needs attention" have the label `host` in place
  of `instance`. They share the message of their cluster, and a silence for them
  needs the label `host`. The first alert waits 30 seconds for others, and
  changes to the group follow at most every two minutes. An alert that comes and
  goes within those times may send no message. An alert that keeps firing is
  repeated every four hours.
- Delivery is at least once. When the server stops abruptly, Grafana can lose
  the record of what it sent and send it again, so a consumer must accept a
  repeated message.

To test the subscription without an alert, publish to the topic yourself:
`aws sns publish --topic-arn <arn> --message test`. To test the whole way,
stop `qdbd` on a test node and start it again after the message.

Two things to know about the numbers, both seen on QuasarDB 3.14.4:

- The RocksDB totals for flush and compaction bytes and for background
  errors keep growing between events. The dashboards therefore show a
  read and write rate from other statistics, and "errors or none" where a
  count would mislead.
- `qdbd` reports as used memory everything that is not free, the page cache
  included. The host's "Memory used" is the lower, more useful number.

Dashboards and rules are files in the image. To change one, change the file
and build a new image. A dashboard whose file is removed disappears with the
new image. A rule that is removed must also be named under `deleteRules` in
`rules.yaml`, because Grafana keeps its rules on the data volume.

## Check a deployment

Run the checks from the root of the repository, at the commit that the image
was built from: the first one expects the dashboards and alert rules of the
files next to it. The password goes into a file that only you can read
(`mktemp` creates it with mode 600) and that is removed afterwards:

```
password_file="$(mktemp)"
aws secretsmanager get-secret-value \
  --query SecretString --output text --secret-id <admin secret ARN> |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["password"])' \
  > "$password_file"
python3 verify/check_server.py --grafana <grafana_url> --ca-file ca.crt \
  --password-file "$password_file" --expect-qdbd-nodes 2
python3 verify/check_dashboards.py --grafana <grafana_url> --ca-file ca.crt \
  --password-file "$password_file"
rm -f "$password_file"
```

[Trust the certificate of the server](#trust-the-certificate-of-the-server)
shows how to get `ca.crt`. Leave `--ca-file` out when the server has a
certificate of a public CA. A certificate that is not trusted ends both
scripts at once.

Each of the two has its own exit status: 0 when everything passed, 1 when a
check failed, 2 when the checks could not run, for example because Grafana
does not answer. A script has to look at both.

`check_server.py` checks Grafana, its datasources, that every dashboard and
alert rule of the repository is there and evaluates, and that the server's
own metrics and logs arrive. What else it expects depends on the deployment:

| Option                  | Checks in addition                                                         |
| ----------------------- | -------------------------------------------------------------------------- |
| `--expect-sns`          | Alerts are routed to an SNS topic. It sends no message                     |
| `--expect-qdbd-nodes N` | Exactly N nodes report statistics, host metrics and logs                   |
| `--expect-rest`         | A `qdb_rest` host reports metrics and logs, and has answered a request     |
| `--expect-cluster NAME` | Nothing more: nodes, REST hosts and logs of other clusters no longer count |

Metrics must be at most a minute old, two for the server itself, and every
expected host must have logged in the last 15 minutes.

The check of log times compares the newest 20 lines of each QuasarDB source
with the times that Loki holds for them. It does not prove that every line
of every host kept its time: up to a quarter of the lines may carry no time
that the script understands. For the RocksDB log, which names no time zone,
it does not notice a time that is off by a whole number of quarter hours.

`check_dashboards.py` runs the queries of every dashboard panel through
Grafana, over the last hour. A panel passes when every query it shows
returns data. A variable whose values cannot be read is a failure too. Four
panels list only warnings, errors and failed queries, and may be empty,
which is reported as `EMPTY`: "QuasarDB errors and warnings" on the
overview, "Warnings and errors" and "Hosts and sources with the most
warnings and errors" on Logs, and "Warnings, errors and failed queries" on
REST API.

All other panels need data, so some deployments fail this check although
nothing is broken:

- Without a `qdb_rest` host, the REST API dashboard fails. With one, it
  needs requests and queries during the last hour.
- The QuasarDB part of the Node dashboard fails for a host without `qdbd`.

Each dashboard is checked with one selection: the overview with the first
cluster by name, Node and Logs with the cluster that has the most QuasarDB
nodes, REST API with the first cluster that has a `qdb_rest` host. Node
takes the first host of its cluster, the other two all hosts.
`--set NAME=VALUE` sets a variable on every dashboard that has it, for
example `--set cluster=NAME --set host=NAME` for another host on Node.

Both wait 30 seconds for Grafana to answer, or as long as `--wait SECONDS`
says. On a new server Grafana answers before every rule was evaluated and
before the first metrics and logs are in: give it a few minutes more.

### Check what a node may do

`check_ingestion.py` runs on a node and checks what the push port lets it do.
An empty push with the token must reach Mimir and Loki, and one without a
token or with a wrong one must be refused. So must a GET with the token of each
path in a sample: queries, other ways to push, and the settings, the state and
the metrics of the stores. That data arrives is what `check_server.py` with
`--expect-qdbd-nodes` shows.

The script takes the address, the token and the CA from the settings of Alloy
and must run as root. Its pushes are empty, so no series and no log line of
the node is stored.

The script is one file and a node has no copy of it. This sends it to the node
with Run Command, runs it there and prints the result. Run it from the root of
the repository. Nothing is installed on the node; SSM Agent keeps its usual
record of the command:

```
node=<instance id of a node>
script="$(base64 < verify/check_ingestion.py | tr -d '\n')"
command_id="$(aws ssm send-command --document-name AWS-RunShellScript \
  --instance-ids "$node" \
  --parameters "commands=[\"echo $script | base64 -d | python3 -\"]" \
  --query Command.CommandId --output text)"
aws ssm wait command-executed --command-id "$command_id" --instance-id "$node"
aws ssm get-command-invocation --command-id "$command_id" --instance-id "$node" \
  --query '[Status, ResponseCode, StandardOutputContent, StandardErrorContent]' \
  --output text
```

This needs a node that Systems Manager manages. `install.sh` does not set that
up. On any other node, copy the file there and run
`sudo python3 check_ingestion.py`.

It prints one line for each check and has the same exit status as the other
two: 0, 1 or 2. Run Command calls the last two `Failed`, and `wait` then ends
with an error; the last command shows why. It prints the state of the command
and the exit status first. A run without the line `N of M checks passed`
checked nothing, also when its state is `Success`.

Each run leaves about twenty refused requests in the journal of nginx on the
server, some of them with `may_push=0`. The server sends these lines to Loki,
where they count as warnings of the monitoring server.

With the default settings a node reaches only port 8443, because the security
group of the server admits it to nothing else. When one of the `ui_ingress`
settings covers the node, it also reaches the sign-in of Grafana on port 443.
The run above looks at port 8443 only. What the server itself would answer on
the other ports is checked with `--all-ports`: Grafana's port must serve no
plain HTTP, and the ports of Grafana, Mimir, Loki and Alloy must refuse a
connection. For the time of that check, both sides must allow these ports. A
group of the node itself must let it out to them; the group of the test fixture
does. And the group of the server must admit the node:

```
ports=(443 3000 3100 7946 9009 9090 9095 9096 12345)
rule=(--group-id <security_group_id> --protocol tcp \
  --cidr <private address of the node>/32)
for port in "${ports[@]}"; do
  aws ec2 authorize-security-group-ingress "${rule[@]}" --port "$port"
done
# Run the check as above, with "python3 - --all-ports" in the command.
for port in "${ports[@]}"; do
  aws ec2 revoke-security-group-ingress "${rule[@]}" --port "$port"
done
```

Take the rules away also when the check failed. When the first loop says that
the rule for a port already exists, it was there before: leave that port out
of the second loop.

## Test fixtures

`fixtures/` holds what was used to test the above. These are examples, not
supported images: they are built plainly, without hardening, and they are
not how to run QuasarDB in production.

- `fixtures/packer/qdbd` and `fixtures/packer/qdb-rest`: a QuasarDB node
  image and a REST API image. Both install the node component exactly as
  shown above.
- `fixtures/opentofu/cluster`: a secured two-node cluster and one REST
  instance with a small workload, which push to a monitoring server.
- `fixtures/opentofu/alert-topic`: an SNS topic with an SQS queue
  subscribed, to read the alerts that arrive.

QuasarDB runs here without a license file, as the community edition, which
allows two nodes. Each directory has a short README of its own.

### From nothing to a running cluster

Before you start, on top of the [requirements](#requirements):

- The private subnet needs a way out (a NAT gateway), and the machine that
  runs Packer and opens Grafana must reach addresses in it.
- The four instances use eight vCPUs of the EC2 quota "Running On-Demand
  Standard instances", and each image build two more while it runs. A new
  account can have less:
  `aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A`
- Instances, volumes, snapshots and the NAT gateway cost money until they
  are removed, see [Remove everything](#remove-everything).

Run every block from the root of the repository. In every directory, copy
the `.example` variable file first and fill it in.

1. Build the server image, see [Build the server image](#build-the-server-image),
   and the two fixture images. Each build prints the id of its image. Those
   of the fixture images are also written to `packer-manifest.json`:

   ```
   (cd fixtures/packer/qdbd     && packer init . && packer build .)
   (cd fixtures/packer/qdb-rest && packer init . && packer build .)
   ```

2. Create the alert topic:

   ```
   (cd fixtures/opentofu/alert-topic && tofu init && tofu apply)
   ```

3. [Deploy the server](#deploy-the-server) with the
   `topic_arn` of step 2 as `alert_sns_topic_arn` (CloudFormation:
   `ServerAlertSnsTopicArn`).
4. Deploy the cluster with these values:

   | Variable of the cluster      | Comes from                                                                                                                                       |
   | ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
   | `qdbd_ami_id`, `rest_ami_id` | The two fixture images                                                                                                                           |
   | `ingest`                     | What `tofu output ingest` prints in the directory of the server. With CloudFormation, five outputs of the stack, which the `.example` file names |

   The cluster has no variable for the region. It goes to that of `AWS_REGION`,
   which must be the region of the server:

   ```
   export AWS_REGION=us-east-1
   (cd fixtures/opentofu/cluster && tofu init && tofu apply)
   ```

   Two example roots take `ingest` from the server without a copy. Run `tofu`
   and `tofu output` in their own directory. Both have a variable `region`, which
   must name the same region as `AWS_REGION`:
   - `terraform/examples/cluster-from-remote-state`, in place of this step. It
     reads the state file in `terraform/examples/monitoring-server`, so deploy
     the server in that directory in step 3.
   - `terraform/examples/server-and-cluster`, in place of steps 3 and 4. It takes
     no alert topic. So leave out step 2, [See an alert arrive](#see-an-alert-arrive)
     and step 3 of [Remove everything](#remove-everything).

   With a server from CloudFormation, a single node can take the place of the
   cluster, see [A single node with CloudFormation](#a-single-node-with-cloudformation).
   That section has a check of its own. So leave out step 5 and
   [See an alert arrive](#see-an-alert-arrive), which need the cluster. To check
   the server too, run `check_server.py` without `--expect-qdbd-nodes`.

   **Warning:** the database is on the root volumes of the nodes. A later
   `apply` that changes an image, the name, the node count, the server's
   URLs or a secret replaces nodes and destroys their data, and a
   `destroy` deletes the secrets at once. Read the plan first.

5. Give the instances ten minutes, then [check the deployment](#check-a-deployment).
   The nodes wait up to 15 minutes for their keys. When a node or the REST
   API is still missing after that, `journalctl -u qdb-fixture` on the
   instance says why. `tofu output` in `fixtures/opentofu/cluster`, or in the
   directory of the example root, shows the instance ids for Session Manager.

Node 1 creates the keys of the cluster and of three users at its first boot
and puts them into three Secrets Manager secrets: one for the nodes, one for
the REST instance, and one with only the monitoring user's key, which is the
one the node component reads. Only node 1 may write them, and the REST
instance can read only its own, which holds neither the cluster's private
key nor the monitoring user's.

No key has to leave the instances. If a test needs one, read it into a file
that only you can read, outside the repository, and delete it afterwards: a
key printed to a terminal stays in its history and its logs.

### A single node with CloudFormation

`cloudformation/examples/consumer.yaml` is a stack with one node. It shows how a
stack of yours plugs into the server. It needs a server from CloudFormation in
the same account and region, and an image with the node component. One of the two
fixture images will do, but QuasarDB does not start from it here. So only host
metrics arrive, and an alert says that QuasarDB is down. A comment at `ImageId`
in the file says how to avoid that.

```
aws cloudformation deploy --stack-name qdb-consumer \
  --template-file cloudformation/examples/consumer.yaml \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides MonitoringStackName=qdb-monitoring \
    VpcId=vpc-xxxxxxxxxxxxxxxxx SubnetId=subnet-xxxxxxxxxxxxxxxxx \
    ImageId=ami-xxxxxxxxxxxxxxxxx
```

A stack that is complete does not prove that data arrives. Give the node five
minutes, and then run this query in Grafana, under Explore with the datasource
`Prometheus`. The cluster has the name of the stack, and the result must be 1:

```
up{job="node", cluster="qdb-consumer"}
```

When it is not, the commands at the end of [At deployment](#at-deployment) show
the reason on the node.

### See an alert arrive

Stop `qdbd` on the second node, and wait for the alert. It takes about two
minutes, because the rule waits for a minute and Grafana groups alerts for
30 seconds:

```
node=<second of the node_instance_ids>
host=<second of the node_hosts>
queue_url="$(cd fixtures/opentofu/alert-topic && tofu output -raw queue_url)"

aws sqs purge-queue --queue-url "$queue_url" && sleep 60
command_id="$(aws ssm send-command --document-name AWS-RunShellScript \
  --instance-ids "$node" --parameters 'commands=["systemctl stop qdbd"]' \
  --query Command.CommandId --output text)"
aws ssm wait command-executed --command-id "$command_id" --instance-id "$node"
python3 fixtures/opentofu/alert-topic/wait_for_alert.py \
  --queue-url "$queue_url" --host "$host" --state firing
```

The purge removes older messages, so that none is taken for the new one. The
script prints every message that arrives and ends with exit status 0 at the
right one: rule "QuasarDB node down", this host, under "Firing". It gives up
after ten minutes. Other alerts can arrive too.

Then start `qdbd` again and wait for the recovery:

```
command_id="$(aws ssm send-command --document-name AWS-RunShellScript \
  --instance-ids "$node" --parameters 'commands=["systemctl start qdbd"]' \
  --query Command.CommandId --output text)"
aws ssm wait command-executed --command-id "$command_id" --instance-id "$node"
python3 fixtures/opentofu/alert-topic/wait_for_alert.py \
  --queue-url "$queue_url" --host "$host" --state resolved
```

### Remove everything

In this order: the cluster uses a security group and a policy of the server,
and the server uses the topic.

1. `(cd fixtures/opentofu/cluster && tofu destroy)`, or the same in
   `terraform/examples/cluster-from-remote-state`. Leave this step out for
   `terraform/examples/server-and-cluster`: step 2 in that directory removes the
   cluster too. Remove the stack of the single node, if you made it:

   ```
   aws cloudformation delete-stack --stack-name qdb-consumer
   aws cloudformation wait stack-delete-complete --stack-name qdb-consumer
   ```

2. The server, as in [Remove](#remove): disable the instance, empty the bucket,
   destroy the rest. With CloudFormation, wait for the
   end: `aws cloudformation wait stack-delete-complete --stack-name qdb-monitoring`
3. `(cd fixtures/opentofu/alert-topic && tofu destroy)`
4. The images with their snapshots, one command for each id. [Remove](#remove)
   lists the ids of the server images, and has the command for the parameter
   that names the last one. Those of the fixture images are in
   their two `packer-manifest.json` files, also those of earlier builds:

   ```
   aws ec2 deregister-image --image-id ami-xxxxxxxxxxxxxxxxx --delete-associated-snapshots
   ```

   A snapshot that another image uses too is kept.

5. What you made for this only, such as a NAT gateway.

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

### Metrics storage: Mimir on S3

The bucket makes the metrics independent of the server and of its availability
zone, and its size needs no planning. Prometheus itself cannot store in S3.
Mimir takes the same remote write, answers the same queries and is one more
process of the same kind as Loki: nothing changes for the nodes, the dashboards
and the alert rules, and Grafana still calls the datasource "Prometheus".

**The accepted risk.** All parts of Mimir run in one process, in what Mimir calls
the classic architecture. Its documentation recommends a single process for
getting started and for development, and not for large deployments, and says that
the classic architecture will be deprecated in a later release, without a date.
The new architecture needs a Kafka-compatible broker, which is out of proportion
for one small server. This stack stays with classic Mimir because it is
supported in 3.2.7, one process can hold the metrics of a cluster, and every
upgrade is a new image that somebody builds on purpose. Before a new version of
Mimir, read its release notes for two things: the classic architecture, and the
setting `block_ranges_period`.

That setting makes Mimir cut blocks of one hour in place of two. Mimir calls it
experimental. It halves what is lost with the data volume, where the write-ahead
log, the blocks of the last day and the working files of Mimir are, in
`/var/lib/observability/stores/mimir`.

Measured on AWS, a data volume that was lost 80 seconds before a block was due
cost 1 hour and 29 minutes of metrics. That is close to the worst moment. Mimir
cuts a block when the metrics that it holds in memory span one and a half hours,
and uploads it a minute or two later. The block ends at a full hour, and what is
newer stays in memory: half an hour on a server that has run for some hours, and
up to an hour and a half after the first block of a server that started empty. A
lost volume therefore costs at most about an hour and a half, under two
conditions:

- The uploads work. While the bucket is out of reach, everything new is on the
  volume only. A volume that is lost then costs all metrics since the outage
  began, and those that were not uploaded before it.
- The nodes send on time. The hour and a half counts from when the server took a
  sample. One that a node sent late can be up to about three hours older.

[What a lost or a replaced server costs](#what-a-lost-or-a-replaced-server-costs)
has the other cases.

Run only in a lab, with Mimir 3.2.7 and a stand-in for S3: metrics that were
pushed while the bucket was away survived the end of the process on the local
disk.

**The fallback.** Before you take a new version of Mimir,
[repeat the test](#repeat-the-test) on a test server. The version fails
when a lost volume costs more than two hours, or when a
planned replacement loses anything that a node sent. If only the first is wrong,
for example because `block_ranges_period` is gone, a timer that calls Mimir's
documented `/ingester/flush` once an hour can take the place of the setting. It
has to pass
`wait=true`, or the call returns before the flush is done. The status of the
answer does not say whether the flush worked, so the timer must check that the
new block is in the bucket, and call again when it is not. If that is not
enough, or the classic architecture is gone, the way back is Prometheus on the
data volume with EBS snapshots, while Loki stays on S3. Neither is built or
tested. More series than the largest instance that you accept can hold are a
reason to leave this design too.

By default Mimir asks the bucket only for metrics older than twelve hours, and
hides new blocks from queries for ten. A server that starts on an empty volume
would show nothing for hours, so both are off here. The price is that queries
depend on the bucket sooner, see
[When the bucket is out of reach](#when-the-bucket-is-out-of-reach).

Mimir gets 40 percent of the memory of the instance as a soft limit.

### Log storage: Loki on S3

The bucket makes the logs independent of the server too. Loki uses the storage
client that Loki 4 makes the default. It keeps everything below a prefix, so
that logs and metrics can share a bucket, which the older client offers only as
an experiment.

The write-ahead log, the index that is being built and the working files of
Loki are in `/var/lib/observability/stores/loki` on the data volume.

Measured on AWS, a lost data volume cost 15 to 46 minutes of logs in one run and
30 to 60 minutes in another, depending on the stream. A stream is the lines of
one source on one host with one level and, in the server's own journal, of one
unit. Two things make the difference:

- Every stream closes its chunk at a moment of its own, and only then uploads it:
  at the latest when its lines span an hour, and earlier when the chunk is full or
  the stream was quiet for 15 minutes.
- A chunk in the bucket counts only when the index that names it is there too.
  The index follows up to a quarter of an hour and a few minutes later: Loki
  starts a new index file every 15 minutes, and the check for that and the upload
  take the few minutes. In the test, chunks from a span of 18 minutes were in the
  bucket and lost all the same.

So a stream that logs all the time can lose about an hour and a quarter. By the
source code of Loki, one that goes quiet just before its chunk is an hour old
waits 15 minutes more, which makes about an hour and a half. That case was not
run. The defaults of Loki would make it almost three hours. The price is more
and smaller objects in the bucket.

These figures hold while the bucket can be reached and the lines arrive as they
are written, because Loki measures the hour by the times of the lines. While the
bucket is out of reach, all new logs are on the volume only, as with the metrics.
[What a lost or a replaced server costs](#what-a-lost-or-a-replaced-server-costs)
has the other cases.

Run only in a lab, with Loki 3.7.11 and a stand-in for S3: lines that were pushed
while the bucket was away survived the end of the process on the local disk.

Loki deletes logs from the bucket when their retention ends, about two hours
after it has taken them out of the index. The list of what waits for its deletion
is in the bucket too. A lifecycle rule on all of `loki/` must not do this work:
it would also delete the index.

Loki finds what to delete in the index. So chunks whose index was lost with the
data volume stay in the bucket for good: those that were uploaded in about the
last quarter of an hour before the loss, each with up to an hour of its stream.
To remove them, give a bucket of your own a rule that expires objects below
`loki/fake/` only, where Loki keeps the chunks and nothing else. Its time must be
clearly longer than `logs_retention_days` plus those two hours, for example a
week longer. Raise it before you raise the retention: otherwise it deletes logs
that the index still names. The deployment makes no such rule.

Loki gets 20 percent of the memory of the instance as a soft limit.

### What a lost or a replaced server costs

Measured on AWS with the default instance type (`t4g.medium`), Mimir 3.2.7 and
Loki 3.7.11. Next to the [test fixtures](#test-fixtures), one node pushed 50,000
series every 15 seconds and 12,000 log lines a minute in 10 streams, made so that
every missing sample and line can be found. The server held 65,778 series.

| Event                                                | Metrics that are lost | Logs that are lost                                    | Back in service                                                                 |
| ---------------------------------------------------- | --------------------- | ----------------------------------------------------- | ------------------------------------------------------------------------------- |
| Planned replacement by a new image                   | None                  | None                                                  | Grafana 1 minute 55 seconds after the second update of CloudFormation had ended |
| The server dies without a shutdown, its volume stays | 30 seconds            | 13 seconds                                            | All services about 25 seconds after the reset                                   |
| The data volume is lost too                          | 1 hour 29 minutes     | 15 to 46 minutes, in a second run 30 to 60, by stream | Not measured for a new volume and server, see below                             |

- **Planned replacement.** There was no server for about 2 minutes and 20
  seconds. The old one uploaded at its stop what only the volume held, and the
  nodes sent afterwards what they had held back. Mimir answered two pushes with
  status 500 while it started, and the nodes sent those again too. "None" is
  about what the nodes sent, and it holds when the replacement is shorter than the
  time for which they can hold back, see [Change a setting](#change-a-setting). An
  upload that the old server did not finish stays on the volume for the new one, see
  [Check that everything is in the bucket](#check-that-everything-is-in-the-bucket).
  The last metrics and journal lines of the old server itself can be missing,
  because its Alloy holds them on the root volume, which is deleted.
- **Without a shutdown.** The instance was reset under load. The nodes lost
  nothing on their side. What is lost is what the server had taken in and not yet
  written to the disk: for the metrics, the two scrapes before the reset.
- **With the volume.** Mimir and Loki were killed and their directories deleted,
  80 seconds before Mimir would have cut a block. On the same server Mimir ran
  again after 7 seconds and Loki after 5. A volume that is really lost takes
  longer: it needs a new volume and a new server, see
  [The data volume](#the-data-volume). The older metrics in the bucket
  could be queried in Grafana after 14 seconds. Nine minutes after the loss, at
  the first check, all 31 alert rules of that image evaluated and both scripts of
  [Check a deployment](#check-a-deployment) passed. Loki alone was killed in the
  second run. How much is lost depends on the moment, see
  [Metrics storage](#metrics-storage-mimir-on-s3) and
  [Log storage](#log-storage-loki-on-s3). Grafana's database was not part of this
  test: it is on the volume too, and the bucket has no copy of it.
- **With the volume, while the bucket is out of reach.** Not measured. Everything
  since the outage began is lost too, so it can be more than two hours, see
  [When the bucket is out of reach](#when-the-bucket-is-out-of-reach).

Not run on AWS:

- A full day of compaction, and the removal of data at the end of its retention.
  With a retention of one day, a full day of metrics is gone about two and a half
  days after that day began.
- The bucket out of reach, for a running server and at a start, with the alert
  "Object storage fails" and the recovery. What
  [When the bucket is out of reach](#when-the-bucket-is-out-of-reach) says rests
  on the source code and on lab runs with a stand-in for S3.
- 300,000 series, which is the limit of the server.
- A customer managed KMS key for the bucket, and a bucket that is passed in.

#### Repeat the test

Use a test server that has run for at least three hours, with a node that pushes
to it and logs every minute. **This deletes metrics and logs of that server.** It
finds what is missing to the minute, without the generator of the test above.

1. Lose what the volume holds, about two minutes before a half hour, such as at
   12:28. Mimir then holds the most. Paste the block into a
   [shell](#get-a-shell) on the server as a whole: a store that is killed starts
   again after five seconds, and would then upload what it finds on the volume.

   ```sh
   sudo systemctl kill --signal=SIGKILL mimir loki &&
     sudo systemctl stop mimir loki &&
     sudo find /var/lib/observability/stores/mimir \
       /var/lib/observability/stores/loki -mindepth 1 -delete &&
     sudo systemctl start mimir loki
   ```

2. Wait five minutes. Then run these two queries in Explore in Grafana, the first
   with the datasource Prometheus and the second with Loki, over the last six
   hours and with a step of `1m`. Put the name of the node in the place of
   `NODE`:

   ```
   count_over_time(up{job="node", instance="NODE"}[1m])
   ```

   ```
   sum by (source, level) (count_over_time({host="NODE"}[1m]))
   ```

   The metrics have four samples a minute. The hole that ends at the moment of
   the kill is what was lost. Each stream of logs has a hole of its own, or none,
   and only one that logs every minute shows it. The moment is close to the worst
   for the metrics. For the logs it is a random one.

3. For the planned replacement, [replace the image](#replace-the-image) and run
   the two queries again for the time around it. There must be no new hole.

### Grafana's database: on the data volume

Grafana keeps its database, a single SQLite file, on a small EBS volume. There is
no copy of it in S3 and no database server beside it. The volume is there in any
case: with it, a server that dies without a shutdown loses seconds of metrics and
logs, and without it up to about an hour and a half, or more while the bucket is
out of reach. A copy in S3 would always be a little behind, and would need a
program that makes it and one that brings it back at a start. A database server
is one more service to pay for and to maintain, for a few MB. The price of the
volume is that the server is tied to one availability zone, and that the loss of
the volume is the loss of what [The data volume](#the-data-volume) lists.

Grafana advises against SQLite in production and recommends MySQL or PostgreSQL.
This stack accepts SQLite because it has one server with few users. A second
Grafana beside the first would need one of those two.

By the source code of Grafana, it writes silences and the memory of which alerts
were sent to the database only every 15 minutes and at a planned stop. So a
server that dies without a shutdown can forget the newest of them, although the
volume stays.

### Transport: nodes push

Alloy pushes metrics with Prometheus remote write and logs with the Loki
push API. The server needs no list of nodes and no service discovery, and a
replaced node appears by itself. One security group covers the network: the
server deployment creates an "ingest clients" group, and whatever carries it
reaches the push port.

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

nginx stands between the nodes and the stores, because Mimir and Loki
have no authentication and serve queries and operational endpoints on the port
that takes the pushes. It lets two paths through, only as a `POST` and only
with the token, and sends a fixed path on and never the one that the client
wrote. Grafana, Mimir and Loki listen on the loopback interface.

A refused push is answered with 503 and not with 401. Alloy drops a batch for
good on a 401 and keeps it on a 503. Run in a lab with Alloy 1.23.0: during 40
seconds in which the server did not accept the token of a node nothing was
lost.

The credential is a bearer token in a file. Alloy reads the file again on
every request, so a new token or CA needs no restart, which would lose what
Alloy holds in memory.

The server's own Alloy pushes over the loopback interface without a token. The
server then still records itself when nginx or its certificate is broken.

### Limits of the server

All nodes share one token. Whoever has it, and reaches the push port, can push
under the name of another node, can grow the bucket, and can use up the series
that the server holds, so that new ones of the nodes are refused. It can read and
delete nothing.

Mimir, Loki and Grafana, with every plugin that somebody installs in it, run with
access to the instance role. A flaw in one of them can give away the admin
password and the key of the CA, can put another CA and token into the push
secret, which every node takes within 20 minutes, and can delete all metrics and
logs in the bucket. Two things reduce that. "Sign in to Grafana" shows how to
deny the role to write the secrets once they are filled. And a bucket of your own
can have versioning, so that what is deleted can be brought back for as long as
your rule for old versions keeps it.

What arrives late, is too much or breaks a limit is lost in these cases, also when
the node still has it:

| Limit                                                              | Set in                  |
| ------------------------------------------------------------------ | ----------------------- |
| A sample more than three hours older than the newest one           | `/etc/mimir/config.yml` |
| A sample of a new series while the server holds 300,000 series     | `/etc/mimir/config.yml` |
| A sample more than ten minutes ahead of the clock of the server    | Default of Mimir        |
| A series with over 30 labels, or a label value over 2,048 bytes    | Default of Mimir        |
| A log line older than seven days                                   | `/etc/loki/config.yml`  |
| A log line over 30 minutes older than the newest one of its stream | `/etc/loki/config.yml`  |
| The part of a log line above 256 KB, which is cut off and marked   | `/etc/loki/config.yml`  |

The alert "Metrics are lost on the way to the server" fires for the first four,
also when it happens only once. "Metrics series nearly exhausted" fires at 80% of
the limit on series.
The limit on series protects the memory of the server, which Mimir shares with
Loki and Grafana. It is an upper bound and no promise: the most that the default
instance held in a test is 65,778 series. To store more than the limit, take a
larger instance type and build an image with a higher
`max_global_series_per_user`. Nodes that together send more than 100,000 samples a
second are asked to wait and send again.

A query for metrics may hold 256 MiB of memory. A larger one fails with an error
that names the limit, so that it does not take the memory that the server needs to
record. Mimir runs a query over more than a day as one query for each day, and the
limit holds for each of them. It runs four at a time, which together hold about
1 GiB at the most, and the others wait. Choose a shorter time or fewer series,
or raise `max_estimated_memory_consumption_per_query` in the same way.

What the default instance used under the load of
[that test](#what-a-lost-or-a-replaced-server-costs), with 65,778 series and
12,000 log lines a minute:

| What                       | Used                                                                    |
| -------------------------- | ----------------------------------------------------------------------- |
| Memory                     | 1.3 of 3.8 GiB: Mimir 440 MB, Grafana 360 MB, Alloy 280 MB, Loki 200 MB |
| Data volume, after 2 hours | Mimir 433 MB, Loki 16 to 20 MB, Grafana's database a few MB             |
| Bucket, after 2 hours      | 26 MB for one block with 26 minutes of metrics                          |

Mimir keeps a block on the volume for 25 hours after its upload, so two hours do
not show the most that it takes there. It is an hour more than Mimir trusts an
old list of the blocks in the bucket, so the volume has every block that the
list lacks.

### One implementation for Terraform and CloudFormation

All boot-time logic is in the image. Both templates create the same
resources and hand the instance the same nine settings in the same way: a
cloud-init `write_files` entry that writes
`/etc/qdb-observability/server.env`. The user-data that the two render is
identical for identical inputs.

Live: after a stop, a user-data change and a start, cloud-init holds the new
user-data but does not write the file again, because `write_files` runs once
per instance. The image therefore runs
`cloud-init single --name write_files --frequency always` at every boot.
A changed setting then takes effect the same way under both tools, which
both stop and start the instance on a user-data change.

The data volume is attached as `/dev/sdf` by both. The image formats it only
when it is blank and no filesystem carries the label `qdb-obs-data`, mounts
it by that label, and refuses a volume on which it recognizes anything else,
as well as a second volume with the same label. Blank means no known
signature: a new encrypted volume does not read as zeros, so raw data
without a signature looks blank to it. Only ever attach the new volume that
the deployment creates.

Where the two differ is listed at the top of
`cloudformation/monitoring-server.yaml` and explained there or at its
place in the template.
Most differences are forced by CloudFormation. An operator meets these:

- the availability zone is a parameter;
- fewer mistakes are refused before the deployment starts, which is why
  there are checks to make by hand;
- a replacement of the instance takes two steps, and a new root volume size
  is such a replacement;
- the SSM parameter with the image id must exist even when an image is set;
- the values for a cluster are exports and not one object, and an exported
  value cannot change while a stack imports it;
- the private address is replaced at every change of its setting, also when
  the setting is emptied.

### Secrets

The Grafana admin password, the CA and the push token are generated on the
instance at first boot and stored in AWS Secrets Manager secrets that the
template creates empty. They are in no template, no state file and no
user-data. The instance role may read these three secrets and write new values
into them. A firewall rule on the instance lets only root, Grafana, Mimir and
Loki use the role. If the rule cannot be loaded, nginx and Alloy do not start.
The write permission is rarely needed after the first boot, so
"Sign in to Grafana" shows how to take it away.

The CA and the token have secrets of their own because their readers differ:
a node reads the push secret, with the token and the certificate of the CA,
and cannot read the TLS secret, with the key of the CA. The policy for nodes
denies them the TLS secret and the admin secret, so a role that may read all
secrets of the account cannot read these two either once it has the policy.

The CA is valid for ten years and stays the same when the instance is
replaced. The certificate that it signs is made anew at every boot and every
day, and is valid for 397 days, so nothing has to watch for its end. Its key
is in the memory of the instance only.

Secrets Manager, not SSM Parameter Store, because CloudFormation cannot
create a `SecureString` parameter, and a parameter that the instance creates
by itself would be left behind when the stack is deleted.

The QuasarDB monitoring user's key never reaches the server. It stays on the
nodes, which read it from a secret of their own or from a file.

### Alerts: Grafana-managed rules

Grafana evaluates the rules and sends the notifications. One rule engine
covers the queries of both Mimir and Loki, the SNS contact point signs with
the instance role, and no further daemon runs on the server.

### Versions

Grafana 13.4.1, Mimir 3.2.7, Loki 3.7.11 and Alloy 1.23.0 come from the Grafana
package repository. nginx and OpenSSL are those of Debian 13, at the version that
is current when the image is built.

## Limits

- One server, no high availability.
- Mimir runs as a single process in its classic architecture, which a later
  release will deprecate, see [Metrics storage](#metrics-storage-mimir-on-s3).
- One push token for all nodes. It does not prove which node pushes.
- The server's own CA is unknown to browsers. Import it, or give the server a
  certificate of your own.
- The server and Grafana's database stay in one availability zone, on one EBS
  volume without a backup, see [The data volume](#the-data-volume). The metrics
  and logs are in S3, except for the newest: up to about an hour and a half of
  them, and more while the bucket is out of reach.
- Alerts go to a standard SNS topic only, not to a FIFO topic.
- Debian 13 only.
- Dashboards and alert rules change with a new image, not at run time.

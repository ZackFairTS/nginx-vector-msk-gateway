# MSK Express 集群、SCRAM 账号、两个 topic。对应 cfn/msk.yaml。

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account      = data.aws_caller_identity.current.account_id
  partition    = data.aws_partition.current.partition
  events_topic = "${var.topic_prefix}events"
  bad_topic    = "${var.topic_prefix}bad"
  retention_ms = tostring(var.retention_hours * 3600000)
  brokers      = ["1", "2", "3"]
}

resource "aws_security_group" "broker" {
  name_prefix = "${var.name}-broker-"
  description = "${var.name} MSK brokers"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-broker" }

  lifecycle {
    create_before_destroy = true
  }
}

# Terraform 建的安全组默认没有出站规则（CloudFormation 默认全放行），这里补上
resource "aws_vpc_security_group_egress_rule" "broker_all" {
  security_group_id = aws_security_group.broker.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_kms_key" "secret" {
  description         = "${var.name} MSK SCRAM secret"
  enable_key_rotation = true
}

# MSK 要求密钥名以 AmazonMSK_ 开头，并且用客户自管的 KMS 密钥加密
resource "aws_secretsmanager_secret" "scram" {
  name       = "AmazonMSK_${var.name}"
  kms_key_id = aws_kms_key.secret.id
  # 删除时立即删掉，不留 30 天恢复期：否则同名环境删了之后没法马上重建
  recovery_window_in_days = 0
}

# 密码由 Secrets Manager 生成，通过 write-only 参数写进密钥：不落到部署机器上，也不进状态文件
ephemeral "aws_secretsmanager_random_password" "scram" {
  password_length     = 32
  exclude_punctuation = true
}

resource "aws_secretsmanager_secret_version" "scram" {
  secret_id = aws_secretsmanager_secret.scram.id
  secret_string_wo = jsonencode({
    username = var.scram_username
    password = ephemeral.aws_secretsmanager_random_password.scram.random_password
  })
  secret_string_wo_version = var.scram_password_version
}

resource "aws_msk_cluster" "this" {
  cluster_name           = var.name
  kafka_version          = var.kafka_version
  number_of_broker_nodes = 3
  enhanced_monitoring    = "PER_BROKER"

  broker_node_group_info {
    instance_type   = var.broker_instance_type
    client_subnets  = var.broker_subnet_ids
    security_groups = [aws_security_group.broker.id]
  }

  client_authentication {
    sasl {
      iam   = true # 下游消费方（例如 EMR）用 IAM，端口 9098
      scram = true # 网关用 SCRAM，端口 9096
    }
  }

  encryption_info {
    encryption_in_transit {
      client_broker = "TLS"
      in_cluster    = true
    }
  }

  open_monitoring {
    prometheus {
      jmx_exporter {
        enabled_in_broker = var.msk_open_monitoring
      }
      node_exporter {
        enabled_in_broker = var.msk_open_monitoring
      }
    }
  }
}

resource "aws_msk_single_scram_secret_association" "gateway" {
  cluster_arn = aws_msk_cluster.this.arn
  secret_arn  = aws_secretsmanager_secret.scram.arn

  depends_on = [aws_secretsmanager_secret_version.scram]
}

resource "aws_msk_topic" "events" {
  cluster_arn        = aws_msk_cluster.this.arn
  name               = local.events_topic
  partition_count    = var.partitions
  replication_factor = 3
  configs            = jsonencode({ "retention.ms" = local.retention_ms })
}

resource "aws_msk_topic" "bad" {
  cluster_arn        = aws_msk_cluster.this.arn
  name               = local.bad_topic
  partition_count    = 3
  replication_factor = 3
  configs            = jsonencode({ "retention.ms" = local.retention_ms })
}

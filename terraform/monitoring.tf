# 接入已有的 Prometheus / Alertmanager / Grafana。对应 cfn/monitoring.yaml 和 ./deploy.sh monitoring。
# prom_source 留空时这个文件里什么都不建；填了之后再清空并 apply，就是收回放行、删掉生成的文件。
#
# 做两件事：
#   1. 在安全组上放行 Prometheus 来抓指标（网关任务 9598；打开了 Open Monitoring 时还有 broker 的 11001-11002）
#   2. 用 ../monitoring/ 下的模板生成抓取配置、告警规则、Alertmanager 路由、Grafana 大盘、两份 IAM 策略，
#      放到 ../.work/<name>/monitoring/ 下（和 deploy.sh 生成的位置、内容一样）

locals {
  monitoring      = var.prom_source != ""
  prom_from_sg    = startswith(var.prom_source, "sg-")
  monitoring_out  = "${path.module}/../.work/${var.name}/monitoring"
  ecs_cluster_arn = "arn:${local.partition}:ecs:${var.region}:${local.account}:cluster/${var.name}"

  # 告警没开时，通知主题先用占位符，要自己换成接收方
  urgent_topic = local.alarms ? aws_sns_topic.alarm["urgent"].arn : "<紧急通知的 SNS 主题 ARN>"
  notice_topic = local.alarms ? aws_sns_topic.alarm["notice"].arn : "<提醒通知的 SNS 主题 ARN>"

  # 模板里的占位符是 __NAME__ 这种写法（Prometheus 和 Alertmanager 的配置里本身有 ${...} 和 {{ }}，不能用 templatefile）
  tpl = {
    for f in ["prometheus-scrape.yml", "prometheus-scrape-msk.yml", "gateway-alerts.yml", "msk-alerts.yml", "alertmanager-sns.yml"] :
    f => file("${path.module}/../monitoring/${f}.tpl")
  }
  tpl1 = { for f, s in local.tpl : f => replace(s, "__NAME__", var.name) }
  tpl2 = { for f, s in local.tpl1 : f => replace(s, "__REGION__", var.region) }
  tpl3 = { for f, s in local.tpl2 : f => replace(s, "__ECS_CLUSTER_ARN__", local.ecs_cluster_arn) }
  tpl4 = { for f, s in local.tpl3 : f => replace(s, "__MSK_CLUSTER_ARN__", aws_msk_cluster.this.arn) }
  tpl5 = { for f, s in local.tpl4 : f => replace(s, "__MIN_TASKS__", tostring(var.min_tasks)) }
  tpl6 = { for f, s in local.tpl5 : f => replace(s, "__URGENT_TOPIC_ARN__", local.urgent_topic) }
  tpl7 = { for f, s in local.tpl6 : f => replace(s, "__NOTICE_TOPIC_ARN__", local.notice_topic) }
  tpl8 = { for f, s in local.tpl7 : f => replace(s, "__TOPIC_PREFIX__", var.topic_prefix) }
  rendered = {
    for f, s in local.tpl8 : f => replace(s, "__INGRESS_BYTES__", tostring(var.alarm_broker_ingress_mbps * 1000000))
  }

  # Prometheus 找网关任务（和 broker）要用的只读权限
  discovery_statements = concat([
    {
      Sid    = "FindGatewayTasks"
      Effect = "Allow"
      Action = ["ecs:DescribeClusters", "ecs:DescribeServices", "ecs:DescribeTasks"]
      Resource = [
        local.ecs_cluster_arn,
        # Prometheus 启动时会拿 default 集群试一次权限，少了这一条一个任务都发现不了
        "arn:${local.partition}:ecs:${var.region}:${local.account}:cluster/default",
        "arn:${local.partition}:ecs:${var.region}:${local.account}:service/${var.name}/*",
        "arn:${local.partition}:ecs:${var.region}:${local.account}:task/${var.name}/*",
      ]
    },
    {
      Sid       = "ListInThisCluster"
      Effect    = "Allow"
      Action    = ["ecs:ListServices", "ecs:ListTasks"]
      Resource  = "*"
      Condition = { ArnEquals = { "ecs:cluster" = local.ecs_cluster_arn } }
    },
    {
      Sid      = "ReadTaskNetworkInterfaces"
      Effect   = "Allow"
      Action   = "ec2:DescribeNetworkInterfaces"
      Resource = "*"
    },
    ], [for statement in [
      {
        Sid      = "FindBrokers"
        Effect   = "Allow"
        Action   = ["kafka:DescribeClusterV2", "kafka:ListNodes"]
        Resource = aws_msk_cluster.this.arn
      },
      {
        Sid      = "ListKafkaClusters"
        Effect   = "Allow"
        Action   = "kafka:ListClustersV2"
        Resource = "*"
      },
  ] : statement if var.msk_open_monitoring])

  monitoring_files = {
    for f, content in {
      "prometheus-scrape.yml" = join("", [
        local.rendered["prometheus-scrape.yml"],
        var.msk_open_monitoring ? local.rendered["prometheus-scrape-msk.yml"] : "",
      ])
      "gateway-alerts.yml"               = local.rendered["gateway-alerts.yml"]
      "alertmanager-sns.yml"             = local.rendered["alertmanager-sns.yml"]
      "grafana-gateway-overview.json"    = file("${path.module}/../monitoring/grafana-gateway-overview.json")
      "prometheus-discovery-policy.json" = jsonencode({ Version = "2012-10-17", Statement = local.discovery_statements })
      "alertmanager-sns-policy.json" = jsonencode({
        Version   = "2012-10-17"
        Statement = [{ Effect = "Allow", Action = "sns:Publish", Resource = [local.urgent_topic, local.notice_topic] }]
      })
      "msk-alerts.yml" = local.rendered["msk-alerts.yml"]
    } : f => content if local.monitoring && (f != "msk-alerts.yml" || var.msk_open_monitoring)
  }
}

resource "aws_vpc_security_group_ingress_rule" "gateway_metrics" {
  count                        = local.monitoring ? 1 : 0
  security_group_id            = aws_security_group.gateway.id
  description                  = "prometheus to vector metrics"
  ip_protocol                  = "tcp"
  from_port                    = 9598
  to_port                      = 9598
  cidr_ipv4                    = local.prom_from_sg ? null : var.prom_source
  referenced_security_group_id = local.prom_from_sg ? var.prom_source : null
}

resource "aws_vpc_security_group_ingress_rule" "broker_metrics" {
  count                        = local.monitoring && var.msk_open_monitoring ? 1 : 0
  security_group_id            = aws_security_group.broker.id
  description                  = "prometheus to MSK open monitoring (11001 JMX, 11002 node)"
  ip_protocol                  = "tcp"
  from_port                    = 11001
  to_port                      = 11002
  cidr_ipv4                    = local.prom_from_sg ? null : var.prom_source
  referenced_security_group_id = local.prom_from_sg ? var.prom_source : null
}

resource "local_file" "monitoring" {
  for_each        = local.monitoring_files
  filename        = "${local.monitoring_out}/${each.key}"
  content         = each.value
  file_permission = "0644"
}

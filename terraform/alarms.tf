# CloudWatch 告警、日志指标过滤器、两个 SNS 通知主题。对应 cfn/alarms.yaml，告警名和阈值都一样。
#
# 两个级别，两个主题：
#   urgent  数据进不来，或者马上要进不来。要有人马上看
#   notice  工作时间内知道就行（短暂抖动、容量趋势、证书快到期）
# 每条告警为什么这么定、实测多久响，见 docs/monitoring.md。

locals {
  alarms           = var.enable_alarms
  metric_namespace = "EventGateway/${var.name}"
  service_dims     = { ClusterName = var.name, ServiceName = "gateway" }
  nlb_dims         = { LoadBalancer = aws_lb.gateway.arn_suffix, TargetGroup = aws_lb_target_group.gateway.arn_suffix }

  # ---- 只看一个指标的告警
  simple_alarms = {
    "urgent-gateway-5xx-sustained" = {
      description = "网关连续 3 分钟都在回 503。多半是 MSK 写不进去；数据留在手机端等重发。先看 MSK 集群状态和 broker 指标，再看 /ecs 日志组里 vector 的报错。"
      namespace   = local.metric_namespace, metric = "Http5xx", dimensions = {}
      statistic   = "Sum", period = 60, periods = 3
      comparison  = "GreaterThanOrEqualToThreshold", threshold = var.alarm_5xx_per_minute, missing = "notBreaching"
    }
    # 用 ECS 的运行任务数而不是 NLB 的健康目标数：实测 NLB 这个指标晚 4–5 分钟才到，ECS 的只晚 1 分钟左右
    "urgent-gateway-running-tasks-low" = {
      description = "在运行的网关任务少于最小任务数，已持续 3 分钟。看 ECS 服务事件：任务起不来（镜像、密钥、子网 IP、Fargate 配额）还是启动后马上退出（看任务的停止原因和 vector 日志）。"
      namespace   = "ECS/ContainerInsights", metric = "RunningTaskCount", dimensions = local.service_dims
      statistic   = "Maximum", period = 60, periods = 3
      comparison  = "LessThanThreshold", threshold = var.min_tasks, missing = "breaching"
    }
    "urgent-gateway-cpu-high" = {
      description = "网关任务平均 CPU 连续 5 分钟高于 85%。自动伸缩的目标远低于这个值，说明扩容没跟上或者已经到上限。再涨延迟会变差并开始回 503。调高 MAX_TASKS 或 MIN_TASKS 后重新部署 gateway。"
      namespace   = "AWS/ECS", metric = "CPUUtilization", dimensions = local.service_dims
      statistic   = "Average", period = 60, periods = 5
      comparison  = "GreaterThanOrEqualToThreshold", threshold = 85, missing = "notBreaching"
    }
    "urgent-msk-no-active-controller" = {
      description = "MSK 集群连续 5 分钟没有活动的控制器（或者集群指标整体消失）。集群这时无法切换分区 leader，broker 一出问题写入就会失败。看 MSK 集群状态和 AWS Health 通知，必要时联系 AWS 支持。"
      namespace   = "AWS/Kafka", metric = "ActiveControllerCount", dimensions = { "Cluster Name" = var.name }
      statistic   = "Maximum", period = 60, periods = 5
      comparison  = "LessThanThreshold", threshold = 1, missing = "breaching"
    }
    "notice-gateway-5xx-burst" = {
      description = "某一分钟里 503 超过阈值。短时间出现属于预期（MSK 更新 broker、分区切换时会有几秒），手机端重发即可。持续 3 分钟会升级成 urgent 告警。"
      namespace   = local.metric_namespace, metric = "Http5xx", dimensions = {}
      statistic   = "Sum", period = 60, periods = 1
      comparison  = "GreaterThanOrEqualToThreshold", threshold = var.alarm_5xx_per_minute, missing = "notBreaching"
    }
    # NLB 每分钟给出这一分钟内的最小值和最大值。用最小值：任务被换掉的那一刻也算数
    "notice-gateway-task-lost" = {
      description = "有一分钟内 NLB 后面健康的网关任务少于最小任务数：有任务退出了，ECS 正在补。偶尔一次不用处理；反复出现要看任务的停止原因（内存不够被杀、健康检查不过、Fargate 回收）。这个指标晚 4–5 分钟才到，所以只做提醒。"
      namespace   = "AWS/NetworkELB", metric = "HealthyHostCount", dimensions = local.nlb_dims
      statistic   = "Minimum", period = 60, periods = 1
      comparison  = "LessThanThreshold", threshold = var.min_tasks, missing = "notBreaching"
    }
    "notice-gateway-unhealthy-targets" = {
      description = "有网关任务连续 5 分钟健康检查不过。任务总数可能还够，但有任务一直起不来或反复重启。看 ECS 服务事件和任务的停止原因。"
      namespace   = "AWS/NetworkELB", metric = "UnHealthyHostCount", dimensions = local.nlb_dims
      statistic   = "Maximum", period = 60, periods = 5
      comparison  = "GreaterThanThreshold", threshold = 0, missing = "notBreaching"
    }
    "notice-gateway-memory-high" = {
      description = "网关任务平均内存连续 5 分钟高于 80%。正常只用几百 MB；涨到这个程度通常是 MSK 变慢、事件积在 Vector 的内存缓冲里。"
      namespace   = "AWS/ECS", metric = "MemoryUtilization", dimensions = local.service_dims
      statistic   = "Average", period = 60, periods = 5
      comparison  = "GreaterThanOrEqualToThreshold", threshold = 80, missing = "notBreaching"
    }
    "notice-gateway-at-max-tasks" = {
      description = "网关任务数已经在上限 MAX_TASKS 停了 10 分钟，再涨流量就没有余量了。评估是否调高 MAX_TASKS（同时确认 Fargate 配额和子网 IP 够用）。"
      namespace   = "ECS/ContainerInsights", metric = "DesiredTaskCount", dimensions = local.service_dims
      statistic   = "Maximum", period = 60, periods = 10
      comparison  = "GreaterThanOrEqualToThreshold", threshold = var.max_tasks, missing = "notBreaching"
    }
    # 只在配了证书时才建（见下面 for_each 里的过滤）
    "notice-certificate-expiring" = {
      description = "NLB 上的证书 30 天内到期。导入的证书不会自动续期，到期后手机端全部连不上。换新证书后重新部署 gateway。"
      namespace   = "AWS/CertificateManager", metric = "DaysToExpiry", dimensions = { CertificateArn = var.certificate_arn }
      statistic   = "Minimum", period = 86400, periods = 1
      comparison  = "LessThanOrEqualToThreshold", threshold = 30, missing = "notBreaching"
    }
  }

  # ---- 把 3 台 broker 的指标合起来看的告警。
  # series 里每一项会展开成 3 条指标，ID 是 前缀 + broker 编号（b1、b2、b3）；topic 留空表示整台 broker 的指标。
  # expressions 里第一条是告警实际比较的值。
  math_alarms = {
    "notice-msk-broker-ingress-high" = {
      description = "有一台 broker 的写入流量连续 5 分钟接近配额。超过配额会被限流，网关延迟变大并回 503。把压缩换成 zstd，或换更大的 broker 规格。"
      expressions = [{ id = "busiest", expression = "MAX([b1, b2, b3])", label = "busiest broker bytes in per second" }]
      series      = [{ prefix = "b", metric = "BytesInPerSec", topic = "" }]
      periods     = 5, comparison = "GreaterThanOrEqualToThreshold", threshold = var.alarm_broker_ingress_mbps * 1000000, missing = "notBreaching"
    }
    "notice-msk-broker-cpu-high" = {
      description = "有一台 broker 的 CPU（用户态 + 内核态）连续 10 分钟高于 60%。压测里 15 万条/秒时最高 27%，到 60% 说明负载远超预期，考虑换更大的规格。"
      expressions = [{ id = "busiest", expression = "MAX([u1 + s1, u2 + s2, u3 + s3])", label = "busiest broker cpu percent" }]
      series      = [{ prefix = "u", metric = "CpuUser", topic = "" }, { prefix = "s", metric = "CpuSystem", topic = "" }]
      periods     = 10, comparison = "GreaterThanOrEqualToThreshold", threshold = 60, missing = "notBreaching"
    }
    # 这里要补 0：broker 下线时它的 LeaderCount 先是没有数据（实测 3 分钟），然后才是 0。
    # 补 0 落在告警这一侧，最新一分钟被补成 0 不会让告警漏掉，只会让它早一两分钟响
    "notice-msk-broker-without-leaders" = {
      description = "有一台 broker 连续 5 分钟不承担任何分区（或者它的指标消失了），说明这台 broker 下线的时间超过了一次正常更新（约 2 分钟）。另外两台会接管，网关一般无感，但这段时间集群少了一台的余量。看 MSK 集群的操作记录。"
      expressions = [{ id = "fewest", expression = "MIN([FILL(l1, 0), FILL(l2, 0), FILL(l3, 0)])", label = "fewest partition leaders on a broker" }]
      series      = [{ prefix = "l", metric = "LeaderCount", topic = "" }]
      periods     = 5, comparison = "LessThanThreshold", threshold = 1, missing = "breaching"
    }
    "notice-msk-produce-throttled" = {
      description = "MSK 连续 3 分钟在对写入限流（写入流量超过了 broker 的配额）。网关延迟会变大，严重时回 503。把压缩换成 zstd，或换更大的 broker 规格。"
      expressions = [{ id = "queued", expression = "MAX([q1, q2, q3])", label = "throttled produce requests" }]
      series      = [{ prefix = "q", metric = "ProduceThrottleQueueSize", topic = "" }]
      periods     = 3, comparison = "GreaterThanThreshold", threshold = 0, missing = "notBreaching"
    }
    # 这个指标是滑动平均，停了以后只会越来越小、不会回到 0，所以阈值用 1 字节/秒而不是 0。
    # bad topic 只在收到过数据的 broker 上才有指标，SUM([…]) 会跳过还不存在的那几条
    "notice-bad-topic-receiving" = {
      description = "解析不了的请求体连续 3 分钟都在进 bad topic。网关对这类请求回 200，手机端不会重发，所以这些数据实际上丢了。多半是某个客户端版本的上报格式有问题，消费 bad topic 看内容。"
      expressions = [{ id = "total", expression = "SUM([b1, b2, b3])", label = "bad topic bytes in per second" }]
      series      = [{ prefix = "b", metric = "BytesInPerSec", topic = local.bad_topic }]
      periods     = 3, comparison = "GreaterThanThreshold", threshold = 1, missing = "notBreaching"
    }
    # 只在 alarm_no_data = true 时才建。
    # MSK 的 BytesInPerSec 是滑动平均：数据停了以后它不会立刻归零，而是每分钟降到上一分钟的 37%。
    # 所以不看它“低于多少”，而看它是不是在按“完全没有新数据”的速度下降：(本分钟 - 上分钟) / 本分钟 ≈ -1.72。
    # 这样不用按流量大小调阈值。已经降到 0 时直接算作无数据。
    # 不要用 FILL(…, 0) 补缺：MSK 指标晚 1–2 分钟才到，最新一分钟会被补成 0，告警就看错了
    "urgent-kafka-no-data-in" = {
      description = "事件 topic 连续 3 分钟没有新数据写入。可能是手机端连不上入口（域名、证书、NLB），也可能是网关写不进 MSK。和 5xx 告警一起看：5xx 也在响是 MSK 的问题，5xx 没响是入口之前的问题。"
      expressions = [
        { id = "decay", expression = "IF(total > 0, DIFF(total) / total, -9)", label = "change of events topic ingress relative to its current value (about -1.7 = no new data)" },
        { id = "total", expression = "SUM([b1, b2, b3])", label = "events topic bytes in per second" },
      ]
      series  = [{ prefix = "b", metric = "BytesInPerSec", topic = local.events_topic }]
      periods = 3, comparison = "LessThanOrEqualToThreshold", threshold = -1.5, missing = "breaching"
    }
  }

  skipped_alarms = concat(
    local.has_certificate ? [] : ["notice-certificate-expiring"],
    var.alarm_no_data ? [] : ["urgent-kafka-no-data-in"],
  )
}

# ---- 通知主题

resource "aws_sns_topic" "alarm" {
  for_each = local.alarms ? toset(["urgent", "notice"]) : toset([])
  name     = "${var.name}-alarm-${each.key}"
}

resource "aws_sns_topic_policy" "alarm" {
  for_each = aws_sns_topic.alarm
  arn      = each.value.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AlarmsAndEvents"
      Effect    = "Allow"
      Principal = { Service = ["cloudwatch.amazonaws.com", "events.amazonaws.com"] }
      Action    = "sns:Publish"
      Resource  = each.value.arn
      Condition = { StringEquals = { "aws:SourceAccount" = local.account } }
    }]
  })
}

resource "aws_sns_topic_subscription" "email" {
  for_each  = { for k, v in aws_sns_topic.alarm : k => v.arn if var.alarm_email != "" }
  topic_arn = each.value
  protocol  = "email"
  endpoint  = var.alarm_email
}

# ---- nginx 只记失败的请求，每个一行："gw <时间> <状态码> <耗时> <字节数>"

resource "aws_cloudwatch_log_metric_filter" "http_errors" {
  for_each       = { for k, v in { Http5xx = "5*", Http4xx = "4*" } : k => v if local.alarms }
  name           = "${var.name}-${each.key}"
  log_group_name = aws_cloudwatch_log_group.gateway.name
  pattern        = "[tag=gw, time, status=${each.value}, seconds, bytes]"

  metric_transformation {
    namespace     = local.metric_namespace
    name          = each.key
    value         = "1"
    default_value = "0"
    unit          = "Count"
  }
}

# ---- 告警。名字是 <name>-urgent-... / <name>-notice-...，urgent 的恢复时也发通知

resource "aws_cloudwatch_metric_alarm" "simple" {
  for_each = { for k, v in local.simple_alarms : k => v if local.alarms && !contains(local.skipped_alarms, k) }

  alarm_name          = "${var.name}-${each.key}"
  alarm_description   = each.value.description
  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dimensions
  statistic           = each.value.statistic
  period              = each.value.period
  evaluation_periods  = each.value.periods
  datapoints_to_alarm = each.value.periods
  threshold           = each.value.threshold
  comparison_operator = each.value.comparison
  treat_missing_data  = each.value.missing
  alarm_actions       = [aws_sns_topic.alarm[split("-", each.key)[0]].arn]
  ok_actions          = startswith(each.key, "urgent-") ? [aws_sns_topic.alarm["urgent"].arn] : []

  depends_on = [aws_cloudwatch_log_metric_filter.http_errors, aws_sns_topic_policy.alarm]
}

resource "aws_cloudwatch_metric_alarm" "math" {
  for_each = { for k, v in local.math_alarms : k => v if local.alarms && !contains(local.skipped_alarms, k) }

  alarm_name          = "${var.name}-${each.key}"
  alarm_description   = each.value.description
  evaluation_periods  = each.value.periods
  datapoints_to_alarm = each.value.periods
  threshold           = each.value.threshold
  comparison_operator = each.value.comparison
  treat_missing_data  = each.value.missing
  alarm_actions       = [aws_sns_topic.alarm[split("-", each.key)[0]].arn]
  ok_actions          = startswith(each.key, "urgent-") ? [aws_sns_topic.alarm["urgent"].arn] : []

  dynamic "metric_query" {
    for_each = each.value.expressions
    content {
      id          = metric_query.value.id
      expression  = metric_query.value.expression
      label       = metric_query.value.label
      return_data = metric_query.key == 0
    }
  }

  dynamic "metric_query" {
    for_each = { for pair in setproduct(each.value.series, local.brokers) : "${pair[0].prefix}${pair[1]}" => { series = pair[0], broker = pair[1] } }
    content {
      id = metric_query.key
      metric {
        namespace   = "AWS/Kafka"
        metric_name = metric_query.value.series.metric
        period      = 60
        stat        = "Average"
        dimensions = merge(
          { "Cluster Name" = var.name, "Broker ID" = metric_query.value.broker },
          metric_query.value.series.topic != "" ? { Topic = metric_query.value.series.topic } : {},
        )
      }
    }
  }

  depends_on = [aws_msk_cluster.this, aws_sns_topic_policy.alarm]
}

# ---- ECS 发布失败、任务起不来：这些没有指标，只有事件

resource "aws_cloudwatch_event_rule" "service_events" {
  count       = local.alarms ? 1 : 0
  name        = "${var.name}-gateway-service-events"
  description = "Gateway deployment failures and ECS service warnings"
  event_pattern = jsonencode({
    source        = ["aws.ecs"]
    resources     = ["arn:${local.partition}:ecs:${var.region}:${local.account}:service/${var.name}/gateway"]
    "detail-type" = ["ECS Deployment State Change", "ECS Service Action"]
    detail        = { eventType = ["WARN", "ERROR"] }
  })
}

resource "aws_cloudwatch_event_target" "service_events" {
  count     = local.alarms ? 1 : 0
  rule      = aws_cloudwatch_event_rule.service_events[0].name
  target_id = "notice"
  arn       = aws_sns_topic.alarm["notice"].arn

  input_transformer {
    input_paths    = { name = "$.detail.eventName", type = "$.detail.eventType", time = "$.time" }
    input_template = "\"[${var.name}] 网关 ECS 服务事件 <type>: <name>，时间 <time>。在 ECS 控制台看 gateway 服务的事件和部署记录。\""
  }
}

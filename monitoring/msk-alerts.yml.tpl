# MSK 集群 __NAME__ 的告警规则（集群开了 Open Monitoring 才用得上）：放进 Prometheus 的 rule_files。
# 都是 warning：MSK 真的写不进去时，网关那边的 GatewayRequestsFailing（critical）会先响。这里的几条是用来提前发现和定位的。
groups:
  - name: event-gateway-msk-__NAME__
    rules:
      - alert: MskBrokerDown
        expr: up{cluster="__NAME__", job="msk-__NAME__", exporter="kafka"} == 0
        for: 3m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：{{ $labels.instance }} 的指标已经 3 分钟抓不到"
          action: "重启单台 broker 时指标只断 1 分钟左右，不会触发这条。响了说明这台 broker 一直没回来：看 MSK 控制台和 AWS 健康事件"

      - alert: MskBadTopicReceiving
        # 按条数算，不是 CloudWatch 那个滑动平均的字节数，所以停了马上归零
        expr: sum(rate(kafka_server_BrokerTopicMetrics_Count{cluster="__NAME__", name="MessagesInPerSec", topic="__TOPIC_PREFIX__bad"}[5m])) > 0
        for: 3m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：解析不了的请求体在进 bad topic，每秒 {{ $value | humanize }} 条"
          action: "网关对这类请求回 200，手机端不会重发，这些数据等于丢了。消费 __TOPIC_PREFIX__bad 看内容，多半是某个客户端版本的上报格式有问题"

      - alert: MskProduceSlow
        # broker 处理一次写入的 P99 耗时。正常是几毫秒
        expr: max by (instance) (kafka_network_RequestMetrics_99thPercentile{cluster="__NAME__", name="TotalTimeMs", request="Produce"}) > 100
        for: 5m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：{{ $labels.instance }} 处理写入的 P99 耗时 {{ $value | humanize }} 毫秒"
          action: "看这台 broker 的写入流量和 CPU 是否接近上限；是的话换 zstd 压缩或更大的规格"

      - alert: MskFailedProduceRequests
        # 阈值是每秒 1 个：重启单台 broker 时分区换 leader，会有个位数的写入请求失败后自动重试，那种不用告警
        expr: sum by (instance) (rate(kafka_server_BrokerTopicMetrics_Count{cluster="__NAME__", name="FailedProduceRequestsPerSec", topic=""}[5m])) > 1
        for: 3m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：{{ $labels.instance }} 在拒绝写入请求，每秒 {{ $value | humanize }} 个"
          action: "看 Vector 日志里的报错（topic 不存在、消息太大、权限）"

      - alert: MskBrokerIngressHigh
        expr: sum by (instance) (rate(kafka_server_BrokerTopicMetrics_Count{cluster="__NAME__", name="BytesInPerSec", topic=""}[5m])) > __INGRESS_BYTES__
        for: 5m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：{{ $labels.instance }} 的写入流量 {{ $value | humanize1024 }}B/秒，接近写入配额"
          action: "换 zstd 压缩（写入字节数约为 lz4 的 36%），或换更大的 broker 规格"

      # 用“忙 ÷ 总量”，不用“1 - 空闲”：刚开始抓时窗口没填满，空闲会被低估，算出来的 CPU 偏高
      - alert: MskBrokerCpuHigh
        expr: sum by (instance) (rate(node_cpu_seconds_total{cluster="__NAME__", mode!="idle"}[5m])) / sum by (instance) (rate(node_cpu_seconds_total{cluster="__NAME__"}[5m])) > 0.6
        for: 10m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：{{ $labels.instance }} 的 CPU 使用率 {{ $value | humanizePercentage }}"
          action: "MSK 建议 broker 的 CPU 保持在 60% 以下。换更大的规格"

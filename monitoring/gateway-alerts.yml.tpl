# 埋点网关 __NAME__ 的告警规则：放进 Prometheus 的 rule_files。
# 每条告警带 service=event-gateway、cluster、severity 标签，Alertmanager 按这些标签路由；
# annotations.action 写明先看什么。指标来自每个网关任务里的 Vector（:9598/metrics）。
# 说明：Kafka 写不进去时 Vector 回 400，nginx 把它改成 503 发给手机端。所以这里“不是 2xx”就等于手机端收到了失败。
# vector_http_server_* 都带 component_kind="source"：Prometheus 来抓 :9598 的请求也记在这组指标里（component_kind="sink"），要排除掉，
# 否则“没有请求”的告警永远不会响。
groups:
  - name: event-gateway-__NAME__
    rules:
      - alert: GatewayNoTaskScraped
        # 一个能抓到的网关任务都没有：任务全挂、Prometheus 找不到任务（权限、发现配置）、或者网络不通
        expr: absent(up{cluster="__NAME__", job="gateway-__NAME__"} == 1)
        for: 1m
        labels: { service: event-gateway, cluster: __NAME__, severity: critical }
        annotations:
          summary: "__NAME__：抓不到任何网关任务"
          action: "./deploy.sh status 看任务数和 NLB 目标健康；任务正常就查 Prometheus 的 Targets 页（发现权限、安全组 9598）"

      - alert: GatewayRequestsFailing
        expr: |
          sum(rate(vector_http_server_responses_sent_total{cluster="__NAME__", component_kind="source", status!~"2.."}[1m]))
            / sum(rate(vector_http_server_responses_sent_total{cluster="__NAME__", component_kind="source"}[1m])) > 0.05
          and sum(rate(vector_http_server_responses_sent_total{cluster="__NAME__", component_kind="source"}[1m])) > 1
        for: 2m
        labels: { service: event-gateway, cluster: __NAME__, severity: critical }
        annotations:
          summary: "__NAME__：{{ $value | humanizePercentage }} 的请求没有成功，手机端正在收 503，数据留在手机上等重发"
          action: "看大盘的“写 Kafka 出错”：在涨就是网关写不进 MSK，查 MSK 状态和 Vector 日志（CloudWatch Logs /ecs/__NAME__）"

      - alert: GatewayNoTraffic
        # 任务都在，但一个请求也没收到：问题在网关之前（域名、证书、NLB），或者客户端全部停了
        expr: |
          sum(rate(vector_http_server_requests_received_total{cluster="__NAME__", component_kind="source"}[1m])) == 0
          and count(up{cluster="__NAME__", job="gateway-__NAME__"} == 1) > 0
        for: 2m
        labels: { service: event-gateway, cluster: __NAME__, severity: critical }
        annotations:
          summary: "__NAME__：网关任务在运行，但 3 分钟没有收到任何请求"
          action: "从外面发一个请求试（./deploy.sh smoke）；看域名解析、证书是否过期、NLB 目标健康"

      - alert: GatewayTasksBelowMin
        # “or vector(0)”：一个任务都抓不到时按 0 算。不加的话，任务数在 0 和 1 之间来回跳时这条告警的计时会被反复清零
        expr: (count(up{cluster="__NAME__", job="gateway-__NAME__"} == 1) or vector(0)) < __MIN_TASKS__
        for: 3m
        labels: { service: event-gateway, cluster: __NAME__, severity: critical }
        annotations:
          summary: "__NAME__：能抓到的网关任务只有 {{ $value }} 个，少于最小任务数 __MIN_TASKS__"
          action: "看 ECS 服务事件：任务起不来（镜像、密钥、子网 IP、Fargate 配额）还是起来就退出（任务停止原因、Vector 日志）"

      - alert: GatewayTaskNotResponding
        # ECS 认为任务在运行，但它的指标端口抓不到：Vector 卡住或退出了。NLB 的健康检查只看 nginx，发现不了这种情况
        expr: up{cluster="__NAME__", job="gateway-__NAME__"} == 0
        for: 2m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：任务 {{ $labels.instance }} 在运行，但指标抓不到（Vector 可能卡住了）"
          action: "看这个任务的 Vector 日志；确认卡住就在 ECS 里停掉它，ECS 会补一个新的"

      - alert: GatewayLatencyHigh
        # 成功请求从进 Vector 到 MSK 确认的耗时。正常在几十毫秒
        expr: |
          histogram_quantile(0.99, sum by (le) (rate(vector_http_server_handler_duration_seconds_bucket{cluster="__NAME__", component_kind="source", status="200"}[5m]))) > 1
        for: 5m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：成功请求的 P99 耗时 {{ $value | humanizeDuration }}"
          action: "看大盘上是所有任务都慢（MSK 慢或被限流）还是个别任务慢（负载不均、任务规格不够）"

      - alert: GatewaySendBufferFilling
        # 等着写进 Kafka 的事件占满了内存缓冲的 80%：Kafka 写得比收得慢，再满就开始卡住新请求
        expr: |
          max by (instance) (vector_buffer_size_events{cluster="__NAME__", component_id="kafka"})
            / max by (instance) (vector_buffer_max_size_events{cluster="__NAME__", component_id="kafka"}) > 0.8
        for: 2m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：任务 {{ $labels.instance }} 的发送缓冲用了 {{ $value | humanizePercentage }}"
          action: "看 MSK 是否限流或有 broker 下线；流量超过了当前任务数能扛的量就扩容"

      - alert: GatewayLoadUneven
        # 最忙的任务收到的请求是平均值的 2 倍以上。NLB 按连接分流量，上游用长连接时会这样
        expr: |
          max(sum by (instance) (rate(vector_http_server_requests_received_total{cluster="__NAME__", component_kind="source"}[5m])))
            > 2 * avg(sum by (instance) (rate(vector_http_server_requests_received_total{cluster="__NAME__", component_kind="source"}[5m])))
          and sum(rate(vector_http_server_requests_received_total{cluster="__NAME__", component_kind="source"}[5m])) > 50
          and count(up{cluster="__NAME__", job="gateway-__NAME__"} == 1) > 1
        for: 10m
        labels: { service: event-gateway, cluster: __NAME__, severity: warning }
        annotations:
          summary: "__NAME__：任务之间负载不均，最忙的任务每秒 {{ $value | humanize }} 个请求"
          action: "上游是服务端转发时让它定期重连；手机直连一般不会出现"

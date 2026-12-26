# 告警和监控

两套可以只用一种，也可以都用：

- **CloudWatch 告警**（`./deploy.sh alarms`）：不依赖任何外部系统，也不依赖网关自己还活着，适合作为底线。
- **接入已有的 Prometheus / Alertmanager / Grafana**（`./deploy.sh monitoring`）：部署包只放行网络、生成配置文件，不自带监控系统。能看到 CloudWatch 这边没有的东西：请求延迟、每个任务的负载、Vector 卡住。

两边的通知都发到同两个 SNS 主题，接一次渠道就够。

## CloudWatch 告警

`./deploy.sh alarms` 建 16 条 CloudWatch 告警，按紧急程度发到两个 SNS 主题：

| 通知主题 | 放什么 | 建议接到哪 |
|---|---|---|
| `<NAME>-alarm-urgent` | 数据正在进不来，或者马上要进不来 | 电话、值班系统 |
| `<NAME>-alarm-notice` | 需要有人看一眼，但不用半夜起来 | 邮件、工作群 |

`ALARM_EMAIL` 只是最简单的接法。接别的渠道时给这两个主题加订阅就行，告警本身不用改。每条告警的说明里写了它是什么意思、先去哪看，通知里能直接看到。

下面“实测多久响”是 2026-12-24 在东京注入故障量出来的，从故障开始算到告警状态变化。

**紧急**（告警名前面都有 `<NAME>-urgent-`）

| 告警 | 什么时候响 | 实测多久响 | 说明 |
|---|---|---|---|
| `gateway-5xx-sustained` | 网关每分钟回的 5xx ≥ 100 个，连续 3 分钟 | 3 分 15 秒 | 手机端正在收 503，数据留在手机上等重发。最常见的原因是网关写不进 MSK |
| `kafka-no-data-in` | 事件 topic 连续 3 分钟没有新数据 | 4 分 59 秒 | 和上一条一起看：5xx 也在响是 MSK 的问题；5xx 没响是入口之前的问题（域名、证书、NLB、任务全挂） |
| `gateway-running-tasks-low` | 在运行的任务数少于 `MIN_TASKS`，连续 3 分钟 | 4 分 25 秒 | 任务起不来，或者起来就退出 |
| `gateway-cpu-high` | 任务平均 CPU ≥ 85%，连续 5 分钟 | 没有触发过 | 自动伸缩没跟上，或者已经到 `MAX_TASKS` |
| `msk-no-active-controller` | MSK 集群连续 5 分钟没有控制器 | 没有触发过 | 集群本身出了问题，看 MSK 控制台和 AWS 健康事件 |

**提醒**（告警名前面都有 `<NAME>-notice-`）

| 告警 | 什么时候响 | 实测多久响 | 说明 |
|---|---|---|---|
| `gateway-5xx-burst` | 任意 1 分钟内 5xx ≥ 100 个 | 1 分 51 秒 | broker 更新、短暂抖动都会触发。几分钟内自己恢复就不用处理 |
| `gateway-task-lost` | 某一分钟里 NLB 后面健康的任务少于 `MIN_TASKS` | 5 分 37 秒 | 有任务退出、ECS 正在补。反复出现要查停止原因 |
| `gateway-unhealthy-targets` | 有任务连续 5 分钟健康检查不过 | 没有触发过 | 任务在运行但不健康 |
| `gateway-memory-high` | 任务平均内存 ≥ 80%，连续 5 分钟 | 没有触发过 | 正常只用百分之十几。升高说明 Vector 里积了数据 |
| `gateway-at-max-tasks` | 任务数连续 10 分钟顶在 `MAX_TASKS` | 没有触发过 | 再涨就扛不住了，调高上限 |
| `msk-broker-ingress-high` | 最忙的一台 broker 写入 ≥ `ALARM_BROKER_INGRESS_MBPS`，连续 5 分钟 | 没有触发过 | 快到写入配额了。换 zstd 或更大的规格 |
| `msk-broker-cpu-high` | 最忙的一台 broker CPU ≥ 60%，连续 10 分钟 | 没有触发过 | 同上 |
| `msk-broker-without-leaders` | 有 broker 连续 5 分钟不承担任何分区（或者没有指标） | 约 5 分 15 秒 | 一台 broker 下线了。重启单台 broker 时会响一次，属于正常 |
| `msk-produce-throttled` | MSK 连续 3 分钟对写入限流 | 没有触发过 | 写入超过了配额 |
| `bad-topic-receiving` | `<前缀>bad` 连续 3 分钟有数据写入 | 响了，时间没有单独量 | 有客户端在发解析不了的请求体。网关对它们回 200，手机端不会重发，这些数据等于丢了 |
| `certificate-expiring` | 证书 30 天内到期（配了证书才有） | 没有验证 | ACM 每天只发两次这个指标，验证期间还没有数据 |

另外有一条 EventBridge 规则（不是告警）：ECS 服务出现 WARN 或 ERROR 事件时发到提醒主题，比如滚动发布失败被自动回滚、任务一直起不来。实测发布一个镜像不存在的版本：1 分 48 秒收到第一条“任务起不来”，12 分 24 秒收到“部署失败”（ECS 要等 3 个任务都失败才判定），随后自动回滚，旧任务全程在服务。

“没有触发过”的告警只确认了指标存在、有数据、当前状态是正常，没有用真实故障验证过阈值。

**恢复通知**：紧急告警恢复时也会发通知。`kafka-no-data-in` 在故障解除后 1 分 30 秒恢复；两条 5xx 告警要 6–7 分钟（没有 5xx 的时候这个指标没有数据点，CloudWatch 要多等几分钟才判定恢复）。判断是不是已经恢复，看前一条。

**这些告警覆盖不到的**

- **延迟**：服务端没有延迟指标。nginx 只记录不成功的请求（全量记日志在 10 万条/秒时量太大）。要看延迟，用下面的 Vector 指标，或者在客户端统计。
- **任务全部挂掉时 5xx 告警不会响**：没有任务就没有日志。这种情况靠 `kafka-no-data-in` 和 `gateway-running-tasks-low`。
- **下游消费**：消费作业不在这个部署包里，消费延迟、作业失败要另外做告警。
- **故障恢复后的集中补传**：手机端攒了一段时间的数据同时重发，流量会高于平时。没有测过，`gateway-cpu-high` 和 `gateway-at-max-tasks` 会反映出来。

做这套告警时测出来的几件事（都写在 `cfn/alarms.yaml` 的注释里）：

- MSK 的 `BytesInPerSec` 是滑动平均：数据停了以后它不会归零，而是每分钟降到上一分钟的 37%。“低于某个值”的告警在停流 9 分钟后仍然没响，所以改成看下降的速度。
- MSK 指标晚 1–2 分钟才到。用 `FILL(…, 0)` 给缺的数据补 0 时，最新一分钟永远是 0，“连续 N 分钟大于 0”的告警永远不会响。
- NLB 的 `HealthyHostCount` 晚 4–5 分钟才到，而且要取每分钟的最小值（取最大值时任务被换掉的那几分钟看不出来）。紧急告警改用 ECS 的运行任务数，只晚 1 分钟左右。
- MSK Express 不发布 `OfflinePartitionsCount`，所以用“有没有控制器”和“每台 broker 承担的分区数”代替。

## 在 CloudWatch 里看什么

| 看什么 | 在哪看 |
|---|---|
| 网关回的 5xx / 4xx 个数 | CloudWatch 指标 `EventGateway/<NAME>` 下的 `Http5xx`、`Http4xx`（部署告警后才有） |
| 任务 CPU / 内存 / 任务数 | CloudWatch → Container Insights（集群名 = `NAME`） |
| nginx、Vector 日志 | CloudWatch Logs `/ecs/<NAME>`。nginx 只记录不成功的请求，格式是 `gw 时间 状态码 耗时 请求大小` |
| NLB 流量、健康目标数 | CloudWatch `AWS/NetworkELB` |
| broker 流量、CPU、限流 | CloudWatch `AWS/Kafka`（集群名 = `NAME`） |
| Vector 内部指标 | 每个任务的 `:9598/metrics`（Prometheus 格式）。安全组默认没放行这个端口，要抓取时自己加规则 |

MSK 按 topic 的流量看 `BytesInPerSec`（带 `Topic` 维度）；按 topic 的消息条数指标在默认监控级别下没有。

Vector 每次启动会打一条 `WARN ... Could not generate topic for healthcheck ... Missing fields on event: ["dest"]`，这是 topic 名用了模板造成的，可以忽略。它也意味着 Vector 启动时不会检查 topic 是否存在，topic 名配错要到写入失败（客户端收到 503）才会发现。

## 接入已有的 Prometheus / Grafana / Alertmanager

Vector 自己就在每个任务的 `:9598/metrics` 暴露 Prometheus 格式的指标，不需要额外的 exporter。部署包不自带监控系统，只做接入：

```bash
PROM_SOURCE=10.0.0.10/32 ./deploy.sh monitoring    # Prometheus 服务器的 IP（CIDR）或安全组 ID
./deploy.sh monitoring off                         # 收回安全组放行，删本地生成的文件
```

它做两件事：

1. 在网关任务的安全组上放行 `PROM_SOURCE` 访问 9598（CloudFormation 栈 `<NAME>-monitoring`）。
2. 按这次部署的名字、地域、任务数生成一套文件，放在 `.work/<NAME>/monitoring/`：

| 文件 | 放到哪里 |
|---|---|
| `prometheus-discovery-policy.json` | 加到 Prometheus 所用的 IAM 身份上（EC2 实例角色等）。只读：只能查这一个 ECS 集群里的服务和任务，外加读网卡信息 |
| `prometheus-scrape.yml` | 合并进 `prometheus.yml` 的 `scrape_configs`。Prometheus 通过 ECS API 找到网关任务，再直接抓任务 IP（Fargate 任务的 IP 就是 VPC IP，Prometheus 要和网关同 VPC 或网络打通）。每条指标带 `cluster`、`instance`（任务 ID）、`az` 标签 |
| `gateway-alerts.yml` | 放进 Prometheus 的 `rule_files` |
| `alertmanager-sns.yml` | 合并进 `alertmanager.yml`：`service="event-gateway"` 的告警按级别发到两个 SNS 主题，`critical` 到 `<NAME>-alarm-urgent`，其余到 `<NAME>-alarm-notice`（和 CloudWatch 告警用的是同两个主题，要先执行过 `./deploy.sh alarms`）。换成邮件、Slack、企业微信、Webhook 时只改 receivers |
| `alertmanager-sns-policy.json` | Alertmanager 所用身份需要的权限：只有对这两个主题的 `sns:Publish` |
| `grafana-gateway-overview.json` | Grafana → Dashboards → Import，数据源选你的 Prometheus |

版本要求：ECS 发现（`aws_sd_configs` 的 `ecs` 角色）需要 **Prometheus 3.8 及以上**。更老的版本用 `tools/prom-file-sd.sh`：它把当前的任务列表写成 `file_sd` 的目标文件，用 cron 每分钟跑一次（用法在脚本开头）。

Prometheus 用另一个角色去查 ECS 时（比如跨账号），在 `prometheus-scrape.yml` 里取消 `role_arn` 那一行的注释。

![Grafana 大盘：注入故障期间](grafana-overview.png)

上图是验证时的大盘，从左到右能看到四次注入的故障：07:21 断开 Kafka（请求变成 400）、07:30 指标端口不通（曲线断开）、07:35 客户端停发、07:41 起持续停任务。

### 告警规则

“实测多久响”是 2026-12-24 在东京注入故障量出来的，从故障开始到 Prometheus 里告警变成 firing。Alertmanager 发到 SNS 再晚约 10 秒。

| 告警 | 条件 | 级别 | 实测多久响 |
|---|---|---|---|
| `GatewayRequestsFailing` | 不成功的请求超过 5%，持续 2 分钟（手机端收到的是 503） | critical | 2 分 43 秒（断开网关到 MSK 的网络）。恢复后 1 分 8 秒解除 |
| `GatewayNoTaskScraped` | 一个能抓到的网关任务都没有，持续 1 分钟（任务全挂、发现权限或网络有问题时都会触发） | critical | 1 分 27 秒（封掉指标端口） |
| `GatewayNoTraffic` | 任务都在，但 1 分钟内没有收到任何请求，持续 2 分钟（问题在网关之前：域名、证书、NLB） | critical | 3 分 2 秒（客户端停发） |
| `GatewayTasksBelowMin` | 能抓到的任务少于 `MIN_TASKS`，持续 3 分钟 | critical | 3 分 53 秒（持续停任务） |
| `GatewayTaskNotResponding` | ECS 里任务在运行，但它的指标抓不到，持续 2 分钟（Vector 卡住。NLB 的健康检查只能确认 Vector 进程在应答，发现不了这种情况） | warning | 2 分 27 秒（封掉指标端口） |
| `GatewayLatencyHigh` | 成功请求的 P99 耗时超过 1 秒，持续 5 分钟 | warning | 没有触发到 firing |
| `GatewaySendBufferFilling` | 某个任务等着写 Kafka 的缓冲用了 80% 以上，持续 2 分钟 | warning | 没有触发过 |
| `GatewayLoadUneven` | 最忙的任务收到的请求是平均值的 2 倍以上，持续 10 分钟 | warning | 没有触发到 firing |

- 每条告警都带 `service=event-gateway`、`cluster`、`severity` 标签，`annotations.action` 写明先看什么。
- 8 条规则都有单元测试（`monitoring/tests/gateway-alerts.test.yml`，用造出来的指标检查该响时响、不该响时不响）。后三条在真实环境里没有触发到 firing，只有单元测试这一层验证。改了规则后按测试文件开头的命令跑一遍。
- 和 CloudWatch 那套比：同一次 Kafka 断连，Prometheus 的告警 2 分 43 秒响、恢复后 1 分钟解除；CloudWatch 的紧急告警 3 分 39 秒响、恢复后约 7 分钟解除。Prometheus 这边还多了延迟、单个任务卡住、负载不均三样 CloudWatch 看不到的东西。
- CloudWatch 那套建议保留：Prometheus 自己挂了，或者它和网关之间的网络断了，这边的告警就都没了（或者误报 `GatewayNoTaskScraped`）。

### 接入时测出来的几件事

- **只读权限里有两项容易漏**：`ec2:DescribeNetworkInterfaces`（少了它一个任务都发现不了），以及对 `cluster/default` 的 `ecs:DescribeClusters`（Prometheus 启动时用它自检权限）。生成的策略里都带了。IAM 权限改完要等两三分钟才生效。
- **Prometheus 自己来抓指标的请求，也会被 Vector 记进“收到的请求数”**。规则和大盘里的 `vector_http_server_*` 都加了 `component_kind="source"` 来排除，否则“没有请求”的告警永远不会响。
- **抓取配置里要写 `honor_timestamps: false`**：Vector 给每条指标带了自己的时间戳，不忽略的话，任务消失后它的指标还会在查询里多留 5 分钟。
- **耗时的分位数是按桶估出来的**：Vector 的耗时直方图按 2 的幂分桶（…62.5 毫秒、125 毫秒、250 毫秒…），所以 P99 显示的 120 毫秒左右只说明它落在 62.5–125 毫秒这一档，不是精确值。

### 把 MSK broker 的指标也接进来（可选）

MSK 可以让 broker 自己暴露 Prometheus 格式的指标（Open Monitoring：11001 端口是 Kafka 指标，11002 是机器指标）。实测在 Express 集群上能用。

```bash
# config.env 里设 MSK_OPEN_MONITORING=true
./deploy.sh msk                                    # 在已有集群上打开，约 5 分钟
PROM_SOURCE=10.0.0.10/32 ./deploy.sh monitoring    # 重跑：放行 broker 的端口，重新生成文件
```

重跑之后，`prometheus-scrape.yml` 里多一个抓 broker 的任务，`prometheus-discovery-policy.json` 里多了查 MSK 集群的只读权限（要重新加到 Prometheus 的身份上），另外多一个 `msk-alerts.yml`。broker 的发现需要 **Prometheus 3.10 及以上**。大盘最下面四张 MSK 的图，开了才有数据。

![Grafana 大盘里 MSK 的四张图：重启一台 broker 期间](grafana-msk.png)

上图是重启 broker-1 期间：它的线断了几分钟，写入流量转到另外两台，回来后处理写入的耗时短暂升到 12 毫秒。

| 告警（都是 warning） | 条件 | 实测 |
|---|---|---|
| `MskBadTopicReceiving` | `<前缀>bad` 持续 3 分钟有消息写入 | 4 分钟响（每秒发 5 个非 JSON 请求）。通知里带每秒条数 |
| `MskBrokerDown` | 某台 broker 的指标 3 分钟抓不到 | 重启单台 broker 时指标只断约 1 分钟，没有触发，符合预期 |
| `MskFailedProduceRequests` | 某台 broker 每秒拒绝 1 个以上写入请求，持续 3 分钟 | 没有触发过。最初阈值是 0，重启 broker 时因为 3 个失败后自动重试的请求误报了，所以调到 1 |
| `MskProduceSlow` | broker 处理写入的 P99 耗时超过 100 毫秒，持续 5 分钟 | 没有触发过（正常 3–4 毫秒） |
| `MskBrokerIngressHigh` | 某台 broker 的写入流量超过 `ALARM_BROKER_INGRESS_MBPS`，持续 5 分钟 | 没有触发过 |
| `MskBrokerCpuHigh` | 某台 broker 的 CPU 超过 60%，持续 10 分钟 | 没有触发过 |

这 6 条也有单元测试（`monitoring/tests/msk-alerts.test.yml`）。

和 CloudWatch 里的 MSK 指标比，这边多两样：**每个 topic 每秒写入多少条**（CloudWatch 默认只有字节数），以及**按真实计数算的速率**（CloudWatch 的 `BytesInPerSec` 是滑动平均，停了以后要几分钟才降下来）。

几件要知道的事：

- **只能在集群建好之后打开。** 建集群时就带上这个设置，实测 SCRAM 账号关联等了 22 分钟没完成，整个栈被回滚（只试过一次，原因没有查清）。所以 `./deploy.sh msk` 第一次建集群时会忽略 `MSK_OPEN_MONITORING=true` 并提示再跑一次。
- **在已有集群上打开用了 4 分半**，期间每秒 80 个请求全部成功。
- **每台 broker 一次吐出 1 万多条指标（约 1.7 MB）。** 抓取配置里只保留告警和大盘用到的几种（3 台 broker 合计从 4.1 万条减到 186 条）。要看更多指标，改 `metric_relabel_configs` 里的那一行。
- 对公网开放的 MSK 集群不能开 Open Monitoring（AWS 的限制，这个部署包建的集群不对公网开放）。

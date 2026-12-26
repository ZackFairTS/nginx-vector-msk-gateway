# 埋点网关部署包（nginx + Vector → MSK Express）

把手机 App 上报的埋点事件收下来，写进 MSK。一条命令建 MSK，一条命令建网关，一条命令建告警；已有 Prometheus / Grafana 的，再用一条命令接进去。

有两种部署方式，建出来的东西一样，二选一：`deploy.sh` + CloudFormation（下面讲的），或者 Terraform（见 [terraform/README.md](terraform/README.md)）。

![部署架构：手机 App → NLB → ECS Fargate（nginx + Vector）→ MSK Express](docs/architecture.png)

图里的三段对应三样东西：

| 部分 | 做什么 |
|---|---|
| NLB | 对外的入口。配了证书时在这里做 TLS，然后把连接分给后面的任务 |
| ECS Fargate 任务（ARM64） | 每个任务里两个容器：nginx 收请求并转给 Vector；Vector 把数组拆成单条事件、加上接收时间、写进 Kafka |
| MSK Express | 两个 topic：`<前缀>events` 放正常事件，`<前缀>bad` 放解析不了的请求体。网关用 SASL/SCRAM + TLS 连接 |

下游怎么消费不在这个部署包里。压测时用的是 EMR Serverless 每 15 分钟读一次 MSK、写入 S3 Tables。

架构图的源文件是 `docs/architecture.svg`。

## 它保证什么

网关用的是 Vector 的“内存缓冲 + 端到端确认”模式，事件不落网关的磁盘：

- **回了 200 的事件一定已经写进 MSK**（`acks=all`）。MSK 确认之前不回 200。
- **没回 200 的事件网关不保管**。MSK 5 秒内没确认，或网关任务被杀，客户端收到 503 或连接断开。
- 所以有两个前提：**客户端收不到 200 必须重发**；**下游要去重**（重发会带来重复）。

## 目录

| 文件 | 作用 |
|---|---|
| `config.env.example` | 所有参数。复制成 `config.env` 再改 |
| `deploy.sh` | 部署、查看、删除的入口 |
| `cfn/msk.yaml` | MSK Express 集群、SCRAM 账号（密码由 Secrets Manager 生成）、两个 topic |
| `cfn/gateway.yaml` | NLB、ECS 集群和服务、安全组、日志组、按 CPU 自动伸缩 |
| `cfn/alarms.yaml` | 16 条 CloudWatch 告警、两个 SNS 通知主题、ECS 部署失败的事件通知 |
| `cfn/monitoring.yaml` | 给已有的 Prometheus 放行抓取端口 |
| `terraform/` | 上面这些的 Terraform 版：同样的资源、同样的参数，一次 `terraform apply` 建好。说明见 [terraform/README.md](terraform/README.md) |
| `monitoring/` | 接入 Prometheus / Alertmanager / Grafana 用的模板：抓取配置、告警规则（带单元测试）、SNS 路由、大盘。两种部署方式共用 |
| `docs/monitoring.md` | 告警和监控的细节：每条告警什么时候响、实测多久、先看什么 |
| `gateway/` | 两个镜像的内容：`nginx.conf`、`vector.yaml` 和各自的 Dockerfile。两种部署方式共用 |
| `tools/smoke.sh` | 部署后发几个测试请求 |
| `tools/prom-file-sd.sh` | Prometheus 低于 3.8 时，用它代替 ECS 发现 |
| `docs/architecture.svg` / `.png` | 架构图（源文件和导出的图片） |

## 准备

- AWS CLI v2，登录的身份能建 CloudFormation、MSK、ECS、ELB、ECR、IAM 角色、KMS、Secrets Manager。
- Docker（带 buildx）。镜像只是往官方镜像里拷配置文件，x86 机器上也能构建 ARM64 镜像。
- 一个 VPC：
  - 3 个不同可用区的私有子网给 MSK；
  - 网关任务用的私有子网，要能访问 ECR、CloudWatch Logs、Secrets Manager（NAT 网关或 VPC 终端节点）；
  - NLB 用的子网：对内用私有子网，对公网用公有子网。
- 对外提供服务时准备一张 ACM 证书（NLB 上做 TLS）。

## 部署

```bash
cp config.env.example config.env    # 填 VPC、子网、证书等
./deploy.sh msk                     # 约 30-40 分钟
./deploy.sh images                  # 构建并推送镜像
./deploy.sh gateway                 # 约 5-10 分钟，结束时打印入口地址和任务状态
./deploy.sh smoke                   # 内网 NLB 要在 VPC 里执行
./deploy.sh alarms                  # 约 1 分钟，建告警和通知主题
./deploy.sh alarm-test              # 手动触发两条告警，确认通知能收到
PROM_SOURCE=10.0.0.10/32 ./deploy.sh monitoring   # 可选：接入已有的 Prometheus / Grafana
```

`smoke` 正常时四行都是 200。`./deploy.sh status` 会列出每条告警当前的状态。

## 客户端怎么调

```
POST https://<NLB 域名>/track
Content-Type: application/json
Content-Encoding: gzip        （可选，建议开）

[ {事件1}, {事件2}, ... ]       一个 JSON 数组，一次 1 到几十条
```

| 返回 | 含义 | 客户端该做什么 |
|---|---|---|
| 200 | 这一批全部写进了 MSK | 从本地缓存删除 |
| 503 / 超时 / 连接断开 | 没写成，或不确定 | 保留，稍后带退避地重发 |

网关会给每条事件加一个 `received_at` 字段（网关收到的时间，UTC）。请求体不是 JSON 数组时，原样写进 `<前缀>bad`，同样回 200（重发也没用）。

## 参数

都在 `config.env` 里，常改的几个：

| 参数 | 默认 | 说明 |
|---|---|---|
| `BROKER_INSTANCE_TYPE` | `express.m8g.xlarge` | MSK broker 规格，固定 3 台 |
| `PARTITIONS` / `RETENTION_HOURS` | 24 / 72 | 事件 topic 的分区数和保留时长 |
| `KEY_FIELD` | `user_pseudo_id` | 用哪个字段做消息 key；同一个 key 的事件进同一个分区 |
| `COMPRESSION` | `zstd` | 网关写 Kafka 用的压缩。压测里 `zstd` 的 CPU 和延迟与 `lz4` 相同、写入 MSK 的字节数只有 36% |
| `MIN_TASKS` / `MAX_TASKS` | 3 / 12 | 网关任务数的下限和上限 |
| `CPU_TARGET_PERCENT` | 55 | 自动伸缩盯的平均 CPU 使用率 |
| `CERTIFICATE_ARN` | 空 | 填了是 TLS 443；留空是 TCP 80，只适合内网测试 |
| `ALARM_EMAIL` | 空 | 填了会给两个通知主题都订阅这个邮箱（要去邮箱点确认链接） |
| `ALARM_5XX_PER_MINUTE` | 100 | 网关每分钟回多少个 5xx 算出事。流量很大时可以调高 |
| `ALARM_BROKER_INGRESS_MBPS` | 25 | 单台 broker 写入流量的提醒线。25 是 xlarge 写入配额的 80%，换规格要跟着改 |
| `ALARM_NO_DATA` | `true` | 事件 topic 没有新数据时告警。业务本来就有整段时间没流量的，改成 `false` |
| `MSK_OPEN_MONITORING` | `false` | 让 MSK 的 broker 也暴露 Prometheus 指标。只能在集群建好之后设成 `true` 再执行一次 `./deploy.sh msk`，见 [docs/monitoring.md](docs/monitoring.md) |

## 要多少个任务

下面是 2026-12-23 在东京实测的数字：单条事件约 5 KB（GA4 结构，26 个事件参数），每个请求 1-19 条，任务规格 4 vCPU / 8 GB，Fargate ARM64。事件更小时每个任务能扛的条数更多，换数据后要重新压一次。

| 场景 | 结果 |
|---|---|
| 单个任务，延迟正常的最高吞吐 | 约 2.2 万条/秒（P99 约 70 毫秒，CPU 约 94%） |
| CPU 用量 | 约 0.18 vCPU 每 1,000 条/秒 |
| 34,722 条/秒（30 亿条/天的平均值） | 2 个任务能扛，成功率 100%，P99 约 70 毫秒，CPU 约 78%；坏一个就扛不住，所以建议至少 3 个 |
| 总量 16 vCPU 的三种拆法 | 4 × 4 vCPU 最好（8.8 万条/秒仍正常）；8 × 2 和 2 × 8 都在 7.2 万条/秒后延迟变差 |
| 10 万条/秒，10 分钟 | 6 个任务，6,000 万条全部成功，P50 49 / P99 74 毫秒，CPU 约 76% |
| 15 万条/秒，10 分钟 | 9 个任务，9,000 万条全部成功，P50 50 / P99 76 毫秒，CPU 约 76%；MSK 3 台 xlarge 最忙的一台用到写入配额的 84%（lz4） |
| lz4 换成 zstd（34,722 条/秒） | CPU 和延迟不变；每条在 Kafka 里从约 390 字节降到约 140 字节。建议用 zstd |
| 停掉 1 个任务（共 3 个） | 0 个请求失败 |
| 3 台 broker 全部不可达 60 秒 | 期间全部回 503（约 188 万条事件），解除后 30 秒内恢复 |
| 重启 1 台 broker（约 14 分钟） | 0 个请求失败 |

估算方法：任务数 ≈ 峰值千条/秒 × 0.18 vCPU ÷ 0.75 ÷ 4 vCPU，向上取整；平时至少 3 个（坏一个还能扛住平均流量）。按这个算法，10 万条/秒是 6 个任务。

注意：压测机（或任何上游）如果用不断开的长连接，NLB 会把流量分得很不均匀——任务被替换后旧连接不会搬家，实测出现过一个任务扛 64% 流量、封锁解除后延迟 9 分钟没恢复的情况。手机端的短连接没有这个问题；上游是服务端转发时，要让它定期重连。

## 改配置、发布、扩缩

- **改 nginx 或 Vector 配置**：改 `gateway/` 下的文件，然后 `./deploy.sh images && ./deploy.sh gateway`。镜像标签是配置内容的哈希，配置一变就滚动发布（先起新任务，健康后再停旧任务）。
- **改任务数范围、压缩、证书等**：改 `config.env`，然后 `./deploy.sh gateway`。
- **改任务规格**：`vector.yaml` 里有 4 条并行的“入口 + 拆分”链路，`nginx.conf` 在 8081-8084 之间轮询，这是按 4 vCPU 调的。链路数应等于 vCPU 数，改规格要同步增减这两处。
- **高峰前提前扩容**：自动伸缩从触发到新任务接流量要几分钟。已知的高峰（活动、开服）建议提前把 `MIN_TASKS` 调高。

## 告警和监控

细节在 [docs/monitoring.md](docs/monitoring.md)。两套可以只用一种，也可以都用：

| 方式 | 命令 | 得到什么 |
|---|---|---|
| CloudWatch 告警 | `./deploy.sh alarms` | 16 条告警，按紧急程度发到两个 SNS 主题（`<NAME>-alarm-urgent`、`<NAME>-alarm-notice`）。不依赖任何外部系统，适合作为底线 |
| 接入已有的 Prometheus / Grafana | `PROM_SOURCE=<CIDR 或安全组> ./deploy.sh monitoring` | 放行抓取端口，生成抓取配置、告警规则、Alertmanager 路由、Grafana 大盘。能看到延迟、每个任务的负载、Vector 卡住 |

两套的通知都发到同两个 SNS 主题，通知渠道接一次就够。建议两套都用：Prometheus 这边响得更快、看得更细，CloudWatch 那边不依赖 Prometheus 自己还活着。

2026-12-24 实测，同一次“网关连不上 MSK”：Prometheus 的告警 2 分 43 秒响，CloudWatch 的紧急告警 3 分 39 秒响。

## 踩过的坑（已经在配置里处理）

- **单条链路时延迟突然变差**：`vector.yaml` 只有 1 条“入口 + 拆分”链路时，4 vCPU 的任务在 1.2 万条/秒以上 P50 从 44 毫秒跳到 250 毫秒以上，而 CPU 只用到约 57%。拆成 4 条并行链路后同一规格到 2.2 万条/秒仍正常。
- **topic 名不能整个用变量**：Vector 0.64 要求 topic 模板以固定文字开头，所以写成“前缀 + events/bad”。
- **环境变量替换要显式打开**：Vector 0.64 起需要 `VECTOR_DANGEROUSLY_ALLOW_ENV_VAR_INTERPOLATION=true`，模板里已经设了。
- **健康检查只看 nginx 时，发布一个 Vector 起不来的版本会有 503**：新任务里 nginx 先起来并通过健康检查，接到几秒流量，而同一个任务里的 Vector 已经退出。实测 ECS 回滚前的 7 分钟里约 1% 的请求回 503。现在 nginx 的 `/health` 转去问 Vector（`vector.yaml` 里的 `api`），同样的操作 503 是 0。
- **Fargate ARM64 不能指定 CPU 代数**：同一个任务定义，有的任务拿到 Graviton3，有的拿到 Graviton4。

## 已知的限制

- **MSK 整体不可用时全部回 503**，数据留在客户端等重发。网关侧没有兜底存储，这是这个模式的设计。
- **长连接客户端会让任务之间负载不均**：NLB 按连接分流量。少量客户端各自保持长连接、连接又被大量复用时（比如服务端转发），新起的任务拿不到流量，重连风暴后流量可能压在某一个任务上。手机直连（每次上报一条短连接）没有这个问题。
- **健康检查能发现 Vector 没起来，发现不了 Vector 卡住**：NLB 检查的是 nginx 的 `/health`，nginx 再去问 Vector 的健康接口，所以 Vector 没起来或正在退出的任务不会接到流量。Vector 进程还在、只是处理变慢或卡住的情况没有测过，按接口的定义它仍会回 200，健康检查发现不了；接了 Prometheus 时 `GatewayTaskNotResponding` 会告警，但不会自动替换任务。健康检查有意不看 MSK：MSK 出问题时任务仍算健康，否则所有任务会被反复替换。
- **自动伸缩的参数是默认值，没有压测过**。
- **滚动发布只在一种流量下验证过**：2026-12-25 在每秒 3 万条事件（每秒 3,000 个请求，每条连接发 200 个请求后重连，3 个任务）下滚动发布一次，全程 99 万个请求全部回 200。更高的流量、不重连的长连接没有测。
- **数组里不是对象的元素会被写成空事件**：请求体是合法的 JSON 数组，但某个元素不是对象（比如一个字符串）时，这个元素会变成只有 `received_at` 的一条事件进 `<前缀>events`，原内容丢失。整个请求体不是数组时才进 `<前缀>bad`。
- **没有验证过的组合**：对公网的 NLB 在这个部署包里没有部署过。带证书的 TLS 443 和 `zstd` 压缩在 2026-12-24 的验证里走通了（内网 NLB）。

## 部署验证记录

2026-12-23 用这个部署包在东京完整走过一遍（3 × express.m8g.large，内网 NLB，TCP 80），随后全部删除：

| 步骤 | 耗时 | 结果 |
|---|---|---|
| `./deploy.sh msk` | 36 分钟 | 集群、SCRAM 账号、两个 topic 都建好，分区数和保留期正确 |
| `./deploy.sh images` | 11 秒 | 在 x86 机器上构建出 ARM64 镜像 |
| `./deploy.sh gateway`（首次） | 约 5 分钟 | 任务数到位，NLB 目标全部健康 |
| `./deploy.sh smoke` | — | 4 个请求都是 200，topic 上能看到写入流量 |
| 改配置后滚动发布 | 约 4 分钟 | 期间 838 个请求全部 200 |
| 不改任何东西再执行 `gateway` | 13 秒 | 无变更 |
| 只改任务数范围 | 约 1 分钟 | 不触发滚动发布 |
| `./deploy.sh destroy` | 约 11 分钟 | 逐项核对无残留（KMS 密钥待删除除外） |

2026-12-24 第二次部署（3 × express.m8g.large，内网 NLB，**TLS 443，zstd**），用来验证告警，随后全部删除：

| 步骤 | 结果 |
|---|---|
| `msk` → `images` → `gateway` → `smoke` | 36 分钟 + 约 6 分钟；TLS 443 上 4 个请求都是 200 |
| `./deploy.sh alarms` | 约 1 分钟，16 条告警建好，有数据后全部是正常状态；整个验证期间两个主题共发出 26 条通知，都收到了 |
| 封锁网关到 MSK 的网络 7 分钟 | 请求全部回 503；1 分 51 秒提醒、3 分 15 秒紧急、4 分 59 秒“无数据”告警；解除后请求立刻恢复 200 |
| 每 20 秒停一个任务，持续 5 分钟 | 4 分 25 秒紧急告警；停止后 2 分半恢复 |
| 每秒 20 个非 JSON 请求 | bad topic 告警响；停发后约 9 分钟恢复（滑动平均降下来要时间） |
| 重启 1 台 broker | 重启用了 13 分钟；这台 broker 下线约 6 分钟，下线那一刻有约 1 秒的请求回 503（每秒 60 个请求里共 78 个），之后全部 200；`msk-broker-without-leaders` 在 5 分 15 秒后响，broker 回来后 3 分钟恢复；紧急告警没有响 |
| 发布一个镜像不存在的版本 | 新任务拉不到镜像，旧任务继续服务，请求全部 200；提醒主题收到 3 条“任务起不来”和 1 条“部署失败”；ECS 在 12 分钟后自动回滚 |
| `./deploy.sh alarm-test` | 两个主题各收到一条告警通知，紧急那条 1 分 20 秒后收到恢复通知 |

2026-12-24 第三次部署（3 × express.m8g.large，内网 NLB，TCP 80，zstd），用来验证 Prometheus / Grafana 接入，随后全部删除。在同一个 VPC 的一台机器上起了 Prometheus 3.17、Alertmanager 0.35、Grafana 13.4，Prometheus 和 Alertmanager 都用一个只带生成的两份策略的 IAM 角色：

| 步骤 | 结果 |
|---|---|
| `./deploy.sh monitoring` | 约 30 秒。Prometheus 通过 ECS 发现找到 3 个任务并抓到指标；大盘导入后有数据 |
| 封锁网关到 MSK 的网络 5 分半 | `GatewayRequestsFailing` 2 分 43 秒响，6 秒后 SNS 紧急主题收到；解除后 1 分 8 秒告警解除 |
| 封掉指标端口 4 分钟（任务照常服务） | `GatewayNoTaskScraped` 1 分 27 秒、`GatewayTaskNotResponding` 2 分 27 秒 |
| 客户端停发 4 分半 | `GatewayNoTraffic` 3 分 2 秒 |
| 每 20 秒停一个任务，持续 5 分钟 | `GatewayTasksBelowMin` 3 分 53 秒 |
| 在已有集群上打开 MSK Open Monitoring | 4 分半，期间请求全部 200；Prometheus 找到 3 台 broker 并抓到指标 |
| 每秒 5 个非 JSON 请求 | `MskBadTopicReceiving` 4 分钟响 |
| 重启 1 台 broker | 13 分半；下线那一刻 19 个请求回 503，之后全部 200；紧急告警没有响 |
| `./deploy.sh monitoring off` | 安全组上的放行收回，本地生成的文件删除 |
| 建集群时就打开 Open Monitoring | **失败**：SCRAM 账号关联 22 分钟没完成，栈回滚。部署脚本已改成建好之后才打开 |

这一轮里 Prometheus 和 Alertmanager 一共往两个 SNS 主题发了 18 条通知，都收到了。

2026-12-24 第四次部署用的是 Terraform 版（`terraform/`），同样走了一遍部署、滚动发布、发布失败回滚、接入 Prometheus、删除。记录在 [terraform/README.md](terraform/README.md)。

2026-12-25 第五次部署（Terraform 版，3 × express.m8g.large，内网 NLB，TCP 80，zstd，3 个任务），用来验证“健康检查也看 Vector”这个改动，随后全部删除。压力是从同一个 VPC 的一台机器发的 GA4 结构事件（每条约 5 KB，gzip，每个请求 1-19 条）：

| 步骤 | 结果 |
|---|---|
| 改之前，每秒 3 万条事件，5 分钟 | 900,126 个请求全部 200；P50 53.2 / P99 67.3 毫秒；任务平均 CPU 49.0% |
| 换成新配置滚动发布 | 2 分 58 秒，期间请求全部 200；NLB 上的 `/health` 回的是 Vector 的 `{"ok":true}` |
| 改之后，同样的压力 | 900,183 个请求全部 200；P50 53.0 / P99 66.3 毫秒；任务平均 CPU 47.7%。和改之前没有差别 |
| 发布一个写坏的 Vector 配置（每秒 20 个请求） | 5 分 30 秒后 ECS 自动回滚；期间约 6,600 个请求全部 200。改之前同样的操作有 94 个 503 |
| 每秒 3 万条事件下再滚动发布一次 | 2 分 48 秒；压测的 5 分半里 990,003 个请求全部 200，最慢的一秒 P99 是 96 毫秒 |
| `terraform destroy` | 6 分 58 秒，64 个资源全部删除，逐项核对无残留；Container Insights 的日志组这次没有被重建 |

本机用 docker 单独确认过的行为：Vector 没起来时 `/health` 回 502，起来后约 1 秒回 200，收到停止信号后先回 503；Kafka 连不上时 `/health` 仍回 200（`/track` 回 503）；健康检查的请求不计入 Vector 的请求数指标；`/health` 的失败不进 nginx 的访问日志，不会被算进 5xx 告警。

## 删除

```bash
./deploy.sh destroy     # 要输入 NAME 确认；topic 里的数据一并删除
```

删除全部 CloudFormation 栈（监控接入、告警、网关、MSK）、ECR 里的镜像和 Container Insights 自动建的日志组，约 10 分钟。删完还会留下两样东西，都不收费：

- KMS 密钥按 AWS 的规则进入 30 天待删除期。
- ECS 任务定义的历史版本以 INACTIVE 状态留在账号里。想清掉：`aws ecs delete-task-definitions --task-definitions <NAME>-gateway:1 <NAME>-gateway:2 ...`

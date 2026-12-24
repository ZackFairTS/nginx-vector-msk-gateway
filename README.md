# 埋点网关部署包（nginx + Vector → MSK Express）

把手机 App 上报的埋点事件收下来，写进 MSK。一条命令建 MSK，一条命令建网关。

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
| `gateway/` | 两个镜像的内容：`nginx.conf`、`vector.yaml` 和各自的 Dockerfile |
| `tools/smoke.sh` | 部署后发几个测试请求 |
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
```

`smoke` 正常时四行都是 200。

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
| `COMPRESSION` | `lz4` | 网关写 Kafka 用的压缩。压测里 `zstd` 的 CPU 和延迟与 `lz4` 相同、写入 MSK 的字节数只有 36%，生产建议改成 `zstd`；默认值保留 `lz4` 是因为这个部署包只用 `lz4` 走过完整部署 |
| `MIN_TASKS` / `MAX_TASKS` | 3 / 12 | 网关任务数的下限和上限 |
| `CPU_TARGET_PERCENT` | 55 | 自动伸缩盯的平均 CPU 使用率 |
| `CERTIFICATE_ARN` | 空 | 填了是 TLS 443；留空是 TCP 80，只适合内网测试 |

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

## 监控

| 看什么 | 在哪看 |
|---|---|
| 任务 CPU / 内存 | CloudWatch → Container Insights（集群名 = `NAME`） |
| nginx、Vector 日志 | CloudWatch Logs `/ecs/<NAME>` |
| NLB 流量、健康目标数 | CloudWatch `AWS/NetworkELB` |
| broker 流量、CPU、限流 | CloudWatch `AWS/Kafka`（集群名 = `NAME`） |
| Vector 内部指标 | 每个任务的 `:9598/metrics`（Prometheus 格式）。安全组默认没放行这个端口，要抓取时自己加规则 |

MSK 按 topic 的流量看 `BytesInPerSec`（带 `Topic` 维度）；按 topic 的消息条数指标在默认监控级别下没有。

Vector 每次启动会打一条 `WARN ... Could not generate topic for healthcheck ... Missing fields on event: ["dest"]`，这是 topic 名用了模板造成的，可以忽略。它也意味着 Vector 启动时不会检查 topic 是否存在，topic 名配错要到写入失败（客户端收到 503）才会发现。

建议的告警：NLB 健康目标数低于 `MIN_TASKS`；任务平均 CPU 持续高于 80%；客户端侧的 503 比例。

## 踩过的坑（已经在配置里处理）

- **单条链路时延迟突然变差**：`vector.yaml` 只有 1 条“入口 + 拆分”链路时，4 vCPU 的任务在 1.2 万条/秒以上 P50 从 44 毫秒跳到 250 毫秒以上，而 CPU 只用到约 57%。拆成 4 条并行链路后同一规格到 2.2 万条/秒仍正常。
- **topic 名不能整个用变量**：Vector 0.64 要求 topic 模板以固定文字开头，所以写成“前缀 + events/bad”。
- **环境变量替换要显式打开**：Vector 0.64 起需要 `VECTOR_DANGEROUSLY_ALLOW_ENV_VAR_INTERPOLATION=true`，模板里已经设了。
- **Fargate ARM64 不能指定 CPU 代数**：同一个任务定义，有的任务拿到 Graviton3，有的拿到 Graviton4。

## 已知的限制

- **MSK 整体不可用时全部回 503**，数据留在客户端等重发。网关侧没有兜底存储，这是这个模式的设计。
- **长连接客户端会让任务之间负载不均**：NLB 按连接分流量。少量客户端各自保持长连接、连接又被大量复用时（比如服务端转发），新起的任务拿不到流量，重连风暴后流量可能压在某一个任务上。手机直连（每次上报一条短连接）没有这个问题。
- **健康检查只看 nginx**：Vector 进程退出时任务会被替换；Vector 卡住但没退出的情况，健康检查发现不了。
- **自动伸缩的参数是默认值，没有压测过**。
- **滚动发布只在很小的流量下验证过**：每秒约 3 个短连接请求，发布全程 838 个请求全部回 200。带真实流量时的错误率没有测。
- **数组里不是对象的元素会被写成空事件**：请求体是合法的 JSON 数组，但某个元素不是对象（比如一个字符串）时，这个元素会变成只有 `received_at` 的一条事件进 `<前缀>events`，原内容丢失。整个请求体不是数组时才进 `<前缀>bad`。
- **没有验证过的组合**：带证书的 TLS 443、对公网的 NLB、`zstd` 压缩在这个部署包里没有部署过（压缩和 TLS 在压测环境里分别跑过）。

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

## 删除

```bash
./deploy.sh destroy     # 要输入 NAME 确认；topic 里的数据一并删除
```

删除两个 CloudFormation 栈、ECR 里的镜像和 Container Insights 自动建的日志组，约 10 分钟。删完还会留下两样东西，都不收费：

- KMS 密钥按 AWS 的规则进入 30 天待删除期。
- ECS 任务定义的历史版本以 INACTIVE 状态留在账号里。想清掉：`aws ecs delete-task-definitions --task-definitions <NAME>-gateway:1 <NAME>-gateway:2 ...`

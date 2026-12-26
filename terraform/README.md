# 用 Terraform 部署

这个目录建的东西和 `deploy.sh` + CloudFormation 完全一样：MSK Express 集群和两个 topic、两个镜像、NLB + ECS Fargate 网关、16 条 CloudWatch 告警、给 Prometheus 的接入文件。网关的配置（`../gateway/`）和监控模板（`../monitoring/`）两种方式共用同一份。

两种方式二选一。**不要对同一个名字（`name` / `NAME`）混着用**：资源名相同，会互相冲突。

## 和 CloudFormation 版的差别

| | `deploy.sh` + CloudFormation | Terraform |
|---|---|---|
| 步骤 | `msk` → `images` → `gateway` → `alarms` → `monitoring`，一步一条命令 | 一次 `terraform apply` 全部建好 |
| 参数 | `config.env` | `terraform.tfvars`，变量名是同一个词的小写（`MIN_TASKS` → `min_tasks`） |
| 镜像 | `./deploy.sh images` | `apply` 时在本机用 docker 构建并推送；`gateway/` 下的文件一改，下次 `apply` 自动重新构建并滚动发布 |
| 告警 | `./deploy.sh alarms` | 默认一起建；不要就设 `enable_alarms = false` |
| 接入 Prometheus | `PROM_SOURCE=... ./deploy.sh monitoring`，收回用 `monitoring off` | 填 `prom_source` 再 `apply`；收回就清空再 `apply` |
| SCRAM 密码 | Secrets Manager 生成，不经过部署机器 | 一样，并且不进状态文件 |
| 任务数 | 模板里不写，首次部署后由自动伸缩拉到下限 | 首次按 `min_tasks` 起，之后交给自动伸缩，`apply` 不会改它 |
| 记录在哪 | CloudFormation 栈 | 状态文件，默认在本目录（`terraform.tfstate`） |
| 删除 | `./deploy.sh destroy` | `terraform destroy` |

## 准备

- Terraform 1.11 或更高（验证时用的是 1.17.3），AWS provider 6.75。
- AWS CLI v2 和 Docker（带 buildx）：构建镜像时用。跑 Terraform 的机器上没有 Docker 时，自己把两个镜像构建好，地址填进 `nginx_image` 和 `vector_image`。
- VPC 和子网的要求与主 README 的“准备”一节相同。

## 部署

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars    # 填 VPC、子网、证书等
terraform init
terraform apply                                 # 约 40 分钟，大部分时间在等 MSK 集群
../tools/smoke.sh "$(terraform output -raw endpoint)"    # 内网 NLB 要在 VPC 里执行
```

`smoke` 正常时四行都是 200。`terraform output` 会列出入口地址、MSK 的连接地址、两个通知主题的 ARN。

告警是和集群一起建的，所以第一次部署会多收到几条通知，都属于正常：

- 流量接进来之前，“事件 topic 没有数据”这条紧急告警一直是告警状态。还没接流量的环境先设 `alarm_no_data = false`。
- 冒烟测试里有一个故意发的坏请求，约 4 分钟后“bad topic 有数据”的提醒会响一次，1 分钟后自己恢复。
- 任务刚起来的那几分钟，“健康任务少于下限”的提醒会响一次。

验证通知能收到（手动把两条告警置为告警状态，CloudWatch 约 1 分钟后自己改回来）：

```bash
NAME=$(terraform output -raw ecs_cluster)
for alarm in urgent-gateway-5xx-sustained notice-gateway-5xx-burst; do
  aws cloudwatch set-alarm-state --alarm-name "$NAME-$alarm" --state-value ALARM --state-reason "手动演练"
done
```

## 日常操作

| 要做什么 | 怎么做 |
|---|---|
| 改 nginx 或 Vector 的配置 | 改 `../gateway/` 下的文件，`terraform apply`。它会重新构建镜像、注册新的任务定义并滚动发布，等发布完成才返回 |
| 改任务数范围、压缩、证书、告警阈值 | 改 `terraform.tfvars`，`terraform apply` |
| 让 broker 也暴露 Prometheus 指标 | **集群建好之后**把 `msk_open_monitoring` 改成 `true` 再 `apply`（约 5 分钟，不影响写入）。建集群时就打开，在 CloudFormation 版里失败过一次，Terraform 版没有试 |
| 接入已有的 Prometheus / Grafana | 填 `prom_source`（Prometheus 的 IP 或安全组），`apply`。文件生成在 `../.work/<name>/monitoring/`，之后的步骤见 [../docs/monitoring.md](../docs/monitoring.md) |
| 换 SCRAM 密码 | `scram_password_version` 加 1，`apply`。没有验证过，换完要让网关任务重启才会用上新密码 |
| 删除 | `terraform destroy` |

## 发布失败时会怎样

新版本的任务起不来时（配置写错、镜像拉不到），ECS 会自动回滚到上一个版本，旧任务一直在服务。`terraform apply` 这时会报错退出。把配置改对再 `apply` 一次即可。

2026-12-24 实测（故意把 `vector.yaml` 写坏再 `apply`）：

- 7 分 12 秒后 `apply` 报错：`Service deployment rolled back because the circuit breaker threshold was exceeded`。
- 服务回到上一个任务定义，3 个旧任务一直在；提醒主题收到一条“部署失败”通知。
- 把配置改回去再 `apply`，2 分 17 秒恢复，之后 `plan` 显示无变更。
- **这 7 分钟里约 1% 的请求回了 503**（每秒 20 个请求，共 94 个 503 和 2 个连接断开）。**这个问题已经改掉**，见本节末尾。从 ECS 的事件看，新任务里 nginx 先起来并通过了健康检查，被 NLB 接进来收了几秒流量，而同一个任务里的 Vector 已经退出了。这是“健康检查只看 nginx”这条已知限制的后果，和用哪种方式部署无关；手机端重发即可，数据不丢。镜像拉不到的那种失败不会这样（任务根本起不来）。

2026-12-25 把 nginx 的 `/health` 改成去问 Vector 之后重测：同样把 `vector.yaml` 写坏再 `apply`，5 分 30 秒后 `apply` 报错、ECS 回滚，期间约 6,600 个请求全部 200，没有 503。

## 要知道的几件事

- **状态文件要保管好**。里面没有 SCRAM 密码，但有全部资源的 ID。默认放在本目录，多人协作时换成远端存储，`versions.tf` 里有一段注释掉的 S3 写法。
- **改用自己提供的镜像会删掉 ECR 仓库**。一开始让 Terraform 构建镜像、之后又填了 `nginx_image` / `vector_image`，下次 `apply` 会把它建的两个 ECR 仓库连同镜像删掉。
- **`terraform destroy` 之后留下两样东西**，都不收费，和 CloudFormation 版一样：KMS 密钥进入 30 天待删除期；ECS 任务定义的历史版本以 INACTIVE 状态留在账号里。如果还看到 `/aws/ecs/containerinsights/<name>/performance` 这个日志组，手动删掉即可：`aws logs delete-log-group --log-group-name /aws/ecs/containerinsights/<name>/performance`。
- **环境变量 `AWS_REGION`**：Terraform 用的是 `terraform.tfvars` 里的 `region`，不受它影响；但你自己执行 `aws` 命令（比如上面的告警演练）时要注意它指向的是不是同一个区域。

## 文件

| 文件 | 内容 | 对应 CloudFormation 版的 |
|---|---|---|
| `variables.tf` | 所有参数和默认值 | `config.env.example` |
| `msk.tf` | MSK 集群、SCRAM 账号、两个 topic | `cfn/msk.yaml` |
| `images.tf` | ECR 仓库、镜像构建 | `./deploy.sh images` |
| `gateway.tf` | NLB、ECS 集群和服务、安全组、日志组、自动伸缩 | `cfn/gateway.yaml` |
| `alarms.tf` | 16 条告警、两个通知主题、ECS 事件通知 | `cfn/alarms.yaml` |
| `monitoring.tf` | 给 Prometheus 放行端口、生成接入文件 | `cfn/monitoring.yaml` 和 `./deploy.sh monitoring` |
| `outputs.tf` | 入口地址、连接地址、主题 ARN | 各个栈的输出 |

## 验证记录

2026-12-24 用这个目录在东京完整走过一遍（Terraform 1.17.3，AWS provider 6.75.0，3 × express.m8g.large，内网 NLB，TCP 80，zstd），随后全部删除。全程有每秒 20 个请求的流量。

| 步骤 | 耗时 | 结果 |
|---|---|---|
| `terraform apply`（首次） | 38 分 42 秒 | 56 个资源一次建好，其中 MSK 集群 35 分半；任务 3 个，NLB 目标全部健康 |
| `smoke.sh` | — | 4 个请求都是 200 |
| 不改任何东西再 `plan` | — | 无变更 |
| 和 CloudFormation 版比对 | — | 线上的 15 条告警与 `cfn/alarms.yaml` 逐字段比对，0 处不同；NLB、目标组、ECS 服务、任务定义、自动伸缩、安全组规则、topic 的分区数和保留期逐项看过，一致 |
| SCRAM 密码 | — | 在状态文件、计划文件、`apply` 的输出里都搜不到 |
| 手动把两条告警置为告警状态 | — | 两个通知主题各收到一条，紧急那条 28 秒后收到恢复通知 |
| 填 `prom_source` 后 `apply` | 9 秒 | 网关任务的 9598 能抓到指标；生成的文件与 `deploy.sh monitoring` 生成的逐字节相同 |
| `msk_open_monitoring = true` 后 `apply` | 4 分 47 秒 | 集群原地更新，期间请求全部 200；3 台 broker 的 11001、11002 都能抓到指标；多生成的规则文件通过 `promtool check rules` |
| 改 `gateway/nginx.conf` 后 `apply` | 2 分 17 秒 | 重新构建镜像并滚动发布，期间请求全部 200；旧的任务定义在服务切过去之后才注销 |
| 故意把 `vector.yaml` 写坏后 `apply` | 7 分 12 秒 | `apply` 报错，ECS 自动回滚，旧任务一直在；期间约 1% 的请求回 503（见上一节） |
| 把配置改回去再 `apply` | 2 分 17 秒 | 恢复，之后 `plan` 无变更 |
| 只改 `max_tasks` | 9 秒 | 不触发滚动发布 |
| 手动把任务数改成 4 再 `plan` | — | 无变更（`apply` 不会把任务数打回去） |
| 清空 `prom_source` 后 `apply` | 9 秒 | 安全组上的放行收回，生成的文件删除 |
| `terraform destroy` | 8 分 12 秒 | 56 个资源全部删除。按名字和标签逐项核对，除了下面说的两样，只多出一个日志组：Container Insights 的日志组刚删掉几秒又被 AWS 自动建了回来。已经改成集群删掉后等 2 分钟再删它（所以现在是 57 个资源，删除多 2 分钟）。这个改法先在一个只有 ECS 集群和 1 个任务的小环境里对照过：不等待时日志组在集群删除后 53 秒被重建，等 2 分钟的那次没有再出现。2026-12-25 在完整环境里又删了一次（64 个资源，6 分 58 秒），日志组没有被重建 |

没有真实部署、只看过 `plan` 的分支：带证书（监听变成 TLS 443、多出证书到期告警，共 16 条）、`enable_alarms = false`、`prom_source` 填安全组、自己提供镜像地址、填 `alarm_email`。换 SCRAM 密码没有验证过。

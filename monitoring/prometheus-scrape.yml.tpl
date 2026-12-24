# 埋点网关 __NAME__ 的抓取配置：粘进已有 Prometheus 的 prometheus.yml 的 scrape_configs 下。
# Prometheus 通过 ECS API 找到网关任务（只读权限见 prometheus-discovery-policy.json），
# 再直接抓任务 IP 上 Vector 的 :9598/metrics（Fargate 任务的 IP 就是 VPC IP，需要网络可达 + 安全组放行）。
# 需要 Prometheus 3.8 及以上（aws_sd_configs 的 ecs 角色）。更老的版本用 tools/prom-file-sd.sh + file_sd_configs。
scrape_configs:
  - job_name: gateway-__NAME__
    scrape_interval: 15s
    metrics_path: /metrics
    # Vector 给每条指标带了自己的时间戳。不忽略的话，任务消失后它的指标还会在查询里多留 5 分钟
    honor_timestamps: false
    aws_sd_configs:
      - role: ecs
        region: __REGION__
        clusters: [__ECS_CLUSTER_ARN__]
        port: 9598
        refresh_interval: 30s
        # Prometheus 不是用自己的身份、而是切换到另一个角色去查 ECS 时，取消下一行的注释
        # role_arn: arn:aws:iam::<账号>:role/<角色名>
    relabel_configs:
      - source_labels: [__meta_ecs_service]
        regex: gateway
        action: keep
      - source_labels: [__meta_ecs_last_status]
        regex: RUNNING
        action: keep
      - target_label: cluster
        replacement: __NAME__
      # instance = 任务 ID（任务 ARN 的最后一段），和 ECS 控制台里看到的一致
      - source_labels: [__meta_ecs_task_arn]
        regex: .*/([^/]+)
        target_label: instance
      - source_labels: [__meta_ecs_availability_zone]
        target_label: az

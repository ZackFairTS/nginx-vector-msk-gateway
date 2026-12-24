  # MSK broker 的指标（集群开了 Open Monitoring 才有）：11001 是 Kafka 的 JMX 指标，11002 是机器指标。
  # 需要 Prometheus 3.10 及以上（aws_sd_configs 的 msk 角色）。
  - job_name: msk-__NAME__
    scrape_interval: 30s
    aws_sd_configs:
      - role: msk
        region: __REGION__
        clusters: [__MSK_CLUSTER_ARN__]
        port: 11001
        refresh_interval: 5m
        # role_arn: arn:aws:iam::<账号>:role/<角色名>
      - role: msk
        region: __REGION__
        clusters: [__MSK_CLUSTER_ARN__]
        port: 11002
        refresh_interval: 5m
        # role_arn: arn:aws:iam::<账号>:role/<角色名>
    relabel_configs:
      - source_labels: [__meta_msk_node_type]
        regex: BROKER
        action: keep
      - target_label: cluster
        replacement: __NAME__
      - source_labels: [__meta_msk_broker_id]
        target_label: instance
        replacement: broker-$1
      - source_labels: [__address__]
        regex: .*:11001
        target_label: exporter
        replacement: kafka
      - source_labels: [__address__]
        regex: .*:11002
        target_label: exporter
        replacement: node
    metric_relabel_configs:
      # 每台 broker 的 JMX 端口一次吐出 1 万多条指标（约 1.7 MB）。只留告警和大盘用到的这几种，其余丢掉
      - source_labels: [__name__, request, name]
        regex: kafka_server_BrokerTopicMetrics_Count;;.*|kafka_network_RequestMetrics_(99thPercentile|Mean);Produce;TotalTimeMs|kafka_server_KafkaServer_Value;;BrokerState|node_cpu_seconds_total;;
        action: keep

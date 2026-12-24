# Alertmanager 示例：把 service=event-gateway 的告警按级别发到两个 SNS 主题，SNS 再分发到邮件、电话、聊天机器人。
# 合并进已有 alertmanager.yml 的 route.routes 和 receivers。
# critical → 紧急主题（要马上处理）；其余 → 提醒主题（工作时间看）。和 ./deploy.sh alarms 建的 CloudWatch 告警用的是同两个主题。
# Alertmanager 用 AWS 默认凭证链签名（EC2 实例角色 / 环境变量），所需权限见 alertmanager-sns-policy.json。
# 换成邮件、Slack、企业微信、Webhook 时只改 receivers。
route:
  receiver: default                    # 你已有的默认接收方
  routes:
    - matchers: [ 'service="event-gateway"' ]
      receiver: event-gateway-notice
      group_by: [cluster, alertname]
      group_wait: 10s
      group_interval: 1m
      repeat_interval: 1h
      routes:
        - matchers: [ 'severity="critical"' ]
          receiver: event-gateway-urgent
receivers:
  - name: default
  - name: event-gateway-urgent
    sns_configs:
      - topic_arn: __URGENT_TOPIC_ARN__
        sigv4: { region: __REGION__ }
        send_resolved: true
        subject: '[{{ .Status | toUpper }}] {{ .CommonLabels.alertname }} ({{ .CommonLabels.cluster }})'
        message: &message |
          {{ range .Alerts }}{{ .Labels.severity | toUpper }} {{ .Labels.alertname }}
          {{ .Annotations.summary }}
          处理：{{ .Annotations.action }}
          开始：{{ .StartsAt }}
          {{ end }}
  - name: event-gateway-notice
    sns_configs:
      - topic_arn: __NOTICE_TOPIC_ARN__
        sigv4: { region: __REGION__ }
        send_resolved: false
        subject: '[{{ .Status | toUpper }}] {{ .CommonLabels.alertname }} ({{ .CommonLabels.cluster }})'
        message: *message

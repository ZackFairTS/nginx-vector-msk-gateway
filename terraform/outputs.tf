output "endpoint" {
  description = "上报入口。冒烟测试：../tools/smoke.sh \"$(terraform output -raw endpoint)\""
  value       = "${local.has_certificate ? "https" : "http"}://${aws_lb.gateway.dns_name}/track"
}

output "nlb_dns_name" {
  value = aws_lb.gateway.dns_name
}

output "ecs_cluster" {
  value = aws_ecs_cluster.this.name
}

output "log_group" {
  value = aws_cloudwatch_log_group.gateway.name
}

output "image_tag" {
  description = "gateway/ 目录内容的哈希，也是镜像标签"
  value       = local.image_tag
}

output "msk_cluster_arn" {
  value = aws_msk_cluster.this.arn
}

output "bootstrap_brokers_sasl_scram" {
  description = "网关用的地址（SCRAM，9096）"
  value       = aws_msk_cluster.this.bootstrap_brokers_sasl_scram
}

output "bootstrap_brokers_sasl_iam" {
  description = "下游消费方用的地址（IAM，9098）"
  value       = aws_msk_cluster.this.bootstrap_brokers_sasl_iam
}

output "broker_security_group_id" {
  description = "下游消费方要访问 broker 时，在这个安全组上加入站规则"
  value       = aws_security_group.broker.id
}

output "gateway_security_group_id" {
  value = aws_security_group.gateway.id
}

output "scram_secret_arn" {
  value = aws_secretsmanager_secret.scram.arn
}

output "urgent_topic_arn" {
  description = "紧急通知的 SNS 主题：接到电话 / 值班工具"
  value       = local.alarms ? aws_sns_topic.alarm["urgent"].arn : null
}

output "notice_topic_arn" {
  description = "一般通知的 SNS 主题：接到工作群 / 邮件"
  value       = local.alarms ? aws_sns_topic.alarm["notice"].arn : null
}

output "monitoring_files" {
  description = "给 Prometheus / Alertmanager / Grafana 用的文件生成在哪（prom_source 留空时没有）"
  value       = local.monitoring ? abspath(local.monitoring_out) : null
}

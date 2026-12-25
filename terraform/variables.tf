# 变量和 config.env 一一对应，只是名字换成小写。默认值也一样。

variable "name" {
  type        = string
  description = "资源名前缀：MSK 集群、ECS 集群、NLB、告警都用它"
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,23}$", var.name))
    error_message = "name 只能用小写字母、数字、连字符，字母开头，不超过 24 个字符。"
  }
}

variable "region" {
  type    = string
  default = "ap-northeast-1"
}

# ---- 网络（都要在同一个 VPC 里）

variable "vpc_id" {
  type = string
}

variable "broker_subnet_ids" {
  type        = list(string)
  description = "3 个不同可用区的私有子网"
  validation {
    condition     = length(var.broker_subnet_ids) == 3
    error_message = "broker_subnet_ids 要正好 3 个子网，分在 3 个可用区。"
  }
}

variable "gateway_subnet_ids" {
  type        = list(string)
  description = "网关任务用的私有子网（要能访问 ECR / CloudWatch Logs / Secrets Manager：NAT 或 VPC 终端节点）"
}

variable "nlb_subnet_ids" {
  type        = list(string)
  description = "NLB 用的子网：对内用私有子网，对公网用公有子网"
}

variable "nlb_scheme" {
  type    = string
  default = "internal"
  validation {
    condition     = contains(["internal", "internet-facing"], var.nlb_scheme)
    error_message = "nlb_scheme 只能是 internal 或 internet-facing。"
  }
}

variable "client_cidr" {
  type        = string
  default     = "10.0.0.0/8"
  description = "允许访问 NLB 的来源网段；对公网时填 0.0.0.0/0"
}

variable "certificate_arn" {
  type        = string
  default     = ""
  description = "ACM 证书 ARN。填了监听 TLS 443；留空监听 TCP 80（只适合内网测试）"
}

# ---- MSK

variable "broker_instance_type" {
  type    = string
  default = "express.m8g.xlarge"
}

variable "kafka_version" {
  type    = string
  default = "4.2.x.kraft"
}

variable "topic_prefix" {
  type        = string
  default     = "ga4-"
  description = "会建 <前缀>events（正常事件）和 <前缀>bad（解析不了的请求体）"
}

variable "partitions" {
  type    = number
  default = 24
}

variable "retention_hours" {
  type    = number
  default = 72
}

variable "scram_username" {
  type    = string
  default = "gateway"
}

variable "scram_password_version" {
  type        = number
  default     = 1
  description = "SCRAM 密码由 Secrets Manager 生成，不进状态文件。把这个数字加 1 再 apply 会换一个新密码；换完要让网关任务重启才会用上"
}

variable "msk_open_monitoring" {
  type        = bool
  default     = false
  description = "让 broker 暴露 Prometheus 指标（11001、11002 端口）。集群建好之后再改成 true"
}

# ---- 网关

variable "key_field" {
  type        = string
  default     = "user_pseudo_id"
  description = "用事件里的哪个字段做 Kafka 消息的 key"
}

variable "compression" {
  type    = string
  default = "zstd"
  validation {
    condition     = contains(["zstd", "lz4"], var.compression)
    error_message = "compression 只能是 zstd 或 lz4。"
  }
}

variable "task_cpu" {
  type        = number
  default     = 4096
  description = "自带的 Vector 配置按 4 vCPU 调好（4 条并行链路），改规格要同步改 gateway/ 下的配置"
}

variable "task_memory" {
  type    = number
  default = 8192
}

variable "min_tasks" {
  type    = number
  default = 3
}

variable "max_tasks" {
  type    = number
  default = 12
}

variable "cpu_target_percent" {
  type        = number
  default     = 55
  description = "自动伸缩的目标 CPU 使用率"
}

variable "log_retention_days" {
  type    = number
  default = 14
}

variable "nginx_image" {
  type        = string
  default     = ""
  description = "留空：apply 时在本机用 docker 构建 gateway/ 下的镜像并推到 ECR。跑 Terraform 的机器没有 docker 时，自己构建好再把两个镜像地址填进来"
}

variable "vector_image" {
  type    = string
  default = ""
  validation {
    condition     = (var.vector_image == "") == (var.nginx_image == "")
    error_message = "nginx_image 和 vector_image 要么都填，要么都留空。"
  }
}

# ---- 告警

variable "enable_alarms" {
  type    = bool
  default = true
}

variable "alarm_email" {
  type        = string
  default     = ""
  description = "可选。填了会订阅两个通知主题，对方要点邮件里的确认链接"
}

variable "alarm_5xx_per_minute" {
  type        = number
  default     = 100
  description = "一分钟里回了多少个 5xx 算有问题"
}

variable "alarm_broker_ingress_mbps" {
  type        = number
  default     = 25
  description = "单台 broker 写入流量到多少算接近配额（MB/秒）。默认是 express.m8g.xlarge 配额 31.2 的 80%"
}

variable "alarm_no_data" {
  type        = bool
  default     = true
  description = "事件 topic 连续 3 分钟没有数据写入时告警。还没接流量的环境可以先设成 false"
}

# ---- 接入已有的 Prometheus / Grafana（可选）

variable "prom_source" {
  type        = string
  default     = ""
  description = "Prometheus 服务器的 IP（CIDR，如 10.0.0.10/32）或安全组 ID（sg-...）。留空就不接入"
}

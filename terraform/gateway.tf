# NLB + ECS Fargate（ARM64）上的 nginx + Vector 服务 + 自动伸缩。对应 cfn/gateway.yaml。

locals {
  has_certificate = var.certificate_arn != ""
  listener_port   = local.has_certificate ? 443 : 80

  log_options = {
    "awslogs-group"  = aws_cloudwatch_log_group.gateway.name
    "awslogs-region" = var.region
    # non-blocking：CloudWatch Logs 变慢或限流时丢日志，而不是卡住容器
    "mode"            = "non-blocking"
    "max-buffer-size" = "25m"
  }
}

resource "aws_cloudwatch_log_group" "gateway" {
  name              = "/ecs/${var.name}"
  retention_in_days = var.log_retention_days
}

# Container Insights 会自己建这个日志组。这里先建好，destroy 时才会跟着删掉
resource "aws_cloudwatch_log_group" "container_insights" {
  name              = "/aws/ecs/containerinsights/${var.name}/performance"
  retention_in_days = 1
}

# destroy 时集群删掉后先等 2 分钟再删上面的日志组：
# 实测集群一删就接着删日志组的话，Container Insights 最后一批数据会把它重新建出来
resource "time_sleep" "container_insights_flush" {
  destroy_duration = "120s"
  depends_on       = [aws_cloudwatch_log_group.container_insights]
}

resource "aws_ecs_cluster" "this" {
  name = var.name

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  depends_on = [time_sleep.container_insights_flush]
}

resource "aws_iam_role" "execution" {
  name_prefix = "${var.name}-exec-"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "scram_secret" {
  name = "scram-secret"
  role = aws_iam_role.execution.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = aws_secretsmanager_secret.scram.arn },
      { Effect = "Allow", Action = "kms:Decrypt", Resource = aws_kms_key.secret.arn },
    ]
  })
}

# ---- 安全组

resource "aws_security_group" "nlb" {
  name_prefix = "${var.name}-nlb-"
  description = "${var.name} NLB"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-nlb" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "nlb_from_clients" {
  security_group_id = aws_security_group.nlb.id
  ip_protocol       = "tcp"
  from_port         = local.listener_port
  to_port           = local.listener_port
  cidr_ipv4         = var.client_cidr
}

resource "aws_vpc_security_group_egress_rule" "nlb_all" {
  security_group_id = aws_security_group.nlb.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_security_group" "gateway" {
  name_prefix = "${var.name}-gateway-"
  description = "${var.name} gateway tasks"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-gateway" }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "gateway_from_nlb" {
  security_group_id            = aws_security_group.gateway.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
  referenced_security_group_id = aws_security_group.nlb.id
}

resource "aws_vpc_security_group_egress_rule" "gateway_all" {
  security_group_id = aws_security_group.gateway.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "broker_from_gateway" {
  security_group_id            = aws_security_group.broker.id
  description                  = "gateway to MSK (SASL/SCRAM)"
  ip_protocol                  = "tcp"
  from_port                    = 9096
  to_port                      = 9096
  referenced_security_group_id = aws_security_group.gateway.id
}

# ---- NLB

resource "aws_lb" "gateway" {
  name                             = var.name
  load_balancer_type               = "network"
  internal                         = var.nlb_scheme == "internal"
  subnets                          = var.nlb_subnet_ids
  security_groups                  = [aws_security_group.nlb.id]
  enable_cross_zone_load_balancing = true
}

resource "aws_lb_target_group" "gateway" {
  name                   = var.name
  vpc_id                 = var.vpc_id
  protocol               = "TCP"
  port                   = 8080
  target_type            = "ip"
  deregistration_delay   = 30
  connection_termination = true

  health_check {
    protocol            = "HTTP"
    path                = "/health"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "gateway" {
  load_balancer_arn = aws_lb.gateway.arn
  port              = local.listener_port
  protocol          = local.has_certificate ? "TLS" : "TCP"
  certificate_arn   = local.has_certificate ? var.certificate_arn : null
  ssl_policy        = local.has_certificate ? "ELBSecurityPolicy-TLS13-1-2-2021-06" : null

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.gateway.arn
  }
}

# ---- ECS

resource "aws_ecs_task_definition" "gateway" {
  family                   = "${var.name}-gateway"
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = aws_iam_role.execution.arn

  runtime_platform {
    cpu_architecture        = "ARM64"
    operating_system_family = "LINUX"
  }

  container_definitions = jsonencode([
    {
      name         = "nginx"
      image        = local.images.nginx
      essential    = true
      stopTimeout  = 30
      portMappings = [{ containerPort = 8080, hostPort = 8080, protocol = "tcp" }]
      ulimits      = [{ name = "nofile", softLimit = 1048576, hardLimit = 1048576 }]
      logConfiguration = {
        logDriver = "awslogs"
        options   = merge(local.log_options, { "awslogs-stream-prefix" = "nginx" })
      }
    },
    {
      name        = "vector"
      image       = local.images.vector
      essential   = true
      stopTimeout = 30
      ulimits     = [{ name = "nofile", softLimit = 1048576, hardLimit = 1048576 }]
      environment = [
        { name = "GW_BROKERS", value = aws_msk_cluster.this.bootstrap_brokers_sasl_scram },
        { name = "GW_COMPRESSION", value = var.compression },
        { name = "GW_TOPIC_PREFIX", value = var.topic_prefix },
        { name = "GW_KEY_FIELD", value = var.key_field },
        # Vector 0.64 要有这个变量才允许在配置文件里用 ${ENV} 取值
        { name = "VECTOR_DANGEROUSLY_ALLOW_ENV_VAR_INTERPOLATION", value = "true" },
      ]
      secrets = [
        { name = "GW_USER", valueFrom = "${aws_secretsmanager_secret.scram.arn}:username::" },
        { name = "GW_PASS", valueFrom = "${aws_secretsmanager_secret.scram.arn}:password::" },
      ]
      logConfiguration = {
        logDriver = "awslogs"
        options   = merge(local.log_options, { "awslogs-stream-prefix" = "vector" })
      }
    },
  ])

  # 新版本先建出来、服务切过去并稳定之后，旧版本才注销。
  # 这样发布失败时 ECS 自动回滚要用的旧版本还在
  lifecycle {
    create_before_destroy = true
  }

  depends_on = [terraform_data.image]
}

resource "aws_ecs_service" "gateway" {
  name                              = "gateway"
  cluster                           = aws_ecs_cluster.this.id
  task_definition                   = aws_ecs_task_definition.gateway.arn
  launch_type                       = "FARGATE"
  platform_version                  = "LATEST"
  desired_count                     = var.min_tasks
  health_check_grace_period_seconds = 30

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = var.gateway_subnet_ids
    security_groups  = [aws_security_group.gateway.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.gateway.arn
    container_name   = "nginx"
    container_port   = 8080
  }

  # apply 等到滚动发布完成才返回；发布失败（ECS 自动回滚）时 apply 报错
  wait_for_steady_state = true

  # 任务数交给自动伸缩管：之后的 apply 不会把扩出来的任务打回去
  lifecycle {
    ignore_changes = [desired_count]
  }

  depends_on = [
    aws_lb_listener.gateway,
    aws_vpc_security_group_ingress_rule.broker_from_gateway,
    aws_vpc_security_group_egress_rule.gateway_all,
    aws_iam_role_policy.scram_secret,
    aws_iam_role_policy_attachment.execution,
    aws_msk_single_scram_secret_association.gateway,
    aws_msk_topic.events,
    aws_msk_topic.bad,
  ]
}

resource "aws_appautoscaling_target" "gateway" {
  service_namespace  = "ecs"
  scalable_dimension = "ecs:service:DesiredCount"
  resource_id        = "service/${aws_ecs_cluster.this.name}/${aws_ecs_service.gateway.name}"
  min_capacity       = var.min_tasks
  max_capacity       = var.max_tasks
}

resource "aws_appautoscaling_policy" "cpu" {
  name               = "${var.name}-cpu"
  policy_type        = "TargetTrackingScaling"
  service_namespace  = aws_appautoscaling_target.gateway.service_namespace
  scalable_dimension = aws_appautoscaling_target.gateway.scalable_dimension
  resource_id        = aws_appautoscaling_target.gateway.resource_id

  target_tracking_scaling_policy_configuration {
    target_value       = var.cpu_target_percent
    scale_out_cooldown = 60
    scale_in_cooldown  = 300

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }
  }
}

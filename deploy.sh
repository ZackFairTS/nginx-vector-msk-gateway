#!/usr/bin/env bash
# 埋点网关（nginx + Vector on Fargate → MSK Express）的部署脚本。
#
#   ./deploy.sh msk       建 MSK 集群、SCRAM 账号、topic            （约 30-40 分钟）
#   ./deploy.sh images    构建并推送 nginx / Vector 两个镜像（linux/arm64）
#   ./deploy.sh gateway   建或更新 NLB + ECS 服务                     （约 5-10 分钟；改了配置或镜像后重跑这一步就是滚动发布）
#   ./deploy.sh alarms    建或更新告警（CloudWatch 告警 + 两个 SNS 通知主题）  （约 1 分钟）
#   ./deploy.sh status    看入口地址、任务数、NLB 目标健康、告警状态
#   ./deploy.sh alarm-test  把一条 urgent 和一条 notice 告警手动置为告警状态，验证通知能收到
#   PROM_SOURCE=<CIDR|sg-id> ./deploy.sh monitoring   接入已有的 Prometheus / Alertmanager / Grafana：放行抓取端口，生成配置文件
#   ./deploy.sh monitoring off   收回放行，删掉生成的文件
#   ./deploy.sh smoke     发 4 个测试请求（内网 NLB 要在 VPC 里执行）
#   ./deploy.sh destroy   全部删除
#
# 第一次部署按 msk → images → gateway → alarms 的顺序执行。monitoring 可选。
set -euo pipefail
cd "$(dirname "$0")"

[ -f config.env ] || { echo "找不到 config.env：先执行 cp config.env.example config.env 并填好"; exit 1; }
set -a; source ./config.env; set +a
for v in NAME AWS_REGION VPC_ID BROKER_SUBNET_IDS GATEWAY_SUBNET_IDS NLB_SUBNET_IDS; do
  [ -n "${!v:-}" ] || { echo "config.env 里的 $v 没填"; exit 1; }
done
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION" AWS_PAGER=""

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
MSK_STACK="$NAME-msk"
GW_STACK="$NAME-gateway"
ALARM_STACK="$NAME-alarms"
MON_STACK="$NAME-monitoring"

output() {   # output <栈名> <输出名>
  aws cloudformation describe-stacks --stack-name "$1" --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}

stack_status() {
  aws cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo NONE
}

# aws cloudformation deploy 自带的等待最长约 1 小时；这里自己再等一层，并在失败时把原因打出来
deploy_stack() {   # deploy_stack <栈名> <模板> <参数...>
  local stack=$1 template=$2; shift 2
  # 第一次创建就失败的栈会停在 ROLLBACK_COMPLETE，不删掉就没法再部署
  if [ "$(stack_status "$stack")" = ROLLBACK_COMPLETE ]; then
    echo "  $stack: 上次创建失败，先删除残留的空栈"
    aws cloudformation delete-stack --stack-name "$stack"
    aws cloudformation wait stack-delete-complete --stack-name "$stack"
  fi
  aws cloudformation deploy --stack-name "$stack" --template-file "$template" --no-fail-on-empty-changeset \
      --capabilities CAPABILITY_IAM --tags "Project=$NAME" --parameter-overrides "$@" || true
  while true; do
    local status; status=$(stack_status "$stack")
    case "$status" in
      *_IN_PROGRESS) echo "  $stack: $status"; sleep 30 ;;
      CREATE_COMPLETE|UPDATE_COMPLETE) echo "  $stack: $status"; return 0 ;;
      *) echo "  $stack: $status"
         aws cloudformation describe-stack-events --stack-name "$stack" --max-items 30 \
           --query "StackEvents[?contains(ResourceStatus, 'FAILED')].[LogicalResourceId,ResourceStatusReason]" --output text | head -10
         return 1 ;;
    esac
  done
}

cmd_msk() {
  # Open Monitoring 只在集群建好之后再打开：建集群时就带上它，实测 SCRAM 账号关联一直完不成，整个栈被回滚
  local open=${MSK_OPEN_MONITORING:-false}
  if [ "$open" = true ] && [ "$(stack_status "$MSK_STACK")" = NONE ]; then
    echo "MSK_OPEN_MONITORING=true 要等集群建好后才能生效：这次先不带它建集群，建好后再执行一次 ./deploy.sh msk（约 5 分钟，不影响写入）"
    open=false
  fi
  deploy_stack "$MSK_STACK" cfn/msk.yaml \
    "Name=$NAME" "VpcId=$VPC_ID" "BrokerSubnetIds=$BROKER_SUBNET_IDS" \
    "BrokerInstanceType=${BROKER_INSTANCE_TYPE:-express.m8g.xlarge}" "KafkaVersion=${KAFKA_VERSION:-4.2.x.kraft}" \
    "TopicPrefix=${TOPIC_PREFIX:-ga4-}" "Partitions=${PARTITIONS:-24}" "RetentionMs=$(( ${RETENTION_HOURS:-72} * 3600000 ))" \
    "OpenMonitoring=$open"
  echo "MSK 集群: $(output "$MSK_STACK" ClusterArn)"
}

image_tag() {   # 用 gateway/ 目录内容的哈希做标签：配置一改，标签就变，gateway 这一步就会滚动发布
  cat gateway/Dockerfile.nginx gateway/nginx.conf gateway/Dockerfile.vector gateway/vector.yaml | sha256sum | cut -c1-12
}

cmd_images() {
  local tag; tag=$(image_tag)
  aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
  for name in nginx vector; do
    aws ecr describe-repositories --repository-names "$NAME/$name" >/dev/null 2>&1 ||
      aws ecr create-repository --repository-name "$NAME/$name" --image-scanning-configuration scanOnPush=true >/dev/null
    docker buildx build --platform linux/arm64 -f "gateway/Dockerfile.$name" -t "$REGISTRY/$NAME/$name:$tag" --push gateway/
  done
  echo "镜像标签: $tag"
}

cmd_gateway() {
  local tag cluster brokers; tag=$(image_tag)
  for name in nginx vector; do
    aws ecr describe-images --repository-name "$NAME/$name" --image-ids "imageTag=$tag" >/dev/null 2>&1 ||
      { echo "ECR 里没有 $NAME/$name:$tag：gateway/ 下的文件改过之后要先执行 ./deploy.sh images"; exit 1; }
  done
  cluster=$(output "$MSK_STACK" ClusterArn)
  # get-bootstrap-brokers 每次返回的 broker 顺序不固定；不排序的话任务定义会被当成有变化，白白触发一次滚动发布
  brokers=$(aws kafka get-bootstrap-brokers --cluster-arn "$cluster" --query BootstrapBrokerStringSaslScram --output text | tr ',' '\n' | sort | paste -sd, -)
  deploy_stack "$GW_STACK" cfn/gateway.yaml \
    "Name=$NAME" "VpcId=$VPC_ID" "GatewaySubnetIds=$GATEWAY_SUBNET_IDS" "NlbSubnetIds=$NLB_SUBNET_IDS" \
    "NlbScheme=${NLB_SCHEME:-internal}" "ClientCidr=${CLIENT_CIDR:-10.0.0.0/8}" "CertificateArn=${CERTIFICATE_ARN:-}" \
    "NginxImage=$REGISTRY/$NAME/nginx:$tag" "VectorImage=$REGISTRY/$NAME/vector:$tag" \
    "BootstrapServers=$brokers" "ScramSecretArn=$(output "$MSK_STACK" ScramSecretArn)" "SecretKeyArn=$(output "$MSK_STACK" SecretKeyArn)" \
    "BrokerSecurityGroupId=$(output "$MSK_STACK" BrokerSecurityGroupId)" \
    "TopicPrefix=${TOPIC_PREFIX:-ga4-}" "KeyField=${KEY_FIELD:-user_pseudo_id}" "Compression=${COMPRESSION:-zstd}" \
    "TaskCpu=${TASK_CPU:-4096}" "TaskMemory=${TASK_MEMORY:-8192}" "MinTasks=${MIN_TASKS:-3}" "MaxTasks=${MAX_TASKS:-12}" \
    "CpuTargetPercent=${CPU_TARGET_PERCENT:-55}"
  # 模板里故意不写任务数（避免每次更新把自动伸缩扩出来的任务打回去）。首次部署时服务先起 1 个任务，
  # 自动伸缩注册后会自己把它拉到 MIN_TASKS；下面这段只是兜底，万一没拉起来就手动补上
  local desired; desired=$(aws ecs describe-services --cluster "$NAME" --services gateway --query 'services[0].desiredCount' --output text)
  if [ "$desired" -lt "${MIN_TASKS:-3}" ]; then
    aws ecs update-service --cluster "$NAME" --service gateway --desired-count "${MIN_TASKS:-3}" >/dev/null
  fi
  echo "等任务全部就绪 ..."
  aws ecs wait services-stable --cluster "$NAME" --services gateway
  cmd_status
}

cmd_alarms() {
  deploy_stack "$ALARM_STACK" cfn/alarms.yaml \
    "Name=$NAME" "LogGroupName=$(output "$GW_STACK" LogGroup)" \
    "LoadBalancerFullName=$(output "$GW_STACK" LoadBalancerFullName)" "TargetGroupFullName=$(output "$GW_STACK" TargetGroupFullName)" \
    "CertificateArn=${CERTIFICATE_ARN:-}" "TopicPrefix=${TOPIC_PREFIX:-ga4-}" \
    "MinTasks=${MIN_TASKS:-3}" "MaxTasks=${MAX_TASKS:-12}" "AlarmEmail=${ALARM_EMAIL:-}" \
    "Error5xxPerMinute=${ALARM_5XX_PER_MINUTE:-100}" \
    "BrokerIngressAlarmBytesPerSec=$(( ${ALARM_BROKER_INGRESS_MBPS:-25} * 1000000 ))" "NoDataAlarm=${ALARM_NO_DATA:-true}"
  echo "紧急通知主题: $(output "$ALARM_STACK" UrgentTopicArn)"
  echo "一般通知主题: $(output "$ALARM_STACK" NoticeTopicArn)"
  [ -n "${ALARM_EMAIL:-}" ] && echo "已订阅 $ALARM_EMAIL：要去邮箱里点确认链接，否则收不到通知"
  alarm_states
}

alarm_states() {
  aws cloudwatch describe-alarms --alarm-name-prefix "$NAME-" \
    --query 'sort_by(MetricAlarms, &AlarmName)[].[AlarmName,StateValue]' --output table
}

cmd_alarm-test() {
  local name
  for name in "$NAME-urgent-gateway-5xx-sustained" "$NAME-notice-gateway-5xx-burst"; do
    aws cloudwatch set-alarm-state --alarm-name "$name" --state-value ALARM --state-reason "手动演练：验证通知渠道（./deploy.sh alarm-test）"
    echo "已把 $name 置为 ALARM。CloudWatch 下一次评估时会自己改回真实状态（约 1 分钟）"
  done
  echo "两个通知主题各应收到一条通知；urgent 那条恢复时还会再收到一条 OK 通知。"
}

cmd_monitoring() {
  local mode=${1:-on} out=".work/$NAME/monitoring"
  if [ "$mode" = off ]; then
    if [ "$(stack_status "$MON_STACK")" != NONE ]; then
      aws cloudformation delete-stack --stack-name "$MON_STACK"
      aws cloudformation wait stack-delete-complete --stack-name "$MON_STACK"
      echo "已收回安全组上给 Prometheus 的放行"
    fi
    rm -rf "$out"
    echo "抓取任务、告警规则和大盘要自己从 Prometheus / Grafana 里删掉；给 Prometheus 身份加的 IAM 权限也要自己收回"
    return 0
  fi
  [ "$mode" = on ] || { echo "用法: PROM_SOURCE=<CIDR|sg-id> ./deploy.sh monitoring [on|off]"; exit 1; }
  [ -n "${PROM_SOURCE:-}" ] || { echo "要指定 Prometheus 服务器从哪来：PROM_SOURCE=10.0.0.10/32（或安全组 sg-...）./deploy.sh monitoring"; exit 1; }
  local cidr="" sg=""
  case "$PROM_SOURCE" in sg-*) sg=$PROM_SOURCE ;; *) cidr=$PROM_SOURCE ;; esac
  local msk_arn open
  msk_arn=$(output "$MSK_STACK" ClusterArn)
  # 以集群上实际的设置为准，不看 config.env：没打开的话放行端口、生成规则都没有意义
  open=$(aws kafka describe-cluster-v2 --cluster-arn "$msk_arn" --query 'ClusterInfo.Provisioned.OpenMonitoring.Prometheus.JmxExporter.EnabledInBroker' --output text)
  [ "$open" = True ] && open=true || open=false
  deploy_stack "$MON_STACK" cfn/monitoring.yaml "PromSourceCidr=$cidr" "PromSourceSecurityGroupId=$sg" \
    "GatewaySecurityGroupId=$(output "$GW_STACK" GatewaySecurityGroupId)" \
    "BrokerSecurityGroupId=$(output "$MSK_STACK" BrokerSecurityGroupId)" "OpenMonitoring=$open"

  local ecs_arn urgent notice
  ecs_arn="arn:aws:ecs:$AWS_REGION:$ACCOUNT:cluster/$NAME"
  urgent="<紧急通知的 SNS 主题 ARN>"; notice="<提醒通知的 SNS 主题 ARN>"
  if [ "$(stack_status "$ALARM_STACK")" != NONE ]; then
    urgent=$(output "$ALARM_STACK" UrgentTopicArn); notice=$(output "$ALARM_STACK" NoticeTopicArn)
  fi
  render() {
    sed -e "s|__NAME__|$NAME|g" -e "s|__REGION__|$AWS_REGION|g" -e "s|__ECS_CLUSTER_ARN__|$ecs_arn|g" \
        -e "s|__MSK_CLUSTER_ARN__|$msk_arn|g" -e "s|__MIN_TASKS__|${MIN_TASKS:-3}|g" \
        -e "s|__URGENT_TOPIC_ARN__|$urgent|g" -e "s|__NOTICE_TOPIC_ARN__|$notice|g" \
        -e "s|__TOPIC_PREFIX__|${TOPIC_PREFIX:-ga4-}|g" -e "s|__INGRESS_BYTES__|$(( ${ALARM_BROKER_INGRESS_MBPS:-25} * 1000000 ))|g" "$1"
  }
  mkdir -p "$out"
  render monitoring/prometheus-scrape.yml.tpl > "$out/prometheus-scrape.yml"
  render monitoring/gateway-alerts.yml.tpl    > "$out/gateway-alerts.yml"
  render monitoring/alertmanager-sns.yml.tpl  > "$out/alertmanager-sns.yml"
  cp monitoring/grafana-gateway-overview.json "$out/"
  local msk_statement=""
  if [ "$open" = true ]; then
    render monitoring/prometheus-scrape-msk.yml.tpl >> "$out/prometheus-scrape.yml"
    render monitoring/msk-alerts.yml.tpl > "$out/msk-alerts.yml"
    msk_statement=',
    {"Sid": "FindBrokers", "Effect": "Allow", "Action": ["kafka:DescribeClusterV2", "kafka:ListNodes"], "Resource": "'$msk_arn'"},
    {"Sid": "ListKafkaClusters", "Effect": "Allow", "Action": "kafka:ListClustersV2", "Resource": "*"}'
  fi
  cat > "$out/prometheus-discovery-policy.json" <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {"Sid": "FindGatewayTasks", "Effect": "Allow",
     "Action": ["ecs:DescribeClusters", "ecs:DescribeServices", "ecs:DescribeTasks"],
     "Resource": ["$ecs_arn", "arn:aws:ecs:$AWS_REGION:$ACCOUNT:cluster/default", "arn:aws:ecs:$AWS_REGION:$ACCOUNT:service/$NAME/*", "arn:aws:ecs:$AWS_REGION:$ACCOUNT:task/$NAME/*"]},
    {"Sid": "ListInThisCluster", "Effect": "Allow", "Action": ["ecs:ListServices", "ecs:ListTasks"], "Resource": "*",
     "Condition": {"ArnEquals": {"ecs:cluster": "$ecs_arn"}}},
    {"Sid": "ReadTaskNetworkInterfaces", "Effect": "Allow", "Action": "ec2:DescribeNetworkInterfaces", "Resource": "*"}$msk_statement
  ]
}
JSON
  cat > "$out/alertmanager-sns-policy.json" <<JSON
{"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Action": "sns:Publish", "Resource": ["$urgent", "$notice"]}]}
JSON
  echo "已放行 $PROM_SOURCE 访问网关任务的 9598$([ "$open" = true ] && echo "、broker 的 11001-11002")。生成的文件在 $out/："
  ls -1 "$out"
  if [ "$(stack_status "$ALARM_STACK")" = NONE ]; then
    echo "告警栈没有部署，alertmanager-sns.yml 里的主题 ARN 是占位符：先执行 ./deploy.sh alarms 再重跑这一步，或者换成自己的接收方"
  fi
  [ "$open" = true ] || echo "MSK 没有打开 Open Monitoring，这次只接了网关的指标。要接 broker 的指标：config.env 里设 MSK_OPEN_MONITORING=true，执行 ./deploy.sh msk，再重跑这一步"
}

cmd_status() {
  echo "入口: $(output "$GW_STACK" Endpoint)"
  aws ecs describe-services --cluster "$NAME" --services gateway \
    --query 'services[0].{desired:desiredCount,running:runningCount,pending:pendingCount,taskDefinition:taskDefinition}' --output table
  local tg; tg=$(aws cloudformation describe-stack-resource --stack-name "$GW_STACK" --logical-resource-id TargetGroup \
    --query 'StackResourceDetail.PhysicalResourceId' --output text)
  aws elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id,Target.AvailabilityZone,TargetHealth.State]' --output table
  if [ "$(stack_status "$ALARM_STACK")" = NONE ]; then
    echo "告警还没有部署：执行 ./deploy.sh alarms"
  else
    alarm_states
  fi
}

cmd_smoke() {
  tools/smoke.sh "$(output "$GW_STACK" Endpoint)"
}

cmd_destroy() {
  read -r -p "将删除 $NAME 的全部栈（监控接入、告警、网关、MSK）和 ECR 里的镜像（topic 里的数据一并删除）。输入 $NAME 确认: " answer
  [ "$answer" = "$NAME" ] || { echo "已取消"; exit 1; }
  rm -rf ".work/$NAME"
  for stack in "$MON_STACK" "$ALARM_STACK" "$GW_STACK" "$MSK_STACK"; do
    if [ "$(stack_status "$stack")" != NONE ]; then
      aws cloudformation delete-stack --stack-name "$stack"
      echo "删除 $stack ..."
      aws cloudformation wait stack-delete-complete --stack-name "$stack"
    fi
    if [ "$stack" = "$GW_STACK" ]; then
      for name in nginx vector; do
        aws ecr delete-repository --repository-name "$NAME/$name" --force >/dev/null 2>&1 || true
      done
      # Container Insights 自动建的日志组不属于栈，要单独删
      aws logs delete-log-group --log-group-name "/aws/ecs/containerinsights/$NAME/performance" >/dev/null 2>&1 || true
    fi
  done
  echo "已删除。KMS 密钥按 AWS 的规则进入 30 天待删除期。"
}

case "${1:-}" in
  msk|images|gateway|alarms|alarm-test|status|smoke|destroy) "cmd_$1" ;;
  monitoring) cmd_monitoring "${2:-on}" ;;
  *) sed -n '2,15p' "$0"; exit 1 ;;
esac

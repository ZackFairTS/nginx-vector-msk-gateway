#!/usr/bin/env bash
# 埋点网关（nginx + Vector on Fargate → MSK Express）的部署脚本。
#
#   ./deploy.sh msk       建 MSK 集群、SCRAM 账号、topic            （约 30-40 分钟）
#   ./deploy.sh images    构建并推送 nginx / Vector 两个镜像（linux/arm64）
#   ./deploy.sh gateway   建或更新 NLB + ECS 服务                     （约 5-10 分钟；改了配置或镜像后重跑这一步就是滚动发布）
#   ./deploy.sh status    看入口地址、任务数、NLB 目标健康
#   ./deploy.sh smoke     发 4 个测试请求（内网 NLB 要在 VPC 里执行）
#   ./deploy.sh destroy   全部删除
#
# 第一次部署按 msk → images → gateway 的顺序执行。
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

output() {   # output <栈名> <输出名>
  aws cloudformation describe-stacks --stack-name "$1" --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}

stack_status() {
  aws cloudformation describe-stacks --stack-name "$1" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo NONE
}

# aws cloudformation deploy 自带的等待最长约 1 小时；这里自己再等一层，并在失败时把原因打出来
deploy_stack() {   # deploy_stack <栈名> <模板> <参数...>
  local stack=$1 template=$2; shift 2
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
  deploy_stack "$MSK_STACK" cfn/msk.yaml \
    "Name=$NAME" "VpcId=$VPC_ID" "BrokerSubnetIds=$BROKER_SUBNET_IDS" \
    "BrokerInstanceType=${BROKER_INSTANCE_TYPE:-express.m8g.xlarge}" "KafkaVersion=${KAFKA_VERSION:-4.2.x.kraft}" \
    "TopicPrefix=${TOPIC_PREFIX:-ga4-}" "Partitions=${PARTITIONS:-24}" "RetentionMs=$(( ${RETENTION_HOURS:-72} * 3600000 ))"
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
    "TopicPrefix=${TOPIC_PREFIX:-ga4-}" "KeyField=${KEY_FIELD:-user_pseudo_id}" "Compression=${COMPRESSION:-lz4}" \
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

cmd_status() {
  echo "入口: $(output "$GW_STACK" Endpoint)"
  aws ecs describe-services --cluster "$NAME" --services gateway \
    --query 'services[0].{desired:desiredCount,running:runningCount,pending:pendingCount,taskDefinition:taskDefinition}' --output table
  local tg; tg=$(aws cloudformation describe-stack-resource --stack-name "$GW_STACK" --logical-resource-id TargetGroup \
    --query 'StackResourceDetail.PhysicalResourceId' --output text)
  aws elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id,Target.AvailabilityZone,TargetHealth.State]' --output table
}

cmd_smoke() {
  tools/smoke.sh "$(output "$GW_STACK" Endpoint)"
}

cmd_destroy() {
  read -r -p "将删除 $GW_STACK、$MSK_STACK 两个栈和 ECR 里的镜像（topic 里的数据一并删除）。输入 $NAME 确认: " answer
  [ "$answer" = "$NAME" ] || { echo "已取消"; exit 1; }
  for stack in "$GW_STACK" "$MSK_STACK"; do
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
  msk|images|gateway|status|smoke|destroy) "cmd_$1" ;;
  *) sed -n '2,12p' "$0"; exit 1 ;;
esac

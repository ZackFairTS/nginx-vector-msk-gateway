#!/usr/bin/env bash
# Prometheus 低于 3.8（没有 aws_sd_configs 的 ecs 角色）时的替代办法：
# 把当前在运行的网关任务写成 file_sd 的目标文件，用 cron 每分钟跑一次。
#   用法:  tools/prom-file-sd.sh <NAME> <地域> <输出文件>
#   cron:  * * * * * /path/tools/prom-file-sd.sh my-gateway ap-northeast-1 /etc/prometheus/file_sd/gateway-my-gateway.json
#   prometheus.yml 里把 aws_sd_configs 和 relabel_configs 整段换成:
#     file_sd_configs: [{files: [/etc/prometheus/file_sd/gateway-<NAME>.json]}]
# 需要的权限和 prometheus-discovery-policy.json 相同（ecs:ListTasks、ecs:DescribeTasks）。
set -euo pipefail
name=$1 region=$2 out=$3
tasks=$(aws ecs list-tasks --region "$region" --cluster "$name" --service-name gateway --desired-status RUNNING --query 'taskArns' --output text)
if [ -z "$tasks" ] || [ "$tasks" = "None" ]; then
  echo '[]' > "$out.tmp"
else
  # shellcheck disable=SC2086
  aws ecs describe-tasks --region "$region" --cluster "$name" --tasks $tasks --output json |
    python3 -c '
import json, sys
name = sys.argv[1]
out = []
for t in json.load(sys.stdin)["tasks"]:
    if t.get("lastStatus") != "RUNNING": continue
    ips = [d["value"] for a in t.get("attachments", []) for d in a.get("details", []) if d["name"] == "privateIPv4Address"]
    if ips:
        out.append({"targets": [ips[0] + ":9598"],
                    "labels": {"cluster": name, "instance": t["taskArn"].rsplit("/", 1)[1], "az": t.get("availabilityZone", "")}})
json.dump(out, sys.stdout, indent=1)' "$name" > "$out.tmp"
fi
mv "$out.tmp" "$out"    # 原子替换，Prometheus 不会读到写了一半的文件

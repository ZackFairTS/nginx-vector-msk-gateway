#!/usr/bin/env bash
# 往网关发 4 个请求：一批正常事件发两次（gzip 和明文各一次，期望 200，进 <前缀>events）、一个不是 JSON 数组的请求体（期望 200，进 <前缀>bad）、健康检查。
# 用法: tools/smoke.sh https://<NLB 域名>/track        自签证书加 -k: CURL_OPTS=-k tools/smoke.sh ...
set -euo pipefail
url=${1:?用法: smoke.sh <入口地址>}
now=$(date +%s)
body=$(printf '[{"event_name":"smoke_test","event_timestamp":%s000000,"user_pseudo_id":"smoke-user-1","event_params":[{"key":"n","value":{"int_value":1}}]},{"event_name":"smoke_test","event_timestamp":%s000001,"user_pseudo_id":"smoke-user-2","event_params":[]}]' "$now" "$now")
send() { curl -sS ${CURL_OPTS:-} -m 20 -o /dev/null -w '%{http_code} %{time_total}s' "$@"; }
echo "正常事件(gzip):  $(printf '%s' "$body" | gzip -c | send -X POST -H 'Content-Type: application/json' -H 'Content-Encoding: gzip' --data-binary @- "$url")"
echo "正常事件(明文):  $(send -X POST -H 'Content-Type: application/json' --data-binary "$body" "$url")"
echo "坏的请求体:      $(send -X POST --data-binary 'not json' "$url")"
echo "健康检查:        $(send "${url%/track}/health")"
